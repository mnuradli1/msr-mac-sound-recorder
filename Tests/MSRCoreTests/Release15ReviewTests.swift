import Foundation
import Testing
@testable import MSRCore
@testable import MSRServices
@testable import MSRMeetingRecorder
import AVFoundation

/// Finding 1: scripted runs (scenarios, snapshots) only ever run against a
/// fixture library carrying the `.msr-fixture` sentinel.
@Suite("1.5 review: scripted-run guard")
struct AutomatedRunGuardTests {
    private let defaultFolder = URL(fileURLWithPath: "/Users/someone/Music/MSR Recordings", isDirectory: true)

    private func decide(_ environment: [String: String], sentinels: Set<String> = []) -> AutomatedRunGuard.Decision {
        AutomatedRunGuard.evaluate(environment: environment, defaultFolder: defaultFolder) { sentinels.contains($0.path) }
    }

    @Test func ordinaryLaunchIsNotScripted() {
        #expect(decide([:]) == .notScripted)
        #expect(decide(["MSR_UI_SCENARIO": ""]) == .notScripted)
        #expect(decide(["MSR_RECORDINGS_FOLDER": "/tmp/x"]) == .notScripted)
    }

    @Test func everyScenarioWithoutOverrideIsRefused() {
        for scenario in ["auto-transcribe", "ui-walkthrough", "ui-walkthrough-empty", "soak", "quit-while-recording", "anything"] {
            guard case .refused = decide(["MSR_UI_SCENARIO": scenario]) else {
                Issue.record("\(scenario) ran without MSR_RECORDINGS_FOLDER"); continue
            }
        }
        guard case .refused = decide(["MSR_UI_SNAPSHOT_PATH": "/tmp/x.png"]) else {
            Issue.record("snapshot ran without MSR_RECORDINGS_FOLDER"); return
        }
    }

    @Test func overrideWithoutSentinelIsRefused() {
        let decision = decide(["MSR_UI_SCENARIO": "ui-walkthrough", "MSR_RECORDINGS_FOLDER": "/tmp/msr-empty"])
        guard case let .refused(reason) = decision else { Issue.record("ran without sentinel"); return }
        #expect(reason.contains(".msr-fixture"))
    }

    @Test func defaultFolderIsRefusedEvenWithSentinel() {
        let sentinel = defaultFolder.appendingPathComponent(".msr-fixture").path
        let environment = ["MSR_UI_SCENARIO": "soak", "MSR_RECORDINGS_FOLDER": defaultFolder.path + "/"]
        guard case .refused = decide(environment, sentinels: [sentinel]) else {
            Issue.record("ran against the default library"); return
        }
        let dotted = ["MSR_UI_SNAPSHOT_PATH": "/tmp/x.png", "MSR_RECORDINGS_FOLDER": defaultFolder.path + "/../MSR Recordings"]
        guard case .refused = decide(dotted, sentinels: [sentinel]) else {
            Issue.record("ran against the default library via ..") ; return
        }
    }

    @Test func fixtureWithSentinelIsAllowed() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("msr-guard-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let environment = ["MSR_UI_SCENARIO": "ui-walkthrough", "MSR_RECORDINGS_FOLDER": folder.path]
        let real = { (url: URL) in FileManager.default.fileExists(atPath: url.path) }
        guard case .refused = AutomatedRunGuard.evaluate(environment: environment, defaultFolder: defaultFolder, sentinelExists: real) else {
            Issue.record("ran before the sentinel existed"); return
        }
        FileManager.default.createFile(atPath: folder.appendingPathComponent(".msr-fixture").path, contents: Data())
        guard case .allowed = AutomatedRunGuard.evaluate(environment: environment, defaultFolder: defaultFolder, sentinelExists: real) else {
            Issue.record("fixture with sentinel refused"); return
        }
    }
}

/// Finding 3: a failed compact/voice encode falls back to the standard export.
@Suite("1.5 review: encode fallback")
struct EncodeFallbackTests {
    static let clip = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Fixtures/meeting-en.m4a")

    struct InjectedFailure: Error {}

    private func duration(of url: URL) async throws -> Double {
        try await AVURLAsset(url: url).load(.duration).seconds
    }

