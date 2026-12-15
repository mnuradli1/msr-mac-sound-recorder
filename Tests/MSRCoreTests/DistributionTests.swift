import Foundation
import Testing
import MSRCore
import MSRServices
@testable import MSRMeetingRecorder

// MARK: - AppVersion

@Suite("App version ordering")
struct AppVersionTests {
    @Test func parsesTheProjectScheme() throws {
        let version = try #require(AppVersion("1.4B"))
        #expect(version.components == [1, 4])
        #expect(version.letter == "B")
        #expect(version.description == "1.4B")
        #expect(AppVersion("v1.5A")?.description == "1.5A")
        #expect(AppVersion("V1.5a")?.description == "1.5A")
        #expect(AppVersion(" 1.0.0 ")?.components == [1, 0, 0])
        #expect(AppVersion("2")?.components == [2])
    }

    @Test func ordersLettersAfterNumbers() throws {
        func v(_ string: String) throws -> AppVersion { try #require(AppVersion(string)) }
        #expect(try v("1.4B") > v("1.4A"))
        #expect(try v("1.5A") > v("1.4B"))
        #expect(try v("1.10A") > v("1.9B"))
        #expect(try v("v1.4B") == v("1.4B"))
        #expect(try v("1.4b") == v("1.4B"))
        #expect(try v("1.4") < v("1.4A"))
        #expect(try v("1.4") == v("1.4.0"))
        #expect(try v("1.4.1") > v("1.4"))
        #expect(try v("1.0.0") < v("1.4A"))
        #expect(try v("2.0") > v("1.99Z"))
        #expect(try !(v("1.4A") < v("1.4A")))
        #expect(Set([try v("1.4"), try v("1.4.0")]).count == 1)
    }

    @Test func rejectsMalformedVersions() {
        for malformed in ["", "v", "V", "abc", "1..2", ".1", "1.", "1.4AB", "1.5-beta", "1.4 B", "v-1.4", "1.a4", "development", "１.４"] {
            #expect(AppVersion(malformed) == nil, "\(malformed) should not parse")
        }
    }
}

// MARK: - UpdateChecker

@Suite("GitHub update check")
struct UpdateCheckerTests {
    static func releaseJSON(tag: String, dmg: Bool = true) -> Data {
        var assets: [[String: String]] = [[
            "name": "MSR-Meeting-Recorder-\(tag)-app.zip",
            "browser_download_url": "https://github.com/mnuradli1/msr-mac-sound-recorder/releases/download/\(tag)/MSR-app.zip"
        ]]
        if dmg {
            assets.append([
                "name": "MSR-Meeting-Recorder-\(tag).dmg",
                "browser_download_url": "https://github.com/mnuradli1/msr-mac-sound-recorder/releases/download/\(tag)/MSR.dmg"
            ])
        }
        let object: [String: Any] = [
            "tag_name": tag,
            "html_url": "https://github.com/mnuradli1/msr-mac-sound-recorder/releases/tag/\(tag)",
            "body": "## What's Changed\n* things",
            "assets": assets
        ]
        return try! JSONSerialization.data(withJSONObject: object)
    }

    @Test func newerReleaseIsAvailableWithTheDMG() async throws {
        let stub = UpdateStub(.ok(Self.releaseJSON(tag: "v1.5A")))
        let outcome = try await stub.checker.check(currentVersion: "1.4B")
        guard case let .updateAvailable(current, latest) = outcome else {
            Issue.record("expected updateAvailable, got \(outcome)")
            return
        }
        #expect(current == "1.4B")
        #expect(latest.displayVersion == "1.5A")
        #expect(latest.dmgURL?.lastPathComponent == "MSR.dmg")
        #expect(latest.downloadURL == latest.dmgURL)
        #expect(latest.htmlURL.absoluteString == "https://github.com/mnuradli1/msr-mac-sound-recorder/releases/tag/v1.5A")
        #expect(latest.notes.contains("What's Changed"))
        let request = try #require(stub.lastRequest)
        #expect(request.value(forHTTPHeaderField: "Accept") == "application/vnd.github+json")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(request.httpMethod == "GET")
        #expect(request.timeoutInterval == 10)
    }

