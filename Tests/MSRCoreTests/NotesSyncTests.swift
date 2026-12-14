import Foundation
import Testing
@testable import MSRCore
@testable import MSRMeetingRecorder

// MARK: - Pure pieces

@Suite("Notes folder: front matter, file names, decisions")
struct NotesSyncCoreTests {
    private let jakarta = TimeZone(identifier: "Asia/Jakarta")!

    @Test func frontMatterMatchesTheDocumentedShape() {
        let id = UUID(uuidString: "6F9619FF-8B86-D011-B42D-00CF4FC964FF")!
        // 2026-12-14 09:38:00 +07:00
        let date = Date(timeIntervalSince1970: 1_797_215_880)
        let yaml = MeetingNotesDocument.frontMatter(
            title: "Weekly Sync",
            date: date,
            durationSeconds: 9_083,
            source: AudioSource.micAndSystem.displayName,
            speakers: ["Sarah", "Speaker 2"],
            recordingID: id,
            timeZone: jakarta
        )
        #expect(yaml == """
        ---
        title: "Weekly Sync"
        date: 2026-12-14T09:38:00+07:00
        duration: "02:31:23"
        source: Mic + System
        speakers: [Sarah, "Speaker 2"]
        tags: [meeting, msr]
        msr_id: 6F9619FF-8B86-D011-B42D-00CF4FC964FF
        ---

        """)
    }

    @Test func yamlStringsAreEscaped() {
        #expect(MeetingNotesDocument.yamlQuoted(#"He said "go": now"#) == #""He said \"go\": now""#)
        #expect(MeetingNotesDocument.yamlQuoted("a\\b\nc\td") == #""a\\b\nc\td""#)
        #expect(MeetingNotesDocument.yamlQuoted("Rapat 🚀 Q4: évaluation") == "\"Rapat 🚀 Q4: évaluation\"")
        #expect(MeetingNotesDocument.yamlQuoted("bell\u{07}") == #""bell\u0007""#)
        // Lists: single safe words stay plain; anything ambiguous is quoted.
        #expect(MeetingNotesDocument.yamlFlowList(["Sarah", "Budi Santoso", "yes", "2026", "a,b", "Ani: PM", "Ümit"])
            == #"[Sarah, "Budi Santoso", "yes", "2026", "a,b", "Ani: PM", Ümit]"#)
        #expect(MeetingNotesDocument.yamlScalar("Mic + System") == "Mic + System")
        #expect(MeetingNotesDocument.yamlScalar("null") == "\"null\"")
        #expect(MeetingNotesDocument.yamlScalar("- dash") == "\"- dash\"")
    }

    @Test func frontMatterHandlesQuotesColonsEmojiAndIndonesian() {
        let yaml = MeetingNotesDocument.frontMatter(
            title: #"Rapat "Anggaran": Q4 🚀 — keputusan akhir"#,
            date: Date(timeIntervalSince1970: 0),
            durationSeconds: 59.6,
            source: "Mic",
            speakers: ["Pak Budi", #"Ibu "Sri""#, "Andi"],
            recordingID: UUID(),
            timeZone: jakarta
        )
        #expect(yaml.contains(#"title: "Rapat \"Anggaran\": Q4 🚀 — keputusan akhir""#))
        #expect(yaml.contains(#"speakers: ["Pak Budi", "Ibu \"Sri\"", Andi]"#))
        #expect(yaml.contains(#"duration: "00:01:00""#))
        #expect(yaml.contains("date: 1970-01-01T07:00:00+07:00"))
    }

    @Test func documentIsFrontMatterThenMeetingNotes() {
        let recording = Self.recording(title: "Kickoff")
        let input = MeetingNotesExportInput(
            recording: recording,
            transcript: "Sarah:\nHello\n\nSpeaker 2:\nHi",
            segments: [],
            summary: "Decisions"
        )
        let document = MeetingNotesDocument.render(input, timeZone: jakarta)
        #expect(document.hasPrefix("---\ntitle: \"Kickoff\"\n"))
        #expect(document.contains("speakers: [Sarah, \"Speaker 2\"]"))
        #expect(document.contains("msr_id: \(recording.id.uuidString)"))
        #expect(document.hasSuffix(TranscriptExporter.meetingNotesMarkdown(input)))
        #expect(document.contains("---\n\n# Kickoff"))
    }

    @Test func fileNameTemplateResolvesAndSanitizes() {
        let date = Date(timeIntervalSince1970: 1_797_215_880)
        #expect(NotesFileNameTemplate.resolve(NotesFileNameTemplate.defaultTemplate, title: "Weekly Sync", date: date, timeZone: jakarta)
            == "2026-12-14 09.38 \u{2013} Weekly Sync")
        #expect(NotesFileNameTemplate.resolve("{title}", title: "Q4/Q1: plan?", date: date, timeZone: jakarta) == "Q4 Q1 plan")
        #expect(NotesFileNameTemplate.resolve("{title}", title: "..hidden", date: date, timeZone: jakarta) == "hidden")
        #expect(NotesFileNameTemplate.resolve("", title: "X", date: date, timeZone: jakarta) == "2026-12-14 09.38 \u{2013} X")
        #expect(NotesFileNameTemplate.resolve("{title} {unknown}", title: "A", date: date, timeZone: jakarta) == "A {unknown}")
        #expect(NotesFileNameTemplate.resolve("{title}", title: "///", date: date, timeZone: jakarta) == "Meeting Notes")
        let long = NotesFileNameTemplate.sanitize(String(repeating: "a", count: 300))
        #expect(long.count == NotesFileNameTemplate.maximumLength)
        let emoji = NotesFileNameTemplate.sanitize(String(repeating: "🚀", count: 120))
        #expect(emoji.utf8.count <= NotesFileNameTemplate.maximumUTF8Bytes)
        #expect(emoji.allSatisfy { $0 == "🚀" })
        #expect((NotesFileNameTemplate.conflictFileName(for: emoji + ".md")).utf8.count < 255)
    }

    @Test func uniqueAndConflictNames() {
        let taken: Set<String> = ["A.md", "A 2.md"]
        #expect(NotesFileNameTemplate.uniqueFileName(base: "A") { taken.contains($0) } == "A 3.md")
        #expect(NotesFileNameTemplate.uniqueFileName(base: "B") { taken.contains($0) } == "B.md")
        #expect(NotesFileNameTemplate.conflictFileName(for: "A.md") == "A (MSR update).md")
    }

    @Test func decisionTable() {
        func decide(
            enabled: Bool = true, mode: NotesSyncMode = .automatic, trigger: Bool = true, folder: Bool = true,
            record: NotesSyncRecord? = NotesSyncRecord(relativePath: "A.md", contentHash: "h1"),
            file: NotesFileState = .present(hash: "h1"), newHash: String = "h2", desired: String = "A.md"
        ) -> NotesSyncDecision {
            NotesSyncPolicy.decide(enabled: enabled, mode: mode, triggerMet: trigger, folderAvailable: folder,
                                   record: record, fileState: file, newHash: newHash, desiredFileName: desired)
        }
        #expect(decide(enabled: false) == .skip(.disabled))
        #expect(decide(enabled: false, mode: .manual) == .update(renameTo: nil))
        #expect(decide(enabled: false, mode: .bulk) == .update(renameTo: nil))
        #expect(decide(trigger: false) == .skip(.notReady))
        #expect(decide(folder: false) == .folderUnavailable)
        #expect(decide(record: nil, file: .missing) == .create)
        #expect(decide() == .update(renameTo: nil))
        #expect(decide(newHash: "h1") == .skip(.upToDate))
        #expect(decide(newHash: "h1", desired: "B.md") == .update(renameTo: "B.md"))
        // The user changed the file: keep it, copy only when MSR has news.
        #expect(decide(file: .present(hash: "user")) == .conflict)
        #expect(decide(file: .present(hash: "user"), newHash: "h1") == .skip(.upToDate))
        #expect(decide(file: .present(hash: "user"), desired: "B.md") == .conflict)
        // The user deleted the file: detach; only a manual save re-creates it.
        #expect(decide(file: .missing) == .markDetached)
        #expect(decide(mode: .bulk, file: .missing) == .markDetached)
        #expect(decide(mode: .manual, file: .missing) == .create)
        let detached = NotesSyncRecord(relativePath: "A.md", contentHash: "h1", detached: true)
        #expect(decide(record: detached, file: .missing) == .skip(.detached))
        #expect(decide(mode: .bulk, record: detached, file: .missing) == .skip(.detached))
        #expect(decide(mode: .manual, record: detached, file: .missing) == .create)
    }

    @Test func triggerRules() {
        #expect(NotesSyncTrigger.summaryReady.isMet(hasTranscript: true, hasSummary: false) == false)
        #expect(NotesSyncTrigger.summaryReady.isMet(hasTranscript: true, hasSummary: true))
        #expect(NotesSyncTrigger.transcriptReady.isMet(hasTranscript: true, hasSummary: false))
        #expect(NotesSyncTrigger.transcriptReady.isMet(hasTranscript: false, hasSummary: false) == false)
    }

    @Test func settingsRoundTripAndUnknownTriggerFallsBack() throws {
        var settings = AppSettings.default
        settings.notesSyncEnabled = true
        settings.notesSyncWhen = .transcriptReady
        settings.notesFileNameTemplate = "{title}"
        let decoded = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        #expect(decoded == settings)
        let future = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"provider":"elevenlabs","notesSyncWhen":"never","notesSyncEnabled":true}"#.utf8))
        #expect(future.notesSyncEnabled)
        #expect(future.notesSyncWhen == .summaryReady)
    }

    static func recording(title: String, folder: URL = FileManager.default.temporaryDirectory) -> RecordingItem {
        RecordingItem(
            metadata: RecordingMetadata(
                id: UUID(), displayName: title, source: .micAndSystem, audioFileName: "a.m4a",
                startedAt: Date(timeIntervalSince1970: 1_797_215_880), endedAt: Date(timeIntervalSince1970: 1_797_216_000),
                durationSeconds: 120, createdAt: Date(), updatedAt: Date()
            ),
            folderURL: folder
        )
    }
}

// MARK: - Controller against a temp folder

@MainActor
@Suite("Notes folder: controller", .serialized)
struct NotesSyncControllerTests {
    @MainActor
    final class Fixture {
        let root: URL
        let library: RecordingLibrary
        let vault: URL
        let defaults: UserDefaults
        let suiteName: String
        let controller: NotesSyncController
        var events: [NotesSyncEvent] = []
        var settings: AppSettings

        @MainActor
        init(trigger: NotesSyncTrigger = .summaryReady, debounce: Duration = .milliseconds(10)) throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("msr-notes-\(UUID().uuidString)", isDirectory: true)
            vault = root.appendingPathComponent("Vault", isDirectory: true)
            try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
            library = RecordingLibrary(folderURL: root.appendingPathComponent("Library", isDirectory: true))
            suiteName = "msr.notes.tests.\(UUID().uuidString)"
            defaults = UserDefaults(suiteName: suiteName)!
            controller = NotesSyncController(configuration: .init(
                defaults: defaults,
                bookmarkKey: "notes",
                stateURL: root.appendingPathComponent("state.json"),
                debounceInterval: debounce,
                retryInterval: .milliseconds(20),
                timeZone: TimeZone(identifier: "Asia/Jakarta")!,
                loadsSavedFolder: false,
                missingGraceInterval: 0
            ))
            settings = AppSettings.default
            settings.notesSyncEnabled = true
            settings.notesSyncWhen = trigger
            settings.notesFileNameTemplate = "{title}"
            controller.setFolder(vault)
            controller.onEvent = { [unowned self] event in self.events.append(event) }
        }

        deinit {
            try? FileManager.default.removeItem(at: root)
            UserDefaults().removePersistentDomain(forName: suiteName)
        }

        func makeRecording(_ title: String) throws -> RecordingItem {
            let audio = root.appendingPathComponent("capture-\(UUID().uuidString).m4a")
            try Data("audio".utf8).write(to: audio)
            return try library.finishRecording(
                temporaryAudioURL: audio, requestedName: title, source: .micAndSystem,
                startedAt: Date(timeIntervalSince1970: 1_797_215_880), endedAt: Date(timeIntervalSince1970: 1_797_216_000)
            )
        }

        @MainActor
        func change(_ recording: RecordingItem) async {
            controller.noteChanged(recording, settings: settings)
            await controller.waitUntilIdle()
        }

        func note(_ name: String) -> String? {
            try? String(contentsOf: vault.appendingPathComponent(name), encoding: .utf8)
        }

        func vaultFiles() -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: vault.path)) ?? []).sorted()
        }
    }

    @Test func firstWriteThenUpdateAfterSummaryEdit() async throws {
        let fixture = try Fixture()
        var recording = try fixture.makeRecording("Weekly Sync")
        recording = try fixture.library.writeTranscript("Sarah:\nBudget is approved.", for: recording)
        await fixture.change(recording)
        #expect(fixture.vaultFiles().isEmpty, "summaryReady: no note before the summary")

        recording = try fixture.library.writeSummary("## Decisions\n- Budget approved", for: recording)
        await fixture.change(recording)
        let first = try #require(fixture.note("Weekly Sync.md"))
        #expect(first.hasPrefix("---\ntitle: \"Weekly Sync\"\n"))
        #expect(first.contains("msr_id: \(recording.id.uuidString)"))
        #expect(first.contains("Budget approved"))
        #expect(first.contains("Budget is approved."))

        try fixture.library.writeSummary("## Decisions\n- Budget approved\n- Hire two", for: recording)
        await fixture.change(recording)
        #expect(fixture.note("Weekly Sync.md")?.contains("Hire two") == true)
        #expect(fixture.vaultFiles() == ["Weekly Sync.md"])
        #expect(fixture.controller.record(for: recording.id)?.contentHash == MeetingNotesDocument.sha256(fixture.note("Weekly Sync.md")!))
    }

    /// Quit (`prepareNotesForQuit`): a change still in its debounce is written
    /// at once by `flushPending()` instead of being lost.
    @Test func flushPendingWritesADebouncedChangeAtOnce() async throws {
        let fixture = try Fixture(debounce: .seconds(60))
        var recording = try fixture.makeRecording("Quit Soon")
        recording = try fixture.library.writeTranscript("Sarah:\nBye.", for: recording)
        recording = try fixture.library.writeSummary("## Decisions\n- Ship it", for: recording)
        fixture.controller.noteChanged(recording, settings: fixture.settings)
        #expect(!fixture.controller.isIdle)
        #expect(fixture.vaultFiles().isEmpty)
        fixture.controller.flushPending()
        await fixture.controller.waitUntilIdle()
        #expect(fixture.note("Quit Soon.md")?.contains("Ship it") == true)
    }

    @Test func transcriptReadyWritesWithoutSummary() async throws {
        let fixture = try Fixture(trigger: .transcriptReady)
        var recording = try fixture.makeRecording("Standup")
        recording = try fixture.library.writeTranscript("Andi: Done.", for: recording)
        await fixture.change(recording)
        #expect(fixture.note("Standup.md")?.contains("_No summary yet._") == true)
    }

    @Test func titleChangeRenamesTheNote() async throws {
        let fixture = try Fixture()
        var recording = try fixture.makeRecording("Meeting 2026-12-14 09.38")
        recording = try fixture.library.writeSummary("Summary", for: recording)
        await fixture.change(recording)
        #expect(fixture.vaultFiles() == ["Meeting 2026-12-14 09.38.md"])
        recording = try fixture.library.rename(recording, to: "Roadmap Review")
        await fixture.change(recording)
        #expect(fixture.vaultFiles() == ["Roadmap Review.md"])
        #expect(fixture.note("Roadmap Review.md")?.contains("title: \"Roadmap Review\"") == true)
    }

    @Test func foreignFileWithTheSameNameIsNeverOverwritten() async throws {
        let fixture = try Fixture()
        try "mine".write(to: fixture.vault.appendingPathComponent("Planning.md"), atomically: true, encoding: .utf8)
        var recording = try fixture.makeRecording("Planning")
        recording = try fixture.library.writeSummary("Summary", for: recording)
        await fixture.change(recording)
        #expect(fixture.note("Planning.md") == "mine")
        #expect(fixture.note("Planning 2.md")?.contains("msr_id") == true)
    }

    @Test func userEditedNoteGetsAConflictCopyAndStaysUntouched() async throws {
        let fixture = try Fixture()
        var recording = try fixture.makeRecording("Retro")
        recording = try fixture.library.writeSummary("First", for: recording)
        await fixture.change(recording)
        let edited = (fixture.note("Retro.md") ?? "") + "\nMy own thoughts.\n"
        try edited.write(to: fixture.vault.appendingPathComponent("Retro.md"), atomically: true, encoding: .utf8)

        try fixture.library.writeSummary("Second", for: recording)
        await fixture.change(recording)
        #expect(fixture.note("Retro.md") == edited)
        #expect(fixture.note("Retro (MSR update).md")?.contains("Second") == true)
        #expect(fixture.events.filter { if case .conflict = $0 { true } else { false } }.count == 1)

        // Later edits refresh the copy; the notice is not repeated.
        try fixture.library.writeSummary("Third", for: recording)
        await fixture.change(recording)
        #expect(fixture.note("Retro.md") == edited)
        #expect(fixture.note("Retro (MSR update).md")?.contains("Third") == true)
        #expect(fixture.events.filter { if case .conflict = $0 { true } else { false } }.count == 1)
    }

    @Test func userDeletedNoteIsNotRecreatedUntilSavedManually() async throws {
        let fixture = try Fixture()
        var recording = try fixture.makeRecording("Sales")
        recording = try fixture.library.writeSummary("One", for: recording)
        await fixture.change(recording)
        try FileManager.default.removeItem(at: fixture.vault.appendingPathComponent("Sales.md"))

        // The first miss only notes it (a delete-and-recreate must not detach);
        // still missing at the next write: detached.
        try fixture.library.writeSummary("Two", for: recording)
        await fixture.change(recording)
        #expect(fixture.vaultFiles().isEmpty)
        #expect(fixture.controller.record(for: recording.id)?.detached == false)
        #expect(fixture.controller.record(for: recording.id)?.missingSince != nil)
        try fixture.library.writeSummary("Two and a half", for: recording)
        await fixture.change(recording)
        #expect(fixture.vaultFiles().isEmpty)
        #expect(fixture.controller.record(for: recording.id)?.detached == true)
        try fixture.library.writeSummary("Three", for: recording)
        await fixture.change(recording)
        #expect(fixture.vaultFiles().isEmpty)

        fixture.controller.saveNow(recording, settings: fixture.settings)
        await fixture.controller.waitUntilIdle()
        #expect(fixture.note("Sales.md")?.contains("Three") == true)
        #expect(fixture.controller.record(for: recording.id)?.detached == false)
    }

    @Test func unavailableFolderShowsOneNoticeAndRecovers() async throws {
        let fixture = try Fixture()
        var recording = try fixture.makeRecording("Ops")
        recording = try fixture.library.writeSummary("A", for: recording)
        await fixture.change(recording)
        let parked = fixture.root.appendingPathComponent("Parked", isDirectory: true)
        try FileManager.default.moveItem(at: fixture.vault, to: parked)

        try fixture.library.writeSummary("B", for: recording)
        await fixture.change(recording)
        try fixture.library.writeSummary("C", for: recording)
        await fixture.change(recording)
        #expect(fixture.controller.attention == .folderUnavailable("Vault"))
        #expect(fixture.events.filter { if case .failing = $0 { true } else { false } }.count == 1)
        // The note was not considered deleted by the user.
        #expect(fixture.controller.record(for: recording.id)?.detached == false)

        try FileManager.default.moveItem(at: parked, to: fixture.vault)
        let recovered = await waitUntil { fixture.controller.attention == nil }
        #expect(recovered)
        await fixture.controller.waitUntilIdle()
        #expect(fixture.note("Ops.md")?.contains("C") == true)
        #expect(fixture.events.contains(.recovered))
    }

    @Test func rapidChangesAreCoalescedIntoOneWrite() async throws {
        let fixture = try Fixture(debounce: .milliseconds(300))
        var recording = try fixture.makeRecording("Debounce")
        recording = try fixture.library.writeSummary("v0", for: recording)
        for index in 1...5 {
            try fixture.library.writeSummary("v\(index)", for: recording)
            fixture.controller.noteChanged(recording, settings: fixture.settings)
        }
        await fixture.controller.waitUntilIdle()
        let writes = fixture.events.filter { if case .wrote = $0 { true } else { false } }
        #expect(writes.count == 1)
        #expect(fixture.note("Debounce.md")?.contains("v5") == true)
    }

    @Test func disabledSyncWritesNothingAndRemovedRecordingKeepsItsNote() async throws {
        let fixture = try Fixture()
        var recording = try fixture.makeRecording("Quiet")
        recording = try fixture.library.writeSummary("S", for: recording)
        fixture.settings.notesSyncEnabled = false
        await fixture.change(recording)
        #expect(fixture.vaultFiles().isEmpty)

        fixture.settings.notesSyncEnabled = true
        await fixture.change(recording)
        #expect(fixture.vaultFiles() == ["Quiet.md"])
        try fixture.library.delete(recording)
        await fixture.change(recording)
        #expect(fixture.vaultFiles() == ["Quiet.md"])
    }

    @Test func saveAllReportsProgressAndSkipsRecordingsWithoutNotes() async throws {
        let fixture = try Fixture()
        var a = try fixture.makeRecording("A")
        a = try fixture.library.writeSummary("S", for: a)
        var b = try fixture.makeRecording("B")
        b = try fixture.library.writeTranscript("T", for: b)
        fixture.settings.notesSyncEnabled = false
        fixture.controller.saveAll([a, b], settings: fixture.settings)
        await fixture.controller.waitUntilIdle()
        #expect(fixture.vaultFiles() == ["A.md", "B.md"])
        #expect(fixture.events.last == .bulkFinished(written: 2, total: 2))
        #expect(fixture.controller.bulkProgress == nil)
    }

    @Test func stateSurvivesANewControllerAndResetsForAnotherFolder() async throws {
        let fixture = try Fixture()
        var recording = try fixture.makeRecording("Persist")
        recording = try fixture.library.writeSummary("S", for: recording)
        await fixture.change(recording)
        _ = await waitUntil { FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("state.json").path) }

        let again = NotesSyncController(configuration: .init(
            defaults: fixture.defaults, bookmarkKey: "notes", stateURL: fixture.root.appendingPathComponent("state.json"),
            debounceInterval: .milliseconds(10), retryInterval: .milliseconds(20), timeZone: .current, loadsSavedFolder: true
        ))
        #expect(again.folderURL?.standardizedFileURL.path == fixture.vault.standardizedFileURL.path)
        #expect(again.record(for: recording.id)?.relativePath == "Persist.md")
        let other = fixture.root.appendingPathComponent("Other", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        again.setFolder(other, persist: false)
        #expect(again.record(for: recording.id) == nil)
    }

    @Test func caseOnlyTitleChangeRenamesInPlace() async throws {
        let fixture = try Fixture()
        var recording = try fixture.makeRecording("roadmap")
        recording = try fixture.library.writeSummary("S", for: recording)
        await fixture.change(recording)
        recording = try fixture.library.rename(recording, to: "Roadmap")
        await fixture.change(recording)
        #expect(fixture.vaultFiles() == ["Roadmap.md"])
    }

    @Test func noteWithTheRecordingsIDIsAdoptedWhenTheMapIsLost() async throws {
        let fixture = try Fixture()
        var recording = try fixture.makeRecording("Adopt")
        recording = try fixture.library.writeSummary("One", for: recording)
        await fixture.change(recording)

        // A fresh map (another state file): unchanged note → adopted, no "Adopt 2.md".
        let fresh = NotesSyncController(configuration: .init(
            defaults: fixture.defaults, bookmarkKey: "fresh", stateURL: nil,
            debounceInterval: .milliseconds(10), retryInterval: .milliseconds(20),
            timeZone: TimeZone(identifier: "Asia/Jakarta")!, loadsSavedFolder: false
        ))
        fresh.setFolder(fixture.vault, persist: false)
        fresh.noteChanged(recording, settings: fixture.settings)
        await fresh.waitUntilIdle()
        #expect(fixture.vaultFiles() == ["Adopt.md"])
        #expect(fresh.record(for: recording.id)?.relativePath == "Adopt.md")
        try fixture.library.writeSummary("Two", for: recording)
        fresh.noteChanged(recording, settings: fixture.settings)
        await fresh.waitUntilIdle()
        #expect(fixture.note("Adopt.md")?.contains("Two") == true)
        #expect(fixture.vaultFiles() == ["Adopt.md"])

        // Another fresh map and a changed note: it may hold the user's edits → kept, copy written.
        let edited = (fixture.note("Adopt.md") ?? "") + "mine\n"
        try edited.write(to: fixture.vault.appendingPathComponent("Adopt.md"), atomically: true, encoding: .utf8)
        let third = NotesSyncController(configuration: .init(
            defaults: fixture.defaults, bookmarkKey: "third", stateURL: nil,
            debounceInterval: .milliseconds(10), retryInterval: .milliseconds(20),
            timeZone: TimeZone(identifier: "Asia/Jakarta")!, loadsSavedFolder: false
        ))
        third.setFolder(fixture.vault, persist: false)
        third.noteChanged(recording, settings: fixture.settings)
        await third.waitUntilIdle()
        #expect(fixture.note("Adopt.md") == edited)
        #expect(fixture.vaultFiles() == ["Adopt (MSR update).md", "Adopt.md"])
    }

    @Test func unreadableNoteIsNotTreatedAsDeleted() async throws {
        let fixture = try Fixture()
        var recording = try fixture.makeRecording("Locked")
        recording = try fixture.library.writeSummary("One", for: recording)
        await fixture.change(recording)
        let url = fixture.vault.appendingPathComponent("Locked.md")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path) }
        try fixture.library.writeSummary("Two", for: recording)
        await fixture.change(recording)
        #expect(fixture.controller.record(for: recording.id)?.detached == false)
        #expect(fixture.controller.attention != nil)
        fixture.controller.clearFolder(persist: false)
    }

    @Test func turningTheSyncOffDuringAnOutageIsNotARecovery() async throws {
        let fixture = try Fixture()
        var recording = try fixture.makeRecording("Outage")
        recording = try fixture.library.writeSummary("A", for: recording)
        let parked = fixture.root.appendingPathComponent("Parked", isDirectory: true)
        try FileManager.default.moveItem(at: fixture.vault, to: parked)
        await fixture.change(recording)
        #expect(fixture.controller.attention != nil)
        fixture.settings.notesSyncEnabled = false
        fixture.controller.updateSettings(fixture.settings)
        try? await Task.sleep(for: .milliseconds(100))
        await fixture.controller.waitUntilIdle()
        #expect(!fixture.events.contains(.recovered))
        #expect(fixture.controller.attention != nil)
        fixture.controller.clearFolder(persist: false)
    }

    private func waitUntil(timeout: TimeInterval = 5, _ condition: @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return true
    }
}
