import AppKit
import Foundation
import MSRCore

/// What the notes folder sync tells the app (the view model turns these into
/// a status line or one dismissible notice; never an alert per write).
enum NotesSyncEvent: Equatable {
    /// A note was written (created, updated or renamed).
    case wrote(recordingID: UUID, fileName: String, mode: NotesSyncMode)
    /// A manual save found the note already up to date (or nothing to save).
    case unchanged(recordingID: UUID, fileName: String?)
    /// The user changed the note in the folder; MSR wrote `copyName` beside it.
    /// Sent once per conflict (and for every manual save that meets one).
    case conflict(recordingID: UUID, fileName: String, copyName: String)
    /// The note could not be written (folder missing/unmounted, permission…).
    /// Sent once when the sync starts failing (and for a manual save), not for every write.
    case failing(NotesSyncFailure)
    /// Writes work again after `failing`.
    case recovered
    /// "Save all existing notes…" progress and result.
    case bulkProgress(done: Int, total: Int)
    case bulkFinished(written: Int, total: Int)
    /// "Save all existing notes…" was stopped before every note was written.
    case bulkStopped(written: Int, total: Int)
}

/// Why notes cannot be written right now.
enum NotesSyncFailure: Equatable, Sendable {
    /// The folder is missing, unmounted or not a folder (its name).
    case folderUnavailable(String)
    /// Reading or writing failed (permission, disk full…): the system's description.
    case writeFailed(String)
}

/// Writes each recording's meeting notes into a user-chosen folder (e.g. an
/// Obsidian vault) and keeps them current, without ever destroying edits the
/// user made there. See `NotesSyncPolicy` for the decisions.
///
/// - Changes are debounced per recording (`debounceInterval`, 2 s) and written
///   one at a time on a background task: reading the sidecars briefly under
///   `LibraryIO`, then writing to the folder outside that lock.
/// - The recording → note map (file name, hash of the last bytes written) is
///   kept per folder in a small JSON file. A note whose front matter carries
///   the recording's `msr_id` is recognised even when the map lost it.
/// - Never touches `workflowState`; works while a recording runs.
@MainActor
final class NotesSyncController: ObservableObject {
    struct Configuration {
        var defaults: UserDefaults
        var bookmarkKey: String
        /// The recording → note map; `nil` keeps it in memory only.
        var stateURL: URL?
        var debounceInterval: Duration
        /// How often failed writes are retried while the folder is unavailable.
        var retryInterval: Duration
        var timeZone: TimeZone
        /// Reads the saved folder bookmark at init (off for scenario runs).
        var loadsSavedFolder: Bool
        /// How long a missing note must stay missing (across two writes) before it is detached.
        var missingGraceInterval: TimeInterval = NotesSyncPolicy.missingGraceInterval
        /// How long one note write may run before the folder counts as not
        /// responding (an unmounted or sleeping volume).
        var writeStallInterval: Duration = .seconds(30)
        /// Performs one write (tests substitute one that blocks).
        var writer: @Sendable (NotesWriteJob) -> NotesWriteOutcome = { NotesWriter.perform($0) }

        static let bookmarkDefaultsKey = "app.msr.notesFolderBookmark"

        /// Where the folder's path is kept beside its bookmark: a vault that is
        /// unmounted at launch (bookmark unresolvable) still shows, and is
        /// retried, instead of looking unconfigured.
        var pathKey: String { bookmarkKey + ".path" }

        /// The app's configuration. UI scenario/snapshot runs and tests never
        /// read or write the user's notes folder or map: they start without a
        /// folder (`MSR_UI_SNAPSHOT_NOTES_FOLDER` sets one for snapshots).
        static func standard(environment: [String: String] = ProcessInfo.processInfo.environment) -> Configuration {
            let isolated = environment["MSR_UI_SCENARIO"] != nil || environment["MSR_UI_SNAPSHOT_PATH"] != nil
                || environment["XCTestConfigurationFilePath"] != nil
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            let stateURL = support
                .appendingPathComponent("MSR Meeting Recorder", isDirectory: true)
                .appendingPathComponent("notes-sync.json")
            return Configuration(
                defaults: .standard,
                bookmarkKey: bookmarkDefaultsKey,
                stateURL: isolated ? nil : stateURL,
                debounceInterval: .seconds(2),
                retryInterval: .seconds(30),
                timeZone: .current,
                loadsSavedFolder: !isolated
            )
        }
    }

