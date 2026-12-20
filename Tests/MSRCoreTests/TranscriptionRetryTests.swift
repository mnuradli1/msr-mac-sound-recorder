import AVFoundation
import Foundation
import Testing
import MSRCore
@testable import MSRServices
@testable import MSRMeetingRecorder

/// 1.4B: smaller uploads, knowing whether an upload completed, and bounded,
/// connectivity-aware automatic retries that never touch older failures.
@Suite("Transcription retry and upload preparation")
struct TranscriptionRetryTests {
    // MARK: Classification

    static let classificationTable: [(URLError.Code, Bool, TranscriptionFailureKind)] = [
        (URLError.Code.notConnectedToInternet, false, TranscriptionFailureKind.networkBeforeUploadCompleted),
        // H3: a code only narrows; once the whole upload was sent nothing is retry-safe.
        (URLError.Code.notConnectedToInternet, true, TranscriptionFailureKind.networkAfterUploadCompleted),
        (URLError.Code.cannotConnectToHost, false, TranscriptionFailureKind.networkBeforeUploadCompleted),
        (URLError.Code.cannotConnectToHost, true, TranscriptionFailureKind.networkAfterUploadCompleted),
        (URLError.Code.cannotFindHost, false, TranscriptionFailureKind.networkBeforeUploadCompleted),
        (URLError.Code.dnsLookupFailed, true, TranscriptionFailureKind.networkAfterUploadCompleted),
        (URLError.Code.dataNotAllowed, false, TranscriptionFailureKind.networkBeforeUploadCompleted),
        (URLError.Code.dataNotAllowed, true, TranscriptionFailureKind.networkAfterUploadCompleted),
        (URLError.Code.internationalRoamingOff, true, TranscriptionFailureKind.networkAfterUploadCompleted),
        (URLError.Code.networkConnectionLost, false, TranscriptionFailureKind.networkBeforeUploadCompleted),
        (URLError.Code.networkConnectionLost, true, TranscriptionFailureKind.networkAfterUploadCompleted),
        (URLError.Code.timedOut, false, TranscriptionFailureKind.networkBeforeUploadCompleted),
        (URLError.Code.timedOut, true, TranscriptionFailureKind.networkAfterUploadCompleted),
        (URLError.Code.badServerResponse, false, TranscriptionFailureKind.other),
        (URLError.Code.secureConnectionFailed, false, TranscriptionFailureKind.other),
        (URLError.Code.cancelled, false, TranscriptionFailureKind.other)
    ]

    @Test(arguments: TranscriptionRetryTests.classificationTable)
    func classifiesNetworkFailures(code: URLError.Code, uploadCompleted: Bool, expected: TranscriptionFailureKind) {
        #expect(TranscriptionFailureKind.classify(urlErrorCode: code, uploadCompleted: uploadCompleted) == expected)
    }

    @Test func classifierMapsEveryErrorType() {
        let incomplete = TranscriptionUploadError(code: .timedOut, uploadCompleted: false, bytesSent: 10, bytesExpected: 1_000_000, underlyingDescription: "t")
        let complete = TranscriptionUploadError(code: .timedOut, uploadCompleted: true, bytesSent: 1_000_000, bytesExpected: 1_000_000, underlyingDescription: "t")
        #expect(TranscriptionFailureClassifier.kind(for: incomplete) == .networkBeforeUploadCompleted)
        #expect(TranscriptionFailureClassifier.kind(for: complete) == .networkAfterUploadCompleted)
        // Progress unknown: a plain dropped connection is ambiguous; one that never opened is not.
        #expect(TranscriptionFailureClassifier.kind(for: URLError(.networkConnectionLost)) == .networkAfterUploadCompleted)
        #expect(TranscriptionFailureClassifier.kind(for: URLError(.cannotFindHost)) == .networkBeforeUploadCompleted)
        #expect(TranscriptionFailureClassifier.kind(for: ProviderError.providerRejected(401, "bad key")) == .providerRejected)
        #expect(TranscriptionFailureClassifier.kind(for: ProviderError.providerRejected(429, "slow down")) == .providerRejected)
        #expect(TranscriptionFailureClassifier.kind(for: ProviderError.providerRejected(500, "oops")) == .providerFailed)
        #expect(TranscriptionFailureClassifier.kind(for: TranscriptionUploadLimitError.tooLarge(bytes: 6, limit: 5, provider: .elevenLabs)) == .fileTooLarge)
        #expect(TranscriptionFailureClassifier.kind(for: CocoaError(.fileReadCorruptFile)) == .other)
    }

    // MARK: Upload progress bookkeeping

    @Test func trackerKnowsWhetherTheBodyWasSent() {
        let tracker = UploadProgressTracker(bodyBytes: 10_000_000)
        #expect(!tracker.uploadCompleted)
        tracker.record(totalBytesSent: 4_000_000, totalBytesExpectedToSend: 10_000_000)
        #expect(tracker.bytesSent == 4_000_000)
        #expect(!tracker.uploadCompleted)
        // Out-of-order callbacks never move progress backwards.
        tracker.record(totalBytesSent: 3_000_000, totalBytesExpectedToSend: 10_000_000)
        #expect(tracker.bytesSent == 4_000_000)
        // Within the last 64 KiB counts as sent (a callback may still be in flight).
        tracker.record(totalBytesSent: 10_000_000 - 32_000, totalBytesExpectedToSend: 10_000_000)
        #expect(tracker.uploadCompleted)
        tracker.record(totalBytesSent: 10_000_000, totalBytesExpectedToSend: 10_000_000)
        #expect(tracker.uploadCompleted)
    }

