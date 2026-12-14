import AVFoundation
import Foundation
import Testing
import MSRCore
@testable import MSRServices
@testable import MSRMeetingRecorder

/// 1.4B review fixes: pure policies (no view model, no I/O beyond temp files).
@Suite("1.4B review fixes: policies")
struct HotfixReviewPolicyTests {
    // MARK: H3 — every automatic retry needs an incomplete upload

    @Test func clientRetriesOnlyWhatCannotHaveBeenProcessed() {
        for code in [URLError.Code.notConnectedToInternet, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed] {
            #expect(ElevenLabsTranscriptionClient.isRetryable(URLError(code), uploadCompleted: false), "\(code)")
            #expect(!ElevenLabsTranscriptionClient.isRetryable(URLError(code), uploadCompleted: true), "\(code)")
        }
        // Dropped connections are never retried inside the client.
        #expect(!ElevenLabsTranscriptionClient.isRetryable(URLError(.timedOut), uploadCompleted: false))
        #expect(!ElevenLabsTranscriptionClient.isRetryable(URLError(.networkConnectionLost), uploadCompleted: false))
        #expect(!ElevenLabsTranscriptionClient.isRetryable(CancellationError(), uploadCompleted: false))
        // 429: refused by the provider, retried whatever the progress.
        #expect(ElevenLabsTranscriptionClient.isRetryable(status: 429, uploadCompleted: true))
        #expect(ElevenLabsTranscriptionClient.isRetryable(status: 429, uploadCompleted: false))
        // 502/503 (L2): only when the body was not fully sent.
        for status in [502, 503] {
            #expect(ElevenLabsTranscriptionClient.isRetryable(status: status, uploadCompleted: false))
            #expect(!ElevenLabsTranscriptionClient.isRetryable(status: status, uploadCompleted: true))
        }
        for status in [400, 401, 413, 500, 504] {
            #expect(!ElevenLabsTranscriptionClient.isRetryable(status: status, uploadCompleted: false))
        }
    }

    @Test func classifierInfersProgressOnlyWhenItIsCertain() {
        let sent = TranscriptionUploadError(code: .notConnectedToInternet, uploadCompleted: true, bytesSent: 9, bytesExpected: 9, underlyingDescription: "x")
        #expect(TranscriptionFailureClassifier.kind(for: sent) == .networkAfterUploadCompleted)
        let unsent = TranscriptionUploadError(code: .cannotConnectToHost, uploadCompleted: false, bytesSent: 0, bytesExpected: 9, underlyingDescription: "x")
        #expect(TranscriptionFailureClassifier.kind(for: unsent) == .networkBeforeUploadCompleted)
        #expect(TranscriptionFailureKind.networkAfterUploadCompleted.mayHaveBeenProcessed)
        #expect(TranscriptionFailureKind.interruptedAfterUpload.mayHaveBeenProcessed)
        #expect(!TranscriptionFailureKind.networkBeforeUploadCompleted.mayHaveBeenProcessed)
        #expect(!TranscriptionFailureKind.interruptedAfterUpload.isRetrySafe)
    }

    @Test func trackerNeverCallsANearlyEmptyBodySentAndReportsMilestonesOnce() {
        // A body under the 64 KiB margin is not "nearly sent" before its first byte.
        let small = UploadProgressTracker(bodyBytes: 10_000)
        #expect(!small.uploadCompleted)
        small.record(totalBytesSent: 10_000, totalBytesExpectedToSend: 10_000)
        #expect(small.uploadCompleted)

        let events = EventLog()
        let tracker = UploadProgressTracker(bodyBytes: 1_000_000) { events.append($0) }
        tracker.begin()
        tracker.record(totalBytesSent: 100_000, totalBytesExpectedToSend: 1_000_000)
        #expect(events.values == [.started])
        tracker.record(totalBytesSent: 1_000_000, totalBytesExpectedToSend: 1_000_000)
        tracker.markResponseReceived()
        #expect(events.values == [.started, .completed])
    }

    // MARK: M4 — a flapping network does not burn the retry budget

