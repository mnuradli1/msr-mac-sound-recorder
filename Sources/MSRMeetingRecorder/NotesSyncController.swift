import AppKit
import Foundation
import MSRCore

/// What the notes folder sync tells the app (the view model turns these into
/// a status line or one dismissible notice; never an alert per write).
enum NotesSyncEvent: Equatable {
    /// A note was written (created, updated or renamed).
    case wrote(recordingID: UUID, fileName: String)
    /// The user changed the note in the folder; MSR wrote `copyName` beside it.
    /// Sent once per conflict.
    case conflict(recordingID: UUID, fileName: String, copyName: String)
    /// The note could not be written (folder missing/unmounted, permission…).
    /// Sent once when the sync starts failing, not for every write.
    case failing(NotesSyncFailure)
    /// Writes work again after `failing`.
    case recovered
    /// "Save all existing notes…" progress and result.
    case bulkProgress(done: Int, total: Int)
    case bulkFinished(written: Int, total: Int)
}

/// Why notes cannot be written right now.
enum NotesSyncFailure: Equatable, Sendable {
    /// The folder is missing, unmounted or not a folder (its name).
    case folderUnavailable(String)
    /// Writing failed (permission, disk full…): the system's description.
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
///   kept in a small JSON file, scoped to the folder.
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

        static let bookmarkDefaultsKey = "app.msr.notesFolderBookmark"

        /// The app's configuration. UI scenario/snapshot runs never read or write
        /// the user's notes folder or map: they start without a folder
        /// (`MSR_UI_SNAPSHOT_NOTES_FOLDER` sets one for snapshots).
        static func standard(environment: [String: String] = ProcessInfo.processInfo.environment) -> Configuration {
            let isolated = environment["MSR_UI_SCENARIO"] != nil || environment["MSR_UI_SNAPSHOT_PATH"] != nil
                || environment["XCTestConfigurationFilePath"] != nil
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            return Configuration(
                defaults: .standard,
                bookmarkKey: bookmarkDefaultsKey,
                stateURL: isolated ? nil : support
                    .appendingPathComponent("MSR Meeting Recorder", isDirectory: true)
                    .appendingPathComponent("notes-sync.json"),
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

    /// The notes folder, when one is chosen and its bookmark resolves.
    @Published private(set) var folderURL: URL?
    /// Why the last write failed, while writes keep failing ("needs attention").
    @Published private(set) var attention: NotesSyncFailure?
    @Published private(set) var bulkProgress: BulkProgress?
    /// File name of the most recent note written (Settings shows it).
    @Published private(set) var lastWrittenFileName: String?

    var onEvent: ((NotesSyncEvent) -> Void)?

    private let configuration: Configuration
    private var settings: AppSettings = .default
    private var securityScopedURL: URL?
    private var state = NotesSyncState()
    private var stateLoaded = false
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

    private struct PendingWrite {
        var recording: RecordingItem
        var mode: NotesSyncMode
    }

    init(configuration: Configuration = .standard()) {
        self.configuration = configuration
        if configuration.loadsSavedFolder, let bookmark = configuration.defaults.data(forKey: configuration.bookmarkKey) {
            var stale = false
            if let url = try? URL(resolvingBookmarkData: bookmark, options: [.withSecurityScope], relativeTo: nil, bookmarkDataIsStale: &stale)
                ?? URL(resolvingBookmarkData: bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) {
                if url.startAccessingSecurityScopedResource() { securityScopedURL = url }
                folderURL = url
                if stale, let refreshed = Self.bookmark(for: url) {
                    configuration.defaults.set(refreshed, forKey: configuration.bookmarkKey)
                }
            }
        }
    }

    // MARK: Folder

    /// Uses `url` as the notes folder and saves its bookmark (`persist`).
    /// A different folder starts with an empty recording → note map.
    func setFolder(_ url: URL, persist: Bool = true) {
        securityScopedURL?.stopAccessingSecurityScopedResource()
        securityScopedURL = url.startAccessingSecurityScopedResource() ? url : nil
        folderURL = url
        if persist, let bookmark = Self.bookmark(for: url) {
            configuration.defaults.set(bookmark, forKey: configuration.bookmarkKey)
        }
        loadStateIfNeeded()
        if state.folderPath != url.standardizedFileURL.path {
            state = NotesSyncState(folderPath: url.standardizedFileURL.path)
            saveState()
        }
        failed = [:]
        retryTask?.cancel()
        retryTask = nil
        if attention != nil {
            attention = nil
        }
    }

    func clearFolder(persist: Bool = true) {
        securityScopedURL?.stopAccessingSecurityScopedResource()
        securityScopedURL = nil
        folderURL = nil
        if persist { configuration.defaults.removeObject(forKey: configuration.bookmarkKey) }
        attention = nil
        failed = [:]
    }

    private static func bookmark(for url: URL) -> Data? {
        (try? url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil))
            ?? (try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil))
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

    /// Retries the writes that failed (folder back, permission fixed).
    func retryFailed() {
        guard !failed.isEmpty else { return }
        let writes = failed
        failed = [:]
        for (id, write) in writes where pending[id] == nil && !queue.contains(id) {
            enqueue(id, write)
        }
    }

    /// The note file for `recordingID` in the current folder, when MSR wrote one.
    func noteURL(for recordingID: UUID) -> URL? {
        loadStateIfNeeded()
        guard let folderURL, let record = state.records[recordingID], !record.detached else { return nil }
        return folderURL.appendingPathComponent(record.relativePath)
    }

    func record(for recordingID: UUID) -> NotesSyncRecord? {
        loadStateIfNeeded()
        return state.records[recordingID]
    }

    /// Fires every pending debounce now (tests, walkthrough, app quit).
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
        worker = Task { [weak self] in
            await self?.drainQueue()
        }
    }

