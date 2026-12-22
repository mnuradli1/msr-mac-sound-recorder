import AppKit
import AVFoundation
import CoreGraphics
import Combine
import Foundation
import SwiftUI
import Network
import UniformTypeIdentifiers
import MSRCore
import MSRServices

enum AppNoticeSeverity {
    case info
    case success
    case warning
    case error
}

enum RecordingDetailTab: String, CaseIterable, Identifiable {
    case review = "Review"
    case notes = "Notes"
    case export = "Export"
    var id: String { rawValue }
}

/// A dismissible message about library or AI activity (rename, delete,
/// import, export, summaries, a recording saved while the user was elsewhere).
/// Kept apart from `workflowState`, which belongs to the capture session.
/// Set once, read from any thread: tells work that cannot be interrupted
/// to stop before its next step.
final class StopFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false

    var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    func stop() {
        lock.lock()
        stopped = true
        lock.unlock()
    }
}

struct ActivityNotice: Equatable, Identifiable {
    let id = UUID()
    var severity: AppNoticeSeverity
    var message: String
    /// "Open" in the banner selects this recording.
    var openRecordingID: UUID?
}

/// What "Retry all failed" would send, for its confirmation.
struct RetryAllFailedSummary: Equatable {
    /// Retried by default (nothing reached the provider, or it refused).
    var recordingIDs: [UUID]
    var totalSeconds: TimeInterval
    var skippedWithoutAudio: Int
    var providerName: String
    /// Failed after the upload completed or while it was being processed
    /// (`TranscriptionFailureKind.mayHaveBeenProcessed`): the provider may
    /// already have transcribed and billed them. Only retried when
    /// `includePossiblyProcessed` (the confirmation's checkbox, off by default).
    var possiblyProcessedIDs: [UUID] = []
    var possiblyProcessedSeconds: TimeInterval = 0
    var includePossiblyProcessed = false
    /// Failed recordings whose audio was removed ("Delete Audio, Keep
    /// Notes"): they can never be transcribed again, so they are skipped.
    var skippedAudioRemoved = 0

    /// The recordings that "Retry" would queue now.
    var selectedIDs: [UUID] { includePossiblyProcessed ? recordingIDs + possiblyProcessedIDs : recordingIDs }
    var selectedSeconds: TimeInterval { includePossiblyProcessed ? totalSeconds + possiblyProcessedSeconds : totalSeconds }
}

/// "Transcribe range" over an existing transcript, until the user confirms
/// replacing it (a range transcript is never merged into the old one).
struct RangeTranscriptionConfirmation: Equatable {
    var recordingID: UUID
    var startSeconds: TimeInterval
    var endSeconds: TimeInterval
    /// `nil`: the whole recording.
    var trimRange: AudioTrimRange?
}

struct SetupHealthItem: Identifiable, Equatable {
    let id: String
    let title: String
    let detail: String
    let severity: AppNoticeSeverity
    let systemImage: String
}

@MainActor
final class AppViewModel: ObservableObject {
    @Published var recordings: [RecordingItem] = []
    /// What the sidebar rows draw for each recording (transcript/summary
    /// presence and badges). Rebuilt once per library load and updated when
    /// the app writes a sidecar, so rendering a row never touches the disk.
    @Published private(set) var recordingRowFacts: [UUID: RecordingRowFacts] = [:]
    /// Storage management: sizes, "Delete Audio, Keep Notes", retention (AppViewModel+Storage.swift).
    let storage = StorageController()
    @Published var selectedRecording: RecordingItem?
    @Published var selectedSource: AudioSource = .micAndSystem
    @Published var settings: AppSettings
    /// The capture session's state. Written only by the session code paths
    /// (start, resume, pause, suspend, finalize, sleep save, recovery, capture
    /// failure); library and AI actions report through `activityNotice` and
    /// `statusMessage` (`reportLibraryOutcome`), so browsing the library during
    /// a recording can never knock the session out of `.recording`.
    @Published private(set) var workflowState: RecordingWorkflowState = .ready {
        didSet { if libraryWatcherMissedEvents { resumeLibraryWatcherAfterBusy() } }
    }
    /// Outcome of the last library/AI action, or a session note (playback
    /// while recording, "Recording saved" while the user was elsewhere).
    @Published var activityNotice: ActivityNotice?
    /// Providers whose account has a billing problem: their queued jobs stay
    /// queued ("Paused: billing problem") until `resumeTranscriptionQueue()`.
    @Published private(set) var billingPausedProviders: Set<AIProvider> = []
    /// When each billing pause began; persisted (`BillingPauseStore`) so a
    /// relaunch does not send the paused jobs again, and lifted after 24 h.
    private var billingPausedSince: [AIProvider: Date] = [:]
    /// One dismissible banner for a billing problem (not one per job).
    @Published var billingNotice: String?
    /// Set by "Retry all failed" until the user confirms or cancels.
    @Published var retryAllFailedConfirmation: RetryAllFailedSummary?
    /// Set by "Transcribe range" over an existing transcript until the user
    /// confirms replacing it or cancels.
    @Published var rangeTranscriptionConfirmation: RangeTranscriptionConfirmation?
    @Published var statusMessage = "Ready" {
        didSet {
            guard statusMessage != oldValue else { return }
            NSAccessibility.post(
                element: NSApp as Any,
                notification: .announcementRequested,
                userInfo: [.announcement: statusMessage, .priority: NSAccessibilityPriorityLevel.medium.rawValue]
            )
        }
    }
    @Published var transcriptText = "" {
        didSet { readModeCache = nil }
    }
    @Published var summaryText = ""
    @Published var recordingSearchQuery = ""
    @Published var renameDraft = ""
    @Published var showingRename = false
    @Published var elevenLabsKeyDraft = ""
    @Published var openAIKeyDraft = ""
    @Published var deepSeekKeyDraft = ""
    @Published var transcriptionStartedAt: Date?
    @Published var selectedTranscriptionJob: TranscriptionJob?
    /// The single in-memory source for job state in render paths (see `job(for:)`).
    @Published var transcriptionJobs: [TranscriptionJob] = [] {
        didSet {
            jobsByRecordingID = Self.latestJobByRecording(transcriptionJobs)
            transcriptionJobsGeneration &+= 1
        }
    }
    @Published var transcriptSegments: [TranscriptSegment] = [] {
        didSet { readModeCache = nil }
    }
    @Published var selectedDetailTab: RecordingDetailTab = .review
    /// Meter levels and elapsed time. Kept out of this object: they change
    /// many times a second while recording, and every `@Published` change here
    /// re-renders every view observing the model (sidebar, detail, commands).
    let live = RecordingLiveState()
    /// Playback position/duration, play state, review waveform and trim range;
    /// separate for the same reason (4 Hz while playing, continuous while a
    /// trim slider is dragged).
    let playback = PlaybackState()
    /// Notes tab search highlighting and find & replace (`TranscriptFindController`).
    lazy var transcriptFind = TranscriptFindController(owner: self)
    /// 1.5 capture options: excluded apps and recording quality (`AppViewModel+Capture.swift`).
    let captureOptions = CaptureOptionsController()
    /// The menu-bar quick recorder (status item + panel). Installed by the app
    /// scene (`installQuickRecorder()`); `nil` in tests and other hosts.
    private(set) var quickRecorder: QuickRecorderController?
    /// Update check, status-message log and diagnostics export (`AppViewModel+Distribution.swift`).
    let distribution = DistributionController()
    @Published var selectedExportFormat: TranscriptExportFormat = .markdown
    @Published var exportPreview = ""
    @Published var transcriptSaveMessage = ""
    @Published var lastExportURL: URL?
    @Published var setupHealthItems: [SetupHealthItem] = []
    @Published var microphoneDevices: [MicrophoneDevice] = []
    @Published var credentialStatusMessage = ""
    @Published var credentialStatusSeverity: AppNoticeSeverity = .info
    @Published var isTestingCredential = false
    @Published var localAPIStatusMessage = ""
    @Published var recoveryMessage = ""
    @Published var recoveryNoticeSeverity: AppNoticeSeverity = .info
    /// Set when auto-transcribe is on but could not run for the recording that
    /// just finished (for example no API key for the provider). Cleared when the
    /// next recording starts, when settings or keys change, or by
    /// `clearAutoTranscribeNotice()`.
    @Published var autoTranscribeNotice: String?
    /// Set when auto-title renamed a recording, e.g. `Titled “Launch date and onboarding owner”`.
    @Published var lastAutoTitleNotice: String?
    /// Set when auto-summarize finished for a recording: `Summary ready via DeepSeek`
    /// or `Auto-summary failed: …`. Dismissible, like `lastAutoTitleNotice`.
    @Published var lastAutoSummaryNotice: String?
    /// Whether `lastAutoSummaryNotice` reports a failure (warning) or a summary (success).
    @Published private(set) var lastAutoSummaryFailed = false
    /// Which text model wrote each summary produced in this run (not stored on
    /// disk), for the Summary panel's "via …" label.
    @Published private(set) var summaryProviderByRecording: [UUID: TextModelProvider] = [:]
    /// Credentials with a key available (session, environment or Keychain),
    /// cached by `refreshSetupHealth()` so views never query the Keychain while rendering.
    @Published private(set) var savedCredentials: Set<CredentialProvider> = []
    /// Outcome of the auto-summarize step per recording in this run (scenario diagnostics).
    private(set) var autoSummaryOutcomes: [UUID: AutoSummaryOutcome] = [:]
    /// Matches of the current query (`nil` when not searching), as streamed by
    /// `searchIndexer` for `searchGeneration`.
    @Published private var filteredRecordingIDs: [UUID]?
    /// Bumped per query; results of an older query are dropped.
    private var searchGeneration = 0
    /// The recording whose transcript is being published (auto-title runs
    /// after the job is marked completed; the summary runs afterwards, on its own).
    @Published private var publishingRecordingID: UUID?
    /// Recordings whose summary is being generated (auto-summarize after a
    /// transcription, or Summarize). Blocks only that recording's summary
    /// editing and summary/transcribe actions; the queue keeps running.
    @Published private(set) var summarizingRecordingIDs: Set<UUID> = []
    /// The text model each in-flight summary uses, for the Summary panel header.
    private var summarizingProviders: [UUID: TextModelProvider] = [:]
    /// In-flight auto-summary tasks, cancelled when the app quits.
    /// The task writing each recording's summary (manual or automatic), so
    /// it can be cancelled.
    private var summaryTasks: [UUID: Task<Void, Never>] = [:]
    /// The run each entry of `summarizingRecordingIDs` belongs to. A run that
    /// was cancelled (and maybe started again) no longer holds the token, so
    /// its late reply writes nothing and its unwind clears nothing.
    private var summaryRunTokens: [UUID: UUID] = [:]

    private let settingsStore = UserDefaultsSettingsStore()
    private let billingPauseStore: BillingPauseStore
    private let keyStore: APIKeyStore
    private let credentialValidator = CredentialValidator()
    private let recorder: AudioRecording
    private let aiService: ProviderAIService
    private let libraryFactory: (URL) -> any RecordingLibraryServing
    private let recordingsFolderOverride: URL?
    private var localServer: LocalHTTPServer?
    private var recordingSessionClock: RecordingSessionClock?
    private var temporaryAudioURL: URL?
    private var completedSegmentURLs: [URL] = []
    private var currentSessionManifest: RecordingSessionManifest?
    private var currentSessionSource: AudioSource?
    private var currentSessionName: String?
    private var audioPlayer: AVAudioPlayer?
    private var playbackTimer: Timer?
    private var recordingTimer: Timer?
    private let recordingActions = RecordingActionCoordinator()
    private var recordingActionInFlight: Bool { recordingActions.actionInFlight }
    var sleepSafetyPending: Bool { recordingActions.sleepPending }
    private var systemSleepCoordinator: SystemSleepCoordinator?
    private var powerEventTask: Task<Void, Never>?
    private var transcriptionQueueTask: Task<Void, Never>?
    private var microphonePeakDuringRecording: Float = 0
    private var systemPeakDuringRecording: Float = 0
    private var powerObserverTokens: [NSObjectProtocol] = []
    private var sleepPreventionActivity: NSObjectProtocol?
    private var settingsWindow: NSWindow?
    private var securityScopedFolderURL: URL?
    private let waveformAnalyzer = WaveformAnalyzer(capacity: 64)
    private var waveformTask: Task<Void, Never>?
    private var transcriptAutosaveTask: Task<Void, Never>?
    private var summaryAutosaveTask: Task<Void, Never>?
    private var recordingSearchTask: Task<Void, Never>?
    private var windowSaveTask: Task<Void, Never>?
    private let globalHotkeyService = GlobalHotkeyService()
    private let folderWatcher = RecordingFolderWatcher()
    /// Full-text index (folded metadata always, transcript/summary text
    /// compressed within a byte budget); every query runs on it, off main.
    private let searchIndexer = RecordingSearchIndexer()
    /// Writes meeting notes to the notes folder (`AppViewModel+NotesVault.swift`).
    let notesSync = NotesSyncController()
    private var searchIndexTask: Task<Void, Never>?
    private var watchedFolderPath: String?
    /// The library folder as of the last load, patched for the app's own
    /// writes since; folder-watcher events that leave it unchanged are ignored.
    private(set) var libraryFolderSnapshot: LibraryFolderSnapshot?
    /// `transcriptionJobs` indexed by recording (the first, i.e. most recently
    /// updated, job of each recording).
    private var jobsByRecordingID: [UUID: TranscriptionJob] = [:]
    /// Bumped on every change to `transcriptionJobs`; the jobs read by a
    /// background load are dropped when memory changed (a job was saved) since.
    private var transcriptionJobsGeneration = 0
    /// Library filesystem work done off the main actor (see `refreshLibrary`).
    private let libraryLoader = LibraryLoader()

    // MARK: Recovery pass and long saves (the ways out)

    /// The recovery pass. Tests replace it with one they can hold.
    var recoveryRunner: @Sendable (URL, @escaping @Sendable () -> Bool) async throws -> [RecordingRecoveryResult] = { folder, shouldStop in
        try await RecordingRecoveryService(folderURL: folder).recoverInterruptedRecordings(shouldStop: shouldStop)
    }
    /// How long a pass runs before "Skip" is offered. The usual
    /// pass at launch finds nothing and ends well before this.
    var recoverySkipOfferDelay: Duration = .seconds(3)
    /// A recovery pass is taking a while: "Skip" frees Record.
    @Published private(set) var canSkipRecovery = false
    /// A pass is running, awaited or skipped. A skipped pass still finishes
    /// the session it is on; no other pass starts until it has returned.
    private var recoveryPassAlive = false
    private var recoveryGeneration = 0
    private var recoveryStop: StopFlag?
    /// The caller waiting for the current pass; `skipRecovery` resumes it with nothing.
    private var recoveryWait: (generation: Int, continuation: CheckedContinuation<Result<[RecordingRecoveryResult], Error>?, Never>)?
    private var recoverySkipOfferTask: Task<Void, Never>?
    private var stateBeforeRecovery: RecordingWorkflowState = .ready

    /// How long a save runs (120 s), or a quit waits for one (30 s), before
    /// the way out is offered. Nothing is stopped when the time is up.
    var savingLongNoticeDelay: Duration = .seconds(120)
    var quitWaitNoticeDelay: Duration = .seconds(30)
    /// A save is taking long: the window says so and offers to quit. A save
    /// cannot be stopped halfway inside the app; quitting can, because the
    /// next launch recovers the recording from what the save wrote down.
    @Published private(set) var savingTakesLong = false
    private var savingLongNoticeTask: Task<Void, Never>?
    /// Called when `savingTakesLong` turns on (set by the app delegate: a
    /// Quit that waits for the save is handed back, so the window answers
    /// again and the way out can be used).
    var savingTakesLongHandler: (() -> Void)?
    /// A Quit was asked for during this save: MSR quits when it is done.
    @Published var quitsWhenSaved = false
    /// Asks before quitting during a save (set by the app delegate).
    var quitWhileSavingHandler: (() -> Void)?
    /// A library load has been reading the recordings folder for
    /// `libraryStallNoticeDelay` (an unmounted or sleeping volume). Only said,
    /// not worked around: every library file operation shares one lock
    /// (`LibraryIO`), so nothing else can read or write the library until
    /// the folder answers.
    @Published private(set) var recordingsFolderNotResponding = false
    /// How long a load may read before the folder counts as not responding.
    /// Tests shorten it.
    var libraryStallNoticeDelay: Duration = .seconds(15)
    private var libraryStallTask: Task<Void, Never>?
    /// Loads asked of the loader, and those of them it has started reading
    /// (a load queued behind other loader work is not timed).
    private var libraryLoadsAsked: Set<UUID> = []
    private var libraryLoadsReading: Set<UUID> = []
    /// Bumped by every library load, sync or async; a background load whose
    /// generation is no longer current when it finishes is dropped.
    private var libraryLoadGeneration = 0
    /// The newest load generation that finished (applied, or dropped by
    /// `onlyWhenIdle`), and the superseded callers waiting for one at least as new.
    private var completedLibraryLoadGeneration = 0
    private var libraryLoadWaiters: [(generation: Int, continuation: CheckedContinuation<Void, Never>)] = []
    /// The newest generation started by a load that must be applied (not
    /// `onlyWhenIdle`). An idle-only load that supersedes it is applied even
    /// when busy, because the superseded caller waits for its result.
    private var newestRequiredLibraryLoadGeneration = 0
    /// Bumped by every in-memory patch of the library (`recordings`, row
    /// facts) made without a reload: rename, speaker rename, delete, sidecar
    /// writes. A background load that was reading while it changed would put
    /// the old state back, so its result is discarded and the load re-run.
    private var libraryMutationCounter = 0
    /// The folder watcher dropped an event while recording or busy; checked
    /// again (with a content re-index) once the workflow is idle.
    private var libraryWatcherMissedEvents = false
    /// Parsed Read-mode transcript; cleared whenever the transcript text or
    /// segments change (not published: it is derived state).
    private var readModeCache: ReadableTranscript?
    private var didBootstrap = false
    /// The settings whose side effects (hotkey, watcher, health, local API) were
    /// last applied; `saveSettings()` only re-runs a side effect when its inputs change.
    private var lastAppliedSettings: AppSettings
    private var settingsSaveTask: Task<Void, Never>?
    /// The folder the running local API server was started for.
    private var localAPIApprovedFolder: URL?
    /// Dev/scenario hook: when `true`, settings changes stay in memory and are
    /// never written to `UserDefaults`.
    var settingsPersistenceSuspended = false
    /// What `loadSelectedSidecars()` last loaded; `loadRecordings()` only reloads
    /// the selection's sidecars (and so resets trims and unsaved edits) when this changes.
    private var lastLoadedSidecarStamp: SidecarStamp?
    /// The recording whose text the transcript and summary editors hold.
    private(set) var editorRecordingID: UUID?
    /// The user typed in the transcript (summary) editor since its text was
    /// last loaded, published or saved. Set only by `userEditedTranscript()`
    /// / `userEditedSummary()` (the editors' bindings), never by programmatic
    /// assignments (`setEditorText`); a flush writes only a dirty editor.
    private(set) var transcriptDirty = false
    private(set) var summaryDirty = false
    /// Modification dates of the transcript and summary files the editors'
    /// text is based on. A flush whose file changed since (a transcript
    /// published, an external edit) never overwrites it: the user's text goes
    /// to a conflict copy instead (`saveEditorConflict`).
    private var editorTranscriptBaseModified: Date?
    private var editorSummaryBaseModified: Date?
    /// The conflict copy holding the editor's text after its file changed
    /// underneath it. Until the editor is loaded again (`setEditorText`),
    /// further edits go to this copy, never over the file, and a library
    /// reload keeps the editor's text.
    private(set) var transcriptConflictURL: URL?
    private(set) var summaryConflictURL: URL?
    /// The user typed in an editor during the current recording session;
    /// finalize then keeps the selection (like `userNavigatedDuringSession`).
    private var userEditedDuringSession = false
    /// A capture failure reported while the session was still `.starting`;
    /// handled as soon as the session reaches `.recording`.
    private var pendingCaptureFailure: Error?
    /// `recoveryMessage` currently describes a capture failure (see `handleCaptureFailure`).
    private var recoveryMessageIsCaptureFailure = false
    /// The user selected (or imported) a recording during the current
    /// session; finalize then leaves the selection alone and offers "Open".
    private var userNavigatedDuringSession = false
    /// The headphones note was shown for the current session.
    private var playbackNoticeShownThisSession = false
    /// Scenario/walkthrough hosts mute the player (its own volume, not the
    /// system's) so test playback never comes out of the speakers.
    var playbackMuted = false {
        didSet { audioPlayer?.volume = playbackMuted ? 0 : 1 }
    }
    /// Sleeps until the queue has something to do again: the earliest
    /// automatic retry, the end of a billing pause, or of a storage backoff.
    private var transcriptionQueueWakeTask: Task<Void, Never>?
    /// The job the queue worker is on right now (set before it is saved as
    /// running, cleared when its attempt returned).
    private var activeTranscriptionJobID: UUID?
    /// Jobs this process started. One that still says `.running` while it is
    /// not the active job has no worker: `settlingStoppedJobs` ends it.
    private var startedTranscriptionJobIDs: Set<UUID> = []
    /// A job's state could not be saved: the queue starts nothing until this
    /// time (or a user action), instead of looping over a job it cannot
    /// record, which could send the same recording again and again.
    @Published private(set) var transcriptionQueueStorageBackoffUntil: Date?
    /// How long the queue waits after a failed save. Tests shorten it.
    var transcriptionStorageBackoff: TimeInterval = 5 * 60
    /// Whether each provider with a queued job had an API key when the queue
    /// last looked (`refreshQueueCredentials`). Views read this instead of
    /// the key store, which may read the Keychain: nothing drawn per row or
    /// per frame touches it.
    @Published private var queueCredentialAvailable: [AIProvider: Bool] = [:]
    private var networkPathMonitor: NWPathMonitor?
    /// The last connectivity reported by `networkPathMonitor` (`true` until it reports).
    private(set) var networkAvailable = true
    /// When the network path last changed (`networkPathChanged`): a
    /// "never connected" failure soon after does not use up a retry.
    private(set) var lastNetworkPathChangeAt: Date?
    /// How close a path change (or wake) may bring a waiting retry:
    /// `TranscriptionRetryPolicy.retryDateAfterPathChange` limits. Tests shorten them.
    var pathChangeRetryMinimumDelay: TimeInterval = TranscriptionRetryPolicy.pathChangeMinimumDelay
    var pathChangeRetryAttemptSpacing: TimeInterval = TranscriptionRetryPolicy.pathChangeAttemptSpacing