    @Test func failedCompactMixFallsBackToStandard() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("msr-encode-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let input = folder.appendingPathComponent("raw.m4a")
        try FileManager.default.copyItem(at: Self.clip, to: input)
        let output = folder.appendingPathComponent("out.m4a")
        let failing: AudioTrackMixer.QualityEncoder = { _, _, url, _ in
            try Data("partial".utf8).write(to: url)
            throw InjectedFailure()
        }

        let used = try await AudioTrackMixer.mixToSingleM4A(
            inputs: [TimedAudioInput(url: input)], outputURL: output, quality: .compact, encoder: failing)
        #expect(used == .standard)
        #expect(FileManager.default.fileExists(atPath: input.path), "input removed")
        #expect(try await duration(of: output) > 1)

        let joined = folder.appendingPathComponent("joined.m4a")
        let usedJoin = try await AudioTrackMixer.concatenateToSingleM4A(
            inputs: [input, input], outputURL: joined, quality: .voice, encoder: failing)
        #expect(usedJoin == .standard)
        #expect(try await duration(of: joined) > 2)
    }

    @Test func cancelledEncodeDoesNotFallBack() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("msr-encode-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let output = folder.appendingPathComponent("out.m4a")
        let cancelled: AudioTrackMixer.QualityEncoder = { _, _, url, _ in
            try Data("partial".utf8).write(to: url)
            throw CancellationError()
        }

        let clip: URL = Self.clip
        await #expect(throws: CancellationError.self) {
            _ = try await AudioTrackMixer.mixToSingleM4A(
                inputs: [TimedAudioInput(url: clip)], outputURL: output, quality: .voice, encoder: cancelled)
        }
        #expect(!FileManager.default.fileExists(atPath: output.path), "a cancelled encode left an output file")
        #expect(FileManager.default.fileExists(atPath: clip.path), "input removed")
    }

    @Test func workingEncoderKeepsTheRequestedQuality() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("msr-encode-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let output = folder.appendingPathComponent("out.m4a")
        let used = try await AudioTrackMixer.mixToSingleM4A(inputs: [Self.clip], outputURL: output, quality: .standard)
        #expect(used == .standard)
        let fake: AudioTrackMixer.QualityEncoder = { _, _, url, _ in try FileManager.default.copyItem(at: EncodeFallbackTests.clip, to: url) }
        let compact = try await AudioTrackMixer.mixToSingleM4A(
            inputs: [TimedAudioInput(url: Self.clip)], outputURL: output, quality: .compact, encoder: fake)
        #expect(compact == .compact)
    }
}