    private func drainQueue() async {
        loadStateIfNeeded()
        while !queue.isEmpty {
            let id = queue.removeFirst()
            guard let write = pending.removeValue(forKey: id) else { continue }
            await perform(write)
        }
        worker = nil
        notifyIdleIfNeeded()
    }

    private func notifyIdleIfNeeded() {
        guard isIdle, !idleWaiters.isEmpty else { return }
        let waiters = idleWaiters
        idleWaiters = []
        for waiter in waiters { waiter.resume() }
    }

    private func perform(_ write: PendingWrite) async {
        let id = write.recording.id
        guard let folderURL else {
            finishBulkItem(id, wrote: false)
            return
        }
        let job = NotesWriteJob(
            recording: write.recording,
            folderURL: folderURL,
            mode: write.mode,
            enabled: settings.notesSyncEnabled,
            trigger: settings.notesSyncWhen,
            template: settings.notesFileNameTemplate,
            record: state.records[id],
            otherFileNames: Set(state.records.filter { $0.key != id }.flatMap { [$0.value.relativePath, $0.value.conflictRelativePath].compactMap { $0 } }),
            timeZone: configuration.timeZone
        )
        let outcome = await Task.detached(priority: .utility) { NotesWriter.perform(job) }.value
        apply(outcome, for: write)
    }

    private func apply(_ outcome: NotesWriteOutcome, for write: PendingWrite) {
        let id = write.recording.id
        var wrote = false
        switch outcome {
        case .skipped:
            break
        case .recordingGone:
            break
        case .wrote(let record, let fileName):
            state.records[id] = record
            saveState()
            lastWrittenFileName = fileName
            wrote = true
            onEvent?(.wrote(recordingID: id, fileName: fileName))
        case .detached(let record):
            state.records[id] = record
            saveState()
        case .conflict(let record, let fileName, let copyName, let firstTime):
            state.records[id] = record
            saveState()
            wrote = true
            if firstTime {
                onEvent?(.conflict(recordingID: id, fileName: fileName, copyName: copyName))
            }
        case .failed(let failure):
            failed[id] = write
            let firstFailure = attention == nil
            attention = failure
            if firstFailure { onEvent?(.failing(failure)) }
            scheduleRetry()
        }
        if !outcome.isFailure, failed.isEmpty, attention != nil {
            attention = nil
            retryTask?.cancel()
            retryTask = nil
            onEvent?(.recovered)
        }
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
        if let folderURL, state.folderPath != folderURL.standardizedFileURL.path {
            state = NotesSyncState(folderPath: folderURL.standardizedFileURL.path)
        }
    }

    private func saveState() {
        guard let url = configuration.stateURL, let data = try? JSONEncoder().encode(state) else { return }
        Task.detached(priority: .utility) {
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
}

enum NotesWriteOutcome: Sendable {
    case skipped(NotesSyncSkipReason)
    /// The recording was removed from the library: nothing is written (and its note is kept).
    case recordingGone
    case wrote(NotesSyncRecord, fileName: String)
    case detached(NotesSyncRecord)
    case conflict(NotesSyncRecord, fileName: String, copyName: String, firstTime: Bool)
    case failed(NotesSyncFailure)

    var isFailure: Bool {
        if case .failed = self { return true }
        return false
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

        let record = job.record
        let base = NotesFileNameTemplate.resolve(job.template, title: recording.displayName, date: recording.startedAt, timeZone: job.timeZone)
        let ownName = record.flatMap { $0.detached ? nil : $0.relativePath }
        let desiredName = NotesFileNameTemplate.uniqueFileName(base: base) { name in
            if name == ownName { return false }
            if job.otherFileNames.contains(name) || name == record?.conflictRelativePath { return true }
            return fileManager.fileExists(atPath: folder.appendingPathComponent(name).path)
        }
        let fileState: NotesFileState
        if let record, folderAvailable, let existing = try? Data(contentsOf: folder.appendingPathComponent(record.relativePath)) {
            fileState = .present(hash: MeetingNotesDocument.sha256(existing))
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
            desiredFileName: desiredName
        )
        do {
            switch decision {
            case .skip(let reason):
                return .skipped(reason)
            case .folderUnavailable:
                return .failed(.folderUnavailable(folder.lastPathComponent))
            case .create:
                try data.write(to: folder.appendingPathComponent(desiredName), options: .atomic)
                return .wrote(NotesSyncRecord(relativePath: desiredName, contentHash: newHash), fileName: desiredName)
            case .update(let renameTo):
                var updated = record ?? NotesSyncRecord(relativePath: desiredName, contentHash: newHash)
                if let renameTo {
                    try fileManager.moveItem(
                        at: folder.appendingPathComponent(updated.relativePath),
                        to: folder.appendingPathComponent(renameTo)
                    )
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
                return .detached(updated)
            case .conflict:
                guard var updated = record else { return .skipped(.upToDate) }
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
}