    @Test func sameVersionIsUpToDate() async throws {
        let stub = UpdateStub(.ok(Self.releaseJSON(tag: "v1.4B")))
        let outcome = try await stub.checker.check(currentVersion: "1.4B")
        #expect(outcome == .upToDate(current: "1.4B", latest: outcome.latest))
    }

    @Test func olderReleaseIsUpToDate() async throws {
        let stub = UpdateStub(.ok(Self.releaseJSON(tag: "v1.4A")))
        let outcome = try await stub.checker.check(currentVersion: "1.4B")
        guard case .upToDate = outcome else {
            Issue.record("expected upToDate, got \(outcome)")
            return
        }
    }

    @Test func developmentBuildCannotBeCompared() async throws {
        let stub = UpdateStub(.ok(Self.releaseJSON(tag: "v1.5A")))
        let outcome = try await stub.checker.check(currentVersion: "development")
        guard case .currentVersionUnknown(current: "development", _) = outcome else {
            Issue.record("expected currentVersionUnknown, got \(outcome)")
            return
        }
    }

    @Test func releaseWithoutDMGFallsBackToTheReleasePage() async throws {
        let stub = UpdateStub(.ok(Self.releaseJSON(tag: "v1.5A", dmg: false)))
        let release = try await stub.checker.latestRelease()
        #expect(release.dmgURL == nil)
        #expect(release.downloadURL == release.htmlURL)
    }

    @Test func malformedJSONFails() async {
        for body in [Data("not json".utf8), Data(#"{"tag_name":""}"#.utf8), Data(#"{"html_url":"https://x"}"#.utf8)] {
            let stub = UpdateStub(.ok(body))
            await #expect(throws: UpdateCheckError.malformedResponse) {
                _ = try await stub.checker.check(currentVersion: "1.4B")
            }
        }
    }