    struct BulkProgress: Equatable {
        var done: Int
        var total: Int
    }

    /// The notes folder, when one is chosen.
    @Published private(set) var folderURL: URL?
    /// Why writes are failing, while they keep failing ("needs attention").
    @Published private(set) var attention: NotesSyncFailure?
    @Published private(set) var bulkProgress: BulkProgress?
    /// A note write has been running longer than `writeStallInterval`: the
    /// folder does not answer. Later notes wait behind it until it does, or
    /// until another folder is chosen.
    @Published private(set) var folderNotResponding = false
    /// File name of the most recent note written.
    @Published private(set) var lastWrittenFileName: String?

    var onEvent: ((NotesSyncEvent) -> Void)?

    private let configuration: Configuration
    private var settings: AppSettings = .default
    private var securityScopedURL: URL?
    private var state = NotesSyncState()
    private var stateLoaded = false
    private var stateSaveChain: Task<Void, Never>?
    private var pending: [UUID: PendingWrite] = [:]
    private var debounceTasks: [UUID: Task<Void, Never>] = [:]
    private var queue: [UUID] = []
    private var worker: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    /// Recordings whose last write failed; retried by `retryTask` and on the next change.
    private var failed: [UUID: PendingWrite] = [:]
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []
    private var bulkIDs: Set<UUID> = []
    private var bulkWritten = 0
    /// Bumped when a worker is left behind (`abandonStalledWorker`): that
    /// worker stops taking from the queue and its late write is only recorded.
    private var workerGeneration = 0
    private var stallTask: Task<Void, Never>?
    private var inFlightID: UUID?
    /// The note that was being written when "Save all" was stopped, with the
    /// count so far: its result corrects the "Stopped" message.
    private var stoppedBulkTail: (id: UUID, written: Int, total: Int)?

    private struct PendingWrite {
        var recording: RecordingItem
        var mode: NotesSyncMode
    }

    init(configuration: Configuration = .standard()) {
        self.configuration = configuration
        guard configuration.loadsSavedFolder else { return }
        if let bookmark = configuration.defaults.data(forKey: configuration.bookmarkKey), resolveBookmark(bookmark) {
            return
        }
        if let path = configuration.defaults.string(forKey: configuration.pathKey), !path.isEmpty {
            folderURL = URL(fileURLWithPath: path, isDirectory: true)
        }
    }

