import AppKit
import Foundation
import Testing
import MSRCore
import MSRServices
@testable import MSRMeetingRecorder

/// Lets a test hold an operation that ignores cancellation, then let it go.
actor BusyGate {
    private var entered = false
    private var released = false
    private var entryWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    /// Called by the held operation: returns only after `release()`.
    func hold() async {
        entered = true
        let waiters = entryWaiters
        entryWaiters = []
        for waiter in waiters { waiter.resume() }
        if !released { await withCheckedContinuation { releaseWaiters.append($0) } }
    }

    func waitUntilEntered() async {
        if !entered { await withCheckedContinuation { entryWaiters.append($0) } }
    }

    func release() {
        released = true
        let waiters = releaseWaiters
        releaseWaiters = []
        for waiter in waiters { waiter.resume() }
    }
}

/// A notes writer whose first write blocks (a folder that does not answer)
/// until `release()`; every write then goes to the real writer.
final class BlockingNotesWriter: @unchecked Sendable {
    private let condition = NSCondition()
    private var calls = 0
    private var released = false

    var entered: Bool { condition.withLock { calls > 0 } }

    func write(_ job: NotesWriteJob) -> NotesWriteOutcome {
        condition.lock()
        calls += 1
        if calls == 1 {
            while !released { condition.wait() }
        }
        condition.unlock()
        return NotesWriter.perform(job)
    }

    func release() {
        condition.withLock {
            released = true
            condition.broadcast()
        }
    }
}

