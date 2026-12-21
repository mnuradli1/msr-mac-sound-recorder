import AVFoundation
import Foundation
import Testing
import MSRCore
@testable import MSRServices
@testable import MSRMeetingRecorder

/// A queued job that is not running always has a named reason, and a job
/// whose worker ended never keeps saying it is running.
@Suite("Queue holds and stopped jobs")
struct QueueHoldTests {
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)

    private static func queued(nextAttemptAt: Date? = nil) -> TranscriptionJob {
        TranscriptionRetryTests.job(status: .queued, nextAttemptAt: nextAttemptAt)
    }

    private static func hold(
        _ job: TranscriptionJob, billing: Bool = false, key: Bool = true, online: Bool = true, storage: Bool = true
    ) -> TranscriptionQueueHold {
        TranscriptionRetryPolicy.hold(
            for: job, now: now, billingPaused: billing, credentialAvailable: key,
            networkAvailable: online, storageAvailable: storage
        )
    }

    @Test func everyReasonAJobIsHeldHasAName() {
        let later = Self.now.addingTimeInterval(30)
        let due = Self.now.addingTimeInterval(-1)
        #expect(Self.hold(Self.queued()) == .none)
        #expect(Self.hold(Self.queued(), billing: true) == .billingPaused)
        #expect(Self.hold(Self.queued(), key: false) == .missingCredential)
        #expect(Self.hold(Self.queued(), storage: false) == .storageUnavailable)
        #expect(Self.hold(Self.queued(nextAttemptAt: later)) == .waitingForRetry(until: later))
        #expect(Self.hold(Self.queued(nextAttemptAt: due)) == .none)
        #expect(Self.hold(Self.queued(nextAttemptAt: later), online: false) == .offline)
        // Offline holds a waiting retry even when it is due, never a fresh job.
        #expect(Self.hold(Self.queued(nextAttemptAt: due), online: false) == .offline)
        #expect(Self.hold(Self.queued(), online: false) == .none)
        // What needs the user comes first.
        #expect(Self.hold(Self.queued(nextAttemptAt: later), billing: true, key: false, online: false) == .billingPaused)
        #expect(Self.hold(Self.queued(nextAttemptAt: later), key: false, online: false, storage: false) == .missingCredential)
        #expect(Self.hold(Self.queued(nextAttemptAt: later), online: false, storage: false) == .storageUnavailable)
        #expect(!TranscriptionQueueHold.none.isHeld)
        #expect(TranscriptionQueueHold.offline.isHeld)
    }

    @Test(arguments: [TranscriptionJobStatus.running, .failed, .completed, .cancelled])
    func onlyQueuedJobsAreHeld(status: TranscriptionJobStatus) {
        let job = TranscriptionRetryTests.job(status: status, nextAttemptAt: Self.now.addingTimeInterval(30))
        #expect(Self.hold(job, billing: true, key: false, online: false, storage: false) == .none)
    }

    /// The same rule the queue runner used before, for every combination.
    @Test func theHoldAgreesWithTheRunnableRule() {
        for next in [nil, Self.now.addingTimeInterval(30), Self.now.addingTimeInterval(-1)] as [Date?] {
            for billing in [false, true] {
                for key in [false, true] {
                    for online in [false, true] {
                        let job = Self.queued(nextAttemptAt: next)
                        let legacy: Bool = TranscriptionRetryPolicy.isRunnable(job, now: Self.now)
                            && !billing && key && (online || !TranscriptionRetryPolicy.isWaitingForRetry(job))
                        let held: Bool = Self.hold(job, billing: billing, key: key, online: online).isHeld
                        #expect(held == !legacy)
                    }
                }
            }
        }
    }

    @Test func aStoppedJobNeverStaysRunningAndIsNeverReSentByItself() {
        // Nothing was sent: failed, the user retries.
        var beforeUpload = TranscriptionRetryTests.job(status: .running)
        beforeUpload.markStoppedUnexpectedly()
        #expect(beforeUpload.status == .failed)
        #expect(beforeUpload.errorMessage == TranscriptionJob.stoppedBeforeUploadMessage)
        #expect(beforeUpload.lastFailureKind == TranscriptionFailureKind.other.rawValue)

        // The upload had started: it may have been billed.
        var afterUpload = TranscriptionRetryTests.job(status: .running)
        afterUpload.uploadStartedAt = Date()
        afterUpload.markStoppedUnexpectedly()
        #expect(afterUpload.status == .failed)
        #expect(afterUpload.errorMessage == TranscriptionJob.stoppedAfterUploadMessage)
        let kind = afterUpload.lastFailureKind.flatMap(TranscriptionFailureKind.init(rawValue:))
        #expect(kind == .interruptedAfterUpload)
        #expect(kind?.mayHaveBeenProcessed == true)
        #expect(!TranscriptionRetryPolicy.isRunnable(afterUpload, now: Date()))

        // The transcript was already received: published from disk, no provider call.
        var received = TranscriptionRetryTests.job(status: .running)
        received.uploadStartedAt = Date()
        received.transcriptContentSHA256 = "abc"
        received.markStoppedUnexpectedly()
        #expect(received.status == .queued)
        #expect(received.transcriptContentSHA256 == "abc")

        // Only running jobs are touched.
        var failed = TranscriptionRetryTests.job(status: .failed)
        failed.errorMessage = "kept"
        failed.markStoppedUnexpectedly()
        #expect(failed.status == .failed && failed.errorMessage == "kept")
    }
}