    @Test func rateLimitIsReported() async {
        let stub = UpdateStub(.status(403, Data(#"{"message":"API rate limit exceeded"}"#.utf8)))
        await #expect(throws: UpdateCheckError.rateLimited) {
            _ = try await stub.checker.check(currentVersion: "1.4B")
        }
    }

    @Test func notFoundMeansReleasesAreNotPublic() async {
        let stub = UpdateStub(.status(404, Data(#"{"message":"Not Found"}"#.utf8)))
        await #expect(throws: UpdateCheckError.releasesNotPublic) {
            _ = try await stub.checker.check(currentVersion: "1.4B")
        }
    }

    @Test func serverErrorKeepsTheStatus() async {
        let stub = UpdateStub(.status(502, Data()))
        await #expect(throws: UpdateCheckError.httpStatus(502)) {
            _ = try await stub.checker.check(currentVersion: "1.4B")
        }
    }

    @Test func networkErrorIsReported() async {
        let stub = UpdateStub(.failure(.notConnectedToInternet))
        await #expect(throws: UpdateCheckError.network("offline")) {
            _ = try await stub.checker.check(currentVersion: "1.4B")
        }
    }
}

// MARK: - Update notices and the automatic check

@MainActor
@Suite("Update check in the app")
struct UpdateCheckAppTests {
    private func makeModel() -> AppViewModel {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("msr-update-\(UUID().uuidString)")
        let model = AppViewModel(recordingsFolderOverride: folder)
        model.settingsPersistenceSuspended = true
        model.settings.language = .english
        return model
    }

    private func release(_ tag: String) -> ReleaseInfo {
        ReleaseInfo(
            tagName: tag,
            htmlURL: URL(string: "https://github.com/mnuradli1/msr-mac-sound-recorder/releases/tag/\(tag)")!,
            dmgURL: URL(string: "https://github.com/mnuradli1/msr-mac-sound-recorder/releases/download/\(tag)/MSR.dmg")!
        )
    }

    @Test func userInitiatedCheckReportsEveryOutcome() async {
        let model = makeModel()
        model.distribution.updateOutcomeOverride = .success(.upToDate(current: "1.4B", latest: release("v1.4B")))
        await model.checkForUpdates(userInitiated: true)
        #expect(model.distribution.updateNotice?.message == "You're up to date (MSR 1.4B).")
        #expect(model.distribution.updateNotice?.downloadURL == nil)
        #expect(model.statusMessage == "You're up to date (MSR 1.4B).")

        model.distribution.updateOutcomeOverride = .success(.updateAvailable(current: "1.4B", latest: release("v1.5A")))
        await model.checkForUpdates(userInitiated: true)
        #expect(model.distribution.updateNotice?.message == "MSR 1.5A is available (you have 1.4B).")
        #expect(model.distribution.updateNotice?.downloadURL?.lastPathComponent == "MSR.dmg")
        #expect(model.distribution.updateNotice?.releaseNotesURL?.lastPathComponent == "v1.5A")

        model.distribution.updateOutcomeOverride = .failure(.releasesNotPublic)
        await model.checkForUpdates(userInitiated: true)
        #expect(model.distribution.updateNotice?.message == "Update check failed: Releases are not public, so updates cannot be checked.")
        #expect(model.distribution.updateNotice?.severity == .warning)
    }

    @Test func automaticCheckIsSilentUnlessANewerVersionExists() async {
        let model = makeModel()
        for result: Result<UpdateCheckOutcome, UpdateCheckError> in [
            .success(.upToDate(current: "1.4B", latest: release("v1.4B"))),
            .success(.currentVersionUnknown(current: "development", latest: release("v1.5A"))),
            .failure(.rateLimited),
            .failure(.network("offline"))
        ] {
            model.distribution.updateOutcomeOverride = result
            await model.checkForUpdates(userInitiated: false)
            #expect(model.distribution.updateNotice == nil)
        }
        model.distribution.updateOutcomeOverride = .success(.updateAvailable(current: "1.4B", latest: release("v1.5A")))
        await model.checkForUpdates(userInitiated: false)
        #expect(model.distribution.updateNotice?.message == "MSR 1.5A is available (you have 1.4B).")
        model.distribution.dismissUpdateNotice()
        #expect(model.distribution.updateNotice == nil)
    }

    @Test func downloadAndReleaseNotesOpenTheirURLs() async {
        let model = makeModel()
        var opened: [URL] = []
        model.distribution.openURL = { opened.append($0) }
        model.distribution.updateOutcomeOverride = .success(.updateAvailable(current: "1.4B", latest: release("v1.5A")))
        await model.checkForUpdates(userInitiated: true)
        model.distribution.openDownload()
        model.distribution.openReleaseNotes()
        #expect(opened.map(\.lastPathComponent) == ["MSR.dmg", "v1.5A"])
    }

    @Test func automaticCheckRunsAtMostOncePerDayAndNeverInScenarios() throws {
        let suite = "msr-update-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        let controller = DistributionController(defaults: defaults, now: { clock })
        #expect(!AppSettings.default.automaticUpdateCheck)
        #expect(!controller.automaticCheckIsDue(enabled: false, isolatedHost: false, environment: [:]))
        #expect(controller.automaticCheckIsDue(enabled: true, isolatedHost: false, environment: [:]))
        #expect(!controller.automaticCheckIsDue(enabled: true, isolatedHost: true, environment: [:]))
        #expect(!controller.automaticCheckIsDue(enabled: true, isolatedHost: false, environment: ["MSR_UI_SCENARIO": "ui-walkthrough"]))
        #expect(!controller.automaticCheckIsDue(enabled: true, isolatedHost: false, environment: ["MSR_UI_SNAPSHOT_PATH": "/tmp/x.png"]))
        controller.markAutomaticCheck()
        #expect(defaults.object(forKey: DistributionController.lastUpdateCheckKey) as? Date == clock)
        clock = clock.addingTimeInterval(23 * 3600)
        #expect(!controller.automaticCheckIsDue(enabled: true, isolatedHost: false, environment: [:]))
        clock = clock.addingTimeInterval(3600)
        #expect(controller.automaticCheckIsDue(enabled: true, isolatedHost: false, environment: [:]))
    }

    @Test func settingDecodesAsOffAndRoundTrips() throws {
        let legacy = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"provider":"elevenlabs"}"#.utf8))
        #expect(!legacy.automaticUpdateCheck)
        var settings = AppSettings.default
        settings.automaticUpdateCheck = true
        let decoded = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        #expect(decoded.automaticUpdateCheck)
    }
}

// MARK: - Diagnostics

@Suite("Diagnostics bundle")
struct DiagnosticsBundleTests {
    static let title = "Quarterly Budget Review with Acme"
    static let home = "/Users/jane.doe"
    static let secrets = [
        "sk-proj-AbCdEfGhIjKlMnOpQrStUv123456",
        "sk_live_51HxYzAbCdEfGh12345678",
        "sk_9f8e7d6c5b4a39281706"
    ]

