import AppKit
import Combine
import Foundation
import MSRCore
import MSRServices

/// The update-check banner: "MSR 1.5A is available" with Download and
/// Release notes, "You're up to date", or why the check failed.
struct UpdateNotice: Equatable, Identifiable {
    let id = UUID()
    var severity: AppNoticeSeverity
    var message: String
    var downloadURL: URL?
    var releaseNotesURL: URL?
}

/// The last ~200 status-bar messages with their time, in memory only (never
/// persisted), for the diagnostics bundle.
struct StatusMessageLog {
    struct Entry: Equatable, Sendable {
        var date: Date
        var message: String
    }

    let capacity: Int
    private(set) var entries: [Entry] = []

    init(capacity: Int = 200) {
        self.capacity = max(1, capacity)
    }

    mutating func append(_ message: String, at date: Date = Date()) {
        entries.append(Entry(date: date, message: message))
        if entries.count > capacity {
            entries.removeFirst(entries.count - capacity)
        }
    }
}

/// 1.5 distribution features owned by `AppViewModel` (`viewModel.distribution`):
/// the GitHub update check, the status-message ring buffer and the
/// diagnostics export state. Views that show its state observe it directly.
@MainActor
final class DistributionController: ObservableObject {
    /// Key of the last automatic check in `UserDefaults` (not in `AppSettings`).
    static let lastUpdateCheckKey = "lastUpdateCheckAt"
    static let automaticCheckInterval: TimeInterval = 24 * 60 * 60

    @Published var updateNotice: UpdateNotice?
    @Published private(set) var isCheckingForUpdates = false
    /// One-line result of the last check, for Settings → Advanced.
    @Published var lastUpdateResult: String?
    @Published private(set) var isExportingDiagnostics = false

    /// Test/walkthrough seam: when set, checks return this instead of asking GitHub.
    var updateOutcomeOverride: Result<UpdateCheckOutcome, UpdateCheckError>?
    var checker: UpdateChecker
    let defaults: UserDefaults
    var now: () -> Date
    var openURL: (URL) -> Void
    /// The running version (`CFBundleShortVersionString`, `development` for `swift run`).
    let currentVersion: String
    let buildNumber: String?
    /// `MSRGitCommit` in Info.plist, when the packager recorded it.
    let commit: String?

    private(set) var statusLog = StatusMessageLog()
    /// Every recording title and file name seen in this run (also after a
    /// rename or delete), so the diagnostics bundle can scrub them from the
    /// status messages logged while they were current.
    private(set) var seenRecordingTerms: Set<String> = []
    private var statusCancellable: AnyCancellable?
    private var recordingsCancellable: AnyCancellable?
    private var updateTask: Task<Void, Never>?

    init(
        checker: UpdateChecker = UpdateChecker(),
        defaults: UserDefaults = .standard,
        bundle: Bundle = .main,
        now: @escaping () -> Date = Date.init,
        openURL: @escaping (URL) -> Void = { NSWorkspace.shared.open($0) }
    ) {
        self.checker = checker
        self.defaults = defaults
        self.now = now
        self.openURL = openURL
        currentVersion = (bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
            .flatMap { $0.isEmpty ? nil : $0 } ?? "development"
        buildNumber = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        commit = bundle.object(forInfoDictionaryKey: "MSRGitCommit") as? String
    }

    /// Starts recording status-bar messages and the recording names they may
    /// mention (idempotent).
    func attach(statusMessages: Published<String>.Publisher, recordings: Published<[RecordingItem]>.Publisher) {
        guard statusCancellable == nil else { return }
        statusCancellable = statusMessages
            .removeDuplicates()
            .sink { [weak self] message in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.statusLog.append(message, at: self.now())
                }
            }
        recordingsCancellable = recordings.sink { [weak self] items in
            MainActor.assumeIsolated {
                self?.noteRecordings(items)
            }
        }
    }

    func noteRecordings(_ items: [RecordingItem]) {
        for item in items {
            seenRecordingTerms.formUnion(Self.sensitiveTerms(for: item))
        }
    }

    /// A recording's title, storage name, audio file name (with and without
    /// extension), and its speakers' labels and display names.
    nonisolated static func sensitiveTerms(for recording: RecordingItem) -> [String] {
        let audio = recording.metadata.audioFileName
        var terms: [String] = [recording.displayName, recording.storageBaseName, audio, (audio as NSString).deletingPathExtension]
        for (label, name) in recording.speakerNames {
            terms.append(label)
            terms.append(name)
        }
        return terms
    }

    /// An imported file's name (with and without extension), kept for this
    /// session: the status log names it before (or without) a recording.
    func noteImportedFile(_ url: URL) {
        seenRecordingTerms.formUnion([url.lastPathComponent, url.deletingPathExtension().lastPathComponent])
    }

    func recordStatus(_ message: String) {
        statusLog.append(message, at: now())
    }

    // MARK: Update check

    var lastUpdateCheckAt: Date? {
        defaults.object(forKey: Self.lastUpdateCheckKey) as? Date
    }

    /// Whether an automatic check is due: enabled, not a scenario/snapshot/test
    /// host, and the last automatic check is at least 24 h old.
    func automaticCheckIsDue(enabled: Bool, isolatedHost: Bool, environment: [String: String]) -> Bool {
        guard enabled, !isolatedHost else { return false }
        if environment["MSR_UI_SCENARIO"]?.isEmpty == false { return false }
        if environment["MSR_UI_SNAPSHOT_PATH"]?.isEmpty == false { return false }
        guard let last = lastUpdateCheckAt else { return true }
        return now().timeIntervalSince(last) >= Self.automaticCheckInterval
    }

    /// Runs one check (the stub when `updateOutcomeOverride` is set).
    func fetchOutcome() async -> Result<UpdateCheckOutcome, UpdateCheckError>? {
        if let updateOutcomeOverride { return updateOutcomeOverride }
        isCheckingForUpdates = true
        defer { isCheckingForUpdates = false }
        let checker = checker
        let version = currentVersion
        do {
            return .success(try await checker.check(currentVersion: version))
        } catch let error as UpdateCheckError {
            return .failure(error)
        } catch is CancellationError {
            return nil
        } catch {
            return .failure(.network(String(describing: type(of: error))))
        }
    }

    func markAutomaticCheck() {
        defaults.set(now(), forKey: Self.lastUpdateCheckKey)
    }

    /// Replaces a running check (a second "Check now" cancels the first).
    func run(_ body: @escaping @MainActor @Sendable () async -> Void) {
        updateTask?.cancel()
        updateTask = Task { @MainActor in await body() }
    }

    func waitForRunningCheck() async {
        await updateTask?.value
    }

    func dismissUpdateNotice() {
        updateNotice = nil
    }

    func openDownload() {
        guard let url = updateNotice?.downloadURL else { return }
        openURL(url)
    }

    func openReleaseNotes() {
        guard let url = updateNotice?.releaseNotesURL else { return }
        openURL(url)
    }

    // MARK: Diagnostics

    func beginDiagnosticsExport() -> Bool {
        guard !isExportingDiagnostics else { return false }
        isExportingDiagnostics = true
        return true
    }

    func endDiagnosticsExport() {
        isExportingDiagnostics = false
    }
}