/// The view model's queue against the ways it could wait forever.
@Suite("The transcription queue never waits forever", .serialized)
@MainActor
struct QueueNeverStuckTests {
    private static let badKey = Data("invalid_api_key".utf8)

    /// The job's running state cannot be written: it is not sent at all, the
    /// queue stops instead of picking it again and again, the screen says
    /// why, and "Retry now" runs it once the folder works.
    @Test(.timeLimit(.minutes(1)))
    func aJobThatCannotBeRecordedAsRunningIsNotSentAndTheQueueStops() async throws {
        let fixture = try SessionFixture()
        let model = fixture.model
        let recording = try fixture.addRecording(name: "Read-only folder")
        await model.refreshLibrary()
        fixture.stub.set(.status(401, Self.badKey), path: fixture.transcriptionPath)
        model.select(recording)
        await model.transcribeSelected()
        try Self.setWritable(false, fixture.folder)
        defer { try? Self.setWritable(true, fixture.folder) }

        #expect(await waitUntil { model.selectedRecordingQueueHold == .storageUnavailable })
        try await Task.sleep(for: .milliseconds(500))
        #expect(fixture.stub.requestCount(path: fixture.transcriptionPath) == 0)
        #expect(model.job(for: recording.id)?.status == .queued)
        #expect(model.activeTranscriptionJob == nil)
        #expect(model.transcriptionStatusText(for: recording) == "Storage problem")
        #expect(model.primaryActionTitle == "Retry now")
        #expect(model.canRunPrimaryButton)
        #expect(!model.isPrimaryActionBusy)
        #expect(model.nextTranscriptionQueueWakeDate(now: Date()) != nil)

        try Self.setWritable(true, fixture.folder)
        await model.runPrimaryAction()
        #expect(await waitUntil { model.job(for: recording.id)?.status == .failed && model.activeTranscriptionJob == nil })
        #expect(fixture.stub.requestCount(path: fixture.transcriptionPath) == 1)
        #expect(model.selectedRecordingQueueHold == .none)
    }