    /// Resolves the saved bookmark (security-scoped, else plain) into `folderURL`.
    private func resolveBookmark(_ bookmark: Data) -> Bool {
        var stale = false
        let resolved: URL
        do {
            resolved = try URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope], relativeTo: nil, bookmarkDataIsStale: &stale)
        } catch {
            guard let plain = try? URL(resolvingBookmarkData: bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) else {
                return false
            }
            resolved = plain
        }
        securityScopedURL?.stopAccessingSecurityScopedResource()
        securityScopedURL = resolved.startAccessingSecurityScopedResource() ? resolved : nil
        folderURL = resolved
        if stale, let refreshed = Self.bookmark(for: resolved) {
            configuration.defaults.set(refreshed, forKey: configuration.bookmarkKey)
        }
        return true
    }

    // MARK: Folder

    /// Uses `url` as the notes folder and saves its bookmark and path
    /// (`persist`). Each folder keeps its own recording → note map.
    func setFolder(_ url: URL, persist: Bool = true) {
        securityScopedURL?.stopAccessingSecurityScopedResource()
        securityScopedURL = url.startAccessingSecurityScopedResource() ? url : nil
        folderURL = url
        if persist {
            if let bookmark = Self.bookmark(for: url) {
                configuration.defaults.set(bookmark, forKey: configuration.bookmarkKey)
            }
            configuration.defaults.set(url.path, forKey: configuration.pathKey)
        }
        loadStateIfNeeded()
        failed = [:]
        retryTask?.cancel()
        retryTask = nil
        if attention != nil {
            attention = nil
        }
        abandonStalledWorker()
    }

    func clearFolder(persist: Bool = true) {
        securityScopedURL?.stopAccessingSecurityScopedResource()
        securityScopedURL = nil
        folderURL = nil
        if persist {
            configuration.defaults.removeObject(forKey: configuration.bookmarkKey)
            configuration.defaults.removeObject(forKey: configuration.pathKey)
        }
        attention = nil
        failed = [:]
        retryTask?.cancel()
        retryTask = nil
        abandonStalledWorker()
    }

    /// Snapshot runs only, in memory: "Save all" in progress on a folder that
    /// does not answer.
    func applyBusySnapshotState() {
        bulkProgress = BulkProgress(done: 3, total: 12)
        folderNotResponding = true
    }

    /// "Stop" during "Save all existing notes…": the notes not written yet
    /// are dropped. The one being written finishes and is recorded as usual.
    func cancelBulk() {
        guard let progress = bulkProgress else { return }
        for id in queue where pending[id]?.mode == .bulk { pending[id] = nil }
        queue.removeAll { pending[$0] == nil }
        let written = bulkWritten
        stoppedBulkTail = inFlightID.flatMap { id in
            bulkIDs.contains(id) ? (id: id, written: written, total: progress.total) : nil
        }
        bulkIDs = []
        bulkProgress = nil
        onEvent?(.bulkStopped(written: written, total: progress.total))
        notifyIdleIfNeeded()
    }

    /// The folder was changed while a write to the old one hangs: that worker
    /// is left behind (what it wrote is still recorded when it returns) and
    /// a new one takes the queue.
    private func abandonStalledWorker() {
        guard folderNotResponding else { return }
        workerGeneration += 1
        stallTask?.cancel()
        stallTask = nil
        folderNotResponding = false
        worker = nil
        if let id = inFlightID { finishBulkItem(id, wrote: false) }
        inFlightID = nil
        stoppedBulkTail = nil
        if queue.isEmpty { notifyIdleIfNeeded() } else { startWorkerIfNeeded() }
    }

    private static func bookmark(for url: URL) -> Data? {
        if let scoped = try? url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil) {
            return scoped
        }
        return try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    // MARK: Requests

    /// A recording's transcript, summary, title or speakers changed. Cheap
    /// when the sync is off; otherwise the write follows after the debounce.
    func noteChanged(_ recording: RecordingItem, settings: AppSettings) {
        self.settings = settings
        guard settings.notesSyncEnabled, folderURL != nil else { return }
        if var existing = pending[recording.id] {
            existing.recording = recording
            pending[recording.id] = existing
        } else {
            pending[recording.id] = PendingWrite(recording: recording, mode: .automatic)
        }
        debounceTasks[recording.id]?.cancel()
        let interval = configuration.debounceInterval
        let id = recording.id
        debounceTasks[id] = Task { [weak self] in
            try? await Task.sleep(for: interval)
            guard !Task.isCancelled else { return }
            self?.debounceFired(id)
        }
        // A change is a good moment to retry earlier failures.
        retryFailed()
    }

    /// "Save Notes to Folder": writes now (no debounce), re-attaching a note the
    /// user deleted; a note the user edited still gets the `(MSR update)` copy.
    func saveNow(_ recording: RecordingItem, settings: AppSettings) {
        self.settings = settings
        debounceTasks[recording.id]?.cancel()
        debounceTasks[recording.id] = nil
        enqueue(recording.id, PendingWrite(recording: recording, mode: .manual))
    }

    /// "Save all existing notes…": queues every recording in `recordings`.
    func saveAll(_ recordings: [RecordingItem], settings: AppSettings) {
        self.settings = settings
        guard !recordings.isEmpty else { return }
        bulkIDs = Set(recordings.map(\.id))
        stoppedBulkTail = nil
        bulkWritten = 0
        bulkProgress = BulkProgress(done: 0, total: recordings.count)
        onEvent?(.bulkProgress(done: 0, total: recordings.count))
        for recording in recordings {
            debounceTasks[recording.id]?.cancel()
            debounceTasks[recording.id] = nil
            enqueue(recording.id, PendingWrite(recording: recording, mode: .bulk))
        }
    }

    func updateSettings(_ settings: AppSettings) {
        self.settings = settings
    }

    /// Settings → Retry: retries the failed writes; with none left (e.g. the
    /// sync was turned off meanwhile) the warning is simply cleared.
    func retryNow() {
        if failed.isEmpty {
            attention = nil
            return
        }
        retryFailed()
    }

    /// Retries the writes that failed (folder back, permission fixed).
    func retryFailed() {
        guard !failed.isEmpty else { return }
        // A vault that was unmounted at launch: its bookmark may resolve now.
        if securityScopedURL == nil, configuration.loadsSavedFolder,
           let bookmark = configuration.defaults.data(forKey: configuration.bookmarkKey) {
            _ = resolveBookmark(bookmark)
        }
        let writes = failed
        failed = [:]
        for (id, write) in writes where pending[id] == nil && !queue.contains(id) {
            enqueue(id, write)
        }
    }

    /// The note file for `recordingID` in the current folder, when MSR wrote one.
    func noteURL(for recordingID: UUID) -> URL? {
        loadStateIfNeeded()
        guard let folderURL, let record = state[folderURL, recordingID], !record.detached else { return nil }
        return folderURL.appendingPathComponent(record.relativePath)
    }

    func record(for recordingID: UUID) -> NotesSyncRecord? {
        loadStateIfNeeded()
        guard let folderURL else { return nil }
        return state[folderURL, recordingID]
    }

    /// Fires every pending debounce now (tests and the walkthrough).
    func flushPending() {
        let ids = Array(debounceTasks.keys)
        for id in ids {
            debounceTasks[id]?.cancel()
            debounceFired(id)
        }
    }

    /// Returns once nothing is debouncing, queued or being written.
    func waitUntilIdle() async {
        if isIdle { return }
        await withCheckedContinuation { idleWaiters.append($0) }
    }

    var isIdle: Bool { debounceTasks.isEmpty && queue.isEmpty && worker == nil }

    // MARK: Queue

    private func debounceFired(_ id: UUID) {
        debounceTasks[id] = nil
        guard let write = pending[id] else { notifyIdleIfNeeded(); return }
        enqueue(id, write)
    }

    private func enqueue(_ id: UUID, _ write: PendingWrite) {
        if let existing = pending[id], queue.contains(id) {
            // Keep the strongest mode already queued (manual > bulk > automatic).
            pending[id] = PendingWrite(recording: write.recording, mode: Self.stronger(existing.mode, write.mode))
        } else {
            pending[id] = write
            queue.append(id)
        }
        startWorkerIfNeeded()
    }

    private static func stronger(_ a: NotesSyncMode, _ b: NotesSyncMode) -> NotesSyncMode {
        if a == .manual || b == .manual { return .manual }
        if a == .bulk || b == .bulk { return .bulk }
        return .automatic
    }

    private func startWorkerIfNeeded() {
        guard worker == nil else { return }
        let generation = workerGeneration
        worker = Task { [weak self] in
            await self?.drainQueue(generation)
        }
    }

    private func drainQueue(_ generation: Int) async {
        loadStateIfNeeded()
        while generation == workerGeneration, !queue.isEmpty {
            let id = queue.removeFirst()
            guard let write = pending.removeValue(forKey: id) else { continue }
            await perform(write, generation: generation)
        }
        guard generation == workerGeneration else { return }
        await stateSaveChain?.value
        guard generation == workerGeneration else { return }
        worker = nil
        notifyIdleIfNeeded()
    }

    /// Flags the folder as not responding when the write that is starting
    /// has not returned after `writeStallInterval`.
    private func startStallWatch(_ generation: Int) {
        stallTask?.cancel()
        let interval = configuration.writeStallInterval
        stallTask = Task { [weak self] in
            try? await Task.sleep(for: interval)
            guard !Task.isCancelled, let self, generation == self.workerGeneration else { return }
            self.folderNotResponding = true
        }
    }

    /// A write that returned after its worker was left behind: what it put
    /// in the folder is recorded (so the next save does not write a second
    /// copy); nothing else about it is reported.
    private func recordLate(_ outcome: NotesWriteOutcome, recordingID id: UUID, folder: URL) {
        switch outcome {
        case .wrote(let record, _), .detached(let record), .noteMissing(let record):
            state[folder, id] = record
            saveState()
        case .conflict(let record, _, _, _):
            state[folder, id] = record
            saveState()
        case .skipped, .recordingGone, .failed:
            break
        }
    }

    private func notifyIdleIfNeeded() {
        guard isIdle, !idleWaiters.isEmpty else { return }
        let waiters = idleWaiters
        idleWaiters = []
        for waiter in waiters { waiter.resume() }
    }

    private func perform(_ write: PendingWrite, generation: Int) async {
        let id = write.recording.id
        guard let folderURL else {
            finishBulkItem(id, wrote: false)
            return
        }
        let records: [UUID: NotesSyncRecord] = state.records(in: folderURL)
        var otherFileNames = Set<String>()
        for (otherID, record) in records where otherID != id {
            otherFileNames.insert(record.relativePath)
            if let copy = record.conflictRelativePath { otherFileNames.insert(copy) }
        }
        let job = NotesWriteJob(
            recording: write.recording,
            folderURL: folderURL,
            mode: write.mode,
            enabled: settings.notesSyncEnabled,
            trigger: settings.notesSyncWhen,
            template: settings.notesFileNameTemplate,
            record: records[id],
            otherFileNames: otherFileNames,
            timeZone: configuration.timeZone,
            missingGraceInterval: configuration.missingGraceInterval
        )
        let writer = configuration.writer
        inFlightID = id
        startStallWatch(generation)
        let outcome: NotesWriteOutcome = await Task.detached(priority: .utility) { writer(job) }.value
        guard generation == workerGeneration else {
            recordLate(outcome, recordingID: id, folder: folderURL)
            return
        }
        inFlightID = nil
        stallTask?.cancel()
        stallTask = nil
        if folderNotResponding { folderNotResponding = false }
        apply(outcome, for: write, folder: folderURL)
    }

    private func apply(_ outcome: NotesWriteOutcome, for write: PendingWrite, folder: URL) {
        let id = write.recording.id
        let manual = write.mode == .manual
        var wrote = false
        switch outcome {
        case .skipped(let reason, let fileName):
            if manual { onEvent?(.unchanged(recordingID: id, fileName: reason == .upToDate ? fileName : nil)) }
        case .recordingGone:
            break
        case .wrote(let record, let fileName):
            state[folder, id] = record
            saveState()
            lastWrittenFileName = fileName
            wrote = true
            if let tail = stoppedBulkTail, tail.id == id {
                // The last note of a stopped "Save all": counted, not announced on its own.
                onEvent?(.bulkStopped(written: tail.written + 1, total: tail.total))
            } else {
                onEvent?(.wrote(recordingID: id, fileName: fileName, mode: write.mode))
            }
        case .detached(let record), .noteMissing(let record):
            state[folder, id] = record
            saveState()
        case .conflict(let record, let fileName, let copyName, let firstTime):
            state[folder, id] = record
            saveState()
            wrote = true
            if firstTime || manual {
                onEvent?(.conflict(recordingID: id, fileName: fileName, copyName: copyName))
            }
        case .failed(let failure):
            failed[id] = write
            let firstFailure = attention == nil
            attention = failure
            if firstFailure || manual { onEvent?(.failing(failure)) }
            scheduleRetry()
        }
        // Only an outcome that reached the folder proves it works again.
        if outcome.reachedFolder, failed.isEmpty, attention != nil {
            attention = nil
            retryTask?.cancel()
            retryTask = nil
            onEvent?(.recovered)
        }
        if stoppedBulkTail?.id == id { stoppedBulkTail = nil }
        finishBulkItem(id, wrote: wrote)
    }

    private func finishBulkItem(_ id: UUID, wrote: Bool) {
        guard bulkIDs.remove(id) != nil, var progress = bulkProgress else { return }
        if wrote { bulkWritten += 1 }
        progress.done += 1
        if bulkIDs.isEmpty {
            bulkProgress = nil
            onEvent?(.bulkFinished(written: bulkWritten, total: progress.total))
        } else {
            bulkProgress = progress
            onEvent?(.bulkProgress(done: progress.done, total: progress.total))
        }
    }

    private func scheduleRetry() {
        guard retryTask == nil else { return }
        let interval = configuration.retryInterval
        retryTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self else { return }
                if self.failed.isEmpty { self.retryTask = nil; return }
                self.retryFailed()
            }
        }
    }

    // MARK: State file

    private func loadStateIfNeeded() {
        guard !stateLoaded else { return }
        stateLoaded = true
        if let url = configuration.stateURL,
           let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode(NotesSyncState.self, from: data) {
            state = decoded
        }
    }

    /// Writes the map off the main actor; saves are chained so they land in order.
    private func saveState() {
        guard let url = configuration.stateURL, let data = try? JSONEncoder().encode(state) else { return }
        let previous = stateSaveChain
        stateSaveChain = Task.detached(priority: .utility) {
            await previous?.value
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
    }
}