    /// - Parameter recorder: the capture engine. `nil` uses `MeetingAudioRecorder`,
    ///   or, for development, `FileReplayRecorder` when the environment variable
    ///   `MSR_FAKE_RECORDER_CLIP` names an existing audio file (each "recording"
    ///   then becomes a copy of that clip; no microphone or screen permission needed).
    /// - Parameters:
    ///   - keyStore: where API keys come from; tests pass one without the
    ///     environment or the Keychain.
    ///   - aiService: the provider clients; tests pass ones on a stub session.
    init(
        recorder: AudioRecording? = nil,
        libraryFactory: @escaping (URL) -> any RecordingLibraryServing = { RecordingLibrary(folderURL: $0) },
        recordingsFolderOverride: URL? = nil,
        keyStore: APIKeyStore? = nil,
        aiService: ProviderAIService? = nil,
        billingPauseDefaults: UserDefaults = .standard
    ) {
        billingPauseStore = BillingPauseStore(defaults: billingPauseDefaults)
        let loadedSettings = settingsStore.load()
        settings = loadedSettings
        lastAppliedSettings = loadedSettings
        self.recorder = recorder ?? Self.makeDefaultRecorder()
        self.libraryFactory = libraryFactory
        self.recordingsFolderOverride = recordingsFolderOverride
        let keys = keyStore ?? APIKeyStore()
        self.keyStore = keys
        self.aiService = aiService ?? ProviderAIService(keyStore: keys, textModelProvider: loadedSettings.summaryProvider)
        self.aiService.textModelProvider = loadedSettings.summaryProvider
        selectedSource = settings.preferredSource
        self.recorder.setMicrophoneDeviceUID(settings.microphoneDeviceID)
        if recordingsFolderOverride == nil, let bookmark = settings.recordingsFolderBookmark {
            var stale = false
            if let url = try? URL(
                resolvingBookmarkData: bookmark,
                options: [.withSecurityScope],
                relativeTo: nil,
                bookmarkDataIsStale: &stale
            ) {
                _ = url.startAccessingSecurityScopedResource()
                securityScopedFolderURL = url
                if stale,
                   let refreshed = try? url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil) {
                    settings.recordingsFolderBookmark = refreshed
                }
            }
        }
        // `onLevelUpdate` (the combined level) is not installed: no view reads
        // it, and each report would cost a main-actor hop and a model publish.
        self.recorder.onSourceLevelUpdate = { [weak self] channel, level in
            Task { @MainActor in
                self?.updateSourceLevel(channel, level)
            }
        }
        // `onCaptureFailure` is installed per capture segment (see `installCaptureFailureHandler`).
        lastAppliedSettings = settings
    }

    private static func makeDefaultRecorder() -> AudioRecording {
        if let path = ProcessInfo.processInfo.environment["MSR_FAKE_RECORDER_CLIP"], !path.isEmpty,
           FileManager.default.fileExists(atPath: path) {
            let recorder = FileReplayRecorder(clipURL: URL(fileURLWithPath: path))
            // `MSR_FAKE_RECORDER_HOLD_STOP=N`: a save that never ends, from
            // the Nth recording on (`quit-while-saving`).
            // `MSR_FAKE_RECORDER_HOLD_SECONDS=S`: only for that long (a slow save).
            let environment = ProcessInfo.processInfo.environment
            recorder.holdsFromStop = environment["MSR_FAKE_RECORDER_HOLD_STOP"].flatMap { Int($0) }
            recorder.holdSeconds = environment["MSR_FAKE_RECORDER_HOLD_SECONDS"].flatMap { Double($0) }
            return recorder
        }
        return MeetingAudioRecorder()
    }

    /// Binds capture-failure reports to one session segment, so a late report from an
    /// earlier (paused) segment can never stop the capture that replaced it.
    private func installCaptureFailureHandler(sessionID: UUID, segmentFileName: String) {
        recorder.onCaptureFailure = { @Sendable [weak self] error in
            Task { @MainActor in
                await self?.handleCaptureFailure(error, sessionID: sessionID, segmentFileName: segmentFileName)
            }
        }
    }

    var isRecording: Bool {
        workflowState.isRecording
    }

    // Read/write forwarding to `live` and `playback` (source compatibility).
    // Views that draw these values observe `live`/`playback` directly.
    var microphoneLevel: Float { live.microphoneLevel }
    var systemLevel: Float { live.systemLevel }
    var recordingElapsed: TimeInterval { live.recordingElapsed }
    var isPlaying: Bool { playback.isPlaying }
    var playbackPosition: TimeInterval { playback.playbackPosition }
    var playbackDuration: TimeInterval { playback.playbackDuration }
    var reviewWaveform: [Float] { playback.reviewWaveform }
    var trimStartSeconds: TimeInterval {
        get { playback.trimStartSeconds }
        set { playback.trimStartSeconds = newValue }
    }
    var trimEndSeconds: TimeInterval {
        get { playback.trimEndSeconds }
        set { playback.trimEndSeconds = newValue }
    }

    var displayedSource: AudioSource {
        workflowState.lockedSource ?? selectedSource
    }

    var sourcePickerDisabled: Bool {
        !canChangeCaptureConfiguration
    }

    /// Source, recordings folder and microphone device are fixed for a
    /// session; changes apply to the next recording.
    var canChangeCaptureConfiguration: Bool {
        RecordingInteractionPolicy.canChangeCaptureConfiguration(during: workflowState)
    }

    var canToggleRecording: Bool {
        if recordingActionInFlight {
            return false
        }
        if isRecording || workflowState.isPaused {
            return true
        }
        return !workflowState.isBusy
    }

    var canPauseRecording: Bool {
        isRecording && !recordingActionInFlight
    }

    var canSavePausedRecording: Bool {
        workflowState.isPaused && !recordingActionInFlight && !completedSegmentURLs.isEmpty
    }

    var recordingButtonTitle: String {
        switch workflowState {
        case .starting:
            return "Starting..."
        case .recording:
            return "Stop Recording"
        case .suspending:
            return "Pausing..."
        case let .paused(_, reason):
            return reason == .systemSleep ? "Resume Recording" : "Resume"
        case .finalizing:
            return "Finalizing..."
        case .recovering:
            return "Recovering..."
        case .ready, .saved, .failed, .transcribing, .summarizing:
            return "Record"
        }
    }

    var recordingButtonSystemImage: String {
        if workflowState.isPaused {
            return "play.circle.fill"
        }
        return isRecording ? "stop.circle.fill" : "record.circle"
    }

    var secondaryRecordingButtonTitle: String? {
        if isRecording {
            return "Pause"
        }
        if workflowState.isPaused {
            return "Save"
        }
        if canSkipRecovery {
            return "Skip"
        }
        return nil
    }

    var secondaryRecordingButtonSystemImage: String {
        if canSkipRecovery { return "forward.end" }
        return workflowState.isPaused ? "checkmark.circle" : "pause.circle"
    }

    var canUseSecondaryRecordingAction: Bool {
        if isRecording {
            return canPauseRecording
        }
        if workflowState.isPaused {
            return canSavePausedRecording
        }
        return canSkipRecovery
    }

    var primaryAction: RecordingPrimaryAction {
        RecordingPrimaryAction.next(transcript: transcriptText, summary: summaryText)
    }

    var primaryActionTitle: String {
        switch primaryAction {
        case .transcribe:
            // A held job names the way out instead of a spinner.
            switch selectedRecordingQueueHold {
            case .billingPaused: return "Resume transcription"
            case .missingCredential: return "Add API key"
            case .offline, .waitingForRetry, .storageUnavailable: return "Retry now"
            case .none: break
            }
            if selectedTranscriptionJob?.status == .queued {
                return "Queued"
            }
            if selectedTranscriptionJob?.status == .running {
                return "Transcribing..."
            }
            if selectedTranscriptionJob?.status == .failed {
                return "Retry transcription"
            }
            return "Transcribe with \(settings.provider.displayName)"
        case .summarize:
            return "Summarize"
        case .copySummary:
            return "Copy Meeting Notes"
        }
    }

    var hasTranscript: Bool {
        !transcriptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var canPlaySelectedRecording: Bool {
        selectedRecording?.hasAudio == true && RecordingInteractionPolicy.canPlayBack(during: workflowState)
    }

    var canSelectHistory: Bool {
        RecordingInteractionPolicy.canSelectHistory(during: workflowState)
    }

    var canMutateRecordingLibrary: Bool {
        RecordingInteractionPolicy.canMutateRecordingLibrary(during: workflowState)
    }

    var canRunPrimaryAction: Bool {
        guard let selectedRecording, canSelectHistory else { return false }
        // A held job is not in flight: the button is its way out
        // (`resolveSelectedQueueHold`).
        if primaryAction == .transcribe, selectedRecordingQueueHold.isHeld { return true }
        // A summary in flight for this recording blocks Summarize and
        // (re-)transcribing it, which would make that summary stale.
        return !hasPendingTranscription(for: selectedRecording.id)
            && !summarizingRecordingIDs.contains(selectedRecording.id)
    }

    /// The selected recording's job is queued but held by a billing pause of
    /// its provider: nothing runs until the pause is lifted.
    var selectedRecordingIsPausedForBilling: Bool {
        selectedRecordingQueueHold == .billingPaused
    }

    /// Why the selected recording's queued job is not starting (`.none`: it
    /// has no queued job, or the job is only waiting for its turn).
    var selectedRecordingQueueHold: TranscriptionQueueHold {
        guard let selectedRecording, let job = job(for: selectedRecording.id) else { return .none }
        return queueHold(for: job)
    }

    /// Why the queue does not start `job` now: the one answer behind the
    /// queue runner, the chips, the Notes overlay and the next-step button.
    func queueHold(for job: TranscriptionJob, now: Date = Date()) -> TranscriptionQueueHold {
        // In memory only (evaluated while rendering): the key answer is the
        // queue's last look, see `queueCredentialAvailable`.
        guard job.status == .queued else { return .none }
        return TranscriptionRetryPolicy.hold(
            for: job,
            now: now,
            billingPaused: billingPausedProviders.contains(job.provider),
            credentialAvailable: queueCredentialAvailable[job.provider] ?? true,
            networkAvailable: networkAvailable,
            storageAvailable: !transcriptionStorageBackoffActive(now: now)
        )
    }

    /// Looks up, once per provider with a queued job, whether its key exists
    /// now. Called where the queue acts on the answer (it is about to pick a
    /// job) and where keys were saved or removed; never while rendering, and
    /// not when job files are merely loaded (loading must not read the
    /// Keychain). A provider the queue has not looked at yet counts as
    /// having a key: its job shows "Queued" until the queue looks.
    private func refreshQueueCredentials() {
        let providers = Set(transcriptionJobs.filter { $0.status == .queued }.map(\.provider))
        guard !providers.isEmpty else { return }
        var updated: [AIProvider: Bool] = queueCredentialAvailable
        for provider in providers { updated[provider] = credentialAvailable(for: provider) }
        if updated != queueCredentialAvailable { queueCredentialAvailable = updated }
    }

    /// The selected recording's job is running: cancelling it asks first,
    /// since what was already sent may still be billed.
    var selectedTranscriptionIsRunning: Bool {
        guard let selectedRecording else { return false }
        return job(for: selectedRecording.id)?.status == .running
    }

    private func transcriptionStorageBackoffActive(now: Date = Date()) -> Bool {
        guard let until = transcriptionQueueStorageBackoffUntil else { return false }
        return until > now
    }

    /// The selected recording has a queued or running job: Cancel is offered
    /// next to the next-step button, not only in the sidebar's queue section.
    var canCancelSelectedTranscription: Bool {
        guard let selectedRecording, let job = job(for: selectedRecording.id) else { return false }
        return job.status == .queued || job.status == .running
    }

    func cancelSelectedTranscription() {
        guard let selectedRecording else { return }
        cancelTranscription(recordingID: selectedRecording.id)
    }

    /// The way out of a hold, for the selected recording's job: resume after
    /// a billing pause, open Settings for a missing key, or run a waiting
    /// retry now.
    func resolveSelectedQueueHold() {
        guard let selectedRecording, let job = job(for: selectedRecording.id) else { return }
        switch queueHold(for: job) {
        case .none:
            return
        case .billingPaused:
            resumeTranscriptionQueue()
        case .missingCredential:
            openSettingsWindow()
        case .offline, .waitingForRetry, .storageUnavailable:
            retryQueuedTranscriptionNow(job)
        }
    }

    /// "Retry now" on a job waiting for an automatic retry (or behind a
    /// failed save): it runs immediately instead of at its backoff time. It
    /// is still one of the job's bounded attempts, so pressing it while the
    /// problem persists ends in "Needs retry", not in another wait.
    private func retryQueuedTranscriptionNow(_ job: TranscriptionJob) {
        transcriptionQueueStorageBackoffUntil = nil
        if job.nextAttemptAt != nil {
            var due = job
            due.nextAttemptAt = nil
            saveTranscriptionJob(due)
        }
        processTranscriptionQueueIfNeeded()
    }

    var activeTranscriptionJob: TranscriptionJob? {
        transcriptionJobs.first { $0.status == .running }
    }

    var visibleTranscriptionJobs: [TranscriptionJob] {
        transcriptionJobs.filter { job in
            switch job.status {
            case .queued, .running, .failed:
                return true
            case .completed, .cancelled:
                return false
            }
        }
    }

    var hasVisibleTranscriptionJobs: Bool {
        !visibleTranscriptionJobs.isEmpty
    }

    var recentTranscriptionHistory: [TranscriptionJob] {
        transcriptionJobs
            .filter { $0.status == .completed || $0.status == .cancelled }
            .sorted { $0.updatedAt > $1.updatedAt }
            .prefix(20)
            .map { $0 }
    }

    var selectedRecordingIsTranscribing: Bool {
        guard let selectedRecording else { return false }
        return publishingRecordingID == selectedRecording.id || job(for: selectedRecording.id)?.status == .running
    }

    var selectedRecordingIsQueuedForTranscription: Bool {
        guard let selectedRecording else { return false }
        return job(for: selectedRecording.id)?.status == .queued
    }

    var selectedRecordingConfidenceIssues: [RecordingConfidenceIssue] {
        selectedRecording?.metadata.confidenceReport?.issues ?? []
    }

    var miniRecordingIndicatorText: String? {
        switch workflowState {
        case let .recording(source):
            return "Recording \(source.displayName) \(formatDuration(recordingElapsed))"
        case let .paused(source, reason):
            return "\(reason.displayName) \(source.displayName) \(formatDuration(recordingElapsed))"
        default:
            return nil
        }
    }

    var isSearchingRecordings: Bool {
        !recordingSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var filteredRecordings: [RecordingItem] {
        let matches: [RecordingItem]
        if let filteredRecordingIDs {
            let lookup = Dictionary(recordings.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            matches = filteredRecordingIDs.compactMap { lookup[$0] }
        } else {
            matches = recordings
        }
        switch settings.sortOrder {
        case .newest: return matches.sorted { $0.startedAt > $1.startedAt }
        case .oldest: return matches.sorted { $0.startedAt < $1.startedAt }
        case .nameAscending: return matches.sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
        case .nameDescending: return matches.sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedDescending }
        case .durationLongest: return matches.sorted { $0.durationSeconds > $1.durationSeconds }
        case .durationShortest: return matches.sorted { $0.durationSeconds < $1.durationSeconds }
        case .sizeLargest: return matches.sorted { storageBytes(for: $0) > storageBytes(for: $1) }
        case .sizeSmallest: return matches.sorted { storageBytes(for: $0) < storageBytes(for: $1) }
        }
    }

    var recordingSearchResultCount: Int {
        filteredRecordings.count
    }

    var workflowErrorMessage: String? {
        if case let .failed(message) = workflowState {
            return message
        }
        return nil
    }

    var recordingsFolderURL: URL {
        if let recordingsFolderOverride { return recordingsFolderOverride }
        // Developer override so snapshot/UI runs can use a fixture library
        // instead of the user's real recordings.
        if let override = ProcessInfo.processInfo.environment["MSR_RECORDINGS_FOLDER"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        if let securityScopedFolderURL { return securityScopedFolderURL }
        if let path = settings.recordingsFolderPath, !path.isEmpty {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        let music = FileManager.default.urls(for: .musicDirectory, in: .userDomainMask).first
        return (music ?? FileManager.default.homeDirectoryForCurrentUser)
            .appendingPathComponent("MSR Recordings", isDirectory: true)
    }

    var selectedProviderName: String {
        settings.provider.displayName
    }

    // MARK: - Auto-transcribe / auto-title state for the UI

    /// Who chose the selected recording's title (`nil` when nothing is selected).
    var selectedRecordingTitleSource: RecordingTitleSource? {
        selectedRecording?.effectiveTitleSource
    }

    /// Whether the recording's latest transcription job was queued by auto-transcribe.
    func isAutomaticTranscription(for recording: RecordingItem) -> Bool {
        // In-memory only: this is evaluated per row while rendering.
        job(for: recording.id)?.origin == .automatic
    }

    /// Auto-transcribe is switched on AND the current provider has an API key.
    var autoTranscribeIsEffective: Bool {
        settings.autoTranscribe && credentialAvailable(for: settings.provider)
    }

    func clearAutoTranscribeNotice() {
        autoTranscribeNotice = nil
    }

    func clearAutoTitleNotice() {
        lastAutoTitleNotice = nil
    }

    func clearAutoSummaryNotice() {
        lastAutoSummaryNotice = nil
    }

    // MARK: - Summaries (OpenAI or DeepSeek)

    /// Whether a summary can be requested: an OpenAI or DeepSeek key is
    /// available. Read from `savedCredentials`, so views never query the
    /// Keychain while rendering; actions re-check through `aiService`.
    var canSummarize: Bool {
        resolvedSummaryProvider != nil
    }

    /// The text model summaries would use right now (the selected provider when
    /// it has a key, otherwise the other one), or `nil` without either key.
    /// Derived from the cached `savedCredentials` and `settings.summaryProvider`.
    var resolvedSummaryProvider: TextModelProvider? {
        [settings.summaryProvider, settings.summaryProvider.alternative]
            .first { savedCredentials.contains($0.credentialProvider) }
    }

    /// Whether the selected recording's summary is being generated.
    var selectedRecordingIsSummarizing: Bool {
        guard let id = selectedRecording?.id else { return false }
        return summarizingRecordingIDs.contains(id)
    }

    /// The text model writing the selected recording's in-flight summary.
    var selectedSummarizingProvider: TextModelProvider? {
        guard let id = selectedRecording?.id, summarizingRecordingIDs.contains(id) else { return nil }
        return summarizingProviders[id]
    }

    /// `key` from Localizable.strings in the app language chosen in Settings
    /// (the system language for "System"); `key` itself when no table has it
    /// (tables are found next to the executable in dev runs too, see
    /// `localizedResourcesBundle`).
    func L(_ key: String) -> String {
        Self.localizationBundle(for: settings.language)
            .localizedString(forKey: key, value: key, table: nil)
    }

    /// The `.lproj` bundle for `language`, or the resources bundle itself
    /// (system language) when `language` is `.system` or has no table.
    nonisolated static func localizationBundle(for language: AppLanguage, main: Bundle = .main) -> Bundle {
        let resources = localizedResourcesBundle(main: main)
        guard let code = language.localeIdentifier,
              let path = resources.path(forResource: code, ofType: "lproj"),
              let bundle = Bundle(path: path) else { return resources }
        return bundle
    }

    /// `main` when it has the tables (the packaged app copies `*.lproj` into
    /// Contents/Resources). A `swift build` / `swift run` executable has none;
    /// there the SwiftPM resource bundle next to it is used. Looked up by URL,
    /// never through `Bundle.module`, which would trap in the packaged app.
    nonisolated static func localizedResourcesBundle(main: Bundle = .main) -> Bundle {
        if main.path(forResource: "en", ofType: "lproj") != nil { return main }
        let url = main.bundleURL.appendingPathComponent("MSRMacSoundRecorder_MSRMeetingRecorder.bundle")
        return Bundle(url: url) ?? main
    }

    /// `L(format)` with `arguments` substituted (`%@`).
    func L(_ format: String, _ arguments: CVarArg...) -> String {
        String(format: L(format), arguments: arguments)
    }

    /// Auto-summarize is switched on AND an OpenAI or DeepSeek key is available.
    var autoSummarizeIsEffective: Bool {
        settings.autoSummarize && canSummarize
    }

    /// The provider that wrote the selected recording's summary, when known (this run only).
    var selectedSummaryProvider: TextModelProvider? {
        guard hasSummaryText, let id = selectedRecording?.id else { return nil }
        return summaryProviderByRecording[id]
    }

    private var hasSummaryText: Bool {
        !summaryText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Whether `aiService` can summarize right now (reads the key store; for
    /// actions, not for rendering).
    private var summaryKeyAvailableNow: Bool {
        syncTextModelProvider()
        return aiService.canSummarize
    }

    /// `settings` can change (through a binding) before the debounced
    /// `saveSettings()` runs; summaries always follow the current setting.
    private func syncTextModelProvider() {
        if aiService.textModelProvider != settings.summaryProvider {
            aiService.textModelProvider = settings.summaryProvider
        }
    }

    /// Whether a key for `credential` was available at the last `refreshSetupHealth()`.
    func hasSavedCredential(_ credential: CredentialProvider) -> Bool {
        savedCredentials.contains(credential)
    }

    /// Whether an API key for `provider` is available (session, Keychain or environment).
    func credentialAvailable(for provider: AIProvider) -> Bool {
        keyStore.apiKey(for: provider) != nil
    }

    func startLocalAPI() {
        guard settings.localAPIEnabled else {
            localAPIStatusMessage = "Local API disabled"
            return
        }
        guard localServer == nil else { return }
        let approvedFolder = recordingsFolderURL.standardizedFileURL
        let securedProxy = LocalAPIProxy(aiService: aiService) { url in
            StoragePath.isContained(url, in: approvedFolder)
        }
        let server = LocalHTTPServer(proxy: securedProxy)
        do {
            try server.start()
            localServer = server
            localAPIApprovedFolder = approvedFolder
            localAPIStatusMessage = "Local API running on 127.0.0.1:\(server.port) · token \(server.bearerToken)"
            if statusMessage.hasPrefix("Local API") {
                statusMessage = "Ready"
            }
        } catch {
            localAPIStatusMessage = "Local API could not start: \(error.localizedDescription)"
            statusMessage = localAPIStatusMessage
        }
    }

    func stopLocalAPI() {
        localServer?.stop()
        localServer = nil
        localAPIApprovedFolder = nil
        localAPIStatusMessage = "Local API disabled"
    }

    /// The local API only serves files inside the folder it was started for;
    /// restart a running server when the recordings folder changes.
    private func restartLocalAPIIfFolderChanged() {
        guard localServer != nil,
              localAPIApprovedFolder != recordingsFolderURL.standardizedFileURL else { return }
        stopLocalAPI()
        startLocalAPI()
    }

    /// Runs once per process: recreating the window re-runs the view's `.task`,
    /// which must not re-mark running jobs as interrupted or re-run recovery.
    func bootstrap() async {
        guard !didBootstrap else { return }
        didBootstrap = true
        startDistributionServices(isolatedHost: recordingsFolderOverride != nil)
        installPowerObservers()
        microphoneDevices = AudioDeviceCatalog.microphones()
        globalHotkeyService.configure(enabled: settings.globalShortcutEnabled) { [weak self] in
            Task { await self?.toggleRecording() }
        }
        startLibraryWatcher()
        startNetworkMonitor()
        // Automated runs (scenarios, snapshots, a library folder from the
        // environment) never pick up the user's pause.
        if recordingsFolderOverride == nil, !Self.isAutomatedRun {
            restoreBillingPauses()
        }
        // Off the main actor: the window stays responsive while a large library loads.
        await refreshLibrary()
        markInterruptedTranscriptionJobs()
        refreshSetupHealth()
        processTranscriptionQueueIfNeeded()
        await recoverInterruptedRecordings()
        startAudioRetentionSchedule()
    }

    /// Loads the library synchronously on the main actor, for actions that
    /// need the result at once (scenario checks, tests). Everything else uses
    /// `refreshLibrary()`, which does the filesystem work off the main actor.
    /// Supersedes any background load still in flight.
    /// - Parameter folderSnapshot: the folder listing to treat as "before the
    ///   load"; `nil` takes one.
    func loadRecordings(folderSnapshot: LibraryFolderSnapshot? = nil) {
        libraryLoadGeneration += 1
        let generation = libraryLoadGeneration
        let jobsGeneration = transcriptionJobsGeneration
        applyLibraryLoad(
            LibraryLoader.performLoad(library: library(), jobsFolder: recordingsFolderURL, folderSnapshot: folderSnapshot),
            jobsGeneration: jobsGeneration
        )
        completeLibraryLoad(generation)
    }

    /// Reloads the library (recordings, row facts, jobs, folder snapshot) with
    /// the filesystem work off the main actor, then publishes it on the main
    /// actor. When this is still the newest load, the caller continues in the
    /// same main-actor turn as the publish (no frame shows the new list with a
    /// stale workflow state). A newer load (sync or async) started meanwhile
    /// wins: this one's result is dropped, and the call returns once that newer
    /// load has finished, so callers always see a library at least as new as the call.
    /// - Parameters:
    ///   - folderSnapshot: the folder listing to treat as "before the load"
    ///     (the folder watcher passes the one it just took); `nil` takes one.
    ///   - onlyWhenIdle: drop the result when a session transition (start,
    ///     pause, save, recovery) began meanwhile (background refreshes). A
    ///     running or paused recording does not count: the library stays live
    ///     while recording, and a reload never touches the session.
    ///   - beforeLoad: file work to do first, on the loader (e.g. deleting job files).
    ///
    /// When the in-memory library was patched (rename, delete, …) while the
    /// load was reading, its result predates the patch: it is discarded and
    /// the load re-run once, with a fresh folder snapshot.
    func refreshLibrary(
        folderSnapshot: LibraryFolderSnapshot? = nil,
        onlyWhenIdle: Bool = false,
        beforeLoad: (@Sendable () -> Void)? = nil
    ) async {
        var folderSnapshot = folderSnapshot
        var beforeLoad = beforeLoad
        var mayRetry = true
        while true {
            libraryLoadGeneration += 1
            let generation = libraryLoadGeneration
            if !onlyWhenIdle { newestRequiredLibraryLoadGeneration = generation }
            let jobsGeneration = transcriptionJobsGeneration
            let mutations = libraryMutationCounter
            let result = await loadLibraryOffMain(folderSnapshot: folderSnapshot, beforeLoad: beforeLoad)
            guard generation == libraryLoadGeneration else {
                // Superseded: wait for the newer load instead.
                if completedLibraryLoadGeneration < generation {
                    await withCheckedContinuation { libraryLoadWaiters.append((generation, $0)) }
                }
                return
            }
            if mayRetry, mutations != libraryMutationCounter {
                mayRetry = false
                folderSnapshot = nil
                beforeLoad = nil
                continue
            }
            // An idle-only result is dropped while busy, unless a load that
            // must apply was superseded by this one and waits for it.
            let required = newestRequiredLibraryLoadGeneration > completedLibraryLoadGeneration
            if required || !(onlyWhenIdle && workflowState.isBusy) {
                applyLibraryLoad(result, jobsGeneration: jobsGeneration)
            }
            completeLibraryLoad(generation)
            return
        }
    }

    /// One load on the loader. While it reads, a watch flags a folder that
    /// does not answer (`recordingsFolderNotResponding`).
    private func loadLibraryOffMain(
        folderSnapshot: LibraryFolderSnapshot?,
        beforeLoad: (@Sendable () -> Void)?
    ) async -> LibraryLoadResult {
        let ticket = UUID()
        libraryLoadsAsked.insert(ticket)
        let result = await libraryLoader.load(
            library: library(),
            jobsFolder: recordingsFolderURL,
            folderSnapshot: folderSnapshot,
            beforeLoad: { [weak self] in
                // On the loader, as this load starts: timed from here.
                Task { @MainActor [weak self] in self?.libraryLoadStartedReading(ticket) }
                beforeLoad?()
            }
        )
        libraryLoadsAsked.remove(ticket)
        libraryLoadsReading.remove(ticket)
        libraryFolderAnswered()
        return result
    }

    private func libraryLoadStartedReading(_ ticket: UUID) {
        // Already finished (a quick load): nothing to time.
        guard libraryLoadsAsked.contains(ticket) else { return }
        libraryLoadsReading.insert(ticket)
        startLibraryStallWatchIfNeeded()
    }

    private func startLibraryStallWatchIfNeeded() {
        guard libraryStallTask == nil else { return }
        let delay = libraryStallNoticeDelay
        libraryStallTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.libraryStallTask = nil
            guard !self.libraryLoadsReading.isEmpty else { return }
            self.recordingsFolderNotResponding = true
            self.statusMessage = self.L("The recordings folder is not responding.")
        }
    }

    /// A load returned: the folder answers. A load still reading gets a
    /// watch of its own.
    private func libraryFolderAnswered() {
        libraryStallTask?.cancel()
        libraryStallTask = nil
        if recordingsFolderNotResponding { recordingsFolderNotResponding = false }
        if !libraryLoadsReading.isEmpty { startLibraryStallWatchIfNeeded() }
    }

    /// Records that load `generation` finished and resumes the superseded
    /// callers it satisfies.
    private func completeLibraryLoad(_ generation: Int) {
        completedLibraryLoadGeneration = max(completedLibraryLoadGeneration, generation)
        let ready = libraryLoadWaiters.filter { $0.generation <= completedLibraryLoadGeneration }
        libraryLoadWaiters.removeAll { $0.generation <= completedLibraryLoadGeneration }
        for waiter in ready { waiter.continuation.resume() }
    }

    /// Publishes a finished load: recordings, row facts, search documents,
    /// selection, jobs (unless a job changed in memory since the load began,
    /// `jobsGeneration`), the selection's sidecars when they changed, health.
    private func applyLibraryLoad(_ result: LibraryLoadResult, jobsGeneration: Int) {
        let loaded: [RecordingItem]
        switch result.recordings {
        case let .success(items):
            loaded = items
        case let .failure(error):
            // A library outcome: never touches the capture session's state.
            reportLibraryOutcome(.failure(error.localizedDescription))
            return
        }
        libraryFolderSnapshot = result.folderSnapshot
        recordingRowFacts = result.rowFacts
        recordings = loaded
        startSearchIndexing()
        if let selectedRecording,
           let refreshed = recordings.first(where: { $0.id == selectedRecording.id }) {
            self.selectedRecording = refreshed
        } else {
            selectedRecording = recordings.first
        }
        if jobsGeneration == transcriptionJobsGeneration {
            switch result.jobs {
            case let .success(jobs): setTranscriptionJobs(jobs)
            case let .failure(error): statusMessage = error.localizedDescription
            }
        } else {
            // A job was saved while the load ran: memory is newer than what it read.
            setTranscriptionJobs(transcriptionJobs)
        }
        // A background refresh (folder watcher, finished job) must not stop
        // playback or drop trims/unsaved edits of an unchanged selection.
        let sidecarsUnchanged = selectedRecording.map { sidecarStamp(for: $0) == lastLoadedSidecarStamp } ?? false
        if !sidecarsUnchanged {
            loadSelectedSidecars()
        }
        refreshSetupHealth()
    }

    /// Mirrors `recordings` into the search index (metadata only, cheap), re-runs
    /// an active query, then reads the transcripts and summaries that are new
    /// or changed on disk, at utility priority. A query never waits for that
    /// pass: documents not read yet are read by the query itself.
    private func startSearchIndexing() {
        searchIndexTask?.cancel()
        let snapshot = recordings
        let indexer = searchIndexer
        searchIndexTask = Task(priority: .utility) { [weak self] in
            await indexer.update(snapshot)
            guard !Task.isCancelled else { return }
            if let self, self.isSearchingRecordings { self.scheduleRecordingSearch() }
            await indexer.indexContent()
        }
    }

    /// Puts an updated recording (renamed, speakers renamed) into the
    /// in-memory library without a full reload: list, row facts, search
    /// document, selection; `ownWrites` are recorded as the app's own so the
    /// folder watcher does not reload for them.
    func applyUpdatedRecording(_ updated: RecordingItem, ownWrites: [URL]) {
        libraryMutationCounter += 1
        if let index = recordings.firstIndex(where: { $0.id == updated.id }) {
            recordings[index] = updated
        }
        // Re-read (sizes change with the metadata file; badges with the audio).
        recordingRowFacts[updated.id] = LibraryLoader.rowFacts(for: updated, listing: nil)
        refreshSearchDocument(for: updated)
        if selectedRecording?.id == updated.id {
            selectedRecording = updated
        }
        noteOwnLibraryWrites(ownWrites)
    }

    /// The waveform cache of `recording` was written (selecting a recording
    /// does that): only its sizes change. The recording, its search document
    /// and its note are unchanged, so `recordings` is not republished and no
    /// notes-folder write is scheduled.
    func applyWaveformCacheWrite(_ recording: RecordingItem) {
        libraryMutationCounter += 1
        recordingRowFacts[recording.id] = LibraryLoader.rowFacts(for: recording, listing: nil)
        noteOwnLibraryWrites([recording.waveformURL])
    }

    func clearRecordingSearch() {
        recordingSearchQuery = ""
        scheduleRecordingSearch()
    }

    /// Runs the current query after a short debounce. Results stream in:
    /// matches decided from memory first, then those whose text had to be read
    /// from disk. A newer query (generation) or a cleared field drops them.
    func scheduleRecordingSearch() {
        recordingSearchTask?.cancel()
        searchGeneration += 1
        let generation = searchGeneration
        let query = recordingSearchQuery
        if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            filteredRecordingIDs = nil
            return
        }
        let indexer = searchIndexer
        recordingSearchTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            let (updates, continuation) = AsyncStream.makeStream(of: RecordingSearchIndexer.Progress.self)
            let producer = Task.detached(priority: .userInitiated) {
                await indexer.search(query) { continuation.yield($0) }
                continuation.finish()
            }
            await withTaskCancellationHandler {
                for await update in updates {
                    guard let self, generation == self.searchGeneration else { break }
                    // An empty partial result would flash "no results" before
                    // the disk-backed matches arrive.
                    if update.isComplete || !update.matches.isEmpty {
                        self.filteredRecordingIDs = update.matches
                    }
                }
            } onCancel: {
                producer.cancel()
            }
        }
    }

    /// Selects `recording` (allowed at any time, also while recording).
    /// Unsaved transcript and summary edits of the previous selection are saved first.
    func select(_ recording: RecordingItem) {
        guard RecordingInteractionPolicy.canSelectHistory(during: workflowState) else { return }
        flushPendingEdits()
        if needsFinalizeBeforeQuit { userNavigatedDuringSession = true }
        selectedRecording = recording
        loadSelectedSidecars()
        preparePlayback(for: recording)
        statusMessage = isRecordingSessionActive ? statusMessage : "Recording selected"
    }

    /// Saves unsaved transcript and summary edits of the selection now.
    func flushPendingEdits() {
        flushTranscriptEdits()
        flushSummaryEdits()
    }

    /// `flushPendingEdits()` for a quit that must not wait on a library
    /// operation that may never return (a save stuck on a folder that
    /// stopped answering holds the library): the text is written only if
    /// the library is free within `limit`. Returns whether it was written
    /// (or there was none).
    @discardableResult
    func flushPendingEdits(waitingForLibrary limit: TimeInterval) -> Bool {
        guard hasUnsavedEdits else { return true }
        guard LibraryIO.begin(before: Date().addingTimeInterval(limit)) else { return false }
        defer { LibraryIO.end() }
        flushPendingEdits()
        return true
    }

    /// Whether the editors hold text not written to disk yet.
    var hasUnsavedEdits: Bool {
        transcriptDirty || summaryDirty
    }

    /// The one path for programmatic editor text (loads, published
    /// transcripts, generated summaries): sets each non-`nil` field, clears its
    /// dirty flag and records the file state the text is based on. Switching
    /// to another recording clears both flags.
    func setEditorText(transcript: String?, summary: String?, for recording: RecordingItem?) {
        if editorRecordingID != recording?.id {
            transcriptDirty = false
            summaryDirty = false
            editorTranscriptBaseModified = nil
            editorSummaryBaseModified = nil
            transcriptConflictURL = nil
            summaryConflictURL = nil
        }
        editorRecordingID = recording?.id
        if let transcript {
            transcriptText = transcript
            transcriptDirty = false
            transcriptConflictURL = nil
            editorTranscriptBaseModified = recording.flatMap { Self.modificationDate($0.transcriptURL) }
        }
        if let summary {
            summaryText = summary
            summaryDirty = false
            summaryConflictURL = nil
            editorSummaryBaseModified = recording.flatMap { Self.modificationDate($0.summaryURL) }
        }
    }

    /// The transcript editor's binding: the user changed the text.
    func userEditedTranscript() {
        scheduleTranscriptAutosave()
    }

    /// The summary editor's binding: the user changed the text.
    func userEditedSummary() {
        scheduleSummaryAutosave()
    }

    /// The recording the editors belong to (the selection, normally).
    private var editorRecording: RecordingItem? {
        guard let id = editorRecordingID ?? selectedRecording?.id else { return nil }
        if selectedRecording?.id == id { return selectedRecording }
        return recordings.first { $0.id == id }
    }

    nonisolated private static func modificationDate(_ url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    /// Keeps text the user typed when the file under it changed meanwhile:
    /// writes it next to the recording (`…transcript.conflict-<time>.txt`,
    /// deleted with the recording) and says so. Nothing on disk is overwritten.
    @discardableResult
    private func saveEditorConflict(_ text: String, kind: EditorConflictKind, for recording: RecordingItem) -> URL? {
        // Already diverged: keep updating the same copy.
        if let existing = kind == .transcript ? transcriptConflictURL : summaryConflictURL {
            do {
                // Atomic replace without a `.bak` (the copy is itself the backup).
                try LibraryIO.serialized { try Data(text.utf8).write(to: existing, options: .atomic) }
                noteOwnLibraryWrites([existing])
                return existing
            } catch {
                reportLibraryOutcome(.failure(error.localizedDescription))
                return nil
            }
        }
        do {
            let url = try library().writeEditorConflictCopy(text, kind: kind, for: recording, at: Date())
            noteOwnLibraryWrites([url])
            if kind == .transcript { transcriptConflictURL = url } else { summaryConflictURL = url }
            let message = kind == .transcript
                ? L("The transcript changed while you were editing it. Your edits were kept in %@.", url.lastPathComponent)
                : L("The summary changed while you were editing it. Your edits were kept in %@.", url.lastPathComponent)
            activityNotice = ActivityNotice(severity: .warning, message: message)
            statusMessage = message
            return url
        } catch {
            reportLibraryOutcome(.failure(error.localizedDescription))
            return nil
        }
    }

    enum LibraryOutcome {
        case success(String)
        case failure(String)
    }

    /// The one place library and AI actions report how they went: the status
    /// bar, plus a dismissible error notice on failure. Never writes
    /// `workflowState` (a recording may be running).
    func reportLibraryOutcome(_ outcome: LibraryOutcome) {
        switch outcome {
        case let .success(message):
            statusMessage = message
            if activityNotice?.severity == .error { activityNotice = nil }
        case let .failure(message):
            statusMessage = message
            activityNotice = ActivityNotice(severity: .error, message: message)
        }
    }

    func clearActivityNotice() {
        activityNotice = nil
    }

    /// "Open" on a "Recording saved" notice.
    func openActivityNoticeRecording() {
        guard let id = activityNotice?.openRecordingID,
              let recording = recordings.first(where: { $0.id == id }) else {
            activityNotice = nil
            return
        }
        activityNotice = nil
        select(recording)
    }

    /// Dismisses the banner of a failed session (start, pause, resume or
    /// save). A session still held in memory (a failed resume or finalize
    /// keeps its clock and manifest) is first handed to recovery, the path
    /// designed for it: capture stopped, manifest saved as failed (it lists
    /// every segment), the in-memory session cleared, then
    /// `recoverInterruptedRecordings()` publishes it. Otherwise a later sleep
    /// or Stop would save only the completed segments and drop the manifest.
    func acknowledgeSessionFailure() {
        guard case .failed = workflowState else { return }
        guard recordingSessionClock != nil || currentSessionManifest != nil else {
            workflowState = selectedRecording == nil ? .ready : .saved
            return
        }
        sessionHandoffTask = Task { @MainActor [weak self] in
            await self?.handFailedSessionToRecovery()
        }
    }

    /// The `acknowledgeSessionFailure()` hand-off in flight (tests await it).
    private(set) var sessionHandoffTask: Task<Void, Never>?

    private func handFailedSessionToRecovery() async {
        await recordingActions.waitUntilIdle()
        guard case .failed = workflowState else { return }
        if recorder.isRecording { try? await recorder.stop() }
        if var manifest = currentSessionManifest {
            if manifest.state != .failed {
                manifest.state = .failed
                manifest.recoveryNote = manifest.recoveryNote ?? workflowErrorMessage
            }
            manifest.updatedAt = Date()
            try? manifestStore().save(manifest)
        }
        stopRecordingTimer()
        clearRecordingSession()
        resetSignalLevels()
        recoveryMessageIsCaptureFailure = false
        workflowState = selectedRecording == nil ? .ready : .saved
        await recoverInterruptedRecordings()
    }

    func showInFinder(_ recording: RecordingItem? = nil) {
        let target = recording ?? selectedRecording
        guard let target else { return }
        // Without audio, reveal the transcript (or the metadata) instead.
        var file: URL = target.audioURL
        if !target.hasAudio {
            let transcriptExists: Bool = FileManager.default.fileExists(atPath: target.transcriptURL.path)
            file = transcriptExists ? target.transcriptURL : target.metadataURL
        }
        NSWorkspace.shared.activateFileViewerSelecting([file])
        statusMessage = "Showing \(target.displayName) in Finder"
    }

    func selectAdjacentRecording(offset: Int) {
        let items = filteredRecordings
        guard !items.isEmpty else { return }
        let current = selectedRecording.flatMap { selected in items.firstIndex(where: { $0.id == selected.id }) } ?? 0
        select(items[min(max(0, current + offset), items.count - 1)])
    }

    func persistWindowSize(_ size: CGSize) {
        guard size.width >= 980, size.height >= 640 else { return }
        guard abs(settings.windowWidth - size.width) > 0.5 || abs(settings.windowHeight - size.height) > 0.5 else { return }
        settings.windowWidth = size.width
        settings.windowHeight = size.height
        windowSaveTask?.cancel()
        windowSaveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled, let self else { return }
            self.persistSettings()
        }
    }

    private func persistSettings() {
        guard !settingsPersistenceSuspended else { return }
        settingsStore.save(settings)
    }

    func openSettingsWindow() {
        if let settingsWindow {
            settingsWindow.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 560),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "MSR Settings"
        window.center()
        window.contentView = NSHostingView(rootView: SettingsView(viewModel: self))
        window.isReleasedWhenClosed = false
        settingsWindow = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func chooseRecordingsFolder() {
        guard canChangeCaptureConfiguration else {
            statusMessage = L("Save the current recording before changing the recordings folder.")
            return
        }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = recordingsFolderURL
        if panel.runModal() == .OK, let url = panel.url {
            let gainedScope = url.startAccessingSecurityScopedResource()
            do {
                try preflightRecordingsFolder(url)
                let bookmark = try url.bookmarkData(
                    options: [.withSecurityScope],
                    includingResourceValuesForKeys: nil,
                    relativeTo: nil
                )
                securityScopedFolderURL?.stopAccessingSecurityScopedResource()
                securityScopedFolderURL = url
                settings.recordingsFolderPath = url.path
                settings.recordingsFolderBookmark = bookmark
                saveSettings()
                restartLocalAPIIfFolderChanged()
                Task { await refreshLibrary() }
            } catch {
                if gainedScope { url.stopAccessingSecurityScopedResource() }
                statusMessage = "The recordings folder was not changed: \(error.localizedDescription)"
            }
        }
    }

    private func preflightRecordingsFolder(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        _ = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
        let probe = url.appendingPathComponent(".msr-write-probe-\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: probe.path, contents: Data("MSR".utf8)) else {
            throw CocoaError(.fileWriteNoPermission)
        }
        do {
            let handle = try FileHandle(forWritingTo: probe)
            try handle.synchronize()
            try handle.close()
            try FileManager.default.removeItem(at: probe)
        } catch {
            try? FileManager.default.removeItem(at: probe)
            throw error
        }
    }

    func importRecording() {
        guard RecordingInteractionPolicy.canMutateRecordingLibrary(during: workflowState) else {
            statusMessage = "Finish the current recording task first."
            return
        }

        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.wav, .mp3, .mpeg4Audio]
        panel.directoryURL = recordingsFolderURL
        panel.message = "Choose an audio or video file to import for transcription."

        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        Task { await importRecordings(from: panel.urls) }
    }

    /// Imports `urls` in order, each copied into the library off the main
    /// actor, then reloads the library once (not once per file) and selects
    /// the last file imported. A failing file is reported like a single import
    /// would be; the files before and after it are still imported.
    func importRecordings(from urls: [URL]) async {
        guard !urls.isEmpty else { return }
        guard RecordingInteractionPolicy.canMutateRecordingLibrary(during: workflowState) else {
            statusMessage = "Finish the current recording task first."
            return
        }
        var lastImported: RecordingItem?
        var lastError: Error?
        var stoppedByPolicy = false
        for url in urls {
            // Re-checked per file, as before batching: a recording started meanwhile stops the import.
            guard RecordingInteractionPolicy.canMutateRecordingLibrary(during: workflowState) else {
                stoppedByPolicy = true
                break
            }
            distribution.noteImportedFile(url)
            statusMessage = "Importing \(url.lastPathComponent)"
            do {
                let duration = try await audioDuration(for: url)
                let (confidenceReport, reviewWaveform) = await confidenceReportForImportedRecording(url: url, duration: duration)
                let recordingLibrary = library()
                let requestedName = url.deletingPathExtension().lastPathComponent
                let now = Date()
                lastImported = try await libraryLoader.run {
                    let imported = try recordingLibrary.importRecording(
                        sourceURL: url,
                        requestedName: requestedName,
                        source: .microphone,
                        startedAt: now,
                        durationSeconds: duration,
                        importedAt: now,
                        confidenceReport: confidenceReport
                    )
                    // The level check decoded the file once; keep its waveform.
                    if let reviewWaveform { try? recordingLibrary.storeWaveformCache(reviewWaveform, for: imported) }
                    return imported
                }
                lastError = nil
            } catch {
                lastError = error
            }
        }
        if lastImported != nil {
            await refreshLibrary()
        }
        if stoppedByPolicy {
            // A recording task owns the window state now; only report.
            statusMessage = "Finish the current recording task first."
            return
        }
        if let imported = lastImported {
            flushPendingEdits()
            if needsFinalizeBeforeQuit { userNavigatedDuringSession = true }
            selectedRecording = recordings.first(where: { $0.id == imported.id }) ?? imported
            loadSelectedSidecars()
            preparePlayback(for: imported)
        }
        if let lastError {
            reportLibraryOutcome(.failure(lastError.localizedDescription))
        } else if let imported = lastImported {
            reportLibraryOutcome(.success("Imported \(imported.displayName)"))
        }
    }

    func importRecording(from url: URL) async {
        await importRecordings(from: [url])
    }

    func toggleRecording() async {
        await performRecordingAction {
            if self.isRecording {
                await self.runNonCancellableFinalization()
            } else if self.workflowState.isPaused {
                await self.resumeRecordingSession()
            } else {
                await self.startNewRecordingSession()
            }
        }
    }

    func startRecording() async {
        await performRecordingAction {
            await self.startNewRecordingSession()
        }
    }

    /// The capture pipeline reported that it stopped on its own (stream ended,
    /// encoder error). Save whatever was captured instead of showing a live
    /// "Recording" state that is no longer true.
    private func handleCaptureFailure(_ error: Error, sessionID: UUID, segmentFileName: String) async {
        // Let an in-flight start/pause/stop (or sleep save) settle first; it may own the segment.
        await recordingActions.waitUntilIdle()
        guard currentSessionManifest?.id == sessionID,
              currentSessionManifest?.activeSegment?.fileName == segmentFileName else { return }
        if case .starting = workflowState {
            // `startNewRecordingSession`/`resumeRecordingSession` re-deliver it
            // once the session is `.recording`, so the failure is not dropped.
            pendingCaptureFailure = error
            return
        }
        guard isRecording else { return }
        recoveryMessage = "\(error.localizedDescription) The audio captured so far is being saved."
        recoveryNoticeSeverity = .error
        recoveryMessageIsCaptureFailure = true
        await stopRecording()
    }

    /// Hands a capture failure that arrived during `.starting` to
    /// `handleCaptureFailure` now that the session is `.recording`. Runs once
    /// the start action has returned, so its `stopRecording()` is not
    /// swallowed by `performRecordingAction`'s in-flight guard.
    private func deliverPendingCaptureFailure() {
        guard let error = pendingCaptureFailure,
              let sessionID = currentSessionManifest?.id,
              let segmentFileName = currentSessionManifest?.activeSegment?.fileName else { return }
        pendingCaptureFailure = nil
        Task { @MainActor [weak self] in
            await self?.handleCaptureFailure(error, sessionID: sessionID, segmentFileName: segmentFileName)
        }
    }

    func stopRecording() async {
        await performRecordingAction {
            await self.runNonCancellableFinalization()
        }
    }

    /// A recording session is starting, running, paused or being saved, so
    /// quitting must save it first (`applicationShouldTerminate`).
    var needsFinalizeBeforeQuit: Bool {
        workflowState.lockedSource != nil
    }

    /// Quit during a session: lets an in-flight start/pause/stop (or sleep
    /// save) settle, then saves the session through the same non-cancellable
    /// finalization as Stop. Returns once nothing is left to save.
    func finalizeBeforeQuit() async {
        guard needsFinalizeBeforeQuit else { return }
        statusMessage = "Saving recording before quitting…"
        await recordingActions.waitUntilIdle()
        await recordingActions.waitForSleepCompletion()
        if isRecording || workflowState.isPaused {
            await stopRecording()
        }
    }

    func pauseRecording(reason: RecordingPauseReason = .manual) async {
        await performRecordingAction {
            await self.pauseCurrentRecording(reason: reason)
        }
    }

    func useSecondaryRecordingAction() async {
        if canSkipRecovery {
            skipRecovery()
            return
        }
        await performRecordingAction {
            if self.isRecording {
                await self.pauseCurrentRecording(reason: .manual)
            } else if self.workflowState.isPaused {
                await self.runNonCancellableFinalization()
            }
        }
    }

    func recoverInterruptedRecordings() async {
        guard !recordingActionInFlight, !recoveryPassAlive,
              RecordingInteractionPolicy.canRecoverInterruptedRecordings(during: workflowState) else { return }
        let previousState = workflowState
        workflowState = .recovering
        statusMessage = "Checking interrupted recordings"
        // Skipped (`skipRecovery` has already put the state back): nothing to report.
        guard let outcome = await runRecoveryPass(restoring: previousState) else { return }
        do {
            let results = try outcome.get()
            // Nothing recovered and the folder is as last loaded (the usual
            // launch): the library `bootstrap` just loaded is still current.
            let folder = library().folderURL
            let current = results.isEmpty && libraryFolderSnapshot != nil
                ? await libraryLoader.run { LibraryFolderSnapshot.capture(folderURL: folder) }
                : nil
            let folderUnchanged = current != nil && current == libraryFolderSnapshot
            if !folderUnchanged {
                await refreshLibrary()
            }
            let recovered = results.compactMap(\.recording)
            let failedCount = results.filter { if case .failed = $0.status { return true }; return false }.count
            let hasWarnings = results.contains { !$0.warnings.isEmpty || !$0.failedFiles.isEmpty }
            if let firstRecovered = recovered.first {
                flushPendingEdits()
                selectedRecording = recordings.first(where: { $0.id == firstRecovered.id }) ?? firstRecovered
                loadSelectedSidecars()
                recoveryMessage = "\(recovered.count) interrupted recording\(recovered.count == 1 ? "" : "s") recovered."
                if failedCount > 0 { recoveryMessage += " \(failedCount) could not be recovered; original files were preserved." }
                else if hasWarnings { recoveryMessage += " Some source audio was missing or unreadable; recovery is partial." }
                recoveryNoticeSeverity = failedCount > 0 || hasWarnings ? .warning : .success
                statusMessage = recoveryMessage
                workflowState = .saved
            } else if results.contains(where: {
                if case .failed = $0.status { return true }
                return false
            }) {
                recoveryMessage = "Some interrupted recording files could not be recovered."
                recoveryNoticeSeverity = .warning
                statusMessage = recoveryMessage
                workflowState = selectedRecording == nil ? .ready : .saved
            } else {
                recoveryMessage = ""
                recoveryNoticeSeverity = .info
                workflowState = previousState == .recovering ? (selectedRecording == nil ? .ready : .saved) : previousState
                if statusMessage == "Checking interrupted recordings" {
                    statusMessage = selectedRecording == nil ? "Ready" : "Recording selected"
                }
            }
        } catch {
            workflowState = .failed(error.localizedDescription)
            recoveryMessage = "Recovery failed: \(error.localizedDescription)"
            recoveryNoticeSeverity = .error
            statusMessage = recoveryMessage
        }
    }

    /// Runs one recovery pass and waits for it, or for `skipRecovery`
    /// (`nil`). The pass is not tied to the wait: skipped, it still ends on
    /// its own (`recoveryPassEnded`).
    private func runRecoveryPass(restoring previousState: RecordingWorkflowState) async -> Result<[RecordingRecoveryResult], Error>? {
        recoveryGeneration += 1
        let generation = recoveryGeneration
        stateBeforeRecovery = previousState
        let stop = StopFlag()
        recoveryStop = stop
        recoveryPassAlive = true
        let folder = recordingsFolderURL
        let runner = recoveryRunner
        let pass = Task.detached { () -> Result<[RecordingRecoveryResult], Error> in
            do {
                return .success(try await runner(folder) { stop.isStopped })
            } catch {
                return .failure(error)
            }
        }
        Task { @MainActor [weak self] in
            let outcome = await pass.value
            self?.recoveryPassEnded(outcome, generation: generation)
        }
        let offerDelay = recoverySkipOfferDelay
        recoverySkipOfferTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: offerDelay)
            guard !Task.isCancelled, let self, self.recoveryWait?.generation == generation else { return }
            self.canSkipRecovery = true
            self.recoveryMessage = self.L("Recovering an interrupted recording. To record now, skip this: what is left is recovered the next time MSR opens.")
            self.recoveryNoticeSeverity = .info
        }
        // The two tasks above start only once this one waits (same actor).
        let outcome = await withCheckedContinuation { continuation in
            recoveryWait = (generation, continuation)
        }
        endRecoverySkipOffer()
        return outcome
    }

    private func endRecoverySkipOffer() {
        recoverySkipOfferTask?.cancel()
        recoverySkipOfferTask = nil
        if canSkipRecovery { canSkipRecovery = false }
    }

    /// "Skip" during recovery: Record is free at once. The pass is told to stop
    /// before its next session; the one it is on is finished, not cut.
    func skipRecovery() {
        guard workflowState == .recovering, let wait = recoveryWait else { return }
        recoveryWait = nil
        recoveryStop?.stop()
        endRecoverySkipOffer()
        // Here, not when the waiting caller resumes: Record is free at once.
        let previous = stateBeforeRecovery
        workflowState = previous == .recovering ? (selectedRecording == nil ? .ready : .saved) : previous
        recoveryMessage = L("Recovery skipped. What is left is recovered the next time MSR opens.")
        recoveryNoticeSeverity = .info
        statusMessage = recoveryMessage
        wait.continuation.resume(returning: nil)
    }

    private func recoveryPassEnded(_ outcome: Result<[RecordingRecoveryResult], Error>, generation: Int) {
        recoveryPassAlive = false
        recoveryStop = nil
        if let wait = recoveryWait, wait.generation == generation {
            recoveryWait = nil
            wait.continuation.resume(returning: outcome)
            return
        }
        // Skipped earlier and only now at rest. What it finished is in the
        // folder: list it and say so. The session, the selection and the
        // workflow state belong to whatever the user did since.
        let recovered = ((try? outcome.get()) ?? []).compactMap(\.recording)
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.refreshLibrary()
            guard let first = recovered.first else { return }
            self.activityNotice = ActivityNotice(
                severity: .success,
                message: self.L("Interrupted recording recovered: %@", first.displayName),
                openRecordingID: first.id
            )
        }
    }

    // MARK: A save that takes long

    /// Arms the "still saving" notice. Nothing is stopped when it fires.
    private func startSavingLongNotice(after delay: Duration) {
        guard !savingTakesLong, savingLongNoticeTask == nil else { return }
        savingLongNoticeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.savingLongNoticeTask = nil
            self.savingTakesLong = true
            self.savingTakesLongHandler?()
        }
    }

    private func endSavingLongNotice() {
        savingLongNoticeTask?.cancel()
        savingLongNoticeTask = nil
        if savingTakesLong { savingTakesLong = false }
    }

    /// A quit is waiting for the session to be saved (`finalizeBeforeQuit`):
    /// the way out is offered sooner than for a save alone.
    func quitIsWaitingForSave() {
        savingLongNoticeTask?.cancel()
        savingLongNoticeTask = nil
        startSavingLongNotice(after: quitWaitNoticeDelay)
    }

    /// "Quit…" in the still-saving notice.
    func requestQuitWhileSaving() {
        quitWhileSavingHandler?()
    }

    func suspendForSystemSleep() async {
        await recordingActions.prepareForSleep {
            guard self.recordingSessionClock != nil else { return }
            // A failed resume can contain a new partial active segment alongside
            // older paused segments. Preserve the whole manifest for recovery,
            // rather than publishing only older segments and deleting its index.
            if case .failed = self.workflowState { return }
            await self.runNonCancellableFinalization()
        }
    }

    func resumeAfterSystemWake() async {
        recordingActions.didWake()
        await recordingActions.waitForSleepCompletion()
        await recordingActions.waitUntilIdle()
        guard !recordingActions.sleepPending else { return }
        await recoverInterruptedRecordings()
        // Uploads that sleep interrupted before they completed may run now.
        wakeTranscriptionsWaitingForRetry()
    }

    private func startNewRecordingSession() async {
        guard !isRecording, !workflowState.isPaused, !workflowState.isBusy else { return }
        let source = selectedSource
        workflowState = .starting(source: source)
        statusMessage = "Starting \(source.displayName)"
        recoveryMessage = ""
        recoveryNoticeSeverity = .info
        recoveryMessageIsCaptureFailure = false
        pendingCaptureFailure = nil
        autoTranscribeNotice = nil
        userNavigatedDuringSession = false
        userEditedDuringSession = false
        playbackNoticeShownThisSession = false
        // A device chosen during the previous session applies from now on.
        recorder.setMicrophoneDeviceUID(settings.microphoneDeviceID)
        resetSignalLevels()
        microphonePeakDuringRecording = 0
        systemPeakDuringRecording = 0
        stopPlayback()

        do {
            try ensureMinimumRecordingSpace()
            let startedAt = Date()
            let temporaryURL = try makeTemporaryAudioURL(source: source)
            let requestedName = defaultMeetingName(for: startedAt)
            var manifest = RecordingSessionManifest(
                state: .starting,
                finalRecordingID: UUID(),
                source: source,
                requestedName: requestedName,
                startedAt: startedAt,
                updatedAt: startedAt,
                activeSegment: RecordingSessionSegment(
                    fileName: temporaryURL.lastPathComponent,
                    startedAt: startedAt
                )
            )
            manifest.microphoneFileName = source == .system ? nil : DurableCaptureFiles.rawURL(for: temporaryURL, channel: .microphone).lastPathComponent
            manifest.systemFileName = source == .microphone ? nil : DurableCaptureFiles.rawURL(for: temporaryURL, channel: .system).lastPathComponent
            let resolvedExclusions = applyCaptureOptions(to: &manifest, recorder: recorder, newSession: true)
            try manifestStore().save(manifest)
            currentSessionManifest = manifest
            temporaryAudioURL = temporaryURL
            installCaptureFailureHandler(sessionID: manifest.id, segmentFileName: temporaryURL.lastPathComponent)
            try await recorder.start(source: source, outputURL: temporaryURL)
            var capturingManifest = manifest
            recordAppliedExclusions(resolvedExclusions, recorder: recorder, into: &capturingManifest)
            capturingManifest.state = .capturing
            capturingManifest.microphoneFileName = recorder.captureArtifacts?.microphoneFileName
            capturingManifest.systemFileName = recorder.captureArtifacts?.systemFileName
            capturingManifest.updatedAt = Date()
            try manifestStore().save(capturingManifest)
            recordingSessionClock = RecordingSessionClock(startedAt: startedAt)
            completedSegmentURLs = []
            currentSessionSource = source
            currentSessionName = requestedName
            currentSessionManifest = capturingManifest
            workflowState = .recording(source: source)
            live.setElapsed(0)
            startRecordingTimer()
            beginSleepPrevention()
            statusMessage = "Recording \(source.displayName)"
            deliverPendingCaptureFailure()
        } catch {
            pendingCaptureFailure = nil
            if recorder.isRecording {
                try? await recorder.stop()
            }
            if var interrupted = currentSessionManifest {
                interrupted.state = .failed
                interrupted.recoveryNote = error.localizedDescription
                interrupted.updatedAt = Date()
                try? manifestStore().save(interrupted)
            }
            workflowState = .failed(error.localizedDescription)
            temporaryAudioURL = nil
            recordingSessionClock = nil
            completedSegmentURLs = []
            currentSessionManifest = nil
            currentSessionSource = nil
            currentSessionName = nil
            resetSignalLevels()
            endSleepPrevention()
            statusMessage = error.localizedDescription
        }
    }

    private func resumeRecordingSession() async {
        guard workflowState.isPaused,
              let source = workflowState.lockedSource,
              var clock = recordingSessionClock else { return }

        workflowState = .starting(source: source)
        statusMessage = "Resuming \(source.displayName)"
        pendingCaptureFailure = nil
        resetSignalLevels()

        do {
            try ensureMinimumRecordingSpace()
            let temporaryURL = try makeTemporaryAudioURL(source: source)
            var manifest = try currentManifestFallback(source: source, clock: clock)
            let resumedAt = Date()
            manifest.startActiveSegment(
                fileName: temporaryURL.lastPathComponent,
                startedAt: resumedAt,
                updatedAt: resumedAt
            )
            manifest.microphoneFileName = source == .system ? nil : DurableCaptureFiles.rawURL(for: temporaryURL, channel: .microphone).lastPathComponent
            manifest.systemFileName = source == .microphone ? nil : DurableCaptureFiles.rawURL(for: temporaryURL, channel: .system).lastPathComponent
            let resolvedExclusions = applyCaptureOptions(to: &manifest, recorder: recorder, newSession: false)
            try manifestStore().save(manifest)
            currentSessionManifest = manifest
            temporaryAudioURL = temporaryURL
            installCaptureFailureHandler(sessionID: manifest.id, segmentFileName: temporaryURL.lastPathComponent)
            try await recorder.start(source: source, outputURL: temporaryURL)
            recordAppliedExclusions(resolvedExclusions, recorder: recorder, into: &manifest)
            manifest.state = .capturing
            manifest.microphoneFileName = recorder.captureArtifacts?.microphoneFileName
            manifest.systemFileName = recorder.captureArtifacts?.systemFileName
            manifest.updatedAt = Date()
            try manifestStore().save(manifest)
            clock.resume(at: resumedAt)
            recordingSessionClock = clock
            currentSessionManifest = manifest
            workflowState = .recording(source: source)
            startRecordingTimer()
            beginSleepPrevention()
            statusMessage = "Recording \(source.displayName)"
            deliverPendingCaptureFailure()
        } catch {
            pendingCaptureFailure = nil
            if recorder.isRecording {
                try? await recorder.stop()
            }
            if var interrupted = currentSessionManifest {
                interrupted.state = .failed
                interrupted.recoveryNote = error.localizedDescription
                interrupted.updatedAt = Date()
                try? manifestStore().save(interrupted)
            }
            workflowState = .failed(error.localizedDescription)
            temporaryAudioURL = nil
            resetSignalLevels()
            recoveryMessage = "The interrupted segment was preserved for recovery."
            recoveryNoticeSeverity = .warning
            statusMessage = error.localizedDescription
        }
    }

    private func pauseCurrentRecording(reason: RecordingPauseReason) async {
        guard isRecording,
              let source = workflowState.lockedSource,
              let temporaryAudioURL,
              var clock = recordingSessionClock else { return }

        workflowState = .suspending(source: source)
        statusMessage = reason.displayName
        stopRecordingTimer()

        do {
            try await recorder.stop()
            endSleepPrevention()
            let pausedAt = Date()
            clock.pause(at: pausedAt, reason: reason)
            var manifest = try currentManifestFallback(source: source, clock: clock)
            manifest.finishActiveSegment(
                endedAt: pausedAt,
                accumulatedActiveDuration: clock.activeDuration(at: pausedAt),
                reason: reason,
                updatedAt: pausedAt
            )
            try manifestStore().save(manifest)
            completedSegmentURLs.append(temporaryAudioURL)
            self.temporaryAudioURL = nil
            recordingSessionClock = clock
            currentSessionManifest = manifest
            live.setElapsed(clock.activeDuration(at: pausedAt))
            resetSignalLevels()
            workflowState = .paused(source: source, reason: reason)
            statusMessage = reason == .systemSleep
                ? "Recording paused before sleep. Resume after wake."
                : "Recording paused"
        } catch {
            endSleepPrevention()
            workflowState = .failed(error.localizedDescription)
            recoveryMessage = "Could not pause cleanly. Recovery will retry on next launch."
            recoveryNoticeSeverity = .error
            statusMessage = error.localizedDescription
            resetSignalLevels()
        }
    }

    private func finalizeRecordingSession() async {
        guard let source = workflowState.lockedSource ?? currentSessionSource,
              let clock = recordingSessionClock else { return }

        let wasRecording = isRecording
        let activeTemporaryAudioURL = temporaryAudioURL
        workflowState = .finalizing(source: source)
        statusMessage = "Finalizing recording"
        stopRecordingTimer()
        startSavingLongNotice(after: savingLongNoticeDelay)
        defer { endSavingLongNotice() }

        do {
            var finalizedClock = clock
            var finalizingManifest = try currentManifestFallback(source: source, clock: finalizedClock)
            finalizingManifest.state = .finalizing
            finalizingManifest.finalRecordingID = finalizingManifest.finalRecordingID ?? UUID()
            finalizingManifest.finalizationProgress = 0.1
            finalizingManifest.updatedAt = Date()
            try manifestStore().save(finalizingManifest)
            currentSessionManifest = finalizingManifest
            if wasRecording, let temporaryAudioURL = activeTemporaryAudioURL {
                statusMessage = "Saving: closing the capture"
                do {
                    try await recorder.stop()
                } catch where recoveryMessageIsCaptureFailure
                    && FileManager.default.fileExists(atPath: temporaryAudioURL.path) {
                    // The capture already stopped on its own; closing it again can
                    // fail, but the audio written so far is still saved (and checked
                    // and auto-transcribed) like any other recording.
                }
                let stoppedAt = Date()
                finalizedClock.pause(at: stoppedAt, reason: .manual)
                var manifest = try currentManifestFallback(source: source, clock: finalizedClock)
                manifest.finishActiveSegment(
                    endedAt: stoppedAt,
                    accumulatedActiveDuration: finalizedClock.activeDuration(at: stoppedAt),
                    reason: .manual,
                    updatedAt: stoppedAt
                )
                manifest.state = .finalizing
                manifest.finalRecordingID = finalizingManifest.finalRecordingID
                manifest.finalizationProgress = 0.3
                try manifestStore().save(manifest)
                currentSessionManifest = manifest
                completedSegmentURLs.append(temporaryAudioURL)
                self.temporaryAudioURL = nil
            }
            endSleepPrevention()
            let segmentURLs = try finalizedSegmentURLs()
            guard !segmentURLs.isEmpty else {
                throw RecordingSessionError.noCapturedSegments
            }
            try validateCapturedSegmentsExist(segmentURLs)
            let endedAt = Date()
            let finalTemporaryURL: URL
            if segmentURLs.count == 1, let onlySegment = segmentURLs.first {
                finalTemporaryURL = onlySegment
            } else {
                finalTemporaryURL = try makeFinalTemporaryAudioURL()
                statusMessage = "Saving: joining the segments"
                let requestedQuality: RecordingQuality = currentSessionManifest?.effectiveRecordingQuality ?? settings.recordingQuality
                let writtenQuality: RecordingQuality = try await AudioTrackMixer.concatenateToSingleM4A(
                    inputs: segmentURLs, outputURL: finalTemporaryURL, quality: requestedQuality)
                // A failed compact/voice encode fell back to standard: the
                // manifest (saved below) records what was actually written.
                if writtenQuality != requestedQuality {
                    currentSessionManifest?.recordingQuality = writtenQuality
                }
            }
            statusMessage = "Saving: checking the audio"
            // The same decode yields the review waveform, cached next to the
            // recording below so its first selection needs no analysis.
            let (confidenceReport, reviewWaveform) = try await RecordingConfidenceAnalyzer.analyzeWithWaveform(
                audioURL: finalTemporaryURL,
                source: source,
                expectedChannels: [
                    .microphone: microphonePeakDuringRecording,
                    .system: systemPeakDuringRecording
                ],
                minimumDuration: 3,
                silenceThreshold: Float(settings.silenceThreshold),
                waveformBuckets: WaveformAnalyzer.defaultBucketCount
            )
            if var manifest = currentSessionManifest {
                manifest.state = .finalizing
                manifest.finalizationProgress = 0.75
                manifest.updatedAt = Date()
                try manifestStore().save(manifest)
                currentSessionManifest = manifest
            }
            // Publishing (library listing, audio move, durable metadata write)
            // and removing the capture files run off the main actor while the
            // UI shows "Saving"; the workflow stays `.finalizing` throughout.
            let recordingLibrary = library()
            let requestedName = currentSessionName ?? defaultMeetingName(for: finalizedClock.startedAt)
            let startedAt = finalizedClock.startedAt
            let activeDuration = finalizedClock.activeDuration(at: endedAt)
            let finalRecordingID = currentSessionManifest?.finalRecordingID
            let excludedApplications = currentSessionManifest?.excludedApplications
            statusMessage = "Saving: adding to the library"
            let recording = try await libraryLoader.run {
                let recording = try recordingLibrary.finishRecording(
                    temporaryAudioURL: finalTemporaryURL,
                    requestedName: requestedName,
                    source: source,
                    startedAt: startedAt,
                    endedAt: endedAt,
                    durationSecondsOverride: activeDuration,
                    recoveredAt: nil,
                    recoveryNote: nil,
                    segmentCount: max(1, segmentURLs.count),
                    confidenceReport: confidenceReport,
                    recordingID: finalRecordingID,
                    excludedApplications: excludedApplications
                )
                for segment in segmentURLs { DurableCaptureFiles.removeRawFiles(for: segment, source: source) }
                if segmentURLs.count > 1 {
                    for url in segmentURLs {
                        try? FileManager.default.removeItem(at: url)
                    }
                }
                // Best effort: without it the first selection analyzes the audio.
                try? recordingLibrary.storeWaveformCache(reviewWaveform, for: recording)
                return recording
            }
            if let currentSessionManifest {
                var completed = currentSessionManifest
                completed.state = .completed
                completed.finalizationProgress = 1
                completed.updatedAt = Date()
                try? manifestStore().save(completed)
                try? manifestStore().delete(completed)
            }
            clearRecordingSession()
            resetSignalLevels()
            // The user may have been reading or editing another recording
            // during the session: keep that view (edits saved, never dropped)
            // and offer the new recording instead of switching to it.
            let wasEditing = hasUnsavedEdits
            flushPendingEdits()
            // Published before auto-transcribe queues the job (below).
            await refreshLibrary()
            let published = recordings.first(where: { $0.id == recording.id }) ?? recording
            // Read after the reload: a selection or edit made while it ran
            // counts too. So does playback (switching would end it) and any
            // edit typed during the session, even one already saved.
            let keepSelection = wasEditing || hasUnsavedEdits || userNavigatedDuringSession
                || userEditedDuringSession || playback.isPlaying
            flushPendingEdits()
            if keepSelection, let current = selectedRecording, current.id != recording.id {
                activityNotice = ActivityNotice(
                    severity: .success,
                    message: L("Recording saved: %@", published.displayName),
                    openRecordingID: recording.id
                )
            } else {
                selectedRecording = published
                loadSelectedSidecars()
                preparePlayback(for: recording)
            }
            userNavigatedDuringSession = false
            userEditedDuringSession = false
            workflowState = .saved
            statusMessage = segmentURLs.count > 1 ? "Recording saved from \(segmentURLs.count) segments" : "Recording saved"
            if recoveryMessageIsCaptureFailure {
                // The "…is being saved" banner is no longer true; cleared when the next recording starts.
                recoveryMessage = "Saved after the capture stopped unexpectedly."
                recoveryNoticeSeverity = .warning
                recoveryMessageIsCaptureFailure = false
            }
            autoTranscribeIfEnabled(recording: published, confidenceReport: confidenceReport)
        } catch {
            // A failed checkpoint (for example disk full) must not leave capture
            // running while we acknowledge sleep or report finalization failure.
            if recorder.isRecording { try? await recorder.stop() }
            endSleepPrevention()
            if var manifest = currentSessionManifest {
                manifest.state = .failed
                manifest.recoveryNote = error.localizedDescription
                manifest.updatedAt = Date()
                try? manifestStore().save(manifest)
                currentSessionManifest = manifest
            }
            workflowState = .failed(error.localizedDescription)
            recoveryMessage = "Could not finalize cleanly. Recovery will retry on next launch."
            recoveryNoticeSeverity = .error
            recoveryMessageIsCaptureFailure = false
            resetSignalLevels()
            statusMessage = error.localizedDescription
        }
    }

    /// Queues a transcription for a recording that was just captured (never for
    /// recovered or imported recordings) when auto-transcribe is on.
    private func autoTranscribeIfEnabled(recording: RecordingItem, confidenceReport: RecordingConfidenceReport?) {
        guard settings.autoTranscribe else { return }
        let provider = settings.provider
        guard credentialAvailable(for: provider) else {
            let notice = "Recording saved · auto-transcribe skipped: add a \(provider.displayName) API key in Settings"
            autoTranscribeNotice = notice
            statusMessage = notice
            return
        }
        guard RecordingInteractionPolicy.shouldAutoTranscribe(report: confidenceReport) else {
            statusMessage = "Recording saved · auto-transcribe skipped (audio too short or empty)"
            return
        }
        if enqueueTranscription(
            recording: recording,
            replacingExistingTranscript: false,
            origin: .automatic,
            autoTitleRequested: settings.autoTitle
        ) {
            statusMessage = "Recording saved · transcription queued"
        }
    }

    private func runNonCancellableFinalization() async {
        // An unstructured task does not inherit cancellation from a closing view,
        // command, or menu action. Await it so callers cannot start another state
        // transition before the durable finalization checkpoint completes.
        await Task { @MainActor [self] in
            await finalizeRecordingSession()
        }.value
    }

    func startRename(_ recording: RecordingItem? = nil) {
        guard RecordingInteractionPolicy.canMutateRecordingLibrary(during: workflowState) else {
            statusMessage = "Finish the current recording task first."
            return
        }
        let target = recording ?? selectedRecording
        guard let target else { return }
        // Through `select`: the editors must hold the target's own text
        // before `applyRename` flushes them.
        if target.id != selectedRecording?.id { select(target) }
        renameDraft = target.displayName
        showingRename = true
    }

    func applyRename() {
        guard canMutateRecordingLibrary else {
            statusMessage = "Finish the current recording task first."
            showingRename = false
            return
        }
        guard let selectedRecording else { return }
        // A rename reloads the panes: unsaved edits are written first.
        flushPendingEdits()
        do {
            let renamed = try library().rename(selectedRecording, to: renameDraft)
            showingRename = false
            // Reflected at once, without a full reload: a rename rewrites only
            // the metadata file (a legacy recording also moves to immutable
            // storage; reload for that, off the main actor).
            applyUpdatedRecording(renamed, ownWrites: [renamed.metadataURL])
            if !selectedRecording.usesImmutableStorage {
                Task { await refreshLibrary() }
            }
            self.selectedRecording = renamed
            loadSelectedSidecars()
            preparePlayback(for: renamed)
            reportLibraryOutcome(.success("Renamed to \(renamed.displayName)"))
        } catch {
            reportLibraryOutcome(.failure(error.localizedDescription))
        }
    }

    func delete(_ recording: RecordingItem? = nil) {
        guard RecordingInteractionPolicy.canMutateRecordingLibrary(during: workflowState) else {
            statusMessage = "Finish the current recording task first."
            return
        }
        let target = recording ?? selectedRecording
        guard let target else { return }
        // A transcription or summary still writing to the recording would
        // otherwise leave orphan files behind (or fail late).
        if hasPendingTranscriptionReadingDiskIfNeeded(for: target.id) {
            statusMessage = L("Wait for the transcription to finish (or cancel it) before deleting this recording.")
            return
        }
        if summarizingRecordingIDs.contains(target.id) {
            statusMessage = L("Wait for the summary to finish before deleting this recording.")
            return
        }
        do {
            if target.id == selectedRecording?.id {
                stopPlayback()
            }
            try library().delete(target)
            let targetID = target.id
            if transcriptionJobs.contains(where: { $0.recordingID == targetID }) {
                setTranscriptionJobs(transcriptionJobs.filter { $0.recordingID != targetID })
            }
            if target.id == selectedRecording?.id {
                transcriptAutosaveTask?.cancel()
                transcriptAutosaveTask = nil
                summaryAutosaveTask?.cancel()
                summaryAutosaveTask = nil
                selectedRecording = nil
                setEditorText(transcript: "", summary: "", for: nil)
                transcriptSegments = []
                selectedTranscriptionJob = nil
            }
            // Gone from the list at once; the job files and the full reload
            // follow off the main actor.
            libraryMutationCounter += 1
            recordings.removeAll { $0.id == targetID }
            recordingRowFacts[targetID] = nil
            let indexer = searchIndexer
            Task { await indexer.remove(targetID) }
            if isSearchingRecordings { scheduleRecordingSearch() }
            if selectedRecording == nil, let first = recordings.first {
                selectedRecording = first
                loadSelectedSidecars()
            }
            let jobsFolder = recordingsFolderURL
            Task {
                await refreshLibrary(beforeLoad: {
                    try? TranscriptionJobStore(folderURL: jobsFolder).delete(recordingID: targetID)
                })
            }
            reportLibraryOutcome(.success("Recording deleted"))
        } catch {
            reportLibraryOutcome(.failure(error.localizedDescription))
        }
    }

    func runPrimaryAction() async {
        switch primaryAction {
        case .transcribe:
            // A held job: the button is its way out (resume, add a key, retry now).
            if selectedRecordingQueueHold.isHeld {
                resolveSelectedQueueHold()
                return
            }
            await transcribeSelected(replacingExistingTranscript: false)
        case .summarize:
            await summarizeSelected()
        case .copySummary:
            // The case keeps its Core name; with a summary the next step is sharing the notes.
            copyMeetingNotes()
        }
    }

    func transcribeSelected(replacingExistingTranscript: Bool = false) async {
        guard let selectedRecording, RecordingInteractionPolicy.canSelectHistory(during: workflowState) else { return }
        enqueueTranscription(recording: selectedRecording, replacingExistingTranscript: replacingExistingTranscript)
    }

    /// Transcribes the trim range. Over an existing transcript it first asks
    /// (`rangeTranscriptionConfirmation`): the range transcript replaces the
    /// whole transcript, and is never merged into it.
    func transcribeSelectedRange() {
        guard let selectedRecording else { return }
        // Before the confirmation: there is no audio to transcribe.
        guard selectedRecording.hasAudio else { statusMessage = audioRemovedMessage(for: selectedRecording); return }
        let fullRange = trimStartSeconds <= 0.01 && trimEndSeconds >= selectedRecording.durationSeconds - 0.1
        let range = fullRange ? nil : AudioTrimRange(startSeconds: trimStartSeconds, endSeconds: trimEndSeconds)
        guard hasTranscript else {
            enqueueTranscription(recording: selectedRecording, replacingExistingTranscript: false, trimRange: range)
            return
        }
        rangeTranscriptionConfirmation = RangeTranscriptionConfirmation(
            recordingID: selectedRecording.id,
            startSeconds: range?.startSeconds ?? 0,
            endSeconds: range?.endSeconds ?? selectedRecording.durationSeconds,
            trimRange: range
        )
    }

    /// "Replace the current transcript with a transcript of the selected range (00:10–01:20)?"
    func rangeTranscriptionMessage(_ confirmation: RangeTranscriptionConfirmation) -> String {
        L(
            "Replace the current transcript with a transcript of the selected range (%@–%@)?",
            formatClock(confirmation.startSeconds),
            formatClock(confirmation.endSeconds)
        )
    }

    /// "Replace" in the range confirmation.
    func confirmRangeTranscription() {
        guard let confirmation = rangeTranscriptionConfirmation else { return }
        rangeTranscriptionConfirmation = nil
        guard let recording = recordings.first(where: { $0.id == confirmation.recordingID })
            ?? (selectedRecording?.id == confirmation.recordingID ? selectedRecording : nil) else { return }
        // The audio may have been removed while the confirmation was open.
        guard recording.hasAudio else { statusMessage = audioRemovedMessage(for: recording); return }
        enqueueTranscription(recording: recording, replacingExistingTranscript: true, trimRange: confirmation.trimRange)
    }

    func cancelRangeTranscription() {
        rangeTranscriptionConfirmation = nil
    }

    func retranscribeSelected() async {
        await transcribeSelected(replacingExistingTranscript: true)
    }

    func retryTranscription(recordingID: UUID) {
        guard let recording = recordings.first(where: { $0.id == recordingID }) else { return }
        requeue(recording: recording, from: jobReadingDiskIfNeeded(for: recordingID))
    }

    /// Queues `recording` again like its previous job: the same trim range,
    /// and replacing the transcript when that job did or one exists now.
    @discardableResult
    private func requeue(recording: RecordingItem, from previous: TranscriptionJob?) -> Bool {
        guard recording.hasAudio else { statusMessage = audioRemovedMessage(for: recording); return false }
        let hasExistingTranscript = !readTextIfExists(at: recording.transcriptURL)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .isEmpty
        let trimRange: AudioTrimRange? = previous.flatMap { job in
            guard let end = job.trimEndSeconds else { return nil }
            return AudioTrimRange(startSeconds: job.trimStartSeconds ?? 0, endSeconds: end)
        }
        return enqueueTranscription(
            recording: recording,
            replacingExistingTranscript: (previous?.replacingExistingTranscript ?? false) || hasExistingTranscript,
            trimRange: trimRange
        )
    }

    func cancelTranscription(recordingID: UUID) {
        guard var job = jobReadingDiskIfNeeded(for: recordingID),
              job.status == .queued || job.status == .running else { return }
        if job.status == .running {
            transcriptionQueueTask?.cancel()
        }
        job.markCancelled()
        do {
            try transcriptionJobStore().save(job)
            noteOwnJobWrite(job)
            upsertTranscriptionJob(job)
            statusMessage = "Transcription cancelled"
        } catch {
            statusMessage = error.localizedDescription
        }
        // A cancelled job that was waiting for a retry no longer needs a wake-up.
        if transcriptionQueueTask == nil { scheduleTranscriptionQueueWake() }
    }

    func transcriptionStatusText(for recording: RecordingItem) -> String? {
        guard let job = job(for: recording.id) else { return nil }
        switch job.status {
        case .queued:
            switch queueHold(for: job) {
            case .billingPaused: return L("Paused: billing problem")
            case .missingCredential: return L("Needs API key")
            case .storageUnavailable: return L("Storage problem")
            case .offline, .waitingForRetry: return L("Waiting for network")
            case .none: return "Queued"
            }
        case .running:
            return "Transcribing"
        case .failed:
            return "Needs retry"
        case .completed:
            return nil
        case .cancelled:
            return nil
        }
    }

    func jumpToTranscriptSegment(_ segment: TranscriptSegment) {
        guard let startTime = segment.startTime else { return }
        if let selectedRecording, !selectedRecording.hasAudio { statusMessage = audioRemovedMessage(for: selectedRecording); return }
        if let selectedRecording, audioPlayer?.url != selectedRecording.audioURL {
            preparePlayback(for: selectedRecording)
        }
        guard let audioPlayer else { return }
        audioPlayer.currentTime = min(max(0, startTime), audioPlayer.duration)
        playback.playbackPosition = audioPlayer.currentTime
        if !audioPlayer.isPlaying {
            audioPlayer.play()
            playback.isPlaying = true
            startPlaybackTimer()
            notePlaybackDuringSession()
        }
        statusMessage = "Jumped to \(formatDuration(startTime))"
    }

    func saveTranscript(format: TranscriptExportFormat) {
        guard let selectedRecording else { return }
        let transcript = transcriptText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !transcript.isEmpty else {
            statusMessage = "Transcript is empty."
            return
        }

        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.allowedContentTypes = []
        panel.nameFieldStringValue = "\(selectedRecording.displayName).transcript.\(format.fileExtension)"
        panel.directoryURL = recordingsFolderURL

        guard panel.runModal() == .OK, let url = panel.url else {
            return
        }

        do {
            let content = TranscriptExporter.content(
                transcript: transcriptText,
                recordingName: selectedRecording.displayName,
                format: format
            )
            try content.write(to: url, atomically: true, encoding: .utf8)
            reportLibraryOutcome(.success("Transcript saved as .\(format.fileExtension)"))
        } catch {
            reportLibraryOutcome(.failure(error.localizedDescription))
        }
    }

    func summarizeSelected() async {
        guard let selectedRecording, RecordingInteractionPolicy.canSelectHistory(during: workflowState) else { return }
        let targetID = selectedRecording.id
        let transcript = transcriptText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !transcript.isEmpty else {
            statusMessage = "Transcript is empty."
            return
        }
        guard !summarizingRecordingIDs.contains(targetID) else {
            statusMessage = L("Summarizing")
            return
        }
        // Action time: the Keychain/environment, not the cached flags, decide.
        syncTextModelProvider()
        guard let provider = aiService.resolvedTextModelProvider else {
            statusMessage = L("Add an OpenAI or DeepSeek API key in Settings to summarize.")
            return
        }
        // Tracked per recording (`summarizingRecordingIDs`), never in
        // `workflowState`: a summary can run while recording.
        statusMessage = L("Summarizing with %@", provider.displayName)
        let token = beginSummaryRun(targetID, provider: provider)
        // Owned here, not by the view or command that asked: it survives a
        // closed view and `cancelSummary(for:)` can end it.
        let task = Task { [weak self] in
            guard let self else { return }
            await self.runManualSummary(of: selectedRecording, transcript: transcript, provider: provider, token: token)
        }
        summaryTasks[targetID] = task
        await task.value
    }

    private func runManualSummary(
        of recording: RecordingItem,
        transcript: String,
        provider: TextModelProvider,
        token: UUID
    ) async {
        let targetID = recording.id
        defer { endSummaryRun(targetID, token: token) }
        do {
            let decoded = try await aiService.summarize(transcript: transcript)
            // Cancelled while the reply was on its way: nothing is written.
            guard !Task.isCancelled, summaryRunTokens[targetID] == token else { return }
            let written = try library().writeSummary(decoded.markdown, for: recording)
            summaryProviderByRecording[targetID] = provider
            noteSidecarsChanged(for: written, written: [written.summaryURL])
            if RecordingInteractionPolicy.shouldApplyAsyncResult(targetID: targetID, selectedID: self.selectedRecording?.id) {
                // The user asked for it: the generated summary replaces the editor's text.
                summaryAutosaveTask?.cancel()
                summaryAutosaveTask = nil
                setEditorText(transcript: nil, summary: decoded.markdown, for: self.selectedRecording ?? written)
                // Our own write: the next library refresh must not reload over it.
                noteOwnSidecarWrite(for: written, summary: true)
                updateExportPreview()
            }
            reportLibraryOutcome(.success(L("Summary ready via %@", provider.displayName)))
        } catch {
            // A cancelled run already said so (`cancelSummary`).
            guard !Task.isCancelled, summaryRunTokens[targetID] == token, !Self.isCancellation(error) else { return }
            reportLibraryOutcome(.failure(SummaryErrorMessage.message(for: error)))
        }
    }

    // MARK: - Summary runs

    private static func isCancellation(_ error: any Error) -> Bool {
        error is CancellationError || (error as? URLError)?.code == .cancelled
    }

    /// Marks `recordingID` as being summarized and returns the run's token.
    private func beginSummaryRun(_ recordingID: UUID, provider: TextModelProvider) -> UUID {
        let token = UUID()
        summaryRunTokens[recordingID] = token
        summarizingRecordingIDs.insert(recordingID)
        summarizingProviders[recordingID] = provider
        return token
    }

    /// Clears the "summarizing" state of `recordingID`, when run `token`
    /// still owns it (a cancelled run does not).
    private func endSummaryRun(_ recordingID: UUID, token: UUID) {
        guard summaryRunTokens[recordingID] == token else { return }
        summaryRunTokens[recordingID] = nil
        summaryTasks[recordingID] = nil
        summarizingRecordingIDs.remove(recordingID)
        summarizingProviders[recordingID] = nil
    }

    /// Stops the summary being written for `recordingID` (manual or
    /// automatic). The recording is free at once: a reply that still arrives
    /// is dropped, and nothing is written.
    func cancelSummary(for recordingID: UUID) {
        guard summaryRunTokens[recordingID] != nil else { return }
        summaryTasks[recordingID]?.cancel()
        summaryTasks[recordingID] = nil
        summaryRunTokens[recordingID] = nil
        summarizingRecordingIDs.remove(recordingID)
        summarizingProviders[recordingID] = nil
        statusMessage = L("Summary cancelled")
    }

    func cancelSelectedSummary() {
        guard let id = selectedRecording?.id else { return }
        cancelSummary(for: id)
    }

    func copyTranscript() {
        copy(transcriptText)
    }

    func copySummary() {
        copy(summaryText)
    }

    var canCopyMeetingNotes: Bool {
        selectedRecording != nil && (hasTranscript || hasSummaryText)
    }

    /// Shareable Markdown meeting notes (title, details, summary, action
    /// items, transcript) for the selected recording, from what is on screen.
    func meetingNotesMarkdown() -> String? {
        guard let recording = selectedRecording else { return nil }
        return TranscriptExporter.meetingNotesMarkdown(MeetingNotesExportInput(
            recording: recording,
            transcript: transcriptText,
            segments: transcriptSegments,
            summary: summaryText
        ))
    }

    func copyMeetingNotes() {
        guard canCopyMeetingNotes, let markdown = meetingNotesMarkdown() else {
            statusMessage = "Transcribe or summarize this recording first."
            return
        }
        copy(markdown)
        statusMessage = "Meeting notes copied"
    }

    func exportMeetingNotes() {
        guard let recording = selectedRecording, canCopyMeetingNotes else {
            statusMessage = "Transcribe or summarize this recording first."
            return
        }
        flushTranscriptEdits()
        flushSummaryEdits()
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        panel.nameFieldStringValue = "\(recording.displayName).meeting-notes.md"
        panel.directoryURL = recordingsFolderURL
        guard panel.runModal() == .OK, let url = panel.url, let markdown = meetingNotesMarkdown() else { return }
        do {
            try markdown.write(to: url, atomically: true, encoding: .utf8)
            lastExportURL = url
            reportLibraryOutcome(.success("Exported \(url.lastPathComponent)"))
        } catch {
            reportLibraryOutcome(.failure(error.localizedDescription))
        }
    }

    // MARK: - Speaker names

    /// Speaker chips can be renamed: a transcript exists and no transcription
    /// for this recording is waiting or running (it would overwrite the names).
    var canRenameSpeakers: Bool {
        guard let selectedRecording, canMutateRecordingLibrary else { return false }
        return hasTranscript && !hasPendingTranscription(for: selectedRecording.id)
    }

    var selectedRecordingHasSpeakerNames: Bool {
        !(selectedRecording?.speakerNames.isEmpty ?? true)
    }

    /// The provider's label for a speaker now shown as `displayName`, when it was renamed.
    func originalSpeakerLabel(for displayName: String) -> String? {
        selectedRecording?.speakerNames.first { $0.value == displayName }?.key
    }

    /// Names the diarized speaker `label` (its original label or current name)
    /// `name` in the transcript, segments and metadata. An empty name reverts
    /// it to the original label.
    func renameSpeaker(label: String, to name: String) {
        guard let recording = selectedRecording else { return }
        guard canRenameSpeakers else {
            statusMessage = hasPendingTranscription(for: recording.id)
                ? "Wait for the transcription to finish before renaming speakers."
                : "Finish the current recording task first."
            return
        }
        // Unsaved transcript and summary edits would otherwise be overwritten by the reload.
        flushTranscriptEdits()
        flushSummaryEdits()
        do {
            let updated = try library().renameSpeaker(selectedRecording ?? recording, label: label, to: name)
            reloadAfterSpeakerChange(updated)
            let cleaned = SpeakerNames.sanitized(name)
            if !cleaned.isEmpty, updated.speakerNames.values.contains(cleaned) {
                statusMessage = L("Speaker renamed to %@", cleaned)
            } else {
                statusMessage = L("Speaker name reset")
            }
            noteSummaryUsesOldSpeakerLabels()
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    /// Reverts every renamed speaker of the selected recording to its original
    /// label (transcript, segments and metadata).
    func resetSpeakerNames() {
        guard let recording = selectedRecording else { return }
        guard canRenameSpeakers else {
            statusMessage = "Finish the current recording task first."
            return
        }
        flushTranscriptEdits()
        flushSummaryEdits()
        do {
            // Renaming back to the original label rewrites the transcript too
            // (`resetSpeakerNames` alone would only drop the mapping); one
            // library read for all speakers.
            let current = try library().resetAllSpeakerNames(for: recording)
            reloadAfterSpeakerChange(current)
            statusMessage = L("Speaker names reset")
            noteSummaryUsesOldSpeakerLabels()
        } catch {
            Task { await refreshLibrary() }
            statusMessage = error.localizedDescription
        }
    }

    /// A summary is never rewritten by a speaker rename; say so once.
    private func noteSummaryUsesOldSpeakerLabels() {
        guard hasSummaryText else { return }
        lastAutoSummaryNotice = L("The summary still uses the old speaker label. Summarize again to update it.")
        lastAutoSummaryFailed = false
    }

    /// A speaker rename rewrote the transcript, segments and metadata of
    /// `updated`: patch it into memory (no full reload) and reload the panes.
    private func reloadAfterSpeakerChange(_ updated: RecordingItem) {
        applyUpdatedRecording(
            updated,
            ownWrites: [updated.metadataURL, updated.transcriptURL, updated.transcriptSegmentsURL]
        )
        selectedRecording = updated
        loadSelectedSidecars()
    }

    func copyAllNotes() {
        let sections = [
            transcriptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : "Transcript\n\n\(transcriptText)",
            summaryText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : "Summary\n\n\(summaryText)"
        ].compactMap { $0 }
        copy(sections.joined(separator: "\n\n---\n\n"))
    }

    func togglePlayback() {
        guard RecordingInteractionPolicy.canPlayBack(during: workflowState) else {
            statusMessage = "Playback is disabled during the current recording task."
            return
        }
        guard let selectedRecording else { return }
        guard selectedRecording.hasAudio else { statusMessage = audioRemovedMessage(for: selectedRecording); return }
        if audioPlayer?.url != selectedRecording.audioURL {
            preparePlayback(for: selectedRecording)
        }
        guard let audioPlayer else { return }
        if audioPlayer.isPlaying {
            audioPlayer.pause()
            playback.isPlaying = false
            statusMessage = "Playback paused"
        } else {
            audioPlayer.play()
            playback.isPlaying = true
            statusMessage = "Playing \(selectedRecording.displayName)"
            startPlaybackTimer()
            notePlaybackDuringSession()
        }
    }

    /// The first playback of a session that captures the microphone says,
    /// once, that the microphone may pick it up. System audio capture
    /// excludes this app's own audio (`excludesCurrentProcessAudio`).
    private func notePlaybackDuringSession() {
        guard isRecordingSessionActive, !playbackNoticeShownThisSession else { return }
        guard (workflowState.lockedSource ?? .micAndSystem) != .system else { return }
        playbackNoticeShownThisSession = true
        activityNotice = ActivityNotice(severity: .info, message: L("Playback may be picked up by the microphone; use headphones."))
    }

    func stopPlayback() {
        audioPlayer?.stop()
        audioPlayer?.currentTime = 0
        playback.isPlaying = false
        playback.playbackPosition = 0
        playbackTimer?.invalidate()
        playbackTimer = nil
    }

    func skipPlayback(by seconds: TimeInterval) {
        guard let audioPlayer else { return }
        audioPlayer.currentTime = min(max(0, audioPlayer.currentTime + seconds), audioPlayer.duration)
        playback.playbackPosition = audioPlayer.currentTime
    }

    func seekPlayback(to seconds: TimeInterval) {
        guard let audioPlayer else { return }
        audioPlayer.currentTime = min(max(0, seconds), audioPlayer.duration)
        playback.playbackPosition = audioPlayer.currentTime
    }

    func setPlaybackSpeed(_ speed: Double) {
        settings.playbackSpeed = [0.75, 1, 1.25, 1.5, 2].min(by: { abs($0 - speed) < abs($1 - speed) }) ?? 1
        audioPlayer?.enableRate = true
        audioPlayer?.rate = Float(settings.playbackSpeed)
        saveSettings()
    }

    func resetTrim() {
        playback.trimStartSeconds = 0
        playback.trimEndSeconds = selectedRecording?.durationSeconds ?? playbackDuration
        updateExportPreview()
    }

    func saveTrimmedCopy() async {
        guard let recording = selectedRecording else { return }
        guard recording.hasAudio else { statusMessage = audioRemovedMessage(for: recording); return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.mpeg4Audio]
        panel.nameFieldStringValue = "\(recording.displayName).trimmed.m4a"
        panel.directoryURL = recordingsFolderURL
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        do {
            try await TranscriptionAudioPreparer.saveTrimmedCopy(
                sourceURL: recording.audioURL,
                destinationURL: destination,
                range: AudioTrimRange(startSeconds: trimStartSeconds, endSeconds: trimEndSeconds)
            )
            lastExportURL = destination
            reportLibraryOutcome(.success("Trimmed copy saved"))
        } catch { reportLibraryOutcome(.failure(error.localizedDescription)) }
    }

    /// The user edited the transcript (`userEditedTranscript()`): marks it
    /// dirty unless it matches the file again, and saves it shortly.
    func scheduleTranscriptAutosave() {
        transcriptAutosaveTask?.cancel()
        transcriptAutosaveTask = nil
        if editorRecordingID == nil { editorRecordingID = selectedRecording?.id }
        guard let recording = editorRecording else { return }
        if transcriptConflictURL == nil, readTextIfExists(at: recording.transcriptURL) == transcriptText {
            transcriptDirty = false
            transcriptSaveMessage = ""
            return
        }
        transcriptDirty = true
        if needsFinalizeBeforeQuit { userEditedDuringSession = true }
        transcriptSaveMessage = "Unsaved changes"
        transcriptAutosaveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(750))
            guard !Task.isCancelled else { return }
            await MainActor.run { self?.flushTranscriptEdits() }
        }
        updateExportPreview()
    }

    /// Writes the transcript editor's text, only when the user edited it
    /// (`transcriptDirty`) and only to the recording it belongs to. When the
    /// file changed since the text was loaded (a transcript was published,
    /// another app edited it), the file is kept and the text goes to a
    /// conflict copy (`saveEditorConflict`).
    func flushTranscriptEdits() {
        transcriptAutosaveTask?.cancel()
        transcriptAutosaveTask = nil
        guard transcriptDirty, let recording = editorRecording else { return }
        if transcriptConflictURL != nil {
            // The editor diverged from the file: edits update its conflict copy only.
            saveEditorConflict(transcriptText, kind: .transcript, for: recording)
            transcriptDirty = false
            transcriptSaveMessage = ""
            return
        }
        let onDisk = try? String(contentsOf: recording.transcriptURL, encoding: .utf8)
        if onDisk == transcriptText || (transcriptText.isEmpty && onDisk == nil) {
            transcriptDirty = false
            editorTranscriptBaseModified = Self.modificationDate(recording.transcriptURL)
            transcriptSaveMessage = ""
            return
        }
        if Self.modificationDate(recording.transcriptURL) != editorTranscriptBaseModified {
            saveEditorConflict(transcriptText, kind: .transcript, for: recording)
            transcriptDirty = false
            editorTranscriptBaseModified = Self.modificationDate(recording.transcriptURL)
            transcriptSaveMessage = ""
            return
        }
        do {
            let updated = try library().writeTranscript(transcriptText, for: recording)
            if selectedRecording?.id == updated.id { selectedRecording = updated }
            noteSidecarsChanged(for: updated, written: [updated.transcriptURL])
            transcriptDirty = false
            editorTranscriptBaseModified = Self.modificationDate(updated.transcriptURL)
            // Our own write: the next library refresh must not reload over it.
            noteOwnSidecarWrite(for: updated, previous: recording, transcript: true)
            transcriptSaveMessage = "Saved"
        } catch {
            transcriptSaveMessage = "Save failed"
            statusMessage = error.localizedDescription
        }
    }

    /// The user edited the summary (`userEditedSummary()`).
    func scheduleSummaryAutosave() {
        summaryAutosaveTask?.cancel()
        summaryAutosaveTask = nil
        if editorRecordingID == nil { editorRecordingID = selectedRecording?.id }
        guard let recording = editorRecording else { return }
        if summaryConflictURL == nil, readTextIfExists(at: recording.summaryURL) == summaryText {
            summaryDirty = false
            return
        }
        summaryDirty = true
        if needsFinalizeBeforeQuit { userEditedDuringSession = true }
        summaryAutosaveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(750))
            guard !Task.isCancelled else { return }
            await MainActor.run { self?.flushSummaryEdits() }
        }
        updateExportPreview()
    }

    /// `flushTranscriptEdits()` for the summary editor.
    func flushSummaryEdits() {
        summaryAutosaveTask?.cancel()
        summaryAutosaveTask = nil
        guard summaryDirty, let recording = editorRecording else { return }
        if summaryConflictURL != nil {
            saveEditorConflict(summaryText, kind: .summary, for: recording)
            summaryDirty = false
            return
        }
        let onDisk = try? String(contentsOf: recording.summaryURL, encoding: .utf8)
        if onDisk == summaryText || (summaryText.isEmpty && onDisk == nil) {
            summaryDirty = false
            editorSummaryBaseModified = Self.modificationDate(recording.summaryURL)
            return
        }
        if Self.modificationDate(recording.summaryURL) != editorSummaryBaseModified {
            saveEditorConflict(summaryText, kind: .summary, for: recording)
            summaryDirty = false
            editorSummaryBaseModified = Self.modificationDate(recording.summaryURL)
            return
        }
        do {
            let updated = try library().writeSummary(summaryText, for: recording)
            noteSidecarsChanged(for: updated, written: [updated.summaryURL])
            summaryDirty = false
            editorSummaryBaseModified = Self.modificationDate(updated.summaryURL)
            noteOwnSidecarWrite(for: updated, previous: recording, summary: true)
        } catch { statusMessage = error.localizedDescription }
    }

    /// After the app itself wrote some of `recording`'s sidecars: the loaded
    /// stamp takes the new dates of exactly those files, so the next library
    /// refresh does not reload over them while a change to another file still
    /// shows. A write that moved the recording (legacy migration) re-stamps all.
    private func noteOwnSidecarWrite(
        for recording: RecordingItem,
        previous: RecordingItem? = nil,
        transcript: Bool = false,
        summary: Bool = false,
        segments: Bool = false
    ) {
        guard var stamp = lastLoadedSidecarStamp, stamp.recordingID == recording.id else { return }
        if let previous, previous.transcriptURL != recording.transcriptURL {
            lastLoadedSidecarStamp = sidecarStamp(for: recording)
            return
        }
        if transcript { stamp.transcriptModified = Self.modificationDate(recording.transcriptURL) }
        if summary { stamp.summaryModified = Self.modificationDate(recording.summaryURL) }
        if segments { stamp.segmentsModified = Self.modificationDate(recording.transcriptSegmentsURL) }
        lastLoadedSidecarStamp = stamp
    }

    func updateExportPreview() {
        guard let recording = selectedRecording else { exportPreview = ""; return }
        exportPreview = (try? TranscriptExporter.preview(
            MeetingNotesExportInput(recording: recording, transcript: transcriptText, segments: transcriptSegments, summary: summaryText),
            format: selectedExportFormat
        )) ?? "This format is unavailable for the current transcript."
    }

    func exportSelected() {
        guard let recording = selectedRecording else { return }
        flushTranscriptEdits()
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(recording.displayName).export.\(selectedExportFormat.fileExtension)"
        panel.directoryURL = recordingsFolderURL
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try TranscriptExporter.export(
                MeetingNotesExportInput(recording: recording, transcript: transcriptText, segments: transcriptSegments, summary: summaryText),
                format: selectedExportFormat,
                to: url
            )
            lastExportURL = url
            reportLibraryOutcome(.success("Exported \(url.lastPathComponent)"))
        } catch { reportLibraryOutcome(.failure(error.localizedDescription)) }
    }

    func revealLastExport() {
        guard let lastExportURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([lastExportURL])
    }

    /// Debounced `saveSettings()` (600 ms) for controls that change continuously
    /// (sliders, text fields, toggles bound directly to `settings`).
    func scheduleSettingsSave() {
        settingsSaveTask?.cancel()
        settingsSaveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            self?.saveSettings()
        }
    }

    /// Persists `settings` and applies side effects. Expensive side effects
    /// (hotkey registration, folder watcher, setup health, local API restart)
    /// only run when the settings they depend on changed since the last apply.
    func saveSettings() {
        settingsSaveTask?.cancel()
        settingsSaveTask = nil
        persistSettings()
        let previous = lastAppliedSettings
        lastAppliedSettings = settings

        if previous.preferredSource != settings.preferredSource {
            selectedSource = settings.preferredSource
        }
        // During a session the device stays as it was; the next start applies it.
        if previous.microphoneDeviceID != settings.microphoneDeviceID, canChangeCaptureConfiguration {
            recorder.setMicrophoneDeviceUID(settings.microphoneDeviceID)
        }
        audioPlayer?.rate = Float(settings.playbackSpeed)

        let folderChanged = previous.recordingsFolderPath != settings.recordingsFolderPath
            || previous.recordingsFolderBookmark != settings.recordingsFolderBookmark
        if settings.localAPIEnabled {
            startLocalAPI()
            if folderChanged { restartLocalAPIIfFolderChanged() }
        } else if localServer != nil {
            stopLocalAPI()
        }
        if previous.globalShortcutEnabled != settings.globalShortcutEnabled {
            globalHotkeyService.configure(enabled: settings.globalShortcutEnabled) { [weak self] in
                Task { await self?.toggleRecording() }
            }
        }
        if previous.summaryProvider != settings.summaryProvider {
            aiService.textModelProvider = settings.summaryProvider
        }
        if folderChanged || previous.summaryProvider != settings.summaryProvider {
            if folderChanged { startLibraryWatcher() }
            refreshSetupHealth()
        }
        if Self.userFacingSettingsDiffer(previous, settings) {
            autoTranscribeNotice = nil
        }
        // A provider switch can make queued jobs runnable.
        processTranscriptionQueueIfNeeded()
    }

    /// Ignores window geometry, which is saved on its own as the window resizes.
    private static func userFacingSettingsDiffer(_ lhs: AppSettings, _ rhs: AppSettings) -> Bool {
        var lhs = lhs
        lhs.windowWidth = rhs.windowWidth
        lhs.windowHeight = rhs.windowHeight
        return lhs != rhs
    }

    /// Brings the existing main window forward (unhiding the app first); see
    /// `MainWindowLocator`. Without the scene's `openWindow` a closed main
    /// window cannot be re-created here, so the app is only activated then.
    func showMainWindow() {
        if !MainWindowLocator.bringForward() {
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    /// Creates the menu-bar quick recorder once per process; later calls only
    /// refresh `openMainWindow` (the scene's action to re-create a closed main window).
    @discardableResult
    func installQuickRecorder(openMainWindow: (() -> Void)? = nil) -> QuickRecorderController {
        let controller = quickRecorder ?? QuickRecorderController(viewModel: self)
        quickRecorder = controller
        if let openMainWindow { controller.openMainWindow = openMainWindow }
        return controller
    }

    func showQuickRecorder() {
        installQuickRecorder().showQuickRecorder()
    }

    func hideQuickRecorder() {
        quickRecorder?.hideQuickRecorder()
    }

    private func startLibraryWatcher() {
        let folder = recordingsFolderURL
        guard watchedFolderPath != folder.path else { return }
        watchedFolderPath = folder.path
        try? folderWatcher.start(folderURL: folder) { [weak self] in
            // Listed on the watcher queue, off the main thread.
            let snapshot = LibraryFolderSnapshot.capture(folderURL: folder)
            Task { @MainActor in
                guard let self else { return }
                // A running or paused recording does not hold reloads back (the
                // session's own capture files are not in the snapshot); only
                // a transition (start, pause, save, recovery) does, briefly.
                guard !self.workflowState.isBusy else {
                    self.libraryWatcherMissedEvents = true
                    return
                }
                // Only the app's own writes since the last load: nothing to reload.
                if let snapshot, snapshot == self.libraryFolderSnapshot { return }
                await self.refreshLibrary(folderSnapshot: snapshot, onlyWhenIdle: true)
            }
        }
    }

    /// The workflow became idle after the watcher dropped events while
    /// recording or busy: compares the folder again (reloading when it
    /// changed), then re-reads changed transcripts and summaries for search
    /// in any case, so outside edits made meanwhile become searchable.
    private func resumeLibraryWatcherAfterBusy() {
        guard libraryWatcherMissedEvents, !workflowState.isBusy else { return }
        libraryWatcherMissedEvents = false
        let folder = recordingsFolderURL
        let indexer = searchIndexer
        Task { [weak self] in
            guard let self else { return }
            let snapshot = await self.libraryLoader.run { LibraryFolderSnapshot.capture(folderURL: folder) }
            if snapshot == nil || snapshot != self.libraryFolderSnapshot {
                await self.refreshLibrary(folderSnapshot: snapshot, onlyWhenIdle: true)
            }
            await Task.detached(priority: .utility) { await indexer.indexContent() }.value
            if self.isSearchingRecordings { self.scheduleRecordingSearch() }
        }
    }

    /// Saves every typed key (Keychain or session-only, per `rememberCredentials`).
    /// Returns `false` when one could not be saved; the failure is reported in
    /// `credentialStatusMessage`/`statusMessage` only and never touches
    /// `workflowState`, so a failed save during a recording leaves it running.
    @discardableResult
    func saveAPIKeys() -> Bool {
        do {
            if !elevenLabsKeyDraft.isEmpty {
                if settings.rememberCredentials {
                    try keyStore.save(apiKey: elevenLabsKeyDraft, for: .elevenLabs)
                } else {
                    try keyStore.setSession(apiKey: elevenLabsKeyDraft, for: .elevenLabs)
                }
                elevenLabsKeyDraft = ""
                // A new key (another account) may not have the billing problem.
                liftBillingPause(.elevenLabs)
            }
            if !openAIKeyDraft.isEmpty {
                if settings.rememberCredentials {
                    try keyStore.save(apiKey: openAIKeyDraft, for: .openAI)
                } else {
                    try keyStore.setSession(apiKey: openAIKeyDraft, for: .openAI)
                }
                openAIKeyDraft = ""
                liftBillingPause(.openAI)
            }
            if !deepSeekKeyDraft.isEmpty {
                if settings.rememberCredentials {
                    try keyStore.save(apiKey: deepSeekKeyDraft, for: CredentialProvider.deepSeek)
                } else {
                    try keyStore.setSession(apiKey: deepSeekKeyDraft, for: CredentialProvider.deepSeek)
                }
                deepSeekKeyDraft = ""
            }
            autoTranscribeNotice = nil
            saveSettings()
            refreshSetupHealth()
            // A newly added key can make waiting jobs runnable.
            processTranscriptionQueueIfNeeded()
            statusMessage = "Settings saved"
            return true
        } catch {
            let message = error.localizedDescription
            credentialStatusMessage = message
            credentialStatusSeverity = .error
            statusMessage = message
            return false
        }
    }

    func forgetAPIKeys() {
        do {
            try keyStore.forget(.elevenLabs)
            try keyStore.forget(.openAI)
            try keyStore.forget(CredentialProvider.deepSeek)
            refreshSetupHealth()
            statusMessage = "Saved API keys forgotten"
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    /// Transcription-provider entry point (kept for existing callers).
    func testCredential(provider: AIProvider) async {
        await testCredential(credential: provider.credentialProvider)
    }

    /// Tests the drafted key for `credential`, or the stored one when the draft is empty.
    func testCredential(credential: CredentialProvider) async {
        guard !isTestingCredential else { return }
        isTestingCredential = true
        defer { isTestingCredential = false }

        let draft: String
        switch credential {
        case .elevenLabs:
            draft = elevenLabsKeyDraft
        case .openAI:
            draft = openAIKeyDraft
        case .deepSeek:
            draft = deepSeekKeyDraft
        }
        let key = APIKeyNormalizer.normalized(draft) ?? keyStore.apiKey(for: credential) ?? ""
        credentialStatusMessage = "Testing \(credential.displayName) key..."
        credentialStatusSeverity = .info
        let result = await credentialValidator.validate(credential: credential, apiKey: key)
        credentialStatusMessage = result.message
        credentialStatusSeverity = result.isValid ? .success : .error
        statusMessage = result.message
        refreshSetupHealth()
    }

    /// Re-reads which credentials have a key (session, environment or
    /// Keychain) into `savedCredentials`, which `canSummarize`,
    /// `resolvedSummaryProvider` and Settings read while rendering.
    func refreshCredentialCache() {
        // Isolated lifecycle tests must never prompt for the user's Keychain.
        guard recordingsFolderOverride == nil else { return }
        savedCredentials = Set(CredentialProvider.allCases.filter { keyStore.apiKey(for: $0) != nil })
        refreshQueueCredentials()
    }

    func refreshSetupHealth() {
        // Isolated lifecycle tests must never prompt for the user's Keychain.
        guard recordingsFolderOverride == nil else { return }
        let microphoneStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        let microphoneItem: SetupHealthItem
        switch microphoneStatus {
        case .authorized:
            microphoneItem = SetupHealthItem(
                id: "microphone",
                title: "Microphone Permission",
                detail: "Allowed",
                severity: .success,
                systemImage: "mic.fill"
            )
        case .notDetermined:
            microphoneItem = SetupHealthItem(
                id: "microphone",
                title: "Microphone Permission",
                detail: "Not requested yet",
                severity: .warning,
                systemImage: "mic"
            )
        case .denied, .restricted:
            microphoneItem = SetupHealthItem(
                id: "microphone",
                title: "Microphone Permission",
                detail: "Open macOS Privacy settings to allow microphone access.",
                severity: .error,
                systemImage: "mic.slash.fill"
            )
        @unknown default:
            microphoneItem = SetupHealthItem(
                id: "microphone",
                title: "Microphone Permission",
                detail: "Unknown status",
                severity: .warning,
                systemImage: "questionmark.circle"
            )
        }

        let screenAllowed = CGPreflightScreenCaptureAccess()
        let screenItem = SetupHealthItem(
            id: "screen",
            title: "System Audio Permission",
            detail: screenAllowed ? "Screen capture permission looks allowed" : "Allow Screen Recording for system audio capture.",
            severity: screenAllowed ? .success : .warning,
            systemImage: screenAllowed ? "speaker.wave.2.fill" : "speaker.slash.fill"
        )

        let elevenLabsItem = SetupHealthItem(
            id: "elevenlabs",
            title: "ElevenLabs Key",
            detail: keyStore.apiKey(for: .elevenLabs) == nil ? "Missing" : "Saved",
            severity: keyStore.apiKey(for: .elevenLabs) == nil ? .warning : .success,
            systemImage: "text.quote"
        )

        refreshCredentialCache()
        // Summaries use the selected text model, else the other one with a key.
        let summaryProvider = resolvedSummaryProvider
        let summaryItem = SetupHealthItem(
            id: "summary",
            title: "Summary key",
            detail: summaryProvider.map { "\($0.displayName) saved" } ?? "Missing: add an OpenAI or DeepSeek key for summaries",
            severity: summaryProvider == nil ? .info : .success,
            systemImage: "sparkles"
        )

        let folderItem: SetupHealthItem
        do {
            try FileManager.default.createDirectory(at: recordingsFolderURL, withIntermediateDirectories: true)
            let writable = FileManager.default.isWritableFile(atPath: recordingsFolderURL.path)
            folderItem = SetupHealthItem(
                id: "folder",
                title: "Recordings Folder",
                detail: writable ? recordingsFolderURL.path : "Folder is not writable.",
                severity: writable ? .success : .error,
                systemImage: writable ? "folder.fill" : "folder.badge.questionmark"
            )
        } catch {
            folderItem = SetupHealthItem(
                id: "folder",
                title: "Recordings Folder",
                detail: error.localizedDescription,
                severity: .error,
                systemImage: "folder.badge.questionmark"
            )
        }

        setupHealthItems = [microphoneItem, screenItem, elevenLabsItem, summaryItem, folderItem]
    }

    /// Queues a transcription with the current provider. Refuses (and says why
    /// in `statusMessage`) when a job is already pending or the provider has no
    /// API key, so the queue never holds jobs it cannot run.
    /// - Parameter autoTitleRequested: defaults to `settings.autoTitle`.
    /// - Returns: whether a job was queued.
    @discardableResult
    private func enqueueTranscription(
        recording: RecordingItem,
        replacingExistingTranscript: Bool,
        trimRange: AudioTrimRange? = nil,
        origin: TranscriptionJobOrigin = .manual,
        autoTitleRequested: Bool? = nil
    ) -> Bool {
        guard RecordingInteractionPolicy.canSelectHistory(during: workflowState) else { return false }
        guard recording.hasAudio else { statusMessage = audioRemovedMessage(for: recording); return false }
        guard !hasPendingTranscriptionReadingDiskIfNeeded(for: recording.id) else {
            statusMessage = "Transcription already queued"
            return false
        }
        let provider = settings.provider
        guard credentialAvailable(for: provider) else {
            statusMessage = "Add a \(provider.displayName) API key in Settings to transcribe."
            return false
        }

        let store = transcriptionJobStore()
        let previousAttemptCount = jobReadingDiskIfNeeded(for: recording.id)?.attemptCount ?? 0
        let job = TranscriptionJob.queue(
            recordingID: recording.id,
            recordingName: recording.displayName,
            audioFileName: recording.audioURL.lastPathComponent,
            provider: provider,
            replacingExistingTranscript: replacingExistingTranscript,
            previousAttemptCount: previousAttemptCount,
            trimStartSeconds: trimRange?.startSeconds,
            trimEndSeconds: trimRange?.endSeconds,
            origin: origin,
            autoTitleRequested: autoTitleRequested ?? settings.autoTitle,
            // Captured now: only when the switch is on and a summary key exists.
            autoSummarizeRequested: settings.autoSummarize && summaryKeyAvailableNow,
            languageCode: settings.transcriptionLanguage.languageCode
        )

        do {
            try store.save(job)
            noteOwnJobWrite(job)
            upsertTranscriptionJob(job)
            statusMessage = replacingExistingTranscript ? "Re-transcription queued" : "Transcription queued"
            // The job was just written: storage works again.
            transcriptionQueueStorageBackoffUntil = nil
            // Transcribe/Retry pressed by the user says "billing is fixed, try
            // again": lift the provider's pause so this job runs now. Another
            // billing failure pauses the queue again. Automatic jobs stay held.
            if origin == .manual, billingPausedProviders.contains(provider) {
                liftBillingPause(provider)
            }
            processTranscriptionQueueIfNeeded()
            return true
        } catch {
            statusMessage = error.localizedDescription
            return false
        }
    }

    /// The oldest queued job whose provider currently has an API key and
    /// whose automatic retry (if any) is due. A job waiting for the network
    /// is held back while the network path is down.
    private func nextRunnableQueuedJob() -> TranscriptionJob? {
        let now = Date()
        refreshQueueCredentials()
        return transcriptionJobs
            .filter { $0.status == .queued && queueHold(for: $0, now: now) == .none }
            .min { $0.queuedAt < $1.queuedAt }
    }

    /// Starts the queue worker when a runnable job exists. Jobs whose provider
    /// has no key stay queued until a key is added (`saveAPIKeys`/`saveSettings`
    /// call this again). Otherwise sleeps until the next automatic retry is
    /// due (never polls).
    private func processTranscriptionQueueIfNeeded() {
        guard transcriptionQueueTask == nil else { return }
        if !billingPausedSince.isEmpty { expireBillingPauses() }
        if transcriptionQueueStorageBackoffUntil != nil, !transcriptionStorageBackoffActive() {
            transcriptionQueueStorageBackoffUntil = nil
        }
        guard nextRunnableQueuedJob() != nil else {
            scheduleTranscriptionQueueWake()
            return
        }
        transcriptionQueueWakeTask?.cancel()
        transcriptionQueueWakeTask = nil
        transcriptionQueueTask = Task { [weak self] in
            await self?.runTranscriptionQueue()
        }
    }

    /// One sleeper until the earliest future `nextAttemptAt`, replaced on
    /// every call; none when no job waits (or the network is down: the path
    /// monitor wakes the queue when it returns).
    private func scheduleTranscriptionQueueWake() {
        transcriptionQueueWakeTask?.cancel()
        transcriptionQueueWakeTask = nil
        guard let next = nextTranscriptionQueueWakeDate(now: Date()) else { return }
        let delay: TimeInterval = max(0.5, next.timeIntervalSinceNow + 0.25)
        transcriptionQueueWakeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            self.transcriptionQueueWakeTask = nil
            self.processTranscriptionQueueIfNeeded()
        }
    }

    /// When a held job can next become runnable without the user: the
    /// earliest automatic retry (network up), the end of a billing pause
    /// that holds a queued job, or the end of a storage backoff. `nil` when
    /// only the user (or the network coming back) can release the queue.
    func nextTranscriptionQueueWakeDate(now: Date) -> Date? {
        var candidates: [Date] = []
        if networkAvailable, let retry = TranscriptionRetryPolicy.nextWakeDate(for: transcriptionJobs, now: now) {
            candidates.append(retry)
        }
        let queuedProviders = Set(transcriptionJobs.filter { $0.status == .queued }.map(\.provider))
        for (provider, since) in billingPausedSince where queuedProviders.contains(provider) {
            candidates.append(since.addingTimeInterval(BillingPauseStore.maximumAge))
        }
        if let until = transcriptionQueueStorageBackoffUntil, !queuedProviders.isEmpty {
            candidates.append(until)
        }
        return candidates.min()
    }

    private func startNetworkMonitor() {
        guard networkPathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let satisfied = path.status == .satisfied
            Task { @MainActor in self?.networkPathChanged(satisfied: satisfied) }
        }
        monitor.start(queue: DispatchQueue(label: "app.msr.network-path"))
        networkPathMonitor = monitor
    }

    /// Connectivity changed: when it came back, jobs waiting for an automatic
    /// retry run now instead of at their backoff time.
    func networkPathChanged(satisfied: Bool) {
        let wasAvailable = networkAvailable
        networkAvailable = satisfied
        if satisfied != wasAvailable { lastNetworkPathChangeAt = Date() }
        if satisfied, !wasAvailable {
            wakeTranscriptionsWaitingForRetry()
        } else if !satisfied {
            scheduleTranscriptionQueueWake()
        }
    }

    /// Brings every job waiting for an automatic retry forward (network back,
    /// Mac woke up), but never closer than a few seconds from now nor than
    /// `pathChangeRetryAttemptSpacing` after the job's previous attempt, so a
    /// flapping network cannot burn the retries in a burst. Only queued jobs
    /// are touched: a failed job is never re-queued here (jobs that failed
    /// before 1.4B stay failed).
    func wakeTranscriptionsWaitingForRetry() {
        let now = Date()
        for var job in transcriptionJobs where TranscriptionRetryPolicy.isWaitingForRetry(job) {
            guard let next = job.nextAttemptAt, next > now else { continue }
            let moved = TranscriptionRetryPolicy.retryDateAfterPathChange(
                current: next,
                lastAttemptAt: job.startedAt,
                now: now,
                minimumDelay: pathChangeRetryMinimumDelay,
                attemptSpacing: pathChangeRetryAttemptSpacing
            )
            guard moved < next else { continue }
            job.nextAttemptAt = moved
            saveTranscriptionJob(job)
        }
        processTranscriptionQueueIfNeeded()
    }

    private func runTranscriptionQueue() async {
        defer {
            transcriptionQueueTask = nil
            transcriptionStartedAt = nil
            // The worker is gone: nothing may keep saying "Transcribing".
            activeTranscriptionJobID = nil
            settleStoppedTranscriptionJobs()
            // Re-arms only for jobs that can run now (a held job would spin
            // forever); otherwise sleeps until one can (`nextTranscriptionQueueWakeDate`).
            processTranscriptionQueueIfNeeded()
        }

        // Every pass must change the picked job on disk. A failed save sets
        // the storage backoff (`saveTranscriptionJob`) and ends the loop:
        // otherwise the same job would be picked, and possibly sent, forever.
        while !Task.isCancelled {
            await refreshTranscriptionJobs()
            guard var job = nextRunnableQueuedJob() else { break }

            if await recoverPublishedJobIfPossible(&job) {
                guard saveTranscriptionJob(job) else { break }
                continue
            }
            // Its audio was removed ("Delete Audio, Keep Notes"): nothing to send.
            if let recording = recordings.first(where: { $0.id == job.recordingID }), !recording.hasAudio {
                job.markFailed(audioRemovedMessage(for: recording))
                guard saveTranscriptionJob(job) else { break }
                continue
            }
            // Re-queued at launch because its transcript had been received,
            // but it could not be published from disk: sending it again
            // would bill it twice, so the user decides.
            if job.uploadStartedAt != nil || job.uploadCompletedAt != nil {
                job.markFailed(
                    TranscriptionJob.interruptedAfterUploadMessage,
                    failureKind: TranscriptionFailureKind.interruptedAfterUpload.rawValue
                )
                guard saveTranscriptionJob(job) else { break }
                continue
            }

            job.markRunning()
            activeTranscriptionJobID = job.id
            startedTranscriptionJobIDs.insert(job.id)
            // Not recorded as running: do not start it (a relaunch could not
            // tell that it had been sent).
            guard saveTranscriptionJob(job) else { break }
            transcriptionStartedAt = job.startedAt
            statusMessage = "Transcribing \(job.recordingName)"
            await performTranscriptionJob(job)
            activeTranscriptionJobID = nil
            settleStoppedTranscriptionJobs()
        }
    }

    /// Ends every job this process started that still says `.running` while
    /// the worker is not on it (see `settlingStoppedJobs`).
    private func settleStoppedTranscriptionJobs() {
        guard transcriptionJobs.contains(where: { job in isStoppedButRunning(job) }) else { return }
        setTranscriptionJobs(transcriptionJobs)
    }

    private func isStoppedButRunning(_ job: TranscriptionJob) -> Bool {
        job.status == .running && job.id != activeTranscriptionJobID && startedTranscriptionJobIDs.contains(job.id)
    }

    /// `jobs` with every stopped-but-running job ended
    /// (`TranscriptionJob.markStoppedUnexpectedly`), in memory and, when the
    /// folder takes it, on disk. Applied to every list that becomes
    /// `transcriptionJobs`, so a job file that could not be rewritten cannot
    /// bring "Transcribing" back on the next reload. Jobs of another run
    /// (not in `startedTranscriptionJobIDs`) are left to the launch check.
    private func settlingStoppedJobs(in jobs: [TranscriptionJob]) -> [TranscriptionJob] {
        guard jobs.contains(where: { job in isStoppedButRunning(job) }) else { return jobs }
        let store = transcriptionJobStore()
        let settled: [TranscriptionJob] = jobs.map { job in
            guard isStoppedButRunning(job) else { return job }
            var stopped = job
            stopped.markStoppedUnexpectedly()
            if (try? store.save(stopped)) != nil { noteOwnJobWrite(stopped) }
            return stopped
        }
        return settled.sorted(by: TranscriptionJobStore.isNewer)
    }

    private func performTranscriptionJob(_ job: TranscriptionJob) async {
        guard let recording = await recording(for: job) else {
            var failed = job
            failed.markFailed("Recording file is missing.")
            saveTranscriptionJob(failed)
            return
        }

        var running = job
        // Set once the provider returned a transcript: anything failing after
        // that was already processed (and billed), so it is never retried.
        var transcriptReceived = false
        do {
            let recordingLibrary = library()
            let stableRecording = try await libraryLoader.run { try recordingLibrary.migrateIfNeeded(recording) }
            let trimRange: AudioTrimRange? = {
                guard let end = job.trimEndSeconds else { return nil }
                return AudioTrimRange(startSeconds: job.trimStartSeconds ?? 0, endSeconds: end)
            }()
            let prepared = try await TranscriptionAudioPreparer.prepare(
                sourceURL: stableRecording.audioURL,
                durationSeconds: stableRecording.durationSeconds,
                trimRange: trimRange,
                compressionEnabled: settings.compressUploads,
                limits: TranscriptionUploadLimits.limits(for: job.provider),
                provider: job.provider
            )
            defer { prepared.cleanUp() }
            running.usedUncompressedAudioFallback = prepared.usedUncompressedFallback
            running.audioPreparationWarning = prepared.warning
            running.preparedBytes = prepared.preparedBytes
            // Checkpoint before anything is sent: a relaunch must not re-send
            // a job the provider may already have processed (and billed).
            running.uploadStartedAt = Date()
            guard saveTranscriptionJob(running) else {
                // Nothing was sent, and nothing may be: the checkpoint is
                // what keeps a relaunch from sending this job twice.
                running.uploadStartedAt = nil
                throw TranscriptionQueueStorageError.checkpointNotSaved
            }

            let jobID = job.id
            let decoded = try await aiService.transcribe(
                audioURL: prepared.url,
                provider: job.provider,
                // Captured at queue time (nil: auto-detect, also for jobs saved before 1.2).
                languageCode: job.languageCode,
                uploadProgress: { [weak self] event in
                    guard event == .completed else { return }
                    Task { @MainActor in self?.noteUploadCompleted(jobID: jobID) }
                }
            )
            if running.uploadCompletedAt == nil, let saved = self.job(for: job.recordingID), saved.id == job.id {
                running.uploadCompletedAt = saved.uploadCompletedAt
            }
            transcriptReceived = true
            try Task.checkCancellation()

            syncTextModelProvider()
            let service = aiService
            var titleGenerator: TranscriptPublisher.TitleGenerator?
            if service.canGenerateTitlesRemotely {
                titleGenerator = { transcript -> String? in try await service.generateTitle(transcript: transcript) }
            }
            // The title runs inside `publish` after the job is checkpointed as
            // completed; until it returns the recording still counts as busy.
            // The summary is NOT generated here (no summarizer): it starts on
            // its own below, so the transcript shows and the queue moves on.
            publishingRecordingID = recording.id
            defer { publishingRecordingID = nil }
            let result = try await TranscriptPublisher.publish(
                job: running,
                recording: stableRecording,
                decoded: decoded,
                autoTitleRequested: job.autoTitleRequested,
                library: recordingLibrary,
                titleGenerator: titleGenerator,
                summarizer: nil,
                checkpoint: { [weak self] checkpointed in
                    running = checkpointed
                    self?.saveTranscriptionJob(checkpointed)
                }
            )
            publishingRecordingID = nil
            await applyPublishedTranscript(result, transcript: decoded.text, replacedExisting: job.replacingExistingTranscript)
            statusMessage = job.replacingExistingTranscript ? "Transcript refreshed" : "Transcript ready"
            if let title = result.generatedTitle {
                statusMessage += " · titled \u{201C}\(title)\u{201D}"
            }
            if job.autoSummarizeRequested {
                startAutoSummary(for: result.recording, transcript: decoded.text)
            }
        } catch let error where error is CancellationError || (error as? URLError)?.code == .cancelled {
            // A cancelled task surfaces from URLSession as `URLError(.cancelled)`.
            var cancelled = job
            cancelled.markCancelled()
            saveTranscriptionJob(cancelled)
            statusMessage = "Transcription cancelled"
        } catch {
            // A failure after the job was checkpointed as completed (e.g. a
            // summary-clear error) must not flip it back to failed.
            if running.status == .completed {
                await refreshLibrary()
                statusMessage = error.localizedDescription
                return
            }
            // A user cancel always wins over a late failure.
            if Task.isCancelled || self.job(for: job.recordingID).map({ $0.id == job.id && $0.status == .cancelled }) == true {
                var cancelled = running
                if cancelled.status != .cancelled { cancelled.markCancelled() }
                saveTranscriptionJob(cancelled)
                statusMessage = "Transcription cancelled"
                return
            }
            let message = TranscriptionErrorMessage.message(for: error)
            let kind: TranscriptionFailureKind = transcriptReceived ? .other : TranscriptionFailureClassifier.kind(for: error)
            let now = Date()
            var updated = running
            let counts = TranscriptionRetryPolicy.countsTowardRetryBudget(
                kind: kind,
                urlErrorCode: Self.urlErrorCode(of: error),
                failedAt: now,
                lastPathChangeAt: lastNetworkPathChangeAt
            )
            let decision = TranscriptionRetryPolicy.decision(
                for: kind,
                automaticRetryCount: running.automaticRetryCount,
                uncountedRetryCount: running.uncountedRetryCount,
                countsTowardBudget: counts,
                now: now
            )
            switch decision {
            case let .retry(at, retryNumber):
                // Nothing reached the provider: keep it queued and try again later.
                updated.markWaitingForAutomaticRetry(
                    message,
                    failureKind: kind.rawValue,
                    retryAt: at,
                    countsTowardBudget: retryNumber > running.automaticRetryCount,
                    at: now
                )
                statusMessage = waitingForRetryText(retryAt: at)
            case .fail where kind == .billing:
                // Every request to this provider fails the same way until billing
                // is fixed: fail this job, pause the provider's other queued jobs.
                updated.markFailed(message, failureKind: kind.rawValue, at: now)
                pauseForBilling(job.provider)
                billingNotice = L(TranscriptionErrorMessage.billingMessage)
                statusMessage = billingNotice ?? message
            case let .fail(automaticRetries):
                updated.markFailed(
                    TranscriptionErrorMessage.afterAutomaticRetries(message, count: automaticRetries),
                    failureKind: kind.rawValue,
                    at: now
                )
                statusMessage = updated.errorMessage ?? message
            }
            saveTranscriptionJob(updated)
            if RecordingInteractionPolicy.shouldApplyAsyncResult(targetID: recording.id, selectedID: selectedRecording?.id) {
                selectedTranscriptionJob = updated
            }
        }
    }

    /// The upload of running job `jobID` was fully sent: checkpointed once
    /// (the tracker reports completion once per attempt).
    private func noteUploadCompleted(jobID: UUID) {
        guard var job = transcriptionJobs.first(where: { $0.id == jobID }),
              job.status == .running, job.uploadStartedAt != nil, job.uploadCompletedAt == nil else { return }
        job.uploadCompletedAt = Date()
        saveTranscriptionJob(job)
    }

    /// A transcription upload (or the provider's processing of one) is in
    /// flight: quitting now may lose it and need it sent (and billed) again.
    var transcriptionUploadInFlight: Bool {
        guard transcriptionQueueTask != nil || publishingRecordingID != nil else { return false }
        if publishingRecordingID != nil { return true }
        return transcriptionJobs.contains { $0.status == .running && $0.uploadStartedAt != nil }
    }

    nonisolated private static func urlErrorCode(of error: Error) -> URLError.Code? {
        if let upload = error as? TranscriptionUploadError { return upload.code }
        return (error as? URLError)?.code
    }

    /// Whether `job` is held back by a billing pause of its provider.
    func isPausedForBilling(_ job: TranscriptionJob) -> Bool {
        job.status == .queued && billingPausedProviders.contains(job.provider)
    }

    /// "Resume queue" after fixing billing: paused jobs run again.
    func resumeTranscriptionQueue() {
        for provider in billingPausedProviders { liftBillingPause(provider) }
        billingPausedProviders = []
        billingPausedSince = [:]
        billingNotice = nil
        transcriptionQueueStorageBackoffUntil = nil
        processTranscriptionQueueIfNeeded()
    }

    private func pauseForBilling(_ provider: AIProvider, since date: Date = Date()) {
        billingPausedProviders.insert(provider)
        billingPausedSince[provider] = date
        guard !settingsPersistenceSuspended else { return }
        billingPauseStore.save(provider, since: date)
    }

    /// Ends the pause of `provider` (Resume queue, a new key, 24 h passed).
    private func liftBillingPause(_ provider: AIProvider) {
        billingPausedProviders.remove(provider)
        billingPausedSince[provider] = nil
        if !settingsPersistenceSuspended { billingPauseStore.clear(provider) }
        if billingPausedProviders.isEmpty { billingNotice = nil }
    }

    /// Pauses saved by a previous run that are less than 24 h old.
    func restoreBillingPauses(now: Date = Date()) {
        let stored = billingPauseStore.load()
        let active = BillingPauseStore.active(stored, now: now)
        for provider in stored.keys where active[provider] == nil {
            billingPauseStore.clear(provider)
        }
        for (provider, since) in active {
            billingPausedProviders.insert(provider)
            billingPausedSince[provider] = since
        }
        if !active.isEmpty, billingNotice == nil {
            billingNotice = L(TranscriptionErrorMessage.billingMessage)
        }
    }

    /// Lifts pauses older than `BillingPauseStore.maximumAge`.
    private func expireBillingPauses(now: Date = Date()) {
        let active = BillingPauseStore.active(billingPausedSince, now: now)
        for provider in billingPausedProviders where active[provider] == nil && billingPausedSince[provider] != nil {
            liftBillingPause(provider)
        }
    }

    private static var isAutomatedRun: Bool {
        let environment = ProcessInfo.processInfo.environment
        return ["MSR_UI_SCENARIO", "MSR_UI_SNAPSHOT_PATH", "MSR_RECORDINGS_FOLDER"].contains { !(environment[$0] ?? "").isEmpty }
    }

    func clearBillingNotice() {
        billingNotice = nil
    }

    /// Snapshot runs only (`MSR_UI_SNAPSHOT_BILLING_PAUSE=1`): shows the
    /// selected recording as queued behind a billing pause. In memory only:
    /// no job file is written, nothing is persisted and the queue is not run.
    func applyBillingPauseSnapshotOverride() {
        guard let selectedRecording else { return }
        let provider: AIProvider = settings.provider
        let job = TranscriptionJob.queue(
            recordingID: selectedRecording.id,
            recordingName: selectedRecording.displayName,
            audioFileName: selectedRecording.audioURL.lastPathComponent,
            provider: provider
        )
        var jobs: [TranscriptionJob] = transcriptionJobs.filter { $0.recordingID != selectedRecording.id }
        jobs.insert(job, at: 0)
        setTranscriptionJobs(jobs)
        billingPausedProviders.insert(provider)
        billingNotice = L(TranscriptionErrorMessage.billingMessage)
    }

    /// Snapshot runs only, in memory (`MSR_UI_SNAPSHOT_BUSY`, a list of
    /// `summary`, `folder`, `notes`, `saving`, `recovery`): the selected
    /// recording's summary in flight, the recordings folder not responding,
    /// "Save all" in progress on a notes folder that does not answer, a save
    /// that takes long, a recovery pass that can be skipped.
    func applyBusySnapshotOverride(_ kinds: String) {
        let kinds = Set(kinds.split(separator: ",").map(String.init))
        if kinds.contains("summary"), let id = selectedRecording?.id {
            _ = beginSummaryRun(id, provider: .openAI)
        }
        if kinds.contains("folder") { recordingsFolderNotResponding = true }
        if kinds.contains("saving") {
            workflowState = .finalizing(source: selectedSource)
            statusMessage = "Saving: joining the segments"
            savingTakesLong = true
        }
        if kinds.contains("recovery") {
            workflowState = .recovering
            statusMessage = "Checking interrupted recordings"
            canSkipRecovery = true
            recoveryMessage = L("Recovering an interrupted recording. To record now, skip this: what is left is recovered the next time MSR opens.")
            recoveryNoticeSeverity = .info
        }
        // `notes` is applied with the notes folder (`applyNotesSnapshotOverridesIfRequested`).
    }

    /// Snapshot runs only, in memory: the selected recording queued and held
    /// for `kind` (`key`, `offline`, `retry` or `storage`), to capture each held state.
    func applyQueueHoldSnapshotOverride(_ kind: String) {
        guard let selectedRecording else { return }
        var job = TranscriptionJob.queue(
            recordingID: selectedRecording.id,
            recordingName: selectedRecording.displayName,
            audioFileName: selectedRecording.audioURL.lastPathComponent,
            provider: settings.provider
        )
        switch kind {
        case "key":
            break
        case "offline":
            job.nextAttemptAt = Date().addingTimeInterval(600)
            networkAvailable = false
        case "retry":
            job.nextAttemptAt = Date().addingTimeInterval(600)
        case "storage":
            transcriptionQueueStorageBackoffUntil = Date().addingTimeInterval(600)
        default:
            return
        }
        var jobs: [TranscriptionJob] = transcriptionJobs.filter { $0.recordingID != selectedRecording.id }
        jobs.insert(job, at: 0)
        setTranscriptionJobs(jobs)
        if kind == "key" { queueCredentialAvailable[job.provider] = false }
    }

    /// "Waiting for network · retrying at 14:05".
    func waitingForRetryText(retryAt: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return L("Waiting for network · retrying at %@", formatter.string(from: retryAt))
    }

    // MARK: - Retry all failed transcriptions

    /// Recordings whose latest transcription failed and whose audio still
    /// exists, split by whether the provider may already have processed them.
    private func failedTranscriptionCandidates() -> (recordings: [RecordingItem], possiblyProcessed: [RecordingItem], missingAudio: Int, audioRemoved: Int) {
        let failedJobs = jobsByRecordingID.values.filter { $0.status == .failed }
        let failedIDs = Set(failedJobs.map(\.recordingID))
        let processedIDs = Set(failedJobs.filter { job in
            job.lastFailureKind.flatMap(TranscriptionFailureKind.init(rawValue:))?.mayHaveBeenProcessed == true
        }.map(\.recordingID))
        var ready: [RecordingItem] = []
        var processed: [RecordingItem] = []
        var missing = 0
        var removed = 0
        for recording in recordings where failedIDs.contains(recording.id) {
            if !recording.hasAudio {
                removed += 1
            } else if !FileManager.default.fileExists(atPath: recording.audioURL.path) {
                missing += 1
            } else if processedIDs.contains(recording.id) {
                processed.append(recording)
            } else {
                ready.append(recording)
            }
        }
        // Failed jobs of recordings no longer in the library count as missing audio.
        let listed = Set(recordings.map(\.id))
        missing += failedIDs.subtracting(listed).count
        return (ready.sorted { $0.startedAt < $1.startedAt }, processed.sorted { $0.startedAt < $1.startedAt }, missing, removed)
    }

    var hasFailedTranscriptions: Bool {
        jobsByRecordingID.values.contains { $0.status == .failed }
    }

    /// Asks for confirmation (count, audio duration, provider) before
    /// re-queuing every failed transcription. Those the provider may already
    /// have processed are listed apart and left out unless the user opts in.
    func requestRetryAllFailedTranscriptions() {
        let candidates = failedTranscriptionCandidates()
        guard !candidates.recordings.isEmpty || !candidates.possiblyProcessed.isEmpty else {
            if candidates.audioRemoved > 0, candidates.missingAudio == 0 {
                statusMessage = L("No failed transcription can be retried: their audio was removed.")
            } else {
                statusMessage = candidates.missingAudio + candidates.audioRemoved > 0
                    ? L("No failed transcription can be retried: the audio files are missing.")
                    : L("No failed transcriptions.")
            }
            return
        }
        retryAllFailedConfirmation = RetryAllFailedSummary(
            recordingIDs: candidates.recordings.map(\.id),
            totalSeconds: candidates.recordings.reduce(0) { $0 + $1.durationSeconds },
            skippedWithoutAudio: candidates.missingAudio,
            providerName: settings.provider.displayName,
            possiblyProcessedIDs: candidates.possiblyProcessed.map(\.id),
            possiblyProcessedSeconds: candidates.possiblyProcessed.reduce(0) { $0 + $1.durationSeconds },
            skippedAudioRemoved: candidates.audioRemoved
        )
    }

    /// "Retry 21 transcriptions?"
    func retryAllFailedTitle(_ summary: RetryAllFailedSummary) -> String {
        let count = summary.selectedIDs.count
        return count == 1
            ? L("Retry 1 transcription?")
            : L("Retry %d transcriptions?", count)
    }

    /// "About 38 hours of audio will be sent to ElevenLabs."
    func retryAllFailedMessage(_ summary: RetryAllFailedSummary) -> String {
        let seconds = summary.selectedSeconds
        let hours: Double = seconds / 3_600
        let amount: String
        if hours >= 1.5 {
            amount = L("%d hours", Int(hours.rounded()))
        } else if hours >= 0.95 {
            amount = L("1 hour")
        } else {
            amount = L("%d minutes", max(1, Int((seconds / 60).rounded())))
        }
        var text = L("About %@ of audio will be sent to %@.", amount, summary.providerName)
        if summary.skippedWithoutAudio > 0 {
            text += " " + L("%d without audio will be skipped.", summary.skippedWithoutAudio)
        }
        if summary.skippedAudioRemoved == 1 {
            let skipped: String = L("1 whose audio was removed will be skipped.")
            text += " " + skipped
        } else if summary.skippedAudioRemoved > 1 {
            let skipped: String = L("%d whose audio was removed will be skipped.", summary.skippedAudioRemoved)
            text += " " + skipped
        }
        return text
    }

    /// The opt-in checkbox of the confirmation (only shown when there are such recordings).
    func retryAllPossiblyProcessedLabel(_ summary: RetryAllFailedSummary) -> String {
        L("Also retry %d recordings that may already have been processed (may be billed again)", summary.possiblyProcessedIDs.count)
    }

    func setRetryAllIncludesPossiblyProcessed(_ include: Bool) {
        retryAllFailedConfirmation?.includePossiblyProcessed = include
    }

    /// Re-queues the confirmed recordings through the normal queue, one job
    /// each (the queue runs them one after another), each like its failed job
    /// (trim range, replacing the transcript).
    func confirmRetryAllFailedTranscriptions() {
        guard let summary = retryAllFailedConfirmation else { return }
        retryAllFailedConfirmation = nil
        var queued = 0
        for id in summary.selectedIDs {
            guard let recording = recordings.first(where: { $0.id == id }),
                  let failed = job(for: id), failed.status == .failed,
                  recording.hasAudio,
                  FileManager.default.fileExists(atPath: recording.audioURL.path) else { continue }
            if requeue(recording: recording, from: failed) {
                queued += 1
            }
        }
        if queued > 0 {
            statusMessage = L("%d transcriptions queued", queued)
        }
    }

    func cancelRetryAllFailedTranscriptions() {
        retryAllFailedConfirmation = nil
    }

    /// Refreshes the library and, when the published recording is still
    /// selected, the transcript pane, after `TranscriptPublisher` finished.
    private func applyPublishedTranscript(_ result: TranscriptPublishResult, transcript: String, replacedExisting: Bool) async {
        let finalRecording = result.recording
        // Before any await: the editors of the published recording take the
        // new text now (unless the user is typing in them), so nothing that
        // flushes during the refresh below (select, finalize, import, rename)
        // can write the old editor text over the published transcript.
        showPublishedTranscriptIfSelected(result, transcript: transcript, replacedExisting: replacedExisting)
        await refreshLibrary()
        refreshSearchDocument(for: finalRecording)
        if let title = result.generatedTitle {
            lastAutoTitleNotice = "Titled \u{201C}\(title)\u{201D}"
        }
        showPublishedTranscriptIfSelected(result, transcript: transcript, replacedExisting: replacedExisting)
    }

    /// Puts a published transcript into the editors when its recording is
    /// selected. A dirty editor keeps the user's text (its flush finds the
    /// new file and saves the edits as a conflict copy).
    private func showPublishedTranscriptIfSelected(_ result: TranscriptPublishResult, transcript: String, replacedExisting: Bool) {
        let finalRecording = result.recording
        guard RecordingInteractionPolicy.shouldApplyAsyncResult(targetID: finalRecording.id, selectedID: selectedRecording?.id) else { return }
        // The listed item only once the refresh has it at the published paths.
        let current = recordings.first(where: { $0.id == finalRecording.id && $0.transcriptURL == finalRecording.transcriptURL })
            ?? finalRecording
        selectedRecording = current
        let sameEditor = editorRecordingID == current.id
        let keepTranscript = sameEditor && (transcriptDirty || transcriptConflictURL != nil)
        let clearSummary = replacedExisting && !(sameEditor && (summaryDirty || summaryConflictURL != nil))
        if !keepTranscript { transcriptAutosaveTask?.cancel(); transcriptAutosaveTask = nil }
        setEditorText(
            transcript: keepTranscript ? nil : transcript,
            summary: clearSummary ? "" : nil,
            for: current
        )
        if !keepTranscript { transcriptSegments = result.segments }
        if replacedExisting { summaryProviderByRecording[finalRecording.id] = nil }
        selectedTranscriptionJob = job(for: finalRecording.id) ?? result.job
        // Our own write: the refresh must not reload over the editors.
        noteOwnSidecarWrite(for: current, transcript: true, summary: replacedExisting, segments: true)
        updateExportPreview()
    }

    /// Generates the summary of a just-published transcript on its own task
    /// (`TranscriptPublisher.summarize`, which never overwrites an existing
    /// summary), tracked in `summarizingRecordingIDs` until it finishes.
    private func startAutoSummary(for recording: RecordingItem, transcript: String) {
        let recordingID = recording.id
        guard !summarizingRecordingIDs.contains(recordingID) else { return }
        // Action time: the key store, not the cached flags, decides.
        syncTextModelProvider()
        let service = aiService
        guard let provider = service.resolvedTextModelProvider else {
            // The key was removed after the job was queued.
            applyAutoSummary(
                TranscriptSummaryOutcome(recording: recording, error: ProviderError.missingAPIKey(ProviderError.textModelKeyNames)),
                recordingID: recordingID,
                provider: nil
            )
            return
        }
        // Typed-but-unsaved summary text reaches disk first, so it is kept.
        if selectedRecording?.id == recordingID { flushSummaryEdits() }
        let token = beginSummaryRun(recordingID, provider: provider)
        let recordingLibrary = library()
        summaryTasks[recordingID] = Task { [weak self] in
            let outcome = await TranscriptPublisher.summarize(
                recording: recording,
                transcript: transcript,
                library: recordingLibrary,
                summarizer: { text in try await service.summarize(transcript: text) }
            )
            guard let self else { return }
            // A cancelled run (`cancelSummary`) wrote nothing and is not reported.
            guard self.summaryRunTokens[recordingID] == token else { return }
            self.endSummaryRun(recordingID, token: token)
            self.applyAutoSummary(outcome, recordingID: recordingID, provider: provider)
        }
    }

    /// Cancels in-flight summaries (app quit): none of them writes or
    /// reports anything afterwards.
    private func cancelAutoSummaries() {
        for task in summaryTasks.values { task.cancel() }
        summaryTasks = [:]
        summaryRunTokens = [:]
        summarizingRecordingIDs = []
        summarizingProviders = [:]
    }

    /// Shows the auto-summary (or why there is none) after
    /// `TranscriptPublisher.summarize` finished. A failure never fails the job.
    private func applyAutoSummary(_ outcome: TranscriptSummaryOutcome, recordingID: UUID, provider: TextModelProvider?) {
        if let markdown = outcome.markdown {
            if let provider { summaryProviderByRecording[recordingID] = provider }
            noteSidecarsChanged(for: outcome.recording, written: [outcome.recording.summaryURL])
            if RecordingInteractionPolicy.shouldApplyAsyncResult(targetID: recordingID, selectedID: selectedRecording?.id) {
                let userTyped = editorRecordingID == recordingID && (summaryDirty || summaryConflictURL != nil)
                if !userTyped {
                    setEditorText(transcript: nil, summary: markdown, for: selectedRecording ?? outcome.recording)
                    // Our own write: the next library refresh must not reload over it.
                    noteOwnSidecarWrite(for: outcome.recording, summary: true)
                    updateExportPreview()
                } else {
                    // The editor holds text the user typed: it wins over the
                    // generated summary (a deliberate overwrite of our own write).
                    editorSummaryBaseModified = Self.modificationDate(outcome.recording.summaryURL)
                    flushSummaryEdits()
                    summaryProviderByRecording[recordingID] = nil
                    lastAutoSummaryNotice = L(TranscriptPublisher.existingSummaryKept)
                    lastAutoSummaryFailed = false
                    autoSummaryOutcomes[recordingID] = AutoSummaryOutcome(provider: provider, characters: 0, error: nil)
                    return
                }
            }
            lastAutoSummaryNotice = provider.map { L("Summary ready via %@", $0.displayName) } ?? L("Summary ready")
            lastAutoSummaryFailed = false
            statusMessage = lastAutoSummaryNotice ?? statusMessage
            autoSummaryOutcomes[recordingID] = AutoSummaryOutcome(provider: provider, characters: markdown.count, error: nil)
        } else if let error = outcome.error {
            let message = SummaryErrorMessage.message(for: error)
            let cancelled = error is CancellationError || (error as? URLError)?.code == .cancelled
            if !cancelled {
                lastAutoSummaryNotice = L("Auto-summary failed: %@", message)
                lastAutoSummaryFailed = true
                statusMessage = message
            }
            autoSummaryOutcomes[recordingID] = AutoSummaryOutcome(provider: provider, characters: 0, error: message)
        } else if outcome.skippedReason == TranscriptPublisher.existingSummaryKept {
            lastAutoSummaryNotice = L(TranscriptPublisher.existingSummaryKept)
            lastAutoSummaryFailed = false
            autoSummaryOutcomes[recordingID] = AutoSummaryOutcome(provider: provider, characters: 0, error: nil)
        } else {
            // Skipped: an empty transcript, or the recording was deleted meanwhile.
            autoSummaryOutcomes[recordingID] = AutoSummaryOutcome(provider: provider, characters: 0, error: nil)
        }
    }

    /// Reads every job file synchronously (a fallback; loads and saves keep
    /// `transcriptionJobs` current without it).
    private func loadTranscriptionJobs() {
        do {
            setTranscriptionJobs(try transcriptionJobStore().loadAll())
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    /// Re-reads the job files off the main actor (the queue does this before
    /// picking the next job). Dropped when a job changed in memory meanwhile.
    private func refreshTranscriptionJobs() async {
        let generation = transcriptionJobsGeneration
        let folder = recordingsFolderURL
        let result = await libraryLoader.run { Result { try TranscriptionJobStore(folderURL: folder).loadAll() } }
        guard generation == transcriptionJobsGeneration else { return }
        switch result {
        case let .success(jobs): setTranscriptionJobs(jobs)
        case let .failure(error): statusMessage = error.localizedDescription
        }
    }

    /// `jobs` newest first (`TranscriptionJobStore.loadAll` order), plus the selection's job.
    private func setTranscriptionJobs(_ loaded: [TranscriptionJob]) {
        let jobs = settlingStoppedJobs(in: loaded)
        transcriptionJobs = jobs
        if let selectedRecording {
            selectedTranscriptionJob = jobs.first { $0.recordingID == selectedRecording.id }
        } else {
            selectedTranscriptionJob = nil
        }
    }

    /// Launch: jobs left `.running` by a previous run are marked interrupted
    /// (in memory and on disk). `transcriptionJobs` was just loaded.
    func markInterruptedTranscriptionJobs() {
        var jobs = transcriptionJobs
        var changed = false
        // Unfinished jobs of recordings whose audio was removed (an audio
        // removal finished at this launch, an older version's queue) can never
        // run or be retried: dropped instead of failing as "interrupted after
        // upload" with a Retry that cannot work. A job whose transcript was
        // already received (`transcriptContentSHA256`) stays: the queue
        // publishes it from disk without the audio or the provider.
        let audioRemovedIDs = Set(recordings.filter { !$0.hasAudio }.map(\.id))
        let stale: [UUID] = jobs
            .filter { job in
                audioRemovedIDs.contains(job.recordingID)
                    && job.status != .completed
                    && job.transcriptContentSHA256 == nil
            }
            .map(\.recordingID)
        if !stale.isEmpty {
            let staleIDs = Set(stale)
            jobs.removeAll { staleIDs.contains($0.recordingID) }
            changed = true
            dropTranscriptionJobs(of: Array(staleIDs))
        }
        for index in jobs.indices where jobs[index].status == .running {
            jobs[index].markInterruptedIfRunning()
            try? transcriptionJobStore().save(jobs[index])
            noteOwnJobWrite(jobs[index])
            changed = true
        }
        if changed { setTranscriptionJobs(jobs) }
    }

    /// Saves `job` and puts it into `transcriptionJobs` in memory, instead of
    /// re-reading every job file after each checkpoint.
    /// `false` when the job file could not be written: the queue then stops
    /// for `transcriptionStorageBackoff` (it must not go on with a state it
    /// cannot record), and memory shows what is on disk.
    @discardableResult
    private func saveTranscriptionJob(_ job: TranscriptionJob) -> Bool {
        do {
            try transcriptionJobStore().save(job)
            noteOwnJobWrite(job)
            upsertTranscriptionJob(job)
            return true
        } catch {
            transcriptionQueueStorageBackoffUntil = Date().addingTimeInterval(transcriptionStorageBackoff)
            loadTranscriptionJobs()
            statusMessage = L("Could not save the transcription queue: %@", error.localizedDescription)
            return false
        }
    }

    /// Puts a just-saved job into memory as stored (read back from its own
    /// file: dates round-trip through the store's encoding), keeping
    /// `loadAll`'s newest-first order; no folder listing.
    private func upsertTranscriptionJob(_ saved: TranscriptionJob) {
        let job = (try? transcriptionJobStore().load(jobID: saved.id)) ?? saved
        var jobs = transcriptionJobs.filter { $0.id != job.id }
        let index = jobs.firstIndex { !TranscriptionJobStore.isNewer($0, job) } ?? jobs.endIndex
        jobs.insert(job, at: index)
        setTranscriptionJobs(jobs)
    }

    /// Completes a job whose transcript was already written before the app
    /// stopped (SHA-256 checkpoint), including the skipped side effects.
    private func recoverPublishedJobIfPossible(_ job: inout TranscriptionJob) async -> Bool {
        guard job.transcriptContentSHA256 != nil,
              let recording = await recording(for: job),
              let result = TranscriptPublisher.recoverIfPublished(job: job, recording: recording, library: library())
        else { return false }
        job = result.job
        let transcript = readTextIfExists(at: result.recording.transcriptURL)
        await applyPublishedTranscript(result, transcript: transcript, replacedExisting: job.replacingExistingTranscript)
        if job.autoSummarizeRequested,
           readTextIfExists(at: result.recording.summaryURL).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // Recovery never calls the provider; say how to get the summary.
            lastAutoSummaryNotice = L("Transcript recovered; summary was not generated. Press Summarize to create one.")
            lastAutoSummaryFailed = true
        }
        return true
    }

    /// The recording's latest job, from memory only (`transcriptionJobs`).
    /// Evaluated by views while rendering, so it never reads the disk.
    func job(for recordingID: UUID) -> TranscriptionJob? {
        jobsByRecordingID[recordingID]
    }

    /// Like `job(for:)`, but falls back to the job files on disk. Only for
    /// actions (queueing, cancelling, deleting), never while rendering.
    private func jobReadingDiskIfNeeded(for recordingID: UUID) -> TranscriptionJob? {
        job(for: recordingID) ?? transcriptionJobStore().loadIfExists(recordingID: recordingID)
    }

    /// In-memory; safe to evaluate while rendering.
    private func hasPendingTranscription(for recordingID: UUID) -> Bool {
        if publishingRecordingID == recordingID { return true }
        guard let job = job(for: recordingID) else { return false }
        return job.status == .queued || job.status == .running
    }

    /// `hasPendingTranscription(for:)` with the disk fallback, for actions.
    /// `hasPendingTranscriptionReadingDiskIfNeeded` from the loaded jobs only (render paths).
    func hasPendingTranscriptionInMemory(for recordingID: UUID) -> Bool {
        if publishingRecordingID == recordingID { return true }
        guard let job = job(for: recordingID) else { return false }
        return job.status == .queued || job.status == .running
    }

    func hasPendingTranscriptionReadingDiskIfNeeded(for recordingID: UUID) -> Bool {
        if publishingRecordingID == recordingID { return true }
        guard let job = jobReadingDiskIfNeeded(for: recordingID) else { return false }
        return job.status == .queued || job.status == .running
    }

    private static func latestJobByRecording(_ jobs: [TranscriptionJob]) -> [UUID: TranscriptionJob] {
        // `jobs` is newest first (`TranscriptionJobStore.loadAll`); keep the first.
        Dictionary(jobs.map { ($0.recordingID, $0) }, uniquingKeysWith: { first, _ in first })
    }

    // MARK: - Row facts, Read mode and own-write bookkeeping

    /// Parsed once per transcript/segments change instead of on every render.
    var readModeTranscript: ReadableTranscript {
        if let readModeCache { return readModeCache }
        let parsed = TranscriptParser.readableTranscript(saved: transcriptSegments, transcript: transcriptText)
        readModeCache = parsed
        return parsed
    }

    /// After the app wrote (or cleared) some of a recording's sidecars
    /// (`written`: exactly the files it wrote): refreshes its search document
    /// and sidebar facts, and records those files as the app's own so the
    /// folder watcher does not reload for them.
    private func noteSidecarsChanged(for recording: RecordingItem, written: [URL]) {
        libraryMutationCounter += 1
        refreshSearchDocument(for: recording)
        if isSearchingRecordings { scheduleRecordingSearch() }
        recordingRowFacts[recording.id] = LibraryLoader.rowFacts(for: recording, listing: nil)
        noteOwnLibraryWrites(written)
    }

    /// Patches `libraryFolderSnapshot` for files the app itself just wrote or
    /// removed (each with its `DurableFile` backup), with the stamps those
    /// writes recorded under `LibraryIO` (`OwnFileWrites`). The files are never
    /// re-read here: that would also absorb an outside change made since. A
    /// file without a recorded stamp keeps its old entry (the watcher then
    /// reloads, which is always safe).
    private func noteOwnLibraryWrites(_ urls: [URL]) {
        let folder = library().folderURL.standardizedFileURL.path
        let files = urls
            .filter { $0.deletingLastPathComponent().standardizedFileURL.path == folder }
            .flatMap { [$0, DurableFile.backupURL(for: $0)] }
        guard !files.isEmpty else { return }
        let recorded = OwnFileWrites.take(files)
        guard var snapshot = libraryFolderSnapshot else { return }
        for (url, status) in zip(files, recorded) {
            if let status { snapshot.patch(url.lastPathComponent, with: status) }
        }
        libraryFolderSnapshot = snapshot
    }

    private func noteOwnJobWrite(_ job: TranscriptionJob) {
        noteOwnLibraryWrites([transcriptionJobStore().url(for: job.id)])
    }

    /// The job's recording from memory, else from a library read off the main actor.
    private func recording(for job: TranscriptionJob) async -> RecordingItem? {
        if let recording = recordings.first(where: { $0.id == job.recordingID }) {
            return recording
        }
        let recordingLibrary = library()
        let recordingID = job.recordingID
        return await libraryLoader.run { (try? recordingLibrary.loadRecordings())?.first { $0.id == recordingID } }
    }

    private func performRecordingAction(_ operation: () async -> Void) async {
        await recordingActions.perform(operation)
    }

    private func makeTemporaryAudioURL(source: AudioSource) throws -> URL {
        let folder = recordingsFolderURL
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent(".in-progress-\(source.rawValue)-\(UUID().uuidString).m4a")
    }

    private func ensureMinimumRecordingSpace() throws {
        let folder = recordingsFolderURL
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let values = try folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        if let available = values.volumeAvailableCapacityForImportantUsage,
           available < 256 * 1_024 * 1_024 {
            throw RecordingSessionError.insufficientDiskSpace(availableBytes: available)
        }
    }

    private func makeFinalTemporaryAudioURL() throws -> URL {
        let folder = recordingsFolderURL
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent(".final-\(UUID().uuidString).m4a")
    }

    private func manifestStore() -> RecordingSessionManifestStore {
        RecordingSessionManifestStore(folderURL: recordingsFolderURL)
    }

    private func transcriptionJobStore() -> TranscriptionJobStore {
        TranscriptionJobStore(folderURL: recordingsFolderURL)
    }

    func library() -> any RecordingLibraryServing {
        libraryFactory(recordingsFolderURL)
    }

    private func currentManifestFallback(source: AudioSource, clock: RecordingSessionClock) throws -> RecordingSessionManifest {
        if let currentSessionManifest {
            return currentSessionManifest
        }
        let requestedName = currentSessionName ?? defaultMeetingName(for: clock.startedAt)
        var manifest = RecordingSessionManifest(
            source: source,
            requestedName: requestedName,
            startedAt: clock.startedAt,
            updatedAt: Date(),
            accumulatedActiveDuration: clock.accumulatedActiveDuration,
            completedSegments: completedSegmentURLs.map {
                RecordingSessionSegment(fileName: $0.lastPathComponent, startedAt: clock.startedAt)
            },
            pauseReason: clock.pauseReason
        )
        if let temporaryAudioURL, let segmentStartedAt = clock.currentSegmentStartedAt {
            manifest.startActiveSegment(
                fileName: temporaryAudioURL.lastPathComponent,
                startedAt: segmentStartedAt
            )
        }
        return manifest
    }

    private func finalizedSegmentURLs() throws -> [URL] {
        if let currentSessionManifest, !currentSessionManifest.completedSegments.isEmpty {
            return currentSessionManifest.completedSegments.map {
                recordingsFolderURL.appendingPathComponent($0.fileName)
            }
        }
        return completedSegmentURLs
    }

    private func validateCapturedSegmentsExist(_ urls: [URL]) throws {
        for url in urls where !FileManager.default.fileExists(atPath: url.path) {
            throw RecordingSessionError.missingCapturedSegment(url.lastPathComponent)
        }
    }

    func loadSelectedSidecars() {
        guard let selectedRecording else {
            setEditorText(transcript: "", summary: "", for: nil)
            transcriptSegments = []
            selectedTranscriptionJob = nil
            playback.reviewWaveform = []
            exportPreview = ""
            lastLoadedSidecarStamp = nil
            return
        }
        let recordingLibrary = library()
        // One consistent read, never between the steps of an off-main durable write.
        let (transcript, savedSegments, summary) = LibraryIO.serialized {
            (
                (try? String(contentsOf: selectedRecording.transcriptURL, encoding: .utf8)) ?? "",
                recordingLibrary.loadTranscriptSegments(for: selectedRecording),
                (try? String(contentsOf: selectedRecording.summaryURL, encoding: .utf8)) ?? ""
            )
        }
        // A reload of the same recording (the file changed under it) keeps
        // what the user typed: its flush then finds the change and keeps both.
        let sameRecording = editorRecordingID == selectedRecording.id
        let keepTranscript = sameRecording && (transcriptDirty || transcriptConflictURL != nil)
        let keepSummary = sameRecording && (summaryDirty || summaryConflictURL != nil)
        setEditorText(
            transcript: keepTranscript ? nil : transcript,
            summary: keepSummary ? nil : summary,
            for: selectedRecording
        )
        transcriptSegments = savedSegments.isEmpty ? TranscriptParser.segments(from: transcriptText) : savedSegments
        playback.trimStartSeconds = 0
        playback.trimEndSeconds = selectedRecording.durationSeconds
        transcriptSaveMessage = ""
        updateExportPreview()
        waveformTask?.cancel()
        let targetID = selectedRecording.id
        let waveformRecording = selectedRecording
        let analyzer = waveformAnalyzer
        waveformTask = Task { [weak self] in
            guard let result = await Self.reviewWaveform(for: waveformRecording, library: recordingLibrary, analyzer: analyzer),
                  let self else { return }
            if result.stored { self.noteWaveformStored(for: waveformRecording) }
            if !Task.isCancelled, self.selectedRecording?.id == targetID {
                self.playback.reviewWaveform = result.samples
            }
        }
        selectedTranscriptionJob = loadTranscriptionJobForSelection(selectedRecording)
        // Keep an already-loaded player (and its position) for the same file.
        if audioPlayer?.url != selectedRecording.audioURL {
            preparePlayback(for: selectedRecording)
        }
        lastLoadedSidecarStamp = sidecarStamp(for: selectedRecording)
    }

    /// The review waveform of `recording`, off the main actor: the library's
    /// sidecar cache when it matches the audio file, else an analysis
    /// (cancellable), which is then stored (`stored`) for next time.
    nonisolated private static func reviewWaveform(
        for recording: RecordingItem,
        library: any RecordingLibraryServing,
        analyzer: WaveformAnalyzer
    ) async -> (samples: [Float], stored: Bool)? {
        guard recording.hasAudio else { return ([], false) }
        let buckets = WaveformAnalyzer.defaultBucketCount
        if let cached = library.loadWaveformCache(for: recording, bucketCount: buckets) {
            return (cached, false)
        }
        // Stamped before the scan: a file replaced or edited while it is
        // scanned is not cached under its new stamp.
        let scannedAudio = WaveformCacheFile.AudioStamp(audioURL: recording.audioURL)
        guard let samples = try? await analyzer.samples(for: recording.audioURL, bucketCount: buckets) else { return nil }
        guard let scannedAudio else { return (samples, false) }
        let stored = (try? library.storeWaveformCache(samples, for: recording, scannedAudio: scannedAudio)) ?? false
        return (samples, stored)
    }

    /// Identity plus sidecar modification dates of a recording, so a library
    /// refresh can tell whether the selection's transcript/summary/segments changed.
    private struct SidecarStamp: Equatable {
        let recordingID: UUID
        let audioURL: URL
        var transcriptModified: Date?
        var summaryModified: Date?
        var segmentsModified: Date?
    }

    private func sidecarStamp(for recording: RecordingItem) -> SidecarStamp {
        func modified(_ url: URL) -> Date? {
            (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        }
        return SidecarStamp(
            recordingID: recording.id,
            audioURL: recording.audioURL,
            transcriptModified: modified(recording.transcriptURL),
            summaryModified: modified(recording.summaryURL),
            segmentsModified: modified(recording.transcriptSegmentsURL)
        )
    }

    /// Re-indexes `recording` (metadata, and its transcript and summary read
    /// again) off the main actor, then re-runs an active query.
    private func refreshSearchDocument(for recording: RecordingItem) {
        notesSyncRecordingChanged(recording)
        let indexer = searchIndexer
        Task { [weak self] in
            await indexer.refresh(recording)
            if let self, self.isSearchingRecordings { self.scheduleRecordingSearch() }
        }
    }

    private func readTextIfExists(at url: URL) -> String {
        (try? String(contentsOf: url, encoding: .utf8)) ?? ""
    }

    private func loadTranscriptionJobForSelection(_ recording: RecordingItem) -> TranscriptionJob? {
        // `transcriptionJobs` already holds every job file (`loadAll`).
        job(for: recording.id)
    }

    private func copy(_ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
        statusMessage = "Copied"
    }

    private func defaultMeetingName(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH.mm"
        return "Meeting \(formatter.string(from: date))"
    }

    private func audioDuration(for url: URL) async throws -> TimeInterval {
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration).seconds
        guard duration.isFinite, duration > 0 else {
            throw ImportedRecordingError.unreadableDuration
        }
        return duration
    }

    /// The imported file's level report and, from the same decode, its review
    /// waveform (`nil` when the file could not be decoded).
    private func confidenceReportForImportedRecording(url: URL, duration: TimeInterval) async -> (RecordingConfidenceReport, [Float]?) {
        do {
            let analysis = try await RecordingConfidenceAnalyzer.analyzeWithWaveform(
                audioURL: url,
                source: .microphone,
                expectedChannels: [.microphone: 1],
                minimumDuration: 1,
                silenceThreshold: 0.01,
                waveformBuckets: WaveformAnalyzer.defaultBucketCount
            )
            var report = analysis.report
            report.issues.append(importedSourceIssue)
            return (report, analysis.waveform)
        } catch {
            return (RecordingConfidenceReport(
                checkedAt: Date(),
                durationSeconds: duration,
                peakLevel: 0,
                averageLevel: 0,
                issues: [
                    importedSourceIssue,
                    RecordingConfidenceIssue(
                        kind: .silentAudio,
                        severity: .warning,
                        message: "Audio level could not be checked for this file format."
                    )
                ]
            ), nil)
        }
    }

    private var importedSourceIssue: RecordingConfidenceIssue {
        RecordingConfidenceIssue(
            kind: .missingExpectedSource,
            severity: .info,
            message: "Imported file source is external. Confirm it contains the meeting audio you expect."
        )
    }

    private func formatDuration(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded())
        let hours = total / 3_600
        let minutes = (total % 3_600) / 60
        let seconds = total % 60
        if hours > 0 {
            return String(format: "%02d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%02d:%02d", minutes, seconds)
    }

    func preparePlayback(for recording: RecordingItem) {
        stopPlayback()
        guard recording.hasAudio else {
            audioPlayer = nil
            playback.playbackDuration = 0
            return
        }
        do {
            let player = try AVAudioPlayer(contentsOf: recording.audioURL)
            player.volume = playbackMuted ? 0 : 1
            player.enableRate = true
            player.rate = Float(settings.playbackSpeed)
            player.prepareToPlay()
            audioPlayer = player
            playback.playbackDuration = player.duration
            playback.playbackPosition = 0
        } catch {
            audioPlayer = nil
            playback.playbackDuration = 0
            playback.playbackPosition = 0
            statusMessage = "Could not load audio: \(error.localizedDescription)"
        }
    }

    private func startPlaybackTimer() {
        playbackTimer?.invalidate()
        playbackTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let audioPlayer = self.audioPlayer else { return }
                // Only real changes publish (the duration rarely changes).
                if self.playback.playbackPosition != audioPlayer.currentTime {
                    self.playback.playbackPosition = audioPlayer.currentTime
                }
                if self.playback.playbackDuration != audioPlayer.duration {
                    self.playback.playbackDuration = audioPlayer.duration
                }
                if !audioPlayer.isPlaying {
                    self.playback.isPlaying = false
                    self.playbackTimer?.invalidate()
                    self.playbackTimer = nil
                }
            }
        }
    }

    private func startRecordingTimer() {
        recordingTimer?.invalidate()
        recordingTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let recordingSessionClock = self.recordingSessionClock else { return }
                self.live.setElapsed(recordingSessionClock.activeDuration(at: Date()))
            }
        }
    }

    private func stopRecordingTimer() {
        recordingTimer?.invalidate()
        recordingTimer = nil
    }

    private func updateSourceLevel(_ channel: AudioSignalChannel, _ level: Float) {
        let clamped = min(1, max(0, level))
        switch channel {
        case .microphone:
            microphonePeakDuringRecording = max(microphonePeakDuringRecording, clamped)
        case .system:
            systemPeakDuringRecording = max(systemPeakDuringRecording, clamped)
        }
        live.setLevel(clamped, for: channel)
    }

    private func resetSignalLevels() {
        live.resetLevels()
    }

    private func clearRecordingSession() {
        pendingCaptureFailure = nil
        recordingSessionClock = nil
        temporaryAudioURL = nil
        completedSegmentURLs = []
        currentSessionManifest = nil
        currentSessionSource = nil
        currentSessionName = nil
        microphonePeakDuringRecording = 0
        systemPeakDuringRecording = 0
        live.setElapsed(0)
        endSleepPrevention()
    }

    private func installPowerObservers() {
        guard powerObserverTokens.isEmpty else { return }
        let coordinator = SystemSleepCoordinator(onSleep: { [weak self] acknowledgement in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { acknowledgement.complete(); return }
                    let previous = self.powerEventTask
                    self.powerEventTask = Task { @MainActor in
                        await previous?.value
                        await self.suspendForSystemSleep()
                        acknowledgement.complete()
                    }
                }
            }
        }, onWake: { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let previous = self.powerEventTask
                    self.powerEventTask = Task { @MainActor in
                        await previous?.value
                        await self.resumeAfterSystemWake()
                    }
                }
            }
        }, onRegistrationFailure: { [weak self] in
            Task { @MainActor in
                self?.recoveryMessage = "Sleep protection could not register. Stop and save before closing the lid; PCM recovery remains available."
                self?.recoveryNoticeSeverity = .warning
            }
        })
        systemSleepCoordinator = coordinator
        coordinator.start()
        let willTerminate = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                // Nothing here may keep the app from ending: a quit during a
                // save that holds the library gets past this too.
                self?.flushPendingEdits(waitingForLibrary: 1)
                self?.cancelAutoSummaries()
            }
        }
        powerObserverTokens = [willTerminate]
    }

    private func beginSleepPrevention() {
        guard sleepPreventionActivity == nil else { return }
        sleepPreventionActivity = ProcessInfo.processInfo.beginActivity(
            options: [.idleSystemSleepDisabled, .suddenTerminationDisabled],
            reason: "MSR is recording meeting audio"
        )
    }

    private func endSleepPrevention() {
        guard let sleepPreventionActivity else { return }
        ProcessInfo.processInfo.endActivity(sleepPreventionActivity)
        self.sleepPreventionActivity = nil
    }
}