    /// The folder stops taking writes while the provider is answering: the
    /// result cannot be saved, but the job must not keep saying
    /// "Transcribing" (nor be sent again), and the state reaches the disk
    /// once the folder works.
    @Test(.timeLimit(.minutes(1)))
    func aJobWhoseResultCannotBeSavedDoesNotStayTranscribing() async throws {
        let fixture = try SessionFixture()
        let model = fixture.model
        let recording = try fixture.addRecording(name: "Folder lost mid-way")
        await model.refreshLibrary()
        fixture.stub.set(.delayed(2, 401, Self.badKey), path: fixture.transcriptionPath)
        model.select(recording)
        await model.transcribeSelected()
        #expect(await waitUntil {
            model.job(for: recording.id)?.uploadStartedAt != nil
                && fixture.stub.requestCount(path: fixture.transcriptionPath) == 1
        })
        try Self.setWritable(false, fixture.folder)
        defer { try? Self.setWritable(true, fixture.folder) }

        #expect(await waitUntil { model.job(for: recording.id)?.status == .failed })
        let stopped = try #require(model.job(for: recording.id))
        #expect(stopped.errorMessage == TranscriptionJob.stoppedAfterUploadMessage)
        #expect(stopped.lastFailureKind == TranscriptionFailureKind.interruptedAfterUpload.rawValue)
        #expect(model.activeTranscriptionJob == nil)
        #expect(!model.selectedRecordingIsTranscribing)
        #expect(!model.isPrimaryActionBusy)
        #expect(model.primaryActionTitle == "Retry transcription")
        // On disk it still says running; a reload must not bring that back.
        let store = TranscriptionJobStore(folderURL: fixture.folder)
        #expect(try store.load(jobID: stopped.id).status == .running)
        await model.refreshLibrary()
        try await Task.sleep(for: .milliseconds(400))
        #expect(model.job(for: recording.id)?.status == .failed)
        #expect(fixture.stub.requestCount(path: fixture.transcriptionPath) == 1)

        try Self.setWritable(true, fixture.folder)
        await model.refreshLibrary()
        #expect(await waitUntil { (try? store.load(jobID: stopped.id).status) == .failed })
        #expect(fixture.stub.requestCount(path: fixture.transcriptionPath) == 1)
    }

    /// A queued job whose provider has no key: named, with a way out, no
    /// spinner; it runs once the key exists. Cancel is offered on the detail.
    @Test(.timeLimit(.minutes(1)))
    func aJobWithoutAKeyNamesTheReasonAndRunsOnceTheKeyExists() async throws {
        let fixture = try SessionFixture(elevenLabsKey: false)
        let model = fixture.model
        let recording = try fixture.addRecording(name: "No key")
        let dropped = try fixture.addRecording(name: "Dropped")
        // A re-transcription: the next-step button is not Transcribe here.
        let redo = try fixture.addRecording(name: "Redo", transcript: "Old transcript")
        let store = TranscriptionJobStore(folderURL: fixture.folder)
        for item in [recording, dropped, redo] {
            try store.save(TranscriptionJob.queue(
                recordingID: item.id, recordingName: item.displayName,
                audioFileName: item.audioURL.lastPathComponent, provider: .elevenLabs
            ))
        }
        fixture.stub.set(.status(401, Self.badKey), path: fixture.transcriptionPath)
        await model.refreshLibrary()
        model.select(recording)
        #expect(await waitUntil { model.job(for: recording.id)?.status == .queued })
        // Loading job files does not look up keys; the queue does when it runs.
        #expect(model.selectedRecordingQueueHold == .none)
        model.wakeTranscriptionsWaitingForRetry()
        #expect(model.selectedRecordingQueueHold == .missingCredential)
        #expect(model.transcriptionStatusText(for: recording) == "Needs API key")
        #expect(model.jobStatusText(for: try #require(model.job(for: recording.id))) == "Needs API key")
        #expect(model.primaryActionTitle == "Add API key")
        #expect(model.canRunPrimaryButton)
        #expect(!model.isPrimaryActionBusy)
        #expect(model.queueHoldDetail(.missingCredential).contains("ElevenLabs"))
        // The queue is asked to run and leaves the held job alone.
        model.wakeTranscriptionsWaitingForRetry()
        try await Task.sleep(for: .milliseconds(300))
        #expect(fixture.stub.requestCount(path: fixture.transcriptionPath) == 0)
        #expect(model.job(for: recording.id)?.status == .queued)
        #expect(model.activeTranscriptionJob == nil)

        // Cancel from the detail view, for a job that would otherwise wait.
        model.select(dropped)
        #expect(model.canCancelSelectedTranscription)
        model.cancelSelectedTranscription()
        #expect(model.job(for: dropped.id)?.status == .cancelled)
        #expect(!model.canCancelSelectedTranscription)

        // A held re-transcription: the button stays Summarize (and is not
        // usable), so the hold and Cancel must still be offered.
        model.select(redo)
        #expect(await waitUntil { model.hasTranscript })
        #expect(model.primaryAction != .transcribe)
        #expect(model.selectedRecordingQueueHold == .missingCredential)
        #expect(model.transcriptionStatusText(for: redo) == "Needs API key")
        #expect(model.canCancelSelectedTranscription)
        #expect(!model.selectedTranscriptionIsRunning)
        model.cancelSelectedTranscription()
        #expect(model.job(for: redo.id)?.status == .cancelled)
        #expect(model.selectedRecordingQueueHold == .none)

        model.select(recording)
        // The text names the held job's provider, not the current setting.
        model.settings.provider = .openAI
        #expect(model.queueHoldDetail(.missingCredential, provider: model.selectedTranscriptionJob?.provider).contains("ElevenLabs"))
        model.settings.provider = .elevenLabs
        try fixture.keys.setSession(apiKey: "test-elevenlabs", for: .elevenLabs)
        model.resumeTranscriptionQueue()
        #expect(model.selectedRecordingQueueHold == .none)
        #expect(await waitUntil { model.job(for: recording.id)?.status == .failed && model.activeTranscriptionJob == nil })
        #expect(fixture.stub.requestCount(path: fixture.transcriptionPath) == 1)
    }

    /// A job waiting for an automatic retry shows "Retry now" (no spinner);
    /// pressing it runs the job at once, also while the network is reported down.
    @Test(.timeLimit(.minutes(1)))
    func aWaitingRetryCanBeRunNowFromTheDetailButton() async throws {
        let fixture = try SessionFixture()
        let model = fixture.model
        let recording = try fixture.addRecording(name: "Waiting")
        await model.refreshLibrary()
        fixture.stub.set(.failure(.notConnectedToInternet), path: fixture.transcriptionPath)
        model.select(recording)
        await model.transcribeSelected()
        #expect(await waitUntil { model.job(for: recording.id)?.automaticRetryCount == 1 })
        let next = try #require(model.job(for: recording.id)?.nextAttemptAt)
        #expect(model.selectedRecordingQueueHold == .waitingForRetry(until: next))
        #expect(model.primaryActionTitle == "Retry now")
        #expect(model.canRunPrimaryButton)
        #expect(!model.isPrimaryActionBusy)
        #expect(model.canCancelSelectedTranscription)
        model.networkPathChanged(satisfied: false)
        #expect(model.selectedRecordingQueueHold == .offline)
        #expect(model.primaryActionTitle == "Retry now")

        fixture.stub.set(.status(401, Self.badKey), path: fixture.transcriptionPath)
        await model.runPrimaryAction()
        #expect(await waitUntil { model.job(for: recording.id)?.status == .failed && model.activeTranscriptionJob == nil })
        #expect(model.job(for: recording.id)?.lastFailureKind == TranscriptionFailureKind.providerRejected.rawValue)
        #expect(fixture.stub.requestCount(path: fixture.transcriptionPath) == 2)
    }

    /// Nothing else would wake the queue when the 24 h billing pause ends:
    /// the wake date covers it while a job of that provider is queued.
    @Test(.timeLimit(.minutes(1)))
    func theQueueWakesItselfWhenABillingPauseEnds() async throws {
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
        #expect(await waitUntil { model.billingPausedProviders == [.elevenLabs] && model.activeTranscriptionJob == nil })
        let wake = try #require(model.nextTranscriptionQueueWakeDate(now: Date()))
        let untilWake: TimeInterval = wake.timeIntervalSinceNow
        #expect(untilWake > BillingPauseStore.maximumAge - 60 && untilWake <= BillingPauseStore.maximumAge)

        // No queued job of that provider: nothing to wake for.
        for id in [first.id, second.id] where model.job(for: id)?.status == .queued {
            model.cancelTranscription(recordingID: id)
        }
        #expect(model.nextTranscriptionQueueWakeDate(now: Date()) == nil)
    }

    private static func setWritable(_ writable: Bool, _ folder: URL) throws {
        try FileManager.default.setAttributes([.posixPermissions: writable ? 0o755 : 0o555], ofItemAtPath: folder.path)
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

/// The audio steps a transcription waits on end when cancelled or when the
/// encoder has stopped. Not main-actor isolated: the AVFoundation values
/// used here are not sendable.
@Suite("Audio preparation never waits forever")
struct AudioPreparationNeverStuckTests {
    /// A writer that ended while nobody was pumping (it never asks for data
    /// again) ends the wait instead of hanging the encode.
    @Test(.timeLimit(.minutes(1)))
    func anEncodeWhoseWriterEndedDoesNotWaitForever() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("msr-deadend-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("source.m4a")
        try await TranscriptionRetryTests.writeStereoAAC(to: source, seconds: 2, bitRate: 128_000)

        let asset = AVURLAsset(url: source)
        let track = try #require(try await asset.loadTracks(withMediaType: .audio).first)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false
        ])
        reader.add(output)
        let writer = try AVAssetWriter(outputURL: folder.appendingPathComponent("out.m4a"), fileType: .m4a)
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 128_000
        ])
        writer.add(input)
        #expect(writer.startWriting() && reader.startReading())
        writer.startSession(atSourceTime: .zero)
        let session = AudioTranscodeSession(reader: reader, writer: writer, input: input, output: output)
        // The writer ends without the pump ever being asked for data.
        writer.cancelWriting()
        var thrown: (any Error)?
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                session.install(continuation)
                session.startStatusWatch(interval: 0.05)
            }
        } catch {
            thrown = error
        }
        #expect(thrown is AudioReviewError)
        #expect(session.isFinished)
    }

    /// A cancelled trim export stops (and throws) instead of running to the end.
    @Test(.timeLimit(.minutes(1)))
    func aCancelledTrimExportThrowsCancellation() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("msr-export-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("source.m4a")
        try await TranscriptionRetryTests.writeStereoAAC(to: source, seconds: 4, bitRate: 128_000)
        let destination = folder.appendingPathComponent("trimmed.m4a")
        let task = Task {
            // Cancelled before the export starts: it must not produce the file.
            await Task.yield()
            try await TranscriptionAudioPreparer.saveTrimmedCopy(
                sourceURL: source, destinationURL: destination, range: AudioTrimRange(startSeconds: 0, endSeconds: 3)
            )
        }
        task.cancel()
        var thrown: (any Error)?
        do { try await task.value } catch { thrown = error }
        #expect(thrown is CancellationError)
    }

    /// Cancelling while the export runs must end it without crashing
    /// (`AVAssetExportSession` raises when cancel and start are misordered).
    @Test(.timeLimit(.minutes(1)))
    func cancellingARunningTrimExportEndsIt() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("msr-export-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("source.m4a")
        try await TranscriptionRetryTests.writeStereoAAC(to: source, seconds: 40, bitRate: 128_000)
        for delay in [0, 5, 20, 60] {
            let destination = folder.appendingPathComponent("trimmed-\(delay).m4a")
            let task = Task {
                try await TranscriptionAudioPreparer.saveTrimmedCopy(
                    sourceURL: source, destinationURL: destination, range: AudioTrimRange(startSeconds: 0, endSeconds: 39)
                )
            }
            try await Task.sleep(for: .milliseconds(delay))
            task.cancel()
            var thrown: (any Error)?
            do { try await task.value } catch { thrown = error }
            // Either it was stopped, or it had already finished.
            #expect(thrown == nil || thrown is CancellationError)
        }
    }
}