// MARK: - Writer (off the main actor)

struct NotesWriteJob: Sendable {
    var recording: RecordingItem
    var folderURL: URL
    var mode: NotesSyncMode
    var enabled: Bool
    var trigger: NotesSyncTrigger
    var template: String
    var record: NotesSyncRecord?
    /// Files other recordings' notes use: never taken over by this one.
    var otherFileNames: Set<String>
    var timeZone: TimeZone
    var missingGraceInterval: TimeInterval = NotesSyncPolicy.missingGraceInterval
    /// When the write runs (the missing-note grace period is measured against it).
    var now = Date()
}

enum NotesWriteOutcome: Sendable {
    /// `fileName`: the recorded note, when there is one.
    case skipped(NotesSyncSkipReason, fileName: String?)
    /// The recording was removed from the library: nothing is written (and its note is kept).
    case recordingGone
    case wrote(NotesSyncRecord, fileName: String)
    case detached(NotesSyncRecord)
    /// The note is missing (first time or briefly): only the record changes.
    case noteMissing(NotesSyncRecord)
    case conflict(NotesSyncRecord, fileName: String, copyName: String, firstTime: Bool)
    case failed(NotesSyncFailure)

    /// The writer looked at the folder and it was usable.
    var reachedFolder: Bool {
        switch self {
        case .wrote, .detached, .noteMissing, .conflict: true
        case .skipped(let reason, _): reason == .upToDate
        case .recordingGone, .failed: false
        }
    }
}