    @Test func redactorRemovesSecretsPathsAndTitles() {
        let text = """
        Bearer eyJhbGciOiJIUzI1NiJ9.payload.sig failed for \(Self.secrets[0]); key=\(Self.secrets[1]) \
        xi-api-key: \(Self.secrets[2]) at \(Self.home)/Music/MSR Recordings/\(Self.title).m4a \
        and /Users/someone.else/Library — Recording saved: \(Self.title.uppercased())
        """
        let redacted = DiagnosticsRedactor.redact(text, terms: [Self.title, "ab"], homeDirectory: Self.home)
        for secret in Self.secrets { #expect(!redacted.contains(secret)) }
        #expect(!redacted.contains("eyJhbGciOiJIUzI1NiJ9"))
        #expect(!redacted.contains("Bearer eyJ"))
        #expect(!redacted.contains("jane.doe"))
        #expect(!redacted.contains("someone.else"))
        #expect(!redacted.localizedCaseInsensitiveContains(Self.title))
        #expect(redacted.contains("~/Music/MSR Recordings/[recording].m4a"))
        // The account name outside a /Users/ prefix (temporary folders, other volumes).
        let elsewhere = DiagnosticsRedactor.redact(
            "/private/tmp/claude-501/-Users-jane.doe-Documents/x and /Volumes/Backup/Jane.Doe/MSR",
            homeDirectory: Self.home
        )
        #expect(!elsewhere.localizedCaseInsensitiveContains("jane.doe"))
        #expect(elsewhere.contains("-Users-[user]-Documents"))
        // Terms under three characters are ignored, so ordinary words survive.
        #expect(redacted.contains("failed"))
    }

    /// Every piece of input that could carry a secret, a home path or a title
    /// is fed in; nothing of them may come out in any entry.
    @Test func bundleContainsNoSecretsPathsOrTitles() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let entries = DiagnosticsBundle.makeEntries(fixture.input)
        let names = entries.map(\.name)
        #expect(names.prefix(5) == ["summary.json", "setup-health.json", "jobs.json", "library.json", "status-messages.json"])
        #expect(names.contains("crash-logs/msr-crash.log"))
        let everything = entries.map { String(decoding: $0.data, as: UTF8.self) }.joined(separator: "\n")
        for secret in Self.secrets { #expect(!everything.contains(secret), "\(secret) leaked") }
        #expect(!everything.contains("Bearer abc"))
        #expect(!everything.contains("jane.doe"))
        #expect(!everything.contains(fixture.realHomeName), "home folder name leaked")
        #expect(!everything.localizedCaseInsensitiveContains(Self.title))
        #expect(!everything.contains("Transcript text that must never appear"))
        #expect(!everything.contains("bookmark-bytes"))
        #expect(!everything.contains("BuiltInMicrophoneDevice"))

        let jobs = try #require(JSONSerialization.jsonObject(with: entries[2].data) as? [[String: Any]])
        #expect(jobs.count == DiagnosticsBundle.maxJobs)
        #expect(jobs.first?["recording"] as? String == DiagnosticsBundle.recordingHash(fixture.recordingID))
        #expect((jobs.first?["recording"] as? String)?.count == 10)
        #expect(jobs.first?["status"] as? String == "failed")
        #expect(jobs.first?["lastFailureKind"] as? String == "network")
        // The 1.4B retry and upload-checkpoint fields.
        #expect(jobs.first?["automaticRetryCount"] as? Int == 2)
        #expect(jobs.first?["uncountedRetryCount"] as? Int == 1)
        #expect(jobs.first?["preparedBytes"] as? Int == 1_000)
        #expect(jobs.first?["uploadStartedAt"] as? String != nil)
        #expect(jobs.first?["uploadCompletedAt"] as? String != nil)
        #expect(jobs.first?["recordingName"] == nil)
        let library = try #require(JSONSerialization.jsonObject(with: entries[3].data) as? [String: Any])
        #expect(library["recordingCount"] as? Int == 1)
        #expect(library["totalAudioBytes"] as? Int == 4)
        let summary = try #require(JSONSerialization.jsonObject(with: entries[0].data) as? [String: Any])
        let settings = try #require(summary["settings"] as? [String: Any])
        #expect(settings["recordingsFolderBookmark"] == nil)
        #expect(settings["microphoneDeviceID"] == nil)
        #expect(settings["microphoneSelected"] as? Bool == true)
        #expect((settings["recordingsFolderPath"] as? String)?.hasPrefix("~/") == true)
        #expect((summary["app"] as? [String: Any])?["version"] as? String == "1.4B")
    }

    @Test func zipPassesUnzipTestAndListsTheEntries() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let zip = fixture.folder.appendingPathComponent("diagnostics.zip")
        let names = try await DiagnosticsBundle.write(fixture.input, to: zip)
        #expect(names.contains("summary.json"))
        let test = try run("/usr/bin/unzip", ["-t", zip.path])
        #expect(test.status == 0, "unzip -t: \(test.output)")
        #expect(test.output.contains("No errors detected"))
        let list = try run("/usr/bin/unzip", ["-Z1", zip.path])
        let listed = list.output.split(separator: "\n").map(String.init)
        #expect(listed == names)
        for expected in ["summary.json", "setup-health.json", "jobs.json", "library.json", "status-messages.json", "crash-logs/msr-crash.log"] {
            #expect(listed.contains(expected), "\(expected) missing")
        }
    }