/// What the auto-summarize step produced for one recording.
struct AutoSummaryOutcome: Equatable {
    var provider: TextModelProvider?
    var characters: Int
    var error: String?
}

private enum RecordingSessionError: LocalizedError {
    case noCapturedSegments
    case missingCapturedSegment(String)
    case insufficientDiskSpace(availableBytes: Int64)

    var errorDescription: String? {
        switch self {
        case .noCapturedSegments:
            return "No captured audio segments were available to save."
        case let .missingCapturedSegment(fileName):
            return "A recorded audio segment is missing: \(fileName). Recovery will retry on next launch."
        case let .insufficientDiskSpace(availableBytes):
            let available = ByteCountFormatter.string(fromByteCount: availableBytes, countStyle: .file)
            return "Recording needs at least 256 MB of free space. \(available) is available."
        }
    }
}

private enum ImportedRecordingError: LocalizedError {
    case unreadableDuration

    var errorDescription: String? {
        switch self {
        case .unreadableDuration:
            return "Could not read the selected file duration."
        }
    }
}

private final class UserDefaultsSettingsStore {
    private let key = "app.msr.settings"

    func load() -> AppSettings {
        guard let data = UserDefaults.standard.data(forKey: key),
              let settings = try? JSONDecoder().decode(AppSettings.self, from: data) else {
            return .default
        }
        return settings
    }