/// Finding 5: settings written by 1.5 still decode in 1.4B, whose decoder
/// (`git show fix/1.4B-record-freedom:Sources/MSRCore/AIModels.swift`) reads
/// `provider`, `preferredSource`, `sortOrder`, `theme` and `language` strictly.
@Suite("1.5 review: settings rollback")
struct SettingsRollbackTests {
    /// A strict replica of the 1.4B enums and decode calls (unknown keys ignored).
    struct Legacy14Settings: Decodable {
        enum Provider: String, Decodable { case elevenlabs, openai }
        enum Source: String, Decodable { case microphone, system, micAndSystem }
        enum Sort: String, Decodable { case newest, oldest, nameAscending, nameDescending, durationLongest, durationShortest }
        enum Theme: String, Decodable { case system, light, dark }
        enum Language: String, Decodable { case system, english, indonesian }
        enum CodingKeys: String, CodingKey {
            case provider, preferredSource, sortOrder, theme, language
            case silenceThreshold, playbackSpeed, compressUploads, autoTitle, autoTranscribe, autoSummarize
            case rememberCredentials, showMenuBarControl, showMenuBarTimer, globalShortcutEnabled
            case localAPIEnabled, windowWidth, windowHeight, hasCompletedOnboarding
        }
        var sortOrder: Sort?
        var language: Language?
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            _ = try c.decodeIfPresent(Provider.self, forKey: .provider)
            _ = try c.decodeIfPresent(Source.self, forKey: .preferredSource)
            sortOrder = try c.decodeIfPresent(Sort.self, forKey: .sortOrder)
            _ = try c.decodeIfPresent(Theme.self, forKey: .theme)
            language = try c.decodeIfPresent(Language.self, forKey: .language)
            for key in [CodingKeys.silenceThreshold, .playbackSpeed, .windowWidth, .windowHeight] {
                _ = try c.decodeIfPresent(Double.self, forKey: key)
            }
            for key in [CodingKeys.compressUploads, .autoTitle, .autoTranscribe, .autoSummarize, .rememberCredentials,
                        .showMenuBarControl, .showMenuBarTimer, .globalShortcutEnabled, .localAPIEnabled, .hasCompletedOnboarding] {
                _ = try c.decodeIfPresent(Bool.self, forKey: key)
            }
        }
    }

    @Test func everyNewOptionStillDecodesIn14B() throws {
        for sort in RecordingSortOrder.allCases {
            for language in AppLanguage.allCases {
                var settings = AppSettings.default
                settings.sortOrder = sort
                settings.language = language
                settings.recordingQuality = .voice
                settings.notesSyncEnabled = true
                settings.notesSyncWhen = NotesSyncTrigger.allCases.last ?? .summaryReady
                settings.excludedSystemAudioBundleIDs = ["com.example.app"]
                settings.audioRetentionDays = 30
                settings.transcriptionLanguage = TranscriptionLanguage.allCases.last ?? .automatic
                let data = try JSONEncoder().encode(settings)
                let legacy = try JSONDecoder().decode(Legacy14Settings.self, from: data)
                #expect(legacy.sortOrder?.rawValue == (AppSettings.legacySortOrders.contains(sort) ? sort.rawValue : "newest"))
                #expect(legacy.language?.rawValue == (AppSettings.legacyLanguages.contains(language) ? language.rawValue : "system"))
                // 1.5 reads its own value back from the extended key.
                #expect(try JSONDecoder().decode(AppSettings.self, from: data) == settings)
            }
        }
    }

    @Test func legacyKeysOnlyEverHoldLegacyValues() throws {
        var settings = AppSettings.default
        settings.sortOrder = .sizeSmallest
        settings.language = .german
        let object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(settings)) as? [String: Any])
        #expect(object["sortOrder"] as? String == "newest")
        #expect(object["sortOrderExtended"] as? String == "sizeSmallest")
        #expect(object["language"] as? String == "system")
        #expect(object["languageExtended"] as? String == "german")
        // Legacy values write no extended key.
        let plain = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(AppSettings.default)) as? [String: Any])
        #expect(plain["sortOrderExtended"] == nil && plain["languageExtended"] == nil)
        // Settings re-saved by 1.4 (no extended key) fall back to the legacy value.
        let fromLegacy = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"sortOrder":"oldest","language":"indonesian"}"#.utf8))
        #expect(fromLegacy.sortOrder == .oldest && fromLegacy.language == .indonesian)
    }

    @Test func fullRoundTripKeepsEveryField() throws {
        let settings = AppSettings(
            provider: .openAI, recordingsFolderPath: "/tmp/x", recordingsFolderBookmark: Data([1, 2]),
            preferredSource: .system, microphoneDeviceID: "mic", sortOrder: .sizeLargest, silenceThreshold: 0.2,
            playbackSpeed: 1.5, theme: .dark, language: .malay, compressUploads: false, autoTitle: false,
            autoTranscribe: true, autoSummarize: true, summaryProvider: .deepSeek,
            transcriptionLanguage: TranscriptionLanguage.allCases.last ?? .automatic,
            rememberCredentials: true, showMenuBarControl: false, showMenuBarTimer: false,
            globalShortcutEnabled: false, localAPIEnabled: true, windowWidth: 900, windowHeight: 700,
            hasCompletedOnboarding: true, automaticUpdateCheck: true, audioRetentionDays: 14,
            excludedSystemAudioBundleIDs: ["a.b"], recordingQuality: .compact, notesSyncEnabled: true,
            notesSyncWhen: NotesSyncTrigger.allCases.last ?? .summaryReady, notesFileNameTemplate: "{title}"
        )
        #expect(try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings)) == settings)
    }
}

