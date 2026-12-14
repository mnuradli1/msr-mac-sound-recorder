import CryptoKit
import Foundation
import MSRCore

/// Everything the diagnostics bundle reports, captured on the main actor in
/// one go (`AppViewModel.diagnosticsInput()`); the files are read, redacted,
/// zipped and written off the main actor by `DiagnosticsBundle.write(_:to:)`.
///
/// Never part of it: audio, transcript or summary text, API keys or tokens,
/// recording titles (replaced by a short hash of the recording id) and the
/// recordings-folder bookmark. Paths are reduced to `~/…`.
struct DiagnosticsInput: Sendable {
    struct App: Sendable {
        var version: String
        var build: String?
        var commit: String?
    }

    struct HealthItem: Sendable {
        var id: String
        var title: String
        var detail: String
        var severity: String
    }

    struct Recording: Sendable {
        var id: UUID
        var audioURL: URL
        var durationSeconds: TimeInterval
        var hasTranscript: Bool
        var hasSummary: Bool
        var isImported: Bool
        var isRecovered: Bool
        /// "Delete Audio, Keep Notes" removed the audio on purpose (not missing).
        var audioRemoved = false
    }

    var generatedAt: Date
    var app: App
    /// `AppSettings` encoded as JSON; only `allowedSettingsKeys` are copied out.
    var settingsJSON: Data
    var credentialsAvailable: [String: Bool]
    var sessionState: String
    var networkAvailable: Bool
    var setupHealth: [HealthItem]
    var jobs: [TranscriptionJob]
    var recordings: [Recording]
    var statusMessages: [StatusMessageLog.Entry]
    /// Recording titles, file names and storage names to scrub from every text.
    var sensitiveTerms: [String]
    /// Absolute folder paths (recordings, notes) reduced to `<path>/<name>` everywhere.
    var sensitiveFolders: [String] = []
    var crashLogFolder: URL
    var homeDirectory: String
}

enum DiagnosticsBundle {
    static let maxJobs = 50
    static let maxCrashLogs = 10
    static let maxCrashLogBytes = 256 * 1024

    /// Settings copied into `summary.json`. An allowlist, so fields added
    /// later (and the folder bookmark, the microphone UID) stay out.
    static let allowedSettingsKeys: [String] = [
        "provider", "preferredSource", "sortOrder", "silenceThreshold", "playbackSpeed", "theme", "language",
        "compressUploads", "autoTitle", "autoTranscribe", "autoSummarize", "summaryProvider",
        "transcriptionLanguage", "rememberCredentials", "showMenuBarControl", "showMenuBarTimer",
        "globalShortcutEnabled", "localAPIEnabled", "windowWidth", "windowHeight",
        "hasCompletedOnboarding", "automaticUpdateCheck", "audioRetentionDays", "recordingQuality",
        "sortOrderExtended", "languageExtended"
    ]

    /// Builds the archive and writes it atomically to `destination`.
    /// - Returns: the entry names, in archive order.
    @discardableResult
    nonisolated static func write(_ input: DiagnosticsInput, to destination: URL) async throws -> [String] {
        try await Task.detached(priority: .utility) {
            let (data, names) = try makeArchive(input)
            try data.write(to: destination, options: .atomic)
            return names
        }.value
    }

    nonisolated static func makeArchive(_ input: DiagnosticsInput) throws -> (Data, [String]) {
        let entries = makeEntries(input)
        var writer = ZipArchiveWriter(modifiedAt: input.generatedAt)
        for entry in entries {
            try writer.addEntry(entry.name, data: entry.data)
        }
        return (try writer.finalized(), entries.map(\.name))
    }

    nonisolated static func makeEntries(_ input: DiagnosticsInput) -> [(name: String, data: Data)] {
        let scrub = Scrubber(terms: input.sensitiveTerms, folders: input.sensitiveFolders, home: input.homeDirectory)
        var entries: [(name: String, data: Data)] = [
            ("summary.json", json(summary(input, scrub: scrub))),
            ("setup-health.json", json(setupHealth(input, scrub: scrub))),
            ("jobs.json", json(jobs(input, scrub: scrub))),
            ("library.json", json(library(input))),
            ("status-messages.json", json(statusMessages(input, scrub: scrub)))
        ]
        for log in crashLogs(in: input.crashLogFolder) {
            let text = String(decoding: log.data, as: UTF8.self)
            // Old logs may quote titles that no longer exist: quoted text goes too.
            entries.append(("crash-logs/\(log.name)", Data(scrub.logLine(text).utf8)))
        }
        return entries
    }