    func save(_ settings: AppSettings) {
        if let data = try? JSONEncoder().encode(settings) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}

/// Billing pauses of the transcription queue, per provider with the time
/// they began, in `UserDefaults` (so a relaunch keeps the paused jobs
/// queued). A pause older than `maximumAge` is lifted.
/// A job's state could not be written to the recordings folder.
enum TranscriptionQueueStorageError: LocalizedError {
    case checkpointNotSaved

    var errorDescription: String? {
        "The transcription queue could not be saved, so nothing was sent."
    }
}

struct BillingPauseStore {
    static let maximumAge: TimeInterval = 24 * 3_600
    let defaults: UserDefaults

    private static func key(_ provider: AIProvider) -> String { "msr.billingPause.\(provider.rawValue)" }

    func load() -> [AIProvider: Date] {
        var pauses: [AIProvider: Date] = [:]
        for provider in AIProvider.allCases {
            let seconds = defaults.double(forKey: Self.key(provider))
            if seconds > 0 { pauses[provider] = Date(timeIntervalSince1970: seconds) }
        }
        return pauses
    }

    func save(_ provider: AIProvider, since date: Date) {
        defaults.set(date.timeIntervalSince1970, forKey: Self.key(provider))
    }

    func clear(_ provider: AIProvider) {
        defaults.removeObject(forKey: Self.key(provider))
    }

    /// The pauses still in force at `now` (begun less than `maximumAge` ago;
    /// one dated in the future counts as just begun).
    nonisolated static func active(_ pauses: [AIProvider: Date], now: Date) -> [AIProvider: Date] {
        pauses.filter { _, since in now.timeIntervalSince(since) < maximumAge }
    }
}