    @Test func statusLogKeepsTheLastMessages() {
        var log = StatusMessageLog(capacity: 200)
        for index in 0..<250 { log.append("message \(index)") }
        #expect(log.entries.count == 200)
        #expect(log.entries.first?.message == "message 50")
        #expect(log.entries.last?.message == "message 249")
    }

    /// A title named in a status message is scrubbed even after the recording
    /// was renamed or deleted (it is no longer in the library at export time).
    @MainActor
    @Test func titlesOfRenamedAndDeletedRecordingsDoNotSurviveInStatusMessages() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let library = fixture.folder.appendingPathComponent("library", isDirectory: true)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        let clip = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/meeting-en.m4a")
        let capture = library.appendingPathComponent("capture.m4a")
        try FileManager.default.copyItem(at: clip, to: capture)
        let renamedTitle = "Merger talks with Globex"
        _ = try RecordingLibrary(folderURL: library).finishRecording(
            temporaryAudioURL: capture, requestedName: renamedTitle, source: .microphone,
            startedAt: Date(timeIntervalSince1970: 10), endedAt: Date(timeIntervalSince1970: 20)
        )
        let model = AppViewModel(recorder: FileReplayRecorder(clipURL: clip), recordingsFolderOverride: library)
        model.settingsPersistenceSuspended = true
        model.settings.language = .english
        model.startDistributionServices(isolatedHost: true)
        model.loadRecordings()
        let recording = try #require(model.recordings.first)
        #expect(recording.displayName == renamedTitle)
        model.statusMessage = "Showing \(recording.displayName) in Finder"
        model.delete(recording)
        #expect(model.recordings.isEmpty)