/// Busy states outside the transcription queue: each one has a way out, and
/// work that was stopped changes nothing when it still finishes later.
@Suite("Busy states outside the queue have a way out", .serialized)
@MainActor
struct BusyStatesNeverStuckTests {
    private static func summaryReply(_ text: String) -> Data {
        Data(#"{"output":[{"content":[{"type":"output_text","text":"\#(text)"}]}]}"#.utf8)
    }

    private static func storedSummary(_ recording: RecordingItem) -> String {
        (try? String(contentsOf: recording.summaryURL, encoding: .utf8)) ?? ""
    }

    // MARK: Summaries

    /// A manual summary can be cancelled: the recording is free at once,
    /// nothing is written, and summarizing again right away is not undone by
    /// the cancelled run unwinding.
    @Test(.timeLimit(.minutes(1)))
    func aSummaryInFlightCanBeCancelledAndStartedAgain() async throws {
        let fixture = try SessionFixture()
        let model = fixture.model
        let recording = try fixture.addRecording(name: "Long summary", transcript: "Speaker 1:\nHello there.")
        await model.refreshLibrary()
        model.select(try #require(model.recordings.first { $0.id == recording.id }))
        #expect(await waitUntil { model.hasTranscript })

        fixture.stub.set(.delayed(3, 200, Self.summaryReply("Late summary")), path: fixture.responsesPath)
        let first = Task { await model.summarizeSelected() }
        #expect(await waitUntil { model.selectedRecordingIsSummarizing })
        #expect(!model.canRunPrimaryAction)

        model.cancelSelectedSummary()
        #expect(!model.selectedRecordingIsSummarizing)
        #expect(model.canRunPrimaryAction)

        // Again at once, while the cancelled run is still unwinding.
        fixture.stub.set(.delayed(1, 200, Self.summaryReply("Second summary")), path: fixture.responsesPath)
        let second = Task { await model.summarizeSelected() }
        #expect(await waitUntil { model.selectedRecordingIsSummarizing })
        await first.value
        try await Task.sleep(for: .milliseconds(200))
        #expect(model.selectedRecordingIsSummarizing)
        #expect(Self.storedSummary(recording).isEmpty)
        #expect(model.activityNotice?.severity != .error)

        await second.value
        #expect(!model.selectedRecordingIsSummarizing)
        #expect(model.summaryText == "Second summary")
        #expect(Self.storedSummary(recording) == "Second summary")
    }

    /// An automatic summary (after a transcription) can be cancelled too.
    @Test(.timeLimit(.minutes(1)))
    func anAutomaticSummaryCanBeCancelled() async throws {
        let fixture = try SessionFixture()
        let model = fixture.model
        model.settings.autoSummarize = true
        model.settings.autoTitle = false
        let recording = try fixture.addRecording(name: "Auto summary")
        await model.refreshLibrary()
        fixture.stub.set(.status(200, Data(#"{"text":"done","language_code":"en"}"#.utf8)), path: fixture.transcriptionPath)
        fixture.stub.set(.delayed(3, 200, Self.summaryReply("Late summary")), path: fixture.responsesPath)
        model.select(try #require(model.recordings.first { $0.id == recording.id }))
        await model.transcribeSelected()
        #expect(await waitUntil { model.summarizingRecordingIDs.contains(recording.id) })

        model.cancelSummary(for: recording.id)
        #expect(!model.summarizingRecordingIDs.contains(recording.id))
        #expect(model.canRunPrimaryAction)
        try await Task.sleep(for: .milliseconds(400))
        #expect(!model.summarizingRecordingIDs.contains(recording.id))
        #expect(Self.storedSummary(recording).isEmpty)
        #expect(!model.lastAutoSummaryFailed)
    }

    /// The reply of a cancelled automatic summary still arrives (the request
    /// ignored the cancellation): nothing is written.
    @Test(.timeLimit(.minutes(1)))
    func aCancelledSummaryWritesNothingWhenItsReplyStillArrives() async throws {
        let fixture = try SessionFixture()
        let recording = try fixture.addRecording(name: "Late reply", transcript: "Speaker 1:\nHello there.")
        let library = fixture.library
        let gate = BusyGate()
        let run = Task {
            await TranscriptPublisher.summarize(
                recording: recording,
                transcript: "Speaker 1:\nHello there.",
                library: library,
                summarizer: { _ in
                    await gate.hold()
                    return SummarizeResponse(markdown: "Late summary")
                }
            )
        }
        await gate.waitUntilEntered()
        run.cancel()
        await gate.release()
        let outcome = await run.value
        #expect(outcome.markdown == nil)
        #expect(outcome.error is CancellationError)
        #expect(Self.storedSummary(recording).isEmpty)
    }

    // MARK: Notes folder

    @MainActor
    private final class NotesFixture {
        let root: URL
        let vault: URL
        let library: RecordingLibrary
        let writer = BlockingNotesWriter()
        let controller: NotesSyncController
        var events: [NotesSyncEvent] = []
        var settings = AppSettings.default
        private let suiteName = "msr.busy.tests.\(UUID().uuidString)"

        init(stall: Duration = .seconds(30)) throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("msr-busy-\(UUID().uuidString)", isDirectory: true)
            vault = root.appendingPathComponent("Vault", isDirectory: true)
            try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
            library = RecordingLibrary(folderURL: root.appendingPathComponent("Library", isDirectory: true))
            let writer = writer
            controller = NotesSyncController(configuration: .init(
                defaults: UserDefaults(suiteName: suiteName)!,
                bookmarkKey: "notes",
                stateURL: root.appendingPathComponent("state.json"),
                debounceInterval: .milliseconds(10),
                retryInterval: .milliseconds(20),
                timeZone: TimeZone(identifier: "Asia/Jakarta")!,
                loadsSavedFolder: false,
                missingGraceInterval: 0,
                writeStallInterval: stall,
                writer: { job in writer.write(job) }
            ))
            settings.notesSyncEnabled = true
            settings.notesFileNameTemplate = "{title}"
            controller.setFolder(vault)
            controller.onEvent = { [unowned self] event in self.events.append(event) }
        }

        deinit {
            writer.release()
            try? FileManager.default.removeItem(at: root)
            UserDefaults().removePersistentDomain(forName: suiteName)
        }

        func recording(_ title: String) throws -> RecordingItem {
            let audio = root.appendingPathComponent("capture-\(UUID().uuidString).m4a")
            try Data("audio".utf8).write(to: audio)
            let item = try library.finishRecording(
                temporaryAudioURL: audio, requestedName: title, source: .micAndSystem,
                startedAt: Date(timeIntervalSince1970: 1_797_215_880), endedAt: Date(timeIntervalSince1970: 1_797_216_000)
            )
            return try library.writeSummary("Summary of \(title)", for: item)
        }

        func files(in folder: URL) -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
                .filter { $0.hasSuffix(".md") }.sorted()
        }
    }

    /// "Save all existing notes" can be stopped: the notes not written yet
    /// are dropped, and the one being written is still recorded, so saving
    /// it again writes no second copy.
    @Test(.timeLimit(.minutes(1)))
    func savingAllNotesCanBeStopped() async throws {
        let fixture = try NotesFixture()
        let controller = fixture.controller
        let a = try fixture.recording("A")
        let b = try fixture.recording("B")
        let c = try fixture.recording("C")
        controller.saveAll([a, b, c], settings: fixture.settings)
        #expect(await waitUntil { fixture.writer.entered })
        #expect(controller.bulkProgress == NotesSyncController.BulkProgress(done: 0, total: 3))

        controller.cancelBulk()
        #expect(controller.bulkProgress == nil)
        #expect(fixture.events.last == .bulkStopped(written: 0, total: 3))

        fixture.writer.release()
        #expect(await waitUntil { controller.isIdle })
        #expect(fixture.files(in: fixture.vault) == ["A.md"])
        #expect(controller.record(for: a.id) != nil)
        #expect(controller.record(for: b.id) == nil)
        // The note that was being written is counted, not announced on its own.
        #expect(fixture.events.last == .bulkStopped(written: 1, total: 3))

        // Saved again: the note MSR wrote is recognised, not duplicated.
        controller.saveNow(a, settings: fixture.settings)
        #expect(await waitUntil { controller.isIdle })
        #expect(fixture.files(in: fixture.vault) == ["A.md"])
        #expect(fixture.events.last == .unchanged(recordingID: a.id, fileName: "A.md"))
        // And "Save all" works again.
        controller.saveAll([b, c], settings: fixture.settings)
        #expect(await waitUntil { controller.isIdle })
        #expect(fixture.files(in: fixture.vault) == ["A.md", "B.md", "C.md"])
        #expect(fixture.events.last == .bulkFinished(written: 2, total: 2))
    }

    /// A notes folder that does not answer is said so, and choosing another
    /// folder gets the notes moving again. What the hung write still puts in
    /// the old folder is recorded for that folder.
    @Test(.timeLimit(.minutes(1)))
    func aNotesFolderThatDoesNotAnswerIsNamedAndAnotherFolderWorks() async throws {
        let fixture = try NotesFixture(stall: .milliseconds(100))
        let controller = fixture.controller
        let a = try fixture.recording("A")
        let b = try fixture.recording("B")
        controller.saveAll([a, b], settings: fixture.settings)
        #expect(await waitUntil { controller.folderNotResponding })
        #expect(controller.bulkProgress != nil)
        #expect(fixture.files(in: fixture.vault).isEmpty)

        let other = fixture.root.appendingPathComponent("Other vault", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        controller.setFolder(other, persist: false)
        #expect(!controller.folderNotResponding)
        #expect(await waitUntil { fixture.files(in: other) == ["B.md"] })
        #expect(await waitUntil { controller.bulkProgress == nil })
        #expect(await waitUntil { controller.isIdle })
        #expect(fixture.events.last == .bulkFinished(written: 1, total: 2))

        // The old folder answers at last: its note is written and recorded
        // there, and nothing about the new folder changes.
        fixture.writer.release()
        #expect(await waitUntil { fixture.files(in: fixture.vault) == ["A.md"] })
        #expect(fixture.files(in: other) == ["B.md"])
        // Only recorded: the worker that was left behind reports nothing.
        try await Task.sleep(for: .milliseconds(150))
        #expect(fixture.events.last == .bulkFinished(written: 1, total: 2))
        #expect(!controller.folderNotResponding)
        #expect(controller.attention == nil)
        controller.setFolder(fixture.vault, persist: false)
        #expect(await waitUntil { controller.record(for: a.id) != nil })
    }

    private func waitUntil(timeout: TimeInterval = 10, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }
}