    @Test func trackerFallsBackToTheKnownBodySizeAndTreatsUnknownAsSent() {
        let known = UploadProgressTracker(bodyBytes: 5_000_000)
        known.record(totalBytesSent: 1_000, totalBytesExpectedToSend: NSURLSessionTransferSizeUnknown)
        #expect(known.bytesExpected == 5_000_000)
        #expect(!known.uploadCompleted)
        let unknown = UploadProgressTracker(bodyBytes: nil)
        #expect(unknown.bytesExpected == nil)
        #expect(unknown.uploadCompleted)
    }

    @Test func wrappingKeepsCancellationAndCarriesProgress() {
        let tracker = UploadProgressTracker(bodyBytes: 2_000_000)
        tracker.record(totalBytesSent: 500_000, totalBytesExpectedToSend: 2_000_000)
        let wrapped = TranscriptionUploadError.wrap(URLError(.networkConnectionLost), tracker: tracker)
        let typed = wrapped as? TranscriptionUploadError
        #expect(typed?.code == .networkConnectionLost)
        #expect(typed?.uploadCompleted == false)
        #expect(typed?.bytesSent == 500_000)
        #expect(typed?.failureKind == .networkBeforeUploadCompleted)
        #expect((TranscriptionUploadError.wrap(URLError(.cancelled), tracker: tracker) as? URLError)?.code == .cancelled)
        #expect(TranscriptionUploadError.wrap(CancellationError(), tracker: tracker) is CancellationError)
        #expect(TranscriptionUploadError.wrap(ProviderError.invalidResponse, tracker: tracker) is ProviderError)
    }