enum NotesWriter {
    nonisolated static func perform(_ job: NotesWriteJob, fileManager: FileManager = .default) -> NotesWriteOutcome {
        let recording = job.recording
        // Sidecars: read briefly under the library lock (never the folder writes).
        let sidecars: (exists: Bool, transcript: String, summary: String, segments: [TranscriptSegment]) = LibraryIO.serialized {
            guard fileManager.fileExists(atPath: recording.metadataURL.path) else { return (false, "", "", []) }
            let transcript = (try? String(contentsOf: recording.transcriptURL, encoding: .utf8)) ?? ""
            let summary = (try? String(contentsOf: recording.summaryURL, encoding: .utf8)) ?? ""
            let segments = RecordingLibrary(folderURL: recording.folderURL).loadTranscriptSegments(for: recording)
            return (true, transcript, summary, segments)
        }
        guard sidecars.exists else { return .recordingGone }
        let hasTranscript = !sidecars.transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasSummary = !sidecars.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let triggerMet: Bool = job.mode == .automatic
            ? job.trigger.isMet(hasTranscript: hasTranscript, hasSummary: hasSummary)
            : (hasTranscript || hasSummary)

        let folder = job.folderURL
        var isDirectory: ObjCBool = false
        let folderAvailable = fileManager.fileExists(atPath: folder.path, isDirectory: &isDirectory) && isDirectory.boolValue

        let content = MeetingNotesDocument.render(
            MeetingNotesExportInput(recording: recording, transcript: sidecars.transcript, segments: sidecars.segments, summary: sidecars.summary),
            timeZone: job.timeZone
        )
        let data = Data(content.utf8)
        let newHash = MeetingNotesDocument.sha256(data)

        var record = job.record
        let base = NotesFileNameTemplate.resolve(job.template, title: recording.displayName, date: recording.startedAt, timeZone: job.timeZone)
        let ownPath: String? = record.flatMap { $0.detached ? nil : $0.relativePath }
        let idLine = "msr_id: \(recording.id.uuidString)"
        // A file carrying this recording's msr_id is its own note (the map lost it).
        var adoptedName: String?
        let desiredName = NotesFileNameTemplate.uniqueFileName(base: base) { name in
            if name == ownPath { return false }
            // A case-only title change renames the note itself, but only where
            // that name is the same file (case-insensitive volume): on a
            // case-sensitive volume a case variant is someone else's file.
            if let ownPath, name.lowercased() == ownPath.lowercased() {
                return !isSameFile(folder.appendingPathComponent(name), folder.appendingPathComponent(ownPath), fileManager: fileManager)
            }
            if job.otherFileNames.contains(name) || name == record?.conflictRelativePath { return true }
            let url = folder.appendingPathComponent(name)
            guard fileManager.fileExists(atPath: url.path) else { return false }
            if record == nil, adoptedName == nil, frontMatter(of: url).contains(idLine) {
                adoptedName = name
                return false
            }
            return true
        }

        let fileState: NotesFileState
        if var current = record, folderAvailable {
            var url = folder.appendingPathComponent(current.relativePath)
            if !current.detached, !fileManager.fileExists(atPath: url.path),
               let moved = findMovedNote(idLine: idLine, in: folder, excluding: job.otherFileNames.union([current.conflictRelativePath].compactMap { $0 }), fileManager: fileManager) {
                // The user moved or renamed it (e.g. in Obsidian): re-attach, keep its place.
                current.relativePath = moved
                current.userPlaced = true
                current.missingSince = nil
                record = current
                url = folder.appendingPathComponent(moved)
            }
            if fileManager.fileExists(atPath: url.path) {
                // Unreadable is not deleted: never detach on a read error.
                guard let existing = try? Data(contentsOf: url) else {
                    return .failed(.writeFailed("\u{201C}\(current.relativePath)\u{201D} could not be read."))
                }
                if current.missingSince != nil {
                    current.missingSince = nil
                    record = current
                }
                fileState = .present(hash: MeetingNotesDocument.sha256(existing))
            } else {
                fileState = .missing
            }
        } else if let adoptedName, folderAvailable, let existing = try? Data(contentsOf: folder.appendingPathComponent(adoptedName)) {
            // Adopt the file: unchanged content is simply up to date; anything
            // else may be the user's edits and is handled as a conflict.
            let existingHash = MeetingNotesDocument.sha256(existing)
            let adopted = NotesSyncRecord(relativePath: adoptedName, contentHash: existingHash == newHash ? newHash : "")
            record = adopted
            fileState = .present(hash: existingHash)
        } else {
            fileState = .missing
        }

        let decision = NotesSyncPolicy.decide(
            enabled: job.enabled,
            mode: job.mode,
            triggerMet: triggerMet,
            folderAvailable: folderAvailable,
            record: record,
            fileState: fileState,
            newHash: newHash,
            // A note the user moved or renamed keeps its name and folder.
            desiredFileName: record?.userPlaced == true ? (record?.relativePath ?? desiredName) : desiredName,
            missingConfirmed: NotesSyncPolicy.missingConfirmed(since: record?.missingSince, now: job.now, grace: job.missingGraceInterval)
        )
        do {
            switch decision {
            case .skip(let reason):
                if reason == .upToDate, let record, record != job.record {
                    return .wrote(record, fileName: record.relativePath)
                }
                return .skipped(reason, fileName: record?.relativePath)
            case .folderUnavailable:
                return .failed(.folderUnavailable(folder.lastPathComponent))
            case .create:
                // Exclusive: a file that appeared after the name was chosen is never replaced.
                let created = try createExclusively(data, preferred: desiredName, base: base, in: folder, fileManager: fileManager)
                return .wrote(NotesSyncRecord(relativePath: created, contentHash: newHash), fileName: created)
            case .update(let renameTo):
                var updated = record ?? NotesSyncRecord(relativePath: desiredName, contentHash: newHash)
                if let renameTo {
                    // rename(2): atomic, and handles case-only renames.
                    let source = folder.appendingPathComponent(updated.relativePath).path
                    let destination = folder.appendingPathComponent(renameTo).path
                    // A case-only rename of the same file may replace "itself";
                    // any other rename never replaces an existing file.
                    let caseOnly = renameTo.lowercased() == updated.relativePath.lowercased()
                    let result: Int32 = caseOnly
                        ? Darwin.rename(source, destination)
                        : renamex_np(source, destination, UInt32(RENAME_EXCL))
                    if result != 0 {
                        throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: destination])
                    }
                    updated.relativePath = renameTo
                }
                if newHash != updated.contentHash {
                    try data.write(to: folder.appendingPathComponent(updated.relativePath), options: .atomic)
                    updated.contentHash = newHash
                }
                return .wrote(updated, fileName: updated.relativePath)
            case .markDetached:
                var updated = record ?? NotesSyncRecord(relativePath: desiredName, contentHash: newHash)
                updated.detached = true
                updated.missingSince = nil
                return .detached(updated)
            case .awaitMissing:
                guard var updated = record else { return .skipped(.notReady, fileName: nil) }
                if updated.missingSince == nil { updated.missingSince = job.now }
                return .noteMissing(updated)
            case .conflict:
                guard var updated = record else { return .skipped(.upToDate, fileName: nil) }
                let firstTime = updated.conflictRelativePath == nil
                let copyName = updated.conflictRelativePath ?? NotesFileNameTemplate.conflictFileName(for: updated.relativePath)
                let copyURL = folder.appendingPathComponent(copyName)
                if let existing = try? Data(contentsOf: copyURL) {
                    let existingHash = MeetingNotesDocument.sha256(existing)
                    // The user edited the copy too: leave it; nothing changed: no write.
                    if existingHash != updated.conflictHash || existingHash == newHash {
                        updated.conflictRelativePath = copyName
                        return .conflict(updated, fileName: updated.relativePath, copyName: copyName, firstTime: firstTime)
                    }
                }
                try data.write(to: copyURL, options: .atomic)
                updated.conflictRelativePath = copyName
                updated.conflictHash = newHash
                return .conflict(updated, fileName: updated.relativePath, copyName: copyName, firstTime: firstTime)
            }
        } catch {
            let stillThere = fileManager.fileExists(atPath: folder.path)
            return .failed(stillThere ? .writeFailed(error.localizedDescription) : .folderUnavailable(folder.lastPathComponent))
        }
    }

    /// The note carrying `idLine` in its front matter, as a path relative to
    /// `folder`: the top level and one level of subfolders, hidden entries
    /// and `(MSR update)` copies skipped, at most 2,000 Markdown files read.
    nonisolated static func findMovedNote(idLine: String, in folder: URL, excluding: Set<String>, fileManager: FileManager) -> String? {
        var budget = 2_000
        var subfolders: [String] = []
        func scan(_ relativeDirectory: String) -> String? {
            let directory = relativeDirectory.isEmpty ? folder : folder.appendingPathComponent(relativeDirectory, isDirectory: true)
            guard let names = try? fileManager.contentsOfDirectory(atPath: directory.path) else { return nil }
            for name in names.sorted() where !name.hasPrefix(".") {
                let relative = relativeDirectory.isEmpty ? name : relativeDirectory + "/" + name
                var isDirectory: ObjCBool = false
                guard fileManager.fileExists(atPath: directory.appendingPathComponent(name).path, isDirectory: &isDirectory) else { continue }
                if isDirectory.boolValue {
                    if relativeDirectory.isEmpty { subfolders.append(relative) }
                    continue
                }
                guard name.lowercased().hasSuffix(".md"), !name.contains("(MSR update)"), !excluding.contains(relative) else { continue }
                guard budget > 0 else { return nil }
                budget -= 1
                if frontMatter(of: directory.appendingPathComponent(name)).contains(idLine) { return relative }
            }
            return nil
        }
        if let found = scan("") { return found }
        for subfolder in subfolders {
            if let found = scan(subfolder) { return found }
            if budget <= 0 { break }
        }
        return nil
    }

    /// Whether two paths name the same file (same volume and file number).
    nonisolated static func isSameFile(_ a: URL, _ b: URL, fileManager: FileManager) -> Bool {
        guard let first = try? fileManager.attributesOfItem(atPath: a.path),
              let second = try? fileManager.attributesOfItem(atPath: b.path) else { return false }
        let firstNumber = first[.systemFileNumber] as? NSNumber
        let secondNumber = second[.systemFileNumber] as? NSNumber
        let firstVolume = first[.systemNumber] as? NSNumber
        let secondVolume = second[.systemNumber] as? NSNumber
        return firstNumber != nil && firstNumber == secondNumber && firstVolume == secondVolume
    }

    /// Writes a new note without ever replacing a file: a synced temporary
    /// file renamed with `RENAME_EXCL`. When `preferred` was taken meanwhile,
    /// the next free `base N.md` is used. Returns the name written.
    nonisolated static func createExclusively(_ data: Data, preferred: String, base: String, in folder: URL, fileManager: FileManager) throws -> String {
        let temporary = folder.appendingPathComponent(".msr-note-\(UUID().uuidString).tmp")
        try data.write(to: temporary)
        defer { try? fileManager.removeItem(at: temporary) }
        var tried: Set<String> = []
        var name = preferred
        for _ in 0..<20 {
            if renamex_np(temporary.path, folder.appendingPathComponent(name).path, UInt32(RENAME_EXCL)) == 0 {
                return name
            }
            guard errno == EEXIST else { break }
            tried.insert(name)
            name = NotesFileNameTemplate.uniqueFileName(base: base) { candidate in
                tried.contains(candidate) || fileManager.fileExists(atPath: folder.appendingPathComponent(candidate).path)
            }
        }
        throw CocoaError(.fileWriteFileExists, userInfo: [NSFilePathErrorKey: folder.appendingPathComponent(name).path])
    }

    /// The first 2 KB of `url` (enough for the front matter).
    private static func frontMatter(of url: URL) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { try? handle.close() }
        let data = (try? handle.read(upToCount: 2_048)) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }
}