        let zip = fixture.folder.appendingPathComponent("deleted.zip")
        try await model.exportDiagnostics(to: zip, crashLogFolder: fixture.crashFolder)
        let entries = DiagnosticsBundle.makeEntries(model.diagnosticsInput(crashLogFolder: fixture.crashFolder))
        let status = String(decoding: try #require(entries.first { $0.name == "status-messages.json" }).data, as: UTF8.self)
        #expect(status.contains("[recording]"))
        let everything = entries.map { String(decoding: $0.data, as: UTF8.self) }.joined()
        #expect(!everything.localizedCaseInsensitiveContains(renamedTitle))
        #expect(!everything.localizedCaseInsensitiveContains("Globex"))
    }

    @MainActor
    @Test func viewModelExportsDuringALoadedSessionWithoutASavePanel() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let model = AppViewModel(recordingsFolderOverride: fixture.folder.appendingPathComponent("library"))
        model.settingsPersistenceSuspended = true
        model.settings.language = .english
        model.startDistributionServices(isolatedHost: true)
        model.statusMessage = "Showing \(Self.title) in Finder"
        let zip = fixture.folder.appendingPathComponent("vm.zip")
        let names = try await model.exportDiagnostics(to: zip, crashLogFolder: fixture.crashFolder)
        #expect(names.contains("summary.json"))
        #expect(FileManager.default.fileExists(atPath: zip.path))
        #expect(model.statusMessage == "Diagnostics saved: vm.zip")
        #expect(model.activityNotice?.severity == .success)
        #expect(model.distribution.statusLog.entries.contains { $0.message.contains(Self.title) })
        #expect(!model.distribution.isExportingDiagnostics)
    }

    // MARK: Fixture

    struct Fixture {
        let folder: URL
        let crashFolder: URL
        let recordingID: UUID
        let input: DiagnosticsInput
        let realHomeName = (NSHomeDirectory() as NSString).lastPathComponent

        init() throws {
            let recordingID = UUID()
            self.recordingID = recordingID
            folder = FileManager.default.temporaryDirectory.appendingPathComponent("msr-diag-\(UUID().uuidString)")
            crashFolder = folder.appendingPathComponent("Logs", isDirectory: true)
            try FileManager.default.createDirectory(at: crashFolder, withIntermediateDirectories: true)
            let crash = """
            MSR 1.4B
            Uncaught exception for \(DiagnosticsBundleTests.title)
            Authorization: Bearer abc123def456 token=\(DiagnosticsBundleTests.secrets[0])
            \(NSHomeDirectory())/Library/Logs/MSR \(DiagnosticsBundleTests.home)/x
            """
            try Data(crash.utf8).write(to: crashFolder.appendingPathComponent("msr-crash.log"))
            try Data("ignored".utf8).write(to: crashFolder.appendingPathComponent("notes.txt"))
            let audio = folder.appendingPathComponent("\(DiagnosticsBundleTests.title).m4a")
            try Data([0, 1, 2, 3]).write(to: audio)

            var settings = AppSettings.default
            settings.recordingsFolderPath = "\(DiagnosticsBundleTests.home)/Music/\(DiagnosticsBundleTests.title)"
            settings.recordingsFolderBookmark = Data("bookmark-bytes".utf8)
            settings.microphoneDeviceID = "BuiltInMicrophoneDevice"
            let base = Date(timeIntervalSince1970: 1_800_000_000)
            let jobs: [TranscriptionJob] = (0..<60).map { index in
                let newest: Bool = index == 59
                let uploadStarted: Date? = newest ? base.addingTimeInterval(10) : nil
                let uploadCompleted: Date? = newest ? base.addingTimeInterval(20) : nil
                let failureKind: String? = newest ? "network" : nil
                return TranscriptionJob(
                    recordingID: recordingID,
                    recordingName: DiagnosticsBundleTests.title,
                    audioFileName: "\(DiagnosticsBundleTests.title).m4a",
                    provider: .elevenLabs,
                    status: newest ? .failed : .completed,
                    attemptCount: 2,
                    startedAt: base,
                    updatedAt: base.addingTimeInterval(Double(index)),
                    transcriptFileName: "\(DiagnosticsBundleTests.title).transcript.txt",
                    errorMessage: "Upload of \(DiagnosticsBundleTests.title).m4a failed: Bearer abc123 \(DiagnosticsBundleTests.secrets[1])",
                    audioPreparationWarning: "Could not read \(DiagnosticsBundleTests.home)/Music/x.m4a",
                    automaticRetryCount: newest ? 2 : 0,
                    lastFailureKind: failureKind,
                    preparedBytes: 1_000,
                    uploadStartedAt: uploadStarted,
                    uploadCompletedAt: uploadCompleted,
                    uncountedRetryCount: newest ? 1 : 0
                )
            }
            input = DiagnosticsInput(
                generatedAt: base,
                app: DiagnosticsInput.App(version: "1.4B", build: "123", commit: nil),
                settingsJSON: try JSONEncoder().encode(settings),
                credentialsAvailable: ["elevenLabs": true, "openAI": false],
                sessionState: "failed(\"Could not save \(DiagnosticsBundleTests.title)\")",
                networkAvailable: true,
                setupHealth: [
                    DiagnosticsInput.HealthItem(id: "folder", title: "Recordings Folder",
                                                detail: "\(DiagnosticsBundleTests.home)/Music/MSR Recordings", severity: "success"),
                    DiagnosticsInput.HealthItem(id: "elevenlabs", title: "ElevenLabs Key",
                                                detail: "key \(DiagnosticsBundleTests.secrets[2])", severity: "success")
                ],
                jobs: jobs,
                recordings: [DiagnosticsInput.Recording(
                    id: recordingID, audioURL: audio, durationSeconds: 60,
                    hasTranscript: true, hasSummary: false, isImported: false, isRecovered: false
                )],
                statusMessages: [
                    StatusMessageLog.Entry(date: base, message: "Showing \(DiagnosticsBundleTests.title) in Finder"),
                    StatusMessageLog.Entry(date: base, message: "Importing \(DiagnosticsBundleTests.title.lowercased()).m4a"),
                    StatusMessageLog.Entry(date: base, message: "Key sk_live_51HxYzAbCdEfGh12345678 rejected"),
                    StatusMessageLog.Entry(date: base, message: "Saved to \(NSHomeDirectory())/Music")
                ],
                sensitiveTerms: [DiagnosticsBundleTests.title, "\(DiagnosticsBundleTests.title).m4a"],
                crashLogFolder: crashFolder,
                homeDirectory: DiagnosticsBundleTests.home
            )
        }