    @Test func messagesNeverClaimARetryThatDidNotHappen() {
        let ambiguous = TranscriptionUploadError(code: .networkConnectionLost, uploadCompleted: true, bytesSent: 9, bytesExpected: 9, underlyingDescription: "lost")
        let ambiguousText = TranscriptionErrorMessage.message(for: ambiguous)
        #expect(ambiguousText.contains("not retried automatically"))
        let early = TranscriptionUploadError(code: .timedOut, uploadCompleted: false, bytesSent: 1, bytesExpected: 9, underlyingDescription: "t")
        let earlyText = TranscriptionErrorMessage.message(for: early)
        #expect(earlyText.contains("timed out"))
        #expect(!earlyText.contains("automatically"))
        #expect(!TranscriptionErrorMessage.message(for: URLError(.notConnectedToInternet)).contains("automatically"))
        #expect(TranscriptionErrorMessage.afterAutomaticRetries("Network failed.", count: 0) == "Network failed.")
        #expect(TranscriptionErrorMessage.afterAutomaticRetries("Network failed.", count: 3).contains("Retried automatically 3 times"))
        #expect(TranscriptionErrorMessage.afterAutomaticRetries("Network failed.", count: 1).contains("Retried automatically once"))
        // ElevenLabs reports an unpaid invoice as HTTP 401: not a bad key.
        let payment = ProviderError.providerRejected(401, #"{"detail":{"type":"payment_required","code":"payment_issue"}}"#)
        #expect(TranscriptionErrorMessage.message(for: payment) == TranscriptionErrorMessage.billingMessage)
        #expect(!TranscriptionErrorMessage.message(for: payment).contains("key was rejected"))
        #expect(TranscriptionErrorMessage.message(for: ProviderError.providerRejected(401, "invalid_api_key")).contains("key was rejected"))
    }

    // MARK: Retry policy (pure)

    @Test func retryPolicyTable() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let safe = TranscriptionFailureKind.networkBeforeUploadCompleted
        #expect(TranscriptionRetryPolicy.decision(for: safe, automaticRetryCount: 0, now: now) == .retry(at: now.addingTimeInterval(30), retryNumber: 1))
        #expect(TranscriptionRetryPolicy.decision(for: safe, automaticRetryCount: 1, now: now) == .retry(at: now.addingTimeInterval(120), retryNumber: 2))
        #expect(TranscriptionRetryPolicy.decision(for: safe, automaticRetryCount: 2, now: now) == .retry(at: now.addingTimeInterval(600), retryNumber: 3))
        #expect(TranscriptionRetryPolicy.decision(for: safe, automaticRetryCount: 3, now: now) == .fail(automaticRetries: 3))
        #expect(TranscriptionRetryPolicy.decision(for: safe, automaticRetryCount: 9, now: now) == .fail(automaticRetries: 9))
        #expect(TranscriptionRetryPolicy.decision(for: safe, automaticRetryCount: -1, now: now) == .retry(at: now.addingTimeInterval(30), retryNumber: 1))
        for kind in TranscriptionFailureKind.allCases where kind != safe {
            for count in 0...3 {
                #expect(TranscriptionRetryPolicy.decision(for: kind, automaticRetryCount: count, now: now) == .fail(automaticRetries: count),
                        "\(kind) after \(count) retries must not be retried")
            }
        }
    }

    @Test func runnableAndWakeDates() {
        let now = Date(timeIntervalSince1970: 2_000_000)
        var queued = Self.job(status: .queued)
        #expect(TranscriptionRetryPolicy.isRunnable(queued, now: now))
        #expect(!TranscriptionRetryPolicy.isWaitingForRetry(queued))
        queued.markWaitingForAutomaticRetry("offline", failureKind: TranscriptionFailureKind.networkBeforeUploadCompleted.rawValue, retryAt: now.addingTimeInterval(30), at: now)
        #expect(queued.status == .queued)
        #expect(queued.automaticRetryCount == 1)
        #expect(TranscriptionRetryPolicy.isWaitingForRetry(queued))
        #expect(!TranscriptionRetryPolicy.isRunnable(queued, now: now))
        #expect(TranscriptionRetryPolicy.isRunnable(queued, now: now.addingTimeInterval(30)))
        let other = Self.job(status: .queued, nextAttemptAt: now.addingTimeInterval(10))
        #expect(TranscriptionRetryPolicy.nextWakeDate(for: [queued, other, Self.job(status: .failed, nextAttemptAt: now.addingTimeInterval(5))], now: now)
                == now.addingTimeInterval(10))
        #expect(TranscriptionRetryPolicy.nextWakeDate(for: [Self.job(status: .queued)], now: now) == nil)
        // Running keeps the count; cancel and completion clear the wait.
        var running = queued
        running.markRunning(at: now)
        #expect(running.automaticRetryCount == 1)
        #expect(running.nextAttemptAt == nil)
        var cancelled = queued
        cancelled.markCancelled()
        #expect(cancelled.nextAttemptAt == nil)
        #expect(!TranscriptionRetryPolicy.isRunnable(cancelled, now: now.addingTimeInterval(60)))
        var failed = queued
        failed.markFailed("gave up", failureKind: "x")
        #expect(failed.nextAttemptAt == nil)
        #expect(failed.lastFailureKind == "x")
    }

    /// Jobs that failed before 1.4B have none of the new fields: they decode
    /// as never retried and are never runnable (no automatic retry on upgrade).
    @Test func legacyFailedJobsAreNeverRetriedAutomatically() throws {
        let json = #"""
        {"id":"6B1F4B8E-2B47-4B3C-9C77-2E1E7F0C1A11","recordingID":"0E3B6B5C-7D7B-4C49-9E33-6F55C9F6D0A2",
         "recordingName":"Weekly","audioFileName":"recording.m4a","provider":"elevenlabs","status":"failed",
         "attemptCount":1,"startedAt":"2026-11-02T09:00:00Z","updatedAt":"2026-11-02T09:05:00Z",
         "errorMessage":"Network connection failed during transcription. Check the connection and retry."}
        """#
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let job = try decoder.decode(TranscriptionJob.self, from: Data(json.utf8))
        #expect(job.automaticRetryCount == 0)
        #expect(job.nextAttemptAt == nil)
        #expect(job.lastFailureKind == nil)
        #expect(job.preparedBytes == nil)
        let farFuture = Date().addingTimeInterval(365 * 86_400)
        #expect(!TranscriptionRetryPolicy.isRunnable(job, now: farFuture))
        #expect(!TranscriptionRetryPolicy.isWaitingForRetry(job))
        #expect(TranscriptionRetryPolicy.nextWakeDate(for: [job], now: Date()) == nil)
        // A failed job is not runnable even if a field says otherwise.
        var tampered = job
        tampered.nextAttemptAt = Date(timeIntervalSince1970: 0)
        #expect(!TranscriptionRetryPolicy.isRunnable(tampered, now: farFuture))
    }

    @Test func newFieldsRoundTrip() throws {
        var job = Self.job(status: .queued)
        job.markWaitingForAutomaticRetry("offline", failureKind: "network-before-upload-completed", retryAt: Date(timeIntervalSince1970: 1_800_000_000))
        job.preparedBytes = 54_321
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(TranscriptionJob.self, from: encoder.encode(job))
        #expect(decoded.automaticRetryCount == 1)
        #expect(decoded.nextAttemptAt == Date(timeIntervalSince1970: 1_800_000_000))
        #expect(decoded.lastFailureKind == "network-before-upload-completed")
        #expect(decoded.preparedBytes == 54_321)
    }

    // MARK: Upload preparation

    @Test func compressionPolicyTable() {
        let policy = UploadCompressionPolicy.default
        let hour: TimeInterval = 3_600
        // The app's own recordings: ~245 kbps stereo AAC.
        #expect(policy.shouldCompress(pathExtension: "m4a", fileBytes: 110_000_000, durationSeconds: hour, compressionEnabled: true))
        #expect(!policy.shouldCompress(pathExtension: "m4a", fileBytes: 110_000_000, durationSeconds: hour, compressionEnabled: false))
        // Already small, or too short to pay off.
        #expect(!policy.shouldCompress(pathExtension: "m4a", fileBytes: 15_000_000, durationSeconds: hour, compressionEnabled: true))
        #expect(!policy.shouldCompress(pathExtension: "M4A", fileBytes: 3_000_000, durationSeconds: 100, compressionEnabled: true))
        #expect(policy.shouldCompress(pathExtension: "mp3", fileBytes: 4_000_000, durationSeconds: 150, compressionEnabled: true))
        // Uncompressed sources always.
        #expect(policy.shouldCompress(pathExtension: "wav", fileBytes: 100, durationSeconds: 1, compressionEnabled: true))
        #expect(UploadCompressionPolicy.averageBitRate(fileBytes: 275_000_000, durationSeconds: 9_000) == 244_444)
        #expect(UploadCompressionPolicy.averageBitRate(fileBytes: 10, durationSeconds: 0) == 0)
        #expect(policy.estimatedCompressedBytes(durationSeconds: 9_000) == 54_000_000)
    }

    @Test func providerLimitsFollowTheDocs() {
        let eleven = TranscriptionUploadLimits.limits(for: .elevenLabs)
        #expect(eleven.allows(bytes: 4_999_999_999))
        #expect(!eleven.allows(bytes: 5_000_000_000))
        #expect(eleven.allows(durationSeconds: 15 * 3_600))
        #expect(!eleven.allows(durationSeconds: 15 * 3_600 + 1))
        let openAI = TranscriptionUploadLimits.limits(for: .openAI)
        #expect(openAI.allows(bytes: 25 * 1_024 * 1_024 - 1))
        #expect(!openAI.allows(bytes: 25 * 1_024 * 1_024))
        #expect(openAI.allows(durationSeconds: 20 * 3_600))
    }

    @Test(.timeLimit(.minutes(1)))
    func highBitrateM4AIsTranscodedToMonoAndReportsItsSize() async throws {
        let folder = try RetryTestFolder()
        let source = folder.url.appendingPathComponent("meeting.m4a")
        try await Self.writeStereoAAC(to: source, seconds: 20, bitRate: 256_000)
        // The default policy waits for 2 minutes; this one compresses any length.
        let policy = UploadCompressionPolicy(minimumDurationSeconds: 0)
        let bytes = try #require(TranscriptionAudioPreparer.fileSize(source))
        #expect(policy.shouldCompress(pathExtension: "m4a", fileBytes: bytes, durationSeconds: 20, compressionEnabled: true))
        let prepared = try await TranscriptionAudioPreparer.prepare(
            sourceURL: source, durationSeconds: 20, trimRange: nil, compressionEnabled: true, policy: policy
        )
        defer { prepared.cleanUp() }
        #expect(prepared.compressed)
        #expect(prepared.isTemporary)
        #expect(!prepared.usedUncompressedFallback)
        let preparedBytes = try #require(prepared.preparedBytes)
        #expect(preparedBytes < bytes / 3)
        let file = try AVAudioFile(forReading: prepared.url)
        #expect(file.fileFormat.channelCount == 1)
        #expect(file.fileFormat.sampleRate == 48_000)

        // With a trim range the compressed upload holds only that range.
        let trimmed = try await TranscriptionAudioPreparer.prepare(
            sourceURL: source, durationSeconds: 20, trimRange: AudioTrimRange(startSeconds: 5, endSeconds: 9),
            compressionEnabled: true, policy: policy
        )
        defer { trimmed.cleanUp() }
        #expect(trimmed.compressed)
        let duration = try await AVURLAsset(url: trimmed.url).load(.duration).seconds
        #expect(abs(duration - 4) < 0.2)
    }

    @Test func compressionFailureFallsBackToTheOriginal() async throws {
        let folder = try RetryTestFolder()
        let broken = folder.url.appendingPathComponent("broken.m4a")
        try Data(repeating: 0x5A, count: 400_000).write(to: broken)
        let policy = UploadCompressionPolicy(minimumSourceBitRate: 0, minimumDurationSeconds: 0)
        let prepared = try await TranscriptionAudioPreparer.prepare(
            sourceURL: broken, durationSeconds: 30, trimRange: nil, compressionEnabled: true, policy: policy
        )
        #expect(prepared.url == broken)
        #expect(prepared.usedUncompressedFallback)
        #expect(!prepared.compressed)
        #expect(prepared.preparedBytes == 400_000)
        #expect(prepared.warning != nil)
    }

    @Test func audioBeyondTheProviderLimitFailsFastWithAClearMessage() async throws {
        let folder = try RetryTestFolder()
        let source = folder.url.appendingPathComponent("meeting.m4a")
        try FileManager.default.copyItem(at: SessionFixture.clip, to: source)
        let tiny = TranscriptionUploadLimits(maximumBytes: 1_000, maximumDurationSeconds: 10)
        await #expect(throws: TranscriptionUploadLimitError.self) {
            _ = try await TranscriptionAudioPreparer.prepare(
                sourceURL: source, durationSeconds: 28, trimRange: nil, compressionEnabled: false, limits: tiny
            )
        }
        let sizeOnly = TranscriptionUploadLimits(maximumBytes: 1_000, maximumDurationSeconds: nil)
        do {
            _ = try await TranscriptionAudioPreparer.prepare(
                sourceURL: source, durationSeconds: 28, trimRange: nil, compressionEnabled: false, limits: sizeOnly, provider: .openAI
            )
            Issue.record("expected a size-limit error")
        } catch let error as TranscriptionUploadLimitError {
            let message = TranscriptionErrorMessage.message(for: error)
            #expect(message.contains("OpenAI"))
            #expect(message.contains("smaller than"))
        }
        // A trimmed range within the limits passes.
        let ok = try await TranscriptionAudioPreparer.prepare(
            sourceURL: source, durationSeconds: 28, trimRange: AudioTrimRange(startSeconds: 0, endSeconds: 8),
            compressionEnabled: false, limits: TranscriptionUploadLimits(maximumBytes: 10_000_000, maximumDurationSeconds: 10)
        )
        ok.cleanUp()
    }

    // MARK: Helpers

    static func job(status: TranscriptionJobStatus, nextAttemptAt: Date? = nil) -> TranscriptionJob {
        TranscriptionJob(
            recordingID: UUID(), recordingName: "Meeting", audioFileName: "a.m4a", provider: .elevenLabs,
            status: status, attemptCount: 1, startedAt: Date(), updatedAt: Date(), nextAttemptAt: nextAttemptAt
        )
    }

    static func writeStereoAAC(to url: URL, seconds: Int, bitRate: Int) async throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: bitRate
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let frames: AVAudioFrameCount = 48_000
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        var seed: UInt64 = 7
        for _ in 0..<seconds {
            for channel in 0..<2 {
                let data = try #require(buffer.floatChannelData?[channel])
                for frame in 0..<Int(frames) {
                    seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                    let noise = Float(Int64(bitPattern: seed >> 11) % 1_000) / 10_000
                    data[frame] = Float(0.2 * sin(2 * .pi * Double(220 + channel * 110) * Double(frame) / 48_000)) + noise
                }
            }
            try file.write(from: buffer)
        }
    }
}

/// The view model's queue applying the policy (stub provider, private library).
@Suite("Transcription queue retries", .serialized)
@MainActor
struct TranscriptionQueueRetryTests {
    @Test(.timeLimit(.minutes(1)))
    func aFailureBeforeTheUploadWaitsForARetryAndCancelWins() async throws {
        let fixture = try SessionFixture()
        let model = fixture.model
        let recording = try fixture.addRecording(name: "Offline meeting")
        await model.refreshLibrary()
        fixture.stub.set(.failure(.notConnectedToInternet), path: fixture.transcriptionPath)
        model.select(recording)
        await model.transcribeSelected()
        #expect(await waitUntil { model.job(for: recording.id)?.automaticRetryCount == 1 })
        let waiting = try #require(model.job(for: recording.id))
        #expect(waiting.status == .queued)
        #expect(waiting.lastFailureKind == TranscriptionFailureKind.networkBeforeUploadCompleted.rawValue)
        let next = try #require(waiting.nextAttemptAt)
        #expect(next.timeIntervalSinceNow > 20 && next.timeIntervalSinceNow <= 31)
        #expect(model.jobStatusText(for: waiting).hasPrefix("Waiting for network · retrying at "))
        #expect(model.transcriptionStatusText(for: recording) == "Waiting for network")
        // The queue sleeps until then: no further request meanwhile.
        let requests = fixture.stub.requestCount(path: fixture.transcriptionPath)
        try await Task.sleep(for: .milliseconds(400))
        #expect(fixture.stub.requestCount(path: fixture.transcriptionPath) == requests)
        #expect(model.activeTranscriptionJob == nil)
        // A user cancel wins over the pending retry.
        model.cancelTranscription(recordingID: recording.id)
        #expect(model.job(for: recording.id)?.status == .cancelled)
        #expect(model.job(for: recording.id)?.nextAttemptAt == nil)
        model.wakeTranscriptionsWaitingForRetry()
        try await Task.sleep(for: .milliseconds(200))
        #expect(fixture.stub.requestCount(path: fixture.transcriptionPath) == requests)
    }

    @Test(.timeLimit(.minutes(1)))
    func connectivityReturningRunsAWaitingJobAtOnceAndARejectionIsFinal() async throws {
        let fixture = try SessionFixture()
        let model = fixture.model
        let recording = try fixture.addRecording(name: "Flaky meeting")
        await model.refreshLibrary()
        fixture.stub.set(.failure(.cannotConnectToHost), path: fixture.transcriptionPath)
        // The path-change floor (M4) is covered by the pure policy tests.
        model.pathChangeRetryMinimumDelay = 0
        model.pathChangeRetryAttemptSpacing = 0
        model.select(recording)
        await model.transcribeSelected()
        #expect(await waitUntil { model.job(for: recording.id)?.automaticRetryCount == 1 })
        // Offline: the waiting job is held; back online: it runs now (and is rejected: final).
        model.networkPathChanged(satisfied: false)
        fixture.stub.set(.status(401, Data("bad key".utf8)), path: fixture.transcriptionPath)
        model.networkPathChanged(satisfied: true)
        #expect(await waitUntil { model.job(for: recording.id)?.status == .failed })
        let failed = try #require(model.job(for: recording.id))
        #expect(failed.automaticRetryCount == 1)
        #expect(failed.lastFailureKind == TranscriptionFailureKind.providerRejected.rawValue)
        #expect(failed.errorMessage?.contains("Retried automatically once") == true)
        #expect(failed.nextAttemptAt == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func failedJobsFromBeforeTheUpgradeStayFailedAndRetryAllEnqueuesOnlyThoseWithAudio() async throws {
        let fixture = try SessionFixture()
        let model = fixture.model
        let withAudio = try fixture.addRecording(name: "Has audio")
        let withoutAudio = try fixture.addRecording(name: "Audio gone")
        let completed = try fixture.addRecording(name: "Done already")
        let store = TranscriptionJobStore(folderURL: fixture.folder)
        for (recording, status) in [(withAudio, TranscriptionJobStatus.failed), (withoutAudio, .failed), (completed, .completed)] {
            // As written before 1.4B: none of the retry fields.
            var job = TranscriptionJob(
                recordingID: recording.id, recordingName: recording.displayName, audioFileName: recording.audioURL.lastPathComponent,
                provider: .elevenLabs, status: status, attemptCount: 1, startedAt: Date(), updatedAt: Date(),
                errorMessage: status == .failed ? "Network connection failed during transcription. Check the connection and retry." : nil
            )
            job.lastFailureKind = nil
            try store.save(job)
        }
        try FileManager.default.removeItem(at: withoutAudio.audioURL)
        fixture.stub.set(.status(401, Data("bad key".utf8)), path: fixture.transcriptionPath)
        await model.refreshLibrary()

        // Upgrade: wake-ups and connectivity changes never re-queue them.
        model.wakeTranscriptionsWaitingForRetry()
        model.networkPathChanged(satisfied: false)
        model.networkPathChanged(satisfied: true)
        try await Task.sleep(for: .milliseconds(300))
        #expect(fixture.stub.requestCount(path: fixture.transcriptionPath) == 0)
        #expect(model.job(for: withAudio.id)?.status == .failed)

        // "Retry all failed": only the failed one whose audio exists.
        #expect(model.hasFailedTranscriptions)
        model.requestRetryAllFailedTranscriptions()
        let summary = try #require(model.retryAllFailedConfirmation)
        #expect(summary.recordingIDs == [withAudio.id])
        #expect(summary.skippedWithoutAudio == 1)
        #expect(summary.providerName == "ElevenLabs")
        #expect(model.retryAllFailedTitle(summary) == "Retry 1 transcription?")
        #expect(model.retryAllFailedMessage(summary).contains("ElevenLabs"))
        model.confirmRetryAllFailedTranscriptions()
        #expect(model.retryAllFailedConfirmation == nil)
        #expect(await waitUntil { fixture.stub.requestCount(path: fixture.transcriptionPath) == 1 })
        #expect(await waitUntil { model.job(for: withAudio.id)?.status == .failed && model.activeTranscriptionJob == nil })
        #expect(model.job(for: withoutAudio.id)?.status == .failed)
        #expect(model.job(for: completed.id)?.status == .completed)
        #expect(fixture.stub.requestCount(path: fixture.transcriptionPath) == 1)
    }

    @Test func retryAllSummaryWordsHoursAndMinutes() throws {
        let fixture = try SessionFixture()
        let model = fixture.model
        let long = RetryAllFailedSummary(recordingIDs: Array(repeating: UUID(), count: 21), totalSeconds: 38 * 3_600 + 600, skippedWithoutAudio: 0, providerName: "ElevenLabs")
        #expect(model.retryAllFailedTitle(long) == "Retry 21 transcriptions?")
        #expect(model.retryAllFailedMessage(long) == "About 38 hours of audio will be sent to ElevenLabs.")
        let short = RetryAllFailedSummary(recordingIDs: [UUID(), UUID()], totalSeconds: 1_500, skippedWithoutAudio: 2, providerName: "OpenAI")
        #expect(model.retryAllFailedMessage(short) == "About 25 minutes of audio will be sent to OpenAI. 2 without audio will be skipped.")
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

private final class RetryTestFolder {
    let url: URL
    init() throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("msr-retry-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }
    deinit { try? FileManager.default.removeItem(at: url) }
}

/// 1.4B: billing problems (ElevenLabs past-due subscription answers HTTP 401
/// `payment_required`) are never retried and pause the provider's queue.
@Suite("Billing problems")
struct BillingProblemTests {
    static let body401 = #"{"detail":{"status":"payment_required","message":"Your subscription has a failed or incomplete payment."}}"#

    @Test(arguments: [401, 402])
    func billingBodiesClassifyAsBilling(status: Int) {
        let error = ProviderError.providerRejected(status, Self.body401)
        #expect(TranscriptionFailureClassifier.kind(for: error) == .billing)
        #expect(TranscriptionErrorMessage.message(for: error) == TranscriptionErrorMessage.billingMessage)
        #expect(TranscriptionRetryPolicy.decision(for: .billing, automaticRetryCount: 0, now: Date()) == .fail(automaticRetries: 0))
        #expect(SummaryErrorMessage.message(for: error).contains("billing problem"))
    }

    @Test func otherBillingMarkersAndNonBillingBodies() {
        #expect(TranscriptionFailureKind.isBillingProblem(status: 402, body: ""))
        #expect(TranscriptionFailureKind.isBillingProblem(status: 401, body: #"{"detail":{"code":"payment_issue"}}"#))
        #expect(TranscriptionFailureKind.isBillingProblem(status: 429, body: #"{"detail":{"status":"quota_exceeded"}}"#))
        #expect(!TranscriptionFailureKind.isBillingProblem(status: 401, body: #"{"detail":{"status":"invalid_api_key"}}"#))
        #expect(!TranscriptionFailureKind.isBillingProblem(status: 500, body: "payment_required"))
        #expect(TranscriptionFailureClassifier.kind(for: ProviderError.providerRejected(401, "invalid_api_key")) == .providerRejected)
        #expect(TranscriptionErrorMessage.message(for: ProviderError.providerRejected(401, "invalid_api_key")).contains("key was rejected"))
    }
}

@Suite("Billing pause of the queue", .serialized)
@MainActor
struct BillingQueuePauseTests {
    @Test(.timeLimit(.minutes(1)))
    func aBillingFailurePausesTheProvidersQueueUntilResumed() async throws {
        let fixture = try SessionFixture()
        let model = fixture.model
        let first = try fixture.addRecording(name: "First")
        let second = try fixture.addRecording(name: "Second")
        await model.refreshLibrary()
        fixture.stub.set(.delayed(0.3, 401, Data(BillingProblemTests.body401.utf8)), path: fixture.transcriptionPath)
        model.select(first)
        await model.transcribeSelected()
        model.select(second)
        await model.transcribeSelected()
        // Both were queued within the same second: either may run first.
        func failedOne() -> TranscriptionJob? {
            [first.id, second.id].compactMap { model.job(for: $0) }.first { $0.status == .failed }
        }
        #expect(await waitUntil { failedOne() != nil && model.activeTranscriptionJob == nil })
        let failed = try #require(failedOne())
        #expect(failed.lastFailureKind == TranscriptionFailureKind.billing.rawValue)
        #expect(failed.errorMessage == TranscriptionErrorMessage.billingMessage)
        // The other job is paused, not failed in turn; one banner.
        try await Task.sleep(for: .milliseconds(300))
        #expect(fixture.stub.requestCount(path: fixture.transcriptionPath) == 1)
        let pausedID = failed.recordingID == first.id ? second.id : first.id
        let paused = try #require(model.job(for: pausedID))
        #expect(paused.status == .queued)
        #expect(model.isPausedForBilling(paused))
        #expect(model.jobStatusText(for: paused) == "Paused: billing problem")
        #expect(model.billingNotice == TranscriptionErrorMessage.billingMessage)
        // Resume: billing fixed, the paused job runs.
        fixture.stub.set(.status(401, Data("invalid_api_key".utf8)), path: fixture.transcriptionPath)
        model.resumeTranscriptionQueue()
        #expect(model.billingNotice == nil)
        #expect(await waitUntil { model.job(for: pausedID)?.status == .failed })
        #expect(model.job(for: pausedID)?.lastFailureKind == TranscriptionFailureKind.providerRejected.rawValue)
        #expect(model.billingPausedProviders.isEmpty)
    }

    /// 1.5A field report: after a billing failure the user fixed billing and
    /// pressed Retry; the job sat "Queued" for the rest of the 24 h pause.
    @Test(.timeLimit(.minutes(1)))
    func aManualRetryLiftsTheBillingPauseAndRunsNow() async throws {
        let fixture = try SessionFixture()
        let model = fixture.model
        let recording = try fixture.addRecording(name: "Only")
        await model.refreshLibrary()
        fixture.stub.set(.status(401, Data(BillingProblemTests.body401.utf8)), path: fixture.transcriptionPath)
        model.select(recording)
        await model.transcribeSelected()
        #expect(await waitUntil { model.job(for: recording.id)?.status == .failed && model.activeTranscriptionJob == nil })
        #expect(model.billingPausedProviders == [.elevenLabs])

        // Billing fixed (the provider now answers something else): Retry runs at once.
        fixture.stub.set(.status(401, Data("invalid_api_key".utf8)), path: fixture.transcriptionPath)
        model.retryTranscription(recordingID: recording.id)
        #expect(model.billingPausedProviders.isEmpty)
        #expect(model.billingNotice == nil)
        #expect(await waitUntil {
            model.job(for: recording.id)?.lastFailureKind == TranscriptionFailureKind.providerRejected.rawValue
        })
        #expect(fixture.stub.requestCount(path: fixture.transcriptionPath) == 2)
        #expect(model.billingPausedProviders.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func aManualRetryThatHitsBillingAgainPausesAgain() async throws {
        let fixture = try SessionFixture()
        let model = fixture.model
        let recording = try fixture.addRecording(name: "Only")
        await model.refreshLibrary()
        fixture.stub.set(.status(401, Data(BillingProblemTests.body401.utf8)), path: fixture.transcriptionPath)
        model.select(recording)
        await model.transcribeSelected()
        #expect(await waitUntil { model.job(for: recording.id)?.status == .failed && model.activeTranscriptionJob == nil })

        model.retryTranscription(recordingID: recording.id)
        #expect(await waitUntil { fixture.stub.requestCount(path: fixture.transcriptionPath) == 2 })
        #expect(await waitUntil { model.job(for: recording.id)?.status == .failed && model.activeTranscriptionJob == nil })
        #expect(model.billingPausedProviders == [.elevenLabs])
        #expect(model.billingNotice == TranscriptionErrorMessage.billingMessage)
    }

    /// Only the user lifts a pause: a job queued by auto-transcribe after a
    /// recording stays held (nothing is uploaded) until billing is fixed.
    @Test(.timeLimit(.minutes(1)))
    func anAutomaticJobStaysHeldByTheBillingPause() async throws {
        let fixture = try SessionFixture()
        let model = fixture.model
        let recording = try fixture.addRecording(name: "Only")
        await model.refreshLibrary()
        fixture.stub.set(.status(401, Data(BillingProblemTests.body401.utf8)), path: fixture.transcriptionPath)
        model.select(recording)
        await model.transcribeSelected()
        #expect(await waitUntil { model.job(for: recording.id)?.status == .failed && model.activeTranscriptionJob == nil })
        #expect(model.billingPausedProviders == [.elevenLabs])
        let requestsBefore: Int = fixture.stub.requestCount(path: fixture.transcriptionPath)

        model.settings.autoTranscribe = true
        await model.startRecording()
        await model.stopRecording()
        #expect(await waitUntil {
            model.transcriptionJobs.contains { $0.origin == .automatic && $0.status == .queued }
        })
        try await Task.sleep(for: .milliseconds(600))
        #expect(model.billingPausedProviders == [.elevenLabs])
        #expect(fixture.stub.requestCount(path: fixture.transcriptionPath) == requestsBefore)
        #expect(model.transcriptionJobs.first { $0.origin == .automatic }?.status == .queued)
        #expect(model.activeTranscriptionJob == nil)
    }

    /// Job dates are stored to the second. A retry queued in the same second
    /// as the failure it follows must still be the recording's newest job
    /// (found while testing the retry above: the old failed job was shown).
    @Test func aRetryInTheSameSecondAsTheFailureIsTheNewerJob() {
        let recordingID = UUID()
        let second = Date(timeIntervalSince1970: 1_800_000_000)
        var failed = TranscriptionJob.queue(
            recordingID: recordingID, recordingName: "R", audioFileName: "r.m4a", provider: .elevenLabs, at: second
        )
        failed.markFailed("billing", failureKind: TranscriptionFailureKind.billing.rawValue)
        failed.updatedAt = second
        let retry = TranscriptionJob.queue(
            recordingID: recordingID, recordingName: "R", audioFileName: "r.m4a", provider: .elevenLabs,
            previousAttemptCount: failed.attemptCount, at: second
        )
        #expect(retry.updatedAt == failed.updatedAt)
        #expect(TranscriptionJobStore.isNewer(retry, failed))
        #expect(!TranscriptionJobStore.isNewer(failed, retry))
        #expect([failed, retry].sorted(by: TranscriptionJobStore.isNewer).first?.id == retry.id)
        // A later date always wins, whatever the attempt count.
        var later = failed
        later.updatedAt = second.addingTimeInterval(1)
        #expect(TranscriptionJobStore.isNewer(later, retry))
    }

    /// A job held by the pause shows "Resume transcription" on the detail
    /// button (enabled, no spinner), and pressing it resumes the queue.
    @Test(.timeLimit(.minutes(1)))
    func theDetailButtonResumesAJobHeldByABillingPause() async throws {
        let fixture = try SessionFixture()
        let model = fixture.model
        let first = try fixture.addRecording(name: "First")
        let second = try fixture.addRecording(name: "Second")
        await model.refreshLibrary()
        fixture.stub.set(.delayed(0.3, 401, Data(BillingProblemTests.body401.utf8)), path: fixture.transcriptionPath)
        model.select(first)
        await model.transcribeSelected()
        model.select(second)
        await model.transcribeSelected()
        func failedOne() -> TranscriptionJob? {
            [first.id, second.id].compactMap { model.job(for: $0) }.first { $0.status == .failed }
        }
        #expect(await waitUntil { failedOne() != nil && model.activeTranscriptionJob == nil })
        let failed = try #require(failedOne())
        let pausedID: UUID = failed.recordingID == first.id ? second.id : first.id
        model.select(try #require(model.recordings.first { $0.id == pausedID }))
        #expect(model.selectedRecordingIsPausedForBilling)
        #expect(model.primaryActionTitle == "Resume transcription")
        #expect(model.canRunPrimaryAction)
        #expect(model.canRunPrimaryButton)
        #expect(!model.isPrimaryActionBusy)

        fixture.stub.set(.status(401, Data("invalid_api_key".utf8)), path: fixture.transcriptionPath)
        await model.runPrimaryAction()
        #expect(model.billingPausedProviders.isEmpty)
        #expect(await waitUntil {
            model.job(for: pausedID)?.lastFailureKind == TranscriptionFailureKind.providerRejected.rawValue
        })
        #expect(!model.selectedRecordingIsPausedForBilling)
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