/// Finding 4: the diagnostics bundle scrubs speaker names, imported file
/// names, the notes folder, folders outside `~`, truncated note names, old
/// crash-log titles and more secret shapes.
@Suite("1.5 review: diagnostics privacy")
struct DiagnosticsPrivacyReviewTests {
    @Test func syntheticStatusLogLeaksAreScrubbed() throws {
        let home = "/Users/tester"
        let longTitle = "Quarterly planning with the Northwind leadership team about renewals and the confidential acquisition of Contoso Ltd next spring"
        let truncated = NotesFileNameTemplate.sanitize(longTitle)
        #expect(truncated != longTitle)
        let elevenKey = "0123456789abcdef0123456789abcdef"
        let storageKey = "recording-6f1c2a8e4b3d4e5f9a1b2c3d4e5f6a01"
        let leaks: [String] = [
            "Speaker renamed to Dr. Henrietta Quill",
            "Speaker label Boardroom Mic B",
            "Importing secret-merger-call.wav",
            "Notes folder /Volumes/Work/Acme Vault/Meetings ready",
            "Wrote note \(truncated).md",
            "Library at /Volumes/External/Client X Recordings",
            #"request {"api_key":"abcd1234secret","model":"x"}"#,
            "header xi-api-key: zyxw9876",
            "Authorization: Bearer eyJhbGciOiJIUzI1NiJ9.abc",
            "key sk-proj-AbCdEfGhIjKlMnOp",
            "eleven \(elevenKey) rejected",
            "Saved “Old Title Nobody Knows”",
            "storage \(storageKey) ok"
        ]
        let crashFolder = FileManager.default.temporaryDirectory.appendingPathComponent("msr-crash-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: crashFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: crashFolder) }
        try Data("Could not save “Deleted Secret Meeting”\nDr. Henrietta Quill\n".utf8)
            .write(to: crashFolder.appendingPathComponent("old.log"))

        let input = DiagnosticsInput(
            generatedAt: Date(),
            app: DiagnosticsInput.App(version: "1.5", build: nil, commit: nil),
            settingsJSON: Data(#"{"recordingsFolderPath":"/Volumes/External/Client X Recordings"}"#.utf8),
            credentialsAvailable: [:],
            sessionState: "idle",
            networkAvailable: true,
            setupHealth: [],
            jobs: [],
            recordings: [],
            statusMessages: leaks.map { StatusMessageLog.Entry(date: Date(), message: $0) },
            sensitiveTerms: [longTitle, "Dr. Henrietta Quill", "Boardroom Mic B", "secret-merger-call.wav",
                             "secret-merger-call", "Acme Vault", "/Volumes/Work/Acme Vault", storageKey],
            sensitiveFolders: ["/Volumes/External/Client X Recordings", "/Volumes/Work/Acme Vault"],
            crashLogFolder: crashFolder,
            homeDirectory: home
        )
        let entries = DiagnosticsBundle.makeEntries(input)
        let text = entries.map { String(decoding: $0.data, as: UTF8.self) }.joined(separator: "\n")
        for leak in ["Henrietta", "Boardroom", "secret-merger", "Acme", "Volumes", "Northwind",
                     "abcd1234secret", "zyxw9876", "eyJhbGci", "sk-proj", elevenKey, "Old Title", "Deleted Secret"] {
            #expect(!text.contains(leak), "leaked \(leak)")
        }
        // A folder outside `~` keeps only its last component; a vault named by a term is hidden.
        #expect(text.contains("<path>/Client X Recordings"))
        #expect(text.contains("<path>/[recording]/Meetings"))
    }

    @Test func hexRuleSparesStorageKeys() {
        let value = DiagnosticsRedactor.redactSecrets("recording-6f1c2a8e4b3d4e5f9a1b2c3d4e5f6a01 and 6F1C2A8E4B3D4E5F9A1B2C3D4E5F6A01")
        #expect(value == "recording-6f1c2a8e4b3d4e5f9a1b2c3d4e5f6a01 and [REDACTED]")
    }

    @Test func folderOutsideHomeKeepsOnlyItsName() {
        let value = DiagnosticsRedactor.redactFolders("at /Volumes/Data/MSR Recordings/x.m4a", folders: ["/Volumes/Data/MSR Recordings/"])
        #expect(value == "at <path>/MSR Recordings/x.m4a")
        let named = DiagnosticsRedactor.redactFolders("at /Volumes/Data/Acme", folders: ["/Volumes/Data/Acme"], terms: ["Acme"])
        #expect(named == "at <path>/[recording]")
    }
}

/// Finding 6: release links only ever point at this repository on github.com.
@Suite("1.5 review: update URLs")
struct UpdateURLReviewTests {
    private func release(html: String, dmg: String) throws -> ReleaseInfo {
        let object: [String: Any] = [
            "tag_name": "v1.6", "html_url": html,
            "assets": [["name": "MSR.dmg", "browser_download_url": dmg]]
        ]
        return try UpdateChecker.parseRelease(JSONSerialization.data(withJSONObject: object))
    }

    @Test func repositoryLinksAreKept() throws {
        let info = try release(
            html: "https://github.com/mnuradli1/msr-mac-sound-recorder/releases/tag/v1.6",
            dmg: "https://github.com/mnuradli1/msr-mac-sound-recorder/releases/download/v1.6/MSR.dmg")
        #expect(info.htmlURL.absoluteString.hasSuffix("/releases/tag/v1.6"))
        #expect(info.dmgURL?.lastPathComponent == "MSR.dmg")
    }

    @Test func foreignLinksFallBackToTheReleasesPage() throws {
        let bad = [
            "javascript:alert(1)",
            "http://github.com/mnuradli1/msr-mac-sound-recorder/releases/tag/v1.6",
            "https://github.com.evil.example/mnuradli1/msr-mac-sound-recorder/releases",
            "https://evil.example/mnuradli1/msr-mac-sound-recorder/releases",
            "https://github.com/mnuradli1/msr-mac-sound-recorder-evil/releases/tag/v1.6",
            "https://github.com/someone/msr-mac-sound-recorder/releases/tag/v1.6",
            "https://user@github.com/mnuradli1/msr-mac-sound-recorder/releases/tag/v1.6",
            "https://github.com:8443/mnuradli1/msr-mac-sound-recorder/releases/tag/v1.6"
        ]
        for link in bad {
            let info = try release(html: link, dmg: link)
            #expect(info.htmlURL == UpdateChecker.releasesPage, "kept \(link)")
            #expect(info.dmgURL == nil, "kept dmg \(link)")
        }
        // A repository page that is not a release download is no DMG link.
        let info = try release(
            html: "https://github.com/mnuradli1/msr-mac-sound-recorder/releases/tag/v1.6",
            dmg: "https://github.com/mnuradli1/msr-mac-sound-recorder/raw/main/MSR.dmg")
        #expect(info.dmgURL == nil)
    }
}

/// Finding 7 / 13: a note the user moved or renamed is found again by its
/// `msr_id`, a brief disappearance never detaches it, and new notes never
/// replace an existing file.
@Suite("1.5 review: notes re-attach")
struct NotesReattachReviewTests {
    final class Setup {
        let root: URL
        let vault: URL
        let library: RecordingLibrary
        var recording: RecordingItem

        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("msr-notes-review-\(UUID().uuidString)")
            vault = root.appendingPathComponent("Vault", isDirectory: true)
            try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
            let libraryFolder = root.appendingPathComponent("Library", isDirectory: true)
            library = RecordingLibrary(folderURL: libraryFolder)
            try FileManager.default.createDirectory(at: libraryFolder, withIntermediateDirectories: true)
            let capture = libraryFolder.appendingPathComponent("capture.m4a")
            try Data(repeating: 7, count: 64).write(to: capture)
            recording = try library.finishRecording(
                temporaryAudioURL: capture, requestedName: "Roadmap", source: .microphone,
                startedAt: Date(timeIntervalSince1970: 1_000), endedAt: Date(timeIntervalSince1970: 1_060))
            recording = try library.writeSummary("Summary one", for: recording)
        }

        deinit {
            MetadataIndex.drop(for: library.folderURL)
            try? FileManager.default.removeItem(at: root)
        }

        func job(_ record: NotesSyncRecord?, now: Date = Date()) -> NotesWriteJob {
            NotesWriteJob(recording: recording, folderURL: vault, mode: .automatic, enabled: true,
                          trigger: .summaryReady, template: "{title}", record: record, otherFileNames: [],
                          timeZone: TimeZone(identifier: "UTC")!, now: now)
        }

        func files() -> [String] {
            let enumerator = FileManager.default.enumerator(atPath: vault.path)
            return ((enumerator?.allObjects as? [String]) ?? []).filter { $0.hasSuffix(".md") }.sorted()
        }
    }

    private func written(_ outcome: NotesWriteOutcome) -> NotesSyncRecord? {
        switch outcome {
        case .wrote(let record, _), .detached(let record), .noteMissing(let record), .conflict(let record, _, _, _): record
        default: nil
        }
    }

    @Test func movedIntoASubfolderIsReattachedWithoutDuplicates() throws {
        let setup = try Setup()
        let first = try #require(written(NotesWriter.perform(setup.job(nil))))
        #expect(first.relativePath == "Roadmap.md")
        let sub = setup.vault.appendingPathComponent("Meetings", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: setup.vault.appendingPathComponent("Roadmap.md"), to: sub.appendingPathComponent("Q3 Roadmap.md"))

        setup.recording = try setup.library.writeSummary("Summary two", for: setup.recording)
        let second = try #require(written(NotesWriter.perform(setup.job(first))))
        #expect(!second.detached)
        #expect(second.relativePath == "Meetings/Q3 Roadmap.md")
        #expect(second.userPlaced == true)
        #expect(setup.files() == ["Meetings/Q3 Roadmap.md"])
        let text = try String(contentsOf: sub.appendingPathComponent("Q3 Roadmap.md"), encoding: .utf8)
        #expect(text.contains("Summary two"))
    }

    @Test func editedAndRenamedNoteKeepsTheUsersText() throws {
        let setup = try Setup()
        let first = try #require(written(NotesWriter.perform(setup.job(nil))))
        let original = try String(contentsOf: setup.vault.appendingPathComponent("Roadmap.md"), encoding: .utf8)
        let edited = original + "\nMy own line\n"
        try Data(edited.utf8).write(to: setup.vault.appendingPathComponent("Mine.md"))
        try FileManager.default.removeItem(at: setup.vault.appendingPathComponent("Roadmap.md"))

        setup.recording = try setup.library.writeSummary("Summary two", for: setup.recording)
        let outcome = NotesWriter.perform(setup.job(first))
        let record = try #require(written(outcome))
        #expect(record.relativePath == "Mine.md" && !record.detached)
        #expect(try String(contentsOf: setup.vault.appendingPathComponent("Mine.md"), encoding: .utf8) == edited)
        #expect(setup.files().contains("Mine (MSR update).md"))
    }

    @Test func briefDisappearanceNeverDetaches() throws {
        let setup = try Setup()
        let start = Date()
        let first = try #require(written(NotesWriter.perform(setup.job(nil, now: start))))
        let noteURL = setup.vault.appendingPathComponent("Roadmap.md")
        let bytes = try Data(contentsOf: noteURL)
        try FileManager.default.removeItem(at: noteURL)

        setup.recording = try setup.library.writeSummary("Summary two", for: setup.recording)
        let missing = try #require(written(NotesWriter.perform(setup.job(first, now: start))))
        #expect(!missing.detached && missing.missingSince != nil)
        #expect(setup.files().isEmpty, "recreated while missing")
        // Still missing within the grace period: still attached.
        let early = try #require(written(NotesWriter.perform(setup.job(missing, now: start.addingTimeInterval(5)))))
        #expect(!early.detached)
        // The other app writes it back: attached, updated in place, no duplicate.
        try bytes.write(to: noteURL)
        let back = try #require(written(NotesWriter.perform(setup.job(early, now: start.addingTimeInterval(10)))))
        #expect(!back.detached && back.missingSince == nil && back.relativePath == "Roadmap.md")
        #expect(setup.files() == ["Roadmap.md"])
        // Gone for longer than the grace period across two writes: detached.
        try FileManager.default.removeItem(at: noteURL)
        let again = try #require(written(NotesWriter.perform(setup.job(back, now: start.addingTimeInterval(20)))))
        #expect(!again.detached)
        let late = start.addingTimeInterval(20 + NotesSyncPolicy.missingGraceInterval)
        let gone = try #require(written(NotesWriter.perform(setup.job(again, now: late))))
        #expect(gone.detached)
        #expect(setup.files().isEmpty)
    }

    @Test func exclusiveCreateNeverReplacesAFile() throws {
        let setup = try Setup()
        let existing = setup.vault.appendingPathComponent("Roadmap.md")
        try Data("user file".utf8).write(to: existing)
        let name = try NotesWriter.createExclusively(Data("new".utf8), preferred: "Roadmap.md", base: "Roadmap",
                                                     in: setup.vault, fileManager: .default)
        #expect(name == "Roadmap 2.md")
        #expect(try String(contentsOf: existing, encoding: .utf8) == "user file")
        #expect(!NotesWriter.isSameFile(existing, setup.vault.appendingPathComponent(name), fileManager: .default))
        #expect(NotesWriter.isSameFile(existing, existing, fileManager: .default))
        #expect(!setup.files().contains { $0.hasPrefix(".msr-note-") })
    }
}