    /// The first 10 hex digits of SHA-256(recording id): stable across
    /// exports, says nothing about the title.
    nonisolated static func recordingHash(_ id: UUID) -> String {
        let digest = SHA256.hash(data: Data(id.uuidString.lowercased().utf8))
        return digest.prefix(5).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Entries

    private struct Scrubber: Sendable {
        let terms: [String]
        let folders: [String]
        let home: String

        init(terms: [String], folders: [String], home: String) {
            self.terms = DiagnosticsRedactor.normalizedTerms(DiagnosticsRedactor.expandedTerms(terms))
            self.folders = folders
            self.home = home
        }

        func callAsFunction(_ value: String) -> String {
            DiagnosticsRedactor.redact(value, terms: terms, folders: folders, homeDirectory: home)
        }

        /// Status and crash-log text: also every quoted string.
        func logLine(_ value: String) -> String {
            DiagnosticsRedactor.redactQuoted(callAsFunction(value))
        }
    }

    private nonisolated static func summary(_ input: DiagnosticsInput, scrub: Scrubber) -> [String: Any] {
        var settings: [String: Any] = [:]
        if let all = try? JSONSerialization.jsonObject(with: input.settingsJSON) as? [String: Any] {
            for key in allowedSettingsKeys {
                if let value = all[key] { settings[key] = value }
            }
            settings["customRecordingsFolder"] = (all["recordingsFolderPath"] as? String).map { !$0.isEmpty } ?? false
            if let path = all["recordingsFolderPath"] as? String, !path.isEmpty {
                settings["recordingsFolderPath"] = scrub(path)
            }
            settings["microphoneSelected"] = (all["microphoneDeviceID"] as? String).map { !$0.isEmpty } ?? false
            // How many apps are excluded from system audio, not which.
            settings["excludedSystemAudioAppCount"] = (all["excludedSystemAudioBundleIDs"] as? [Any])?.count ?? 0
        }
        let os = ProcessInfo.processInfo.operatingSystemVersion
        return [
            "format": "msr-diagnostics/1",
            "generatedAt": iso(input.generatedAt),
            "app": [
                "version": input.app.version,
                "build": input.app.build ?? NSNull(),
                "commit": input.app.commit ?? NSNull()
            ] as [String: Any],
            "system": [
                "macOS": "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)",
                "macOSDescription": ProcessInfo.processInfo.operatingSystemVersionString,
                "hardwareModel": sysctlString("hw.model") ?? "unknown",
                "architecture": architecture,
                "processorCount": ProcessInfo.processInfo.processorCount,
                "physicalMemoryGB": Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824,
                "locale": Locale.current.identifier,
                "preferredLanguages": Locale.preferredLanguages,
                "timeZoneOffsetSeconds": TimeZone.current.secondsFromGMT()
            ] as [String: Any],
            "settings": settings,
            "credentialsAvailable": input.credentialsAvailable,
            "sessionState": scrub(input.sessionState),
            "networkAvailable": input.networkAvailable
        ]
    }

    private nonisolated static func setupHealth(_ input: DiagnosticsInput, scrub: Scrubber) -> [[String: Any]] {
        input.setupHealth.map { item in
            ["id": item.id, "title": item.title, "detail": scrub(item.detail), "severity": item.severity]
        }
    }

    private nonisolated static func jobs(_ input: DiagnosticsInput, scrub: Scrubber) -> [[String: Any]] {
        let recent = input.jobs.sorted { $0.updatedAt > $1.updatedAt }.prefix(maxJobs)
        return recent.map { job in
            var entry: [String: Any] = [
                "recording": recordingHash(job.recordingID),
                "status": job.status.rawValue,
                "provider": job.provider.rawValue,
                "origin": job.origin.rawValue,
                "attemptCount": job.attemptCount,
                "automaticRetryCount": job.automaticRetryCount,
                "uncountedRetryCount": job.uncountedRetryCount,
                "queuedAt": iso(job.queuedAt),
                "startedAt": iso(job.startedAt),
                "updatedAt": iso(job.updatedAt),
                "replacingExistingTranscript": job.replacingExistingTranscript,
                "trimmed": job.trimStartSeconds != nil || job.trimEndSeconds != nil,
                "usedUncompressedAudioFallback": job.usedUncompressedAudioFallback,
                "autoTitleRequested": job.autoTitleRequested,
                "autoSummarizeRequested": job.autoSummarizeRequested,
                "audioExtension": (job.audioFileName as NSString).pathExtension.lowercased()
            ]
            if let completedAt = job.completedAt { entry["completedAt"] = iso(completedAt) }
            if let nextAttemptAt = job.nextAttemptAt { entry["nextAttemptAt"] = iso(nextAttemptAt) }
            if let kind = job.lastFailureKind { entry["lastFailureKind"] = kind }
            if let uploadStartedAt = job.uploadStartedAt { entry["uploadStartedAt"] = iso(uploadStartedAt) }
            if let uploadCompletedAt = job.uploadCompletedAt { entry["uploadCompletedAt"] = iso(uploadCompletedAt) }
            if let message = job.errorMessage { entry["errorMessage"] = scrub(message) }
            if let warning = job.audioPreparationWarning { entry["audioPreparationWarning"] = scrub(warning) }
            if let bytes = job.preparedBytes { entry["preparedBytes"] = bytes }
            if let language = job.languageCode { entry["languageCode"] = language }
            return entry
        }
    }

    private nonisolated static func library(_ input: DiagnosticsInput) -> [String: Any] {
        var audioBytes: Int64 = 0
        var missingAudio = 0
        var audioRemoved = 0
        var extensions: [String: Int] = [:]
        for recording in input.recordings {
            if recording.audioRemoved {
                audioRemoved += 1
                continue
            }
            let size = (try? recording.audioURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
            if let size { audioBytes += Int64(size) } else { missingAudio += 1 }
            extensions[recording.audioURL.pathExtension.lowercased(), default: 0] += 1
        }
        var jobsByStatus: [String: Int] = [:]
        for job in input.jobs { jobsByStatus[job.status.rawValue, default: 0] += 1 }
        let duration = input.recordings.reduce(0) { $0 + $1.durationSeconds }
        return [
            "recordingCount": input.recordings.count,
            "totalDurationSeconds": duration.rounded(),
            "totalAudioBytes": audioBytes,
            "missingAudioFiles": missingAudio,
            "audioRemoved": audioRemoved,
            "audioFormats": extensions,
            "withTranscript": input.recordings.filter(\.hasTranscript).count,
            "withSummary": input.recordings.filter(\.hasSummary).count,
            "imported": input.recordings.filter(\.isImported).count,
            "recovered": input.recordings.filter(\.isRecovered).count,
            "transcriptionJobs": input.jobs.count,
            "transcriptionJobsByStatus": jobsByStatus
        ]
    }

    private nonisolated static func statusMessages(_ input: DiagnosticsInput, scrub: Scrubber) -> [[String: Any]] {
        input.statusMessages.map { ["at": iso($0.date), "message": scrub.logLine($0.message)] }
    }

    /// The newest `maxCrashLogs` `.log` files, each cut to `maxCrashLogBytes`.
    nonisolated static func crashLogs(in folder: URL) -> [(name: String, data: Data)] {
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        let logs = urls.filter { $0.pathExtension == "log" }.sorted {
            let lhs = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let rhs = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return lhs > rhs
        }
        return logs.prefix(maxCrashLogs).compactMap { url in
            guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
            defer { try? handle.close() }
            let data: Data = (try? handle.read(upToCount: maxCrashLogBytes)) ?? Data()
            return (url.lastPathComponent, data)
        }
    }

    // MARK: Helpers

    private nonisolated static func json(_ object: Any) -> Data {
        (try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]))
            ?? Data("{}".utf8)
    }

    private nonisolated static func iso(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    private nonisolated static func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }

    private nonisolated static var architecture: String {
        #if arch(arm64)
        return "arm64"
        #else
        return "x86_64"
        #endif
    }
}