    @Test func pathChangeNeverPullsARetryTooClose() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let far = now.addingTimeInterval(600)
        // Last attempt long ago: now + 5 s.
        #expect(TranscriptionRetryPolicy.retryDateAfterPathChange(current: far, lastAttemptAt: now.addingTimeInterval(-300), now: now)
                == now.addingTimeInterval(5))
        // Last attempt 3 s ago: 20 s after it.
        #expect(TranscriptionRetryPolicy.retryDateAfterPathChange(current: far, lastAttemptAt: now.addingTimeInterval(-3), now: now)
                == now.addingTimeInterval(17))
        // Already due sooner than the floor: unchanged (never pushed later).
        let soon = now.addingTimeInterval(2)
        #expect(TranscriptionRetryPolicy.retryDateAfterPathChange(current: soon, lastAttemptAt: nil, now: now) == soon)
        // Repeated flaps keep it at the floor, not at "now".
        var next = far
        for _ in 0..<10 {
            next = TranscriptionRetryPolicy.retryDateAfterPathChange(current: next, lastAttemptAt: now, now: now)
        }
        #expect(next == now.addingTimeInterval(20))
    }

    @Test func neverConnectedFailuresRightAfterAPathChangeAreFree() {
        let changed = Date(timeIntervalSince1970: 2_000_000)
        let safe = TranscriptionFailureKind.networkBeforeUploadCompleted
        func counts(_ code: URLError.Code?, after seconds: TimeInterval, kind: TranscriptionFailureKind = .networkBeforeUploadCompleted, changedAt: Date? = changed) -> Bool {
            TranscriptionRetryPolicy.countsTowardRetryBudget(kind: kind, urlErrorCode: code, failedAt: changed.addingTimeInterval(seconds), lastPathChangeAt: changedAt)
        }
        #expect(!counts(.notConnectedToInternet, after: 3))
        #expect(!counts(.cannotFindHost, after: 10))
        #expect(counts(.notConnectedToInternet, after: 10.5))
        #expect(counts(.notConnectedToInternet, after: 3, changedAt: nil))
        // Dropped connections (the upload started) always count.
        #expect(counts(.timedOut, after: 1))
        #expect(counts(.networkConnectionLost, after: 1))
        #expect(counts(nil, after: 1))
        #expect(counts(.notConnectedToInternet, after: 1, kind: .providerRejected))

        // Free retries keep the counted number; the total stays bounded at 8 attempts.
        let now = Date(timeIntervalSince1970: 3_000_000)
        #expect(TranscriptionRetryPolicy.decision(for: safe, automaticRetryCount: 1, uncountedRetryCount: 0, countsTowardBudget: false, now: now)
                == .retry(at: now.addingTimeInterval(120), retryNumber: 1))
        #expect(TranscriptionRetryPolicy.decision(for: safe, automaticRetryCount: 1, uncountedRetryCount: 0, countsTowardBudget: true, now: now)
                == .retry(at: now.addingTimeInterval(120), retryNumber: 2))
        #expect(TranscriptionRetryPolicy.decision(for: safe, automaticRetryCount: 3, uncountedRetryCount: 0, countsTowardBudget: false, now: now)
                == .retry(at: now.addingTimeInterval(600), retryNumber: 3))
        #expect(TranscriptionRetryPolicy.decision(for: safe, automaticRetryCount: 2, uncountedRetryCount: 5, countsTowardBudget: false, now: now)
                == .fail(automaticRetries: 2))
        #expect(TranscriptionRetryPolicy.decision(for: safe, automaticRetryCount: 1, uncountedRetryCount: 6, countsTowardBudget: true, now: now)
                == .fail(automaticRetries: 1))
        #expect(TranscriptionRetryPolicy.decision(for: .providerRejected, automaticRetryCount: 0, uncountedRetryCount: 0, countsTowardBudget: false, now: now)
                == .fail(automaticRetries: 0))

        var job = TranscriptionRetryTests.job(status: .running)
        job.markWaitingForAutomaticRetry("offline", failureKind: safe.rawValue, retryAt: now, countsTowardBudget: false, at: now)
        #expect(job.automaticRetryCount == 0)
        #expect(job.uncountedRetryCount == 1)
    }

    // MARK: H2 — relaunch never re-sends a job the provider may have processed

    @Test func launchRequeuesOnlyJobsWhoseUploadNeverStarted() {
        var notStarted = TranscriptionRetryTests.job(status: .running)
        notStarted.markInterruptedIfRunning()
        #expect(notStarted.status == .queued)
        #expect(notStarted.errorMessage?.contains("queued again") == true)

        var started = TranscriptionRetryTests.job(status: .running)
        started.uploadStartedAt = Date()
        started.markInterruptedIfRunning()
        #expect(started.status == .failed)
        #expect(started.lastFailureKind == TranscriptionFailureKind.interruptedAfterUpload.rawValue)
        #expect(started.errorMessage == TranscriptionJob.interruptedAfterUploadMessage)
        #expect(!TranscriptionRetryPolicy.isRunnable(started, now: Date().addingTimeInterval(86_400)))

        var completed = TranscriptionRetryTests.job(status: .running)
        completed.uploadStartedAt = Date()
        completed.uploadCompletedAt = Date()
        completed.markInterruptedIfRunning()
        #expect(completed.status == .failed)
        #expect(completed.lastFailureKind == TranscriptionFailureKind.interruptedAfterUpload.rawValue)

        // The transcript was received: re-queued so the queue publishes it from disk.
        var received = TranscriptionRetryTests.job(status: .running)
        received.uploadStartedAt = Date()
        received.markPublishing(transcriptFileName: "a.transcript.txt", contentSHA256: "abc")
        received.markInterruptedIfRunning()
        #expect(received.status == .queued)
        #expect(received.transcriptContentSHA256 == "abc")

        // A new attempt starts with no upload checkpoint.
        var rerun = completed
        rerun.markRunning()
        #expect(rerun.uploadStartedAt == nil)
        #expect(rerun.uploadCompletedAt == nil)
    }

    @Test func oldJobFilesDecodeWithoutUploadCheckpointsAndNewOnesRoundTrip() throws {
        let json = #"""
        {"id":"6B1F4B8E-2B47-4B3C-9C77-2E1E7F0C1A11","recordingID":"0E3B6B5C-7D7B-4C49-9E33-6F55C9F6D0A2",
         "recordingName":"Weekly","audioFileName":"recording.m4a","provider":"elevenlabs","status":"running",
         "attemptCount":1,"startedAt":"2026-11-02T09:00:00Z","updatedAt":"2026-11-02T09:05:00Z",
         "automaticRetryCount":1}
        """#
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var old = try decoder.decode(TranscriptionJob.self, from: Data(json.utf8))
        #expect(old.uploadStartedAt == nil)
        #expect(old.uploadCompletedAt == nil)
        #expect(old.uncountedRetryCount == 0)
        // A job saved by 1.4B (no checkpoint) is re-queued as before.
        old.markInterruptedIfRunning()
        #expect(old.status == .queued)

        var job = TranscriptionRetryTests.job(status: .running)
        job.uploadStartedAt = Date(timeIntervalSince1970: 1_800_000_000)
        job.uploadCompletedAt = Date(timeIntervalSince1970: 1_800_000_060)
        job.uncountedRetryCount = 2
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoded = try decoder.decode(TranscriptionJob.self, from: encoder.encode(job))
        #expect(decoded.uploadStartedAt == job.uploadStartedAt)
        #expect(decoded.uploadCompletedAt == job.uploadCompletedAt)
        #expect(decoded.uncountedRetryCount == 2)
    }

    // MARK: H4 — range transcripts keep the recording's time base

    @Test func rangeSegmentsAreMovedToTheRangeStart() {
        let segments = [
            TranscriptSegment(speaker: "Speaker 1", startTime: 0, endTime: 2.5, text: "a"),
            TranscriptSegment(speaker: "Speaker 2", startTime: nil, endTime: nil, text: "b")
        ]
        let moved = TranscriptPublisher.offsetSegments(segments, by: 90)
        #expect(moved[0].startTime == 90)
        #expect(moved[0].endTime == 92.5)
        #expect(moved[1].startTime == nil)
        #expect(moved.map(\.id) == segments.map(\.id))
        #expect(TranscriptPublisher.offsetSegments(segments, by: 0) == segments)
    }

    @Test func overLimitMessagesNoLongerSuggestTranscribingInParts() {
        for error in [
            TranscriptionUploadLimitError.tooLarge(bytes: 6_000_000_000, limit: 5_000_000_000, provider: .elevenLabs),
            TranscriptionUploadLimitError.tooLong(seconds: 20 * 3_600, limit: 15 * 3_600, provider: .elevenLabs)
        ] {
            let text = TranscriptionErrorMessage.message(for: error)
            #expect(!text.contains("in parts"))
            #expect(text.contains("Save trimmed copy"))
            #expect(text.contains("other provider"))
        }
    }

    // MARK: L1 — billing pause expiry

    @Test func billingPausesExpireAfterADay() {
        let now = Date(timeIntervalSince1970: 4_000_000)
        let pauses: [AIProvider: Date] = [
            .elevenLabs: now.addingTimeInterval(-3_600),
            .openAI: now.addingTimeInterval(-25 * 3_600)
        ]
        #expect(BillingPauseStore.active(pauses, now: now) == [.elevenLabs: now.addingTimeInterval(-3_600)])
    }

    // MARK: L3 — the mono upload keeps both sides of a stereo call

    @Test(.timeLimit(.minutes(1)))
    func monoDownmixKeepsALeftOnlyAndARightOnlyTone() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("msr-downmix-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var levels: [Float] = []
        for channel in 0..<2 {
            let source = folder.appendingPathComponent("tone-\(channel).wav")
            try Self.writeStereoTone(to: source, toneChannel: channel)
            let output = folder.appendingPathComponent("mono-\(channel).m4a")
            try await TranscriptionAudioPreparer.compressForUpload(sourceURL: source, destinationURL: output, trimRange: nil, bitRate: 64_000)
            let file = try AVAudioFile(forReading: output)
            #expect(file.fileFormat.channelCount == 1)
            levels.append(try Self.rms(of: file))
        }
        let left = levels[0]
        let right = levels[1]
        #expect(left > 0.02, "left-only tone was dropped (rms \(left))")
        #expect(right > 0.02, "right-only tone was dropped (rms \(right))")
        let louder: Float = max(left, right)
        let quieter: Float = max(min(left, right), 0.000_1)
        let ratio: Float = louder / quieter
        #expect(ratio < 1.5, "sides differ: left \(left), right \(right)")
    }

    static func writeStereoTone(to url: URL, toneChannel: Int) throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let frames: AVAudioFrameCount = 48_000 * 2
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        for channel in 0..<2 {
            let data = try #require(buffer.floatChannelData?[channel])
            for frame in 0..<Int(frames) {
                data[frame] = channel == toneChannel ? Float(0.3 * sin(2 * .pi * 440 * Double(frame) / 48_000)) : 0
            }
        }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        try file.write(from: buffer)
    }

    static func rms(of file: AVAudioFile) throws -> Float {
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        let samples = try #require(buffer.floatChannelData?[0])
        let count = Int(buffer.frameLength)
        guard count > 0 else { return 0 }
        var sum: Float = 0
        for index in 0..<count { sum += samples[index] * samples[index] }
        return (sum / Float(count)).squareRoot()
    }
}

private final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [TranscriptionUploadEvent] = []
    func append(_ event: TranscriptionUploadEvent) { lock.withLock { events.append(event) } }
    var values: [TranscriptionUploadEvent] { lock.withLock { events } }
}

/// 1.4B review fixes through the view model (replay recorder, private
/// library, stub provider: nothing reaches a provider or the user's library).
@Suite("1.4B review fixes: view model", .serialized)
@MainActor
struct HotfixReviewModelTests {
    // MARK: H1 — a stale editor never overwrites a published transcript

    @Test func aPublishedTranscriptSurvivesSelectingAnotherRecording() async throws {
        let fixture = try SessionFixture()
        let model = fixture.model
        let alpha = try fixture.addRecording(name: "Alpha", transcript: "Speaker 1:\nOld.")
        let bravo = try fixture.addRecording(name: "Bravo")
        await model.refreshLibrary()
        model.select(try #require(model.recordings.first { $0.id == alpha.id }))
        #expect(model.transcriptText == "Speaker 1:\nOld.")
        // The job publishes Alpha's transcript; before the view model's
        // refresh has updated the editor, the user selects Bravo.
        _ = try fixture.library.writeTranscript("Speaker 1:\nPublished.", for: alpha)
        model.select(try #require(model.recordings.first { $0.id == bravo.id }))
        #expect(try String(contentsOf: alpha.transcriptURL, encoding: .utf8) == "Speaker 1:\nPublished.")
        // Every other flushing path is equally harmless.
        model.select(try #require(model.recordings.first { $0.id == alpha.id }))
        _ = try fixture.library.writeTranscript("Speaker 1:\nPublished again.", for: alpha)
        model.flushPendingEdits()
        await model.importRecordings(from: [])
        #expect(try String(contentsOf: alpha.transcriptURL, encoding: .utf8) == "Speaker 1:\nPublished again.")
        #expect(!model.transcriptDirty)
    }

    @Test func aDirtyEditorStillSavesAndAReloadKeepsWhatWasTyped() async throws {
        let fixture = try SessionFixture()
        let model = fixture.model
        let alpha = try fixture.addRecording(name: "Alpha", transcript: "Speaker 1:\nOld.", summary: "Old summary")
        let bravo = try fixture.addRecording(name: "Bravo")
        await model.refreshLibrary()
        model.select(try #require(model.recordings.first { $0.id == alpha.id }))
        model.transcriptText = "Speaker 1:\nTyped."
        model.userEditedTranscript()
        #expect(model.transcriptDirty)
        // A background refresh (folder watcher) does not discard it.
        await model.refreshLibrary()
        #expect(model.transcriptText == "Speaker 1:\nTyped.")
        model.summaryText = "Typed summary"
        model.userEditedSummary()
        model.select(try #require(model.recordings.first { $0.id == bravo.id }))
        #expect(try String(contentsOf: alpha.transcriptURL, encoding: .utf8) == "Speaker 1:\nTyped.")
        #expect(try String(contentsOf: alpha.summaryURL, encoding: .utf8) == "Typed summary")
        #expect(!model.transcriptDirty && !model.summaryDirty)
    }

    @Test func anExternalChangeKeepsBothTextsInAConflictCopy() async throws {
        let fixture = try SessionFixture()
        let model = fixture.model
        let alpha = try fixture.addRecording(name: "Alpha", transcript: "Speaker 1:\nOld.")
        await model.refreshLibrary()
        let selected = try #require(model.recordings.first { $0.id == alpha.id })
        model.select(selected)
        model.transcriptText = "Speaker 1:\nMine."
        model.userEditedTranscript()
        // Another writer (a published transcript, another app) lands first.
        try Data("Speaker 1:\nTheirs.".utf8).write(to: alpha.transcriptURL)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(5)], ofItemAtPath: alpha.transcriptURL.path)
        model.flushTranscriptEdits()
        #expect(try String(contentsOf: alpha.transcriptURL, encoding: .utf8) == "Speaker 1:\nTheirs.")
        let conflicts = try FileManager.default.contentsOfDirectory(atPath: fixture.folder.path)
            .filter { selected.ownsEditorConflictFile($0) }
        #expect(conflicts.count == 1)
        let conflict = try #require(conflicts.first)
        #expect(conflict.hasPrefix("\(selected.storageBaseName).transcript.conflict-") && conflict.hasSuffix(".txt"))
        #expect(try String(contentsOf: fixture.folder.appendingPathComponent(conflict), encoding: .utf8) == "Speaker 1:\nMine.")
        #expect(model.transcriptText == "Speaker 1:\nMine.")
        #expect(model.activityNotice?.severity == .warning)
        #expect(model.activityNotice?.message.contains(conflict) == true)
        let conflictURL = fixture.folder.appendingPathComponent(conflict)

        // Typing on never re-arms an overwrite: the copy follows, the file stays,
        // and a reload (folder watcher) keeps what the user typed.
        model.transcriptText = "Speaker 1:\nMine, more."
        model.userEditedTranscript()
        model.flushTranscriptEdits()
        await model.refreshLibrary()
        #expect(try String(contentsOf: alpha.transcriptURL, encoding: .utf8) == "Speaker 1:\nTheirs.")
        #expect(model.transcriptText == "Speaker 1:\nMine, more.")
        #expect(try String(contentsOf: conflictURL, encoding: .utf8) == "Speaker 1:\nMine, more.")
        let copies = try FileManager.default.contentsOfDirectory(atPath: fixture.folder.path)
            .filter { selected.ownsEditorConflictFile($0) }
        #expect(copies == [conflict])
        // The conflict copy belongs to the recording: deleting it removes the copy.
        model.delete(try #require(model.recordings.first { $0.id == alpha.id }))
        #expect(await waitUntil { !FileManager.default.fileExists(atPath: conflictURL.path) })
    }

    @Test func programmaticTextNeverMarksTheEditorDirty() async throws {
        let fixture = try SessionFixture()
        let model = fixture.model
        let alpha = try fixture.addRecording(name: "Alpha", transcript: "Speaker 1:\nOld.")
        await model.refreshLibrary()
        let selected = try #require(model.recordings.first { $0.id == alpha.id })
        model.select(selected)
        model.setEditorText(transcript: "Speaker 1:\nShown.", summary: nil, for: selected)
        #expect(!model.transcriptDirty)
        model.flushTranscriptEdits()
        #expect(try String(contentsOf: alpha.transcriptURL, encoding: .utf8) == "Speaker 1:\nOld.")
        #expect(model.editorRecordingID == alpha.id)
    }

    // MARK: H4 — range transcription asks before replacing, and keeps times

    @Test func rangeTranscriptionOverATranscriptAsksFirst() async throws {
        let fixture = try SessionFixture()
        let model = fixture.model
        let alpha = try fixture.addRecording(name: "Alpha", transcript: "Speaker 1:\nFull meeting.")
        let bravo = try fixture.addRecording(name: "Bravo")
        await model.refreshLibrary()
        fixture.stub.set(.delayed(5, 401, Data("slow".utf8)), path: fixture.transcriptionPath)
        model.select(try #require(model.recordings.first { $0.id == alpha.id }))
        model.playback.trimStartSeconds = 5
        model.playback.trimEndSeconds = 12
        model.transcribeSelectedRange()
        let confirmation = try #require(model.rangeTranscriptionConfirmation)
        #expect(model.job(for: alpha.id) == nil)
        #expect(model.rangeTranscriptionMessage(confirmation)
                == "Replace the current transcript with a transcript of the selected range (00:05–00:12)?")
        model.cancelRangeTranscription()
        #expect(model.rangeTranscriptionConfirmation == nil)
        #expect(model.job(for: alpha.id) == nil)
        model.transcribeSelectedRange()
        model.confirmRangeTranscription()
        let job = try #require(model.job(for: alpha.id))
        #expect(job.replacingExistingTranscript)
        #expect(job.trimStartSeconds == 5)
        #expect(job.trimEndSeconds == 12)
        model.cancelTranscription(recordingID: alpha.id)
        #expect(await waitUntil { model.activeTranscriptionJob == nil })

        // No transcript yet: queued at once, not replacing anything.
        model.select(try #require(model.recordings.first { $0.id == bravo.id }))
        model.playback.trimStartSeconds = 3
        model.playback.trimEndSeconds = 9
        model.transcribeSelectedRange()
        #expect(model.rangeTranscriptionConfirmation == nil)
        let direct = try #require(model.job(for: bravo.id))
        #expect(!direct.replacingExistingTranscript)
        #expect(direct.trimStartSeconds == 3)
        model.cancelTranscription(recordingID: bravo.id)
        #expect(await waitUntil { model.activeTranscriptionJob == nil })
    }

    @Test func aPublishedRangeTranscriptUsesTheRecordingsTimes() async throws {
        let fixture = try SessionFixture()
        let alpha = try fixture.addRecording(name: "Alpha")
        var job = TranscriptionJob.queue(
            recordingID: alpha.id, recordingName: alpha.displayName, audioFileName: alpha.audioURL.lastPathComponent,
            provider: .elevenLabs, trimStartSeconds: 60, trimEndSeconds: 75
        )
        job.markRunning()
        let decoded = TranscribeResponse(text: "Speaker 1:\nHello.", provider: .elevenLabs, languageCode: nil, segments: [
            TranscriptSegment(speaker: "Speaker 1", startTime: 1, endTime: 4, text: "Hello.")
        ])
        let result = try await TranscriptPublisher.publish(
            job: job, recording: alpha, decoded: decoded, autoTitleRequested: false, library: fixture.library
        )
        #expect(result.segments.first?.startTime == 61)
        #expect(result.segments.first?.endTime == 64)
        #expect(fixture.library.loadTranscriptSegments(for: result.recording).first?.startTime == 61)
    }

    // MARK: M2 — "Retry all failed" leaves possibly-billed jobs out by default

    @Test func retryAllLeavesPossiblyProcessedJobsOutUnlessChosen() async throws {
        let fixture = try SessionFixture()
        let model = fixture.model
        let plain = try fixture.addRecording(name: "Plain", transcript: "Speaker 1:\nEarlier.")
        let afterUpload = try fixture.addRecording(name: "After upload")
        let interrupted = try fixture.addRecording(name: "Interrupted")
        let store = TranscriptionJobStore(folderURL: fixture.folder)
        let kinds: [(RecordingItem, TranscriptionFailureKind)] = [
            (plain, .networkBeforeUploadCompleted), (afterUpload, .networkAfterUploadCompleted), (interrupted, .interruptedAfterUpload)
        ]
        for (recording, kind) in kinds {
            var job = TranscriptionJob.queue(
                recordingID: recording.id, recordingName: recording.displayName,
                audioFileName: recording.audioURL.lastPathComponent, provider: .elevenLabs,
                replacingExistingTranscript: recording.id == plain.id,
                trimStartSeconds: recording.id == plain.id ? 4 : nil,
                trimEndSeconds: recording.id == plain.id ? 10 : nil
            )
            job.markFailed("failed", failureKind: kind.rawValue)
            try store.save(job)
        }
        fixture.stub.set(.delayed(5, 401, Data("slow".utf8)), path: fixture.transcriptionPath)
        await model.refreshLibrary()

        model.requestRetryAllFailedTranscriptions()
        let summary = try #require(model.retryAllFailedConfirmation)
        #expect(summary.recordingIDs == [plain.id])
        #expect(Set(summary.possiblyProcessedIDs) == [afterUpload.id, interrupted.id])
        #expect(!summary.includePossiblyProcessed)
        #expect(model.retryAllFailedTitle(summary) == "Retry 1 transcription?")
        #expect(model.retryAllPossiblyProcessedLabel(summary)
                == "Also retry 2 recordings that may already have been processed (may be billed again)")
        model.confirmRetryAllFailedTranscriptions()
        let requeued = try #require(model.job(for: plain.id))
        #expect(requeued.status == .queued || requeued.status == .running)
        #expect(requeued.trimStartSeconds == 4)
        #expect(requeued.trimEndSeconds == 10)
        #expect(requeued.replacingExistingTranscript)
        #expect(model.job(for: afterUpload.id)?.status == .failed)
        #expect(model.job(for: interrupted.id)?.status == .failed)

        // Opting in queues them too.
        model.requestRetryAllFailedTranscriptions()
        model.setRetryAllIncludesPossiblyProcessed(true)
        let opted = try #require(model.retryAllFailedConfirmation)
        #expect(model.retryAllFailedTitle(opted) == "Retry 2 transcriptions?")
        model.confirmRetryAllFailedTranscriptions()
        #expect(model.job(for: afterUpload.id)?.status != .failed)
        #expect(model.job(for: interrupted.id)?.status != .failed)
        for recording in [plain, afterUpload, interrupted] { model.cancelTranscription(recordingID: recording.id) }
        #expect(await waitUntil { model.activeTranscriptionJob == nil })
    }

    // MARK: H2 — the queue never re-sends a job whose upload had started

    @Test(.timeLimit(.minutes(1)))
    func aRequeuedJobThatCannotBePublishedFromDiskFailsInsteadOfUploading() async throws {
        let fixture = try SessionFixture()
        let model = fixture.model
        let alpha = try fixture.addRecording(name: "Alpha")
        var job = TranscriptionJob.queue(
            recordingID: alpha.id, recordingName: alpha.displayName, audioFileName: alpha.audioURL.lastPathComponent, provider: .elevenLabs
        )
        job.markRunning()
        job.uploadStartedAt = Date()
        job.markPublishing(transcriptFileName: alpha.transcriptURL.lastPathComponent, contentSHA256: "not-on-disk")
        job.markInterruptedIfRunning()
        #expect(job.status == .queued)
        try TranscriptionJobStore(folderURL: fixture.folder).save(job)
        await model.refreshLibrary()
        model.wakeTranscriptionsWaitingForRetry()
        #expect(await waitUntil { model.job(for: alpha.id)?.status == .failed })
        #expect(model.job(for: alpha.id)?.lastFailureKind == TranscriptionFailureKind.interruptedAfterUpload.rawValue)
        #expect(fixture.stub.requestCount(path: fixture.transcriptionPath) == 0)
    }

    @Test(.timeLimit(.minutes(1)))
    func theUploadStartIsCheckpointedAndQuitKnowsAboutIt() async throws {
        let fixture = try SessionFixture()
        let model = fixture.model
        let alpha = try fixture.addRecording(name: "Alpha")
        await model.refreshLibrary()
        #expect(!model.transcriptionUploadInFlight)
        fixture.stub.set(.delayed(5, 401, Data("slow".utf8)), path: fixture.transcriptionPath)
        model.select(try #require(model.recordings.first { $0.id == alpha.id }))
        await model.transcribeSelected()
        #expect(await waitUntil { model.job(for: alpha.id)?.uploadStartedAt != nil })
        let onDisk = try #require(TranscriptionJobStore(folderURL: fixture.folder).loadIfExists(recordingID: alpha.id))
        #expect(onDisk.status == .running)
        #expect(onDisk.uploadStartedAt != nil)
        #expect(model.transcriptionUploadInFlight)
        // What the next launch would do with it.
        var relaunched = onDisk
        relaunched.markInterruptedIfRunning()
        #expect(relaunched.status == .failed)
        model.cancelTranscription(recordingID: alpha.id)
        #expect(await waitUntil { model.activeTranscriptionJob == nil })
        #expect(!model.transcriptionUploadInFlight)
    }

    // MARK: M3 — Stop does not end playback or switch away from an edit

    @Test func stopKeepsTheSelectionWhilePlayingOrAfterAnEdit() async throws {
        let fixture = try SessionFixture()
        let model = fixture.model
        model.playbackMuted = true
        let alpha = try fixture.addRecording(name: "Alpha", transcript: "Speaker 1:\nOld.")
        await model.refreshLibrary()
        model.select(try #require(model.recordings.first { $0.id == alpha.id }))

        await model.startRecording()
        model.togglePlayback()
        #expect(model.isPlaying)
        await model.stopRecording()
        #expect(model.selectedRecording?.id == alpha.id)
        #expect(model.isPlaying)
        let saved = try #require(model.activityNotice?.openRecordingID)
        #expect(saved != alpha.id)
        model.stopPlayback()
        model.clearActivityNotice()

        // An edit made (and already saved) during the session counts too.
        await model.startRecording()
        model.transcriptText = "Speaker 1:\nEdited during the session."
        model.userEditedTranscript()
        model.flushTranscriptEdits()
        #expect(!model.transcriptDirty)
        await model.stopRecording()
        #expect(model.selectedRecording?.id == alpha.id)
        #expect(model.activityNotice?.openRecordingID != nil)
    }

    // MARK: L1 — the billing pause survives a relaunch

    @Test func billingPausePersistsAndIsLiftedByResumeOrADay() throws {
        let suiteName = "msr-billing-test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = BillingPauseStore(defaults: defaults)
        store.save(.elevenLabs, since: Date().addingTimeInterval(-3_600))
        store.save(.openAI, since: Date().addingTimeInterval(-25 * 3_600))
        let fixture = try SessionFixture()
        let model = AppViewModel(
            recorder: FileReplayRecorder(clipURL: SessionFixture.clip),
            recordingsFolderOverride: fixture.folder,
            keyStore: APIKeyStore(environment: ["ELEVENLABS_API_KEY": "test-elevenlabs"], keychain: SessionTestKeychain()),
            billingPauseDefaults: defaults
        )
        model.restoreBillingPauses()
        #expect(model.billingPausedProviders == [.elevenLabs])
        #expect(model.billingNotice != nil)
        // The expired one was dropped from the store.
        let remaining: Set<AIProvider> = Set(store.load().keys)
        #expect(remaining == [.elevenLabs])
        model.resumeTranscriptionQueue()
        #expect(model.billingPausedProviders.isEmpty)
        #expect(store.load().isEmpty)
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
