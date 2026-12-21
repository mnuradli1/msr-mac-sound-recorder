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

    private func waitUntil(timeout: TimeInterval = 10, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }
}