        func remove() {
            try? FileManager.default.removeItem(at: folder)
        }
    }

    private func run(_ tool: String, _ arguments: [String]) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}

// MARK: - Stub transport

/// Scripted replies for one `UpdateChecker`, keyed by a unique host.
final class UpdateStub: @unchecked Sendable {
    enum Reply: Sendable {
        case ok(Data)
        case status(Int, Data)
        case failure(URLError.Code)
    }

    let checker: UpdateChecker
    private let host: String

    init(_ reply: Reply) {
        host = "updates-\(UUID().uuidString.lowercased()).example.test"
        UpdateStubProtocol.register(host: host, reply: reply)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [UpdateStubProtocol.self]
        checker = UpdateChecker(
            endpoint: URL(string: "https://\(host)/repos/o/r/releases/latest")!,
            session: URLSession(configuration: configuration)
        )
    }

    var lastRequest: URLRequest? { UpdateStubProtocol.lastRequest(host: host) }
}

final class UpdateStubProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var replies: [String: UpdateStub.Reply] = [:]
    nonisolated(unsafe) private static var requests: [String: URLRequest] = [:]

    static func register(host: String, reply: UpdateStub.Reply) {
        lock.withLock { replies[host] = reply }
    }

    static func lastRequest(host: String) -> URLRequest? {
        lock.withLock { requests[host] }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        guard let host = request.url?.host else { return false }
        return lock.withLock { replies[host] != nil }
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host,
              let reply = Self.lock.withLock({ () -> UpdateStub.Reply? in
                  Self.requests[host] = request
                  return Self.replies[host]
              }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let status: Int
        let body: Data
        switch reply {
        case let .failure(code):
            client?.urlProtocol(self, didFailWithError: URLError(code))
            return
        case let .ok(data):
            status = 200
            body = data
        case let .status(code, data):
            status = code
            body = data
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
