import AppKit
import AVFoundation
import Foundation
import Testing
import MSRCore
import MSRServices
@testable import MSRMeetingRecorder

/// Exercises the actual view-model lifecycle with synthetic media and a private library.
/// No real microphone, ScreenCaptureKit stream, user library, or provider is used.
@Suite("App sleep lifecycle", .serialized)
@MainActor
struct AppViewModelSleepTests {
    @Test func activeSleepPublishesAndWakeDoesNotDuplicate() async throws {
        let fixture = try await SleepFixture()
        let model = fixture.model
        await model.startRecording()
        #expect(model.isRecording)
        await model.suspendForSystemSleep()
        #expect(model.workflowState == .saved)
        #expect(fixture.recorder.stopCount == 1)
        #expect(try fixture.library.loadRecordings().count == 1)
        #expect(try fixture.manifests.loadAll().isEmpty)
        await model.startRecording()
        #expect(fixture.recorder.startCount == 1)
        await model.resumeAfterSystemWake()
        await model.resumeAfterSystemWake()
        #expect(try fixture.library.loadRecordings().count == 1)
    }

    @Test func manuallyPausedSessionIsSavedWithoutStoppingTwice() async throws {
        let fixture = try await SleepFixture()
        await fixture.model.startRecording()
        await fixture.model.pauseRecording()
        #expect(fixture.model.workflowState.isPaused)
        await fixture.model.suspendForSystemSleep()
        #expect(fixture.model.workflowState == .saved)
        #expect(fixture.recorder.stopCount == 1)
        #expect(try fixture.library.loadRecordings().count == 1)
    }

    @Test func sleepDuringStartSurvivesWakeBeforeStartCompletes() async throws {
        let fixture = try await SleepFixture()
        let barrier = SleepTestBarrier()
        fixture.recorder.startBarrier = barrier
        let starting = Task { await fixture.model.startRecording() }
        await barrier.waitUntilEntered()
        let sleeping = Task { await fixture.model.suspendForSystemSleep() }
        try await waitForSleepRequest(fixture.model)
        let waking = Task { await fixture.model.resumeAfterSystemWake() }
        await settleActor()
        await barrier.release()
        await starting.value
        await sleeping.value
        await waking.value
        #expect(fixture.recorder.startCount == 1)
        #expect(fixture.recorder.stopCount == 1)
        #expect(fixture.model.workflowState == .saved)
        #expect(try fixture.library.loadRecordings().count == 1)
    }

    @Test func sleepDuringManualStopPublishesOnlyOnce() async throws {
        let fixture = try await SleepFixture()
        await fixture.model.startRecording()
        let barrier = SleepTestBarrier()
        fixture.recorder.stopBarrier = barrier
        let stopping = Task { await fixture.model.stopRecording() }
        await barrier.waitUntilEntered()
        let sleeping = Task { await fixture.model.suspendForSystemSleep() }
        try await waitForSleepRequest(fixture.model)
        let waking = Task { await fixture.model.resumeAfterSystemWake() }
        await barrier.release()
        await stopping.value
        await sleeping.value
        await waking.value
        #expect(fixture.recorder.stopCount == 1)
        #expect(fixture.model.workflowState == .saved)
        #expect(try fixture.library.loadRecordings().count == 1)
    }

    @Test func sleepDuringManualPauseSavesCompletedSegment() async throws {
        let fixture = try await SleepFixture()
        await fixture.model.startRecording()
        let barrier = SleepTestBarrier()
        fixture.recorder.stopBarrier = barrier
        let pausing = Task { await fixture.model.pauseRecording() }
        await barrier.waitUntilEntered()
        let sleeping = Task { await fixture.model.suspendForSystemSleep() }
        try await waitForSleepRequest(fixture.model)
        await barrier.release()
        await pausing.value
        await sleeping.value
        #expect(fixture.recorder.stopCount == 1)
        #expect(fixture.model.workflowState == .saved)
        #expect(try fixture.library.loadRecordings().count == 1)
    }

    @Test func sleepDuringResumeSavesBothSegments() async throws {
        let fixture = try await SleepFixture()
        await fixture.model.startRecording()
        await fixture.model.pauseRecording()
        let barrier = SleepTestBarrier()
        fixture.recorder.startBarrier = barrier
        let resuming = Task { await fixture.model.toggleRecording() }
        await barrier.waitUntilEntered()
        let sleeping = Task { await fixture.model.suspendForSystemSleep() }
        try await waitForSleepRequest(fixture.model)
        await barrier.release()
        await resuming.value
        await sleeping.value
        #expect(fixture.recorder.startCount == 2)
        #expect(fixture.recorder.stopCount == 2)
        #expect(fixture.model.workflowState == .saved)
        let recordings = try fixture.library.loadRecordings()
        #expect(recordings.count == 1)
        #expect(recordings.first?.metadata.segmentCount == 2)
    }

    @Test func stopFailurePreservesAudioAndWakeRecoversWithoutDuplicate() async throws {
        let fixture = try await SleepFixture()
        await fixture.model.startRecording()
        fixture.recorder.failStop = true
        await fixture.model.suspendForSystemSleep()
        #expect(fixture.model.workflowErrorMessage != nil)
        #expect(!fixture.model.recoveryMessage.isEmpty)
        #expect(!fixture.recorder.isRecording)
        let manifest = try #require(fixture.manifests.loadAll().first)
        let active = try #require(manifest.activeSegment)
        #expect(FileManager.default.fileExists(atPath: fixture.folder.appendingPathComponent(active.fileName).path))
        await fixture.model.resumeAfterSystemWake()
        #expect(try fixture.library.loadRecordings().count == 1)
        await fixture.model.resumeAfterSystemWake()
        #expect(try fixture.library.loadRecordings().count == 1)
        #expect(try fixture.manifests.loadAll().isEmpty)
    }

    @Test func unavailableLibraryCheckpointStillStopsCapture() async throws {
        let fixture = try await SleepFixture()
        await fixture.model.startRecording()
        let manifest = try #require(fixture.manifests.loadAll().first)
        let active = try #require(manifest.activeSegment)
        let offline = fixture.folder.appendingPathExtension("offline")
        try FileManager.default.moveItem(at: fixture.folder, to: offline)
        try Data("Synthetic unavailable library".utf8).write(to: fixture.folder)
        defer {
            try? FileManager.default.removeItem(at: fixture.folder)
            try? FileManager.default.moveItem(at: offline, to: fixture.folder)
        }
        await fixture.model.suspendForSystemSleep()
        #expect(fixture.model.workflowErrorMessage != nil)
        #expect(!fixture.model.recoveryMessage.isEmpty)
        #expect(!fixture.recorder.isRecording)
        #expect(fixture.recorder.stopCount == 1)
        #expect(FileManager.default.fileExists(atPath: offline.appendingPathComponent(active.fileName).path))
    }

    @Test func lateFailureFromPausedSegmentDoesNotStopResumedCapture() async throws {
        let fixture = try await SleepFixture()
        await fixture.model.startRecording()
        let oldFailure = try #require(fixture.recorder.onCaptureFailure)
        await fixture.model.pauseRecording()
        await fixture.model.toggleRecording()
        oldFailure(RecordingError.captureInterrupted("Synthetic delayed failure from previous segment"))
        await settleActor()
        #expect(fixture.model.isRecording)
        #expect(fixture.recorder.stopCount == 1)
        await fixture.model.stopRecording()
        #expect(try fixture.library.loadRecordings().count == 1)
    }

    @Test func failedResumeThenSleepRetainsThePartiallyStartedSegment() async throws {
        let fixture = try await SleepFixture()
        await fixture.model.startRecording()
        await fixture.model.pauseRecording()
        fixture.recorder.failStartAfterWriting = true
        await fixture.model.toggleRecording()
        #expect(fixture.model.workflowErrorMessage != nil)
        let manifest = try #require(fixture.manifests.loadAll().first)
        #expect(manifest.completedSegments.count == 1)
        #expect(manifest.activeSegment != nil)
        await fixture.model.suspendForSystemSleep()
        await fixture.model.resumeAfterSystemWake()
        let recordings = try fixture.library.loadRecordings()
        #expect(recordings.count == 1)
        #expect(recordings.first?.metadata.segmentCount == 2)
        let recording = try #require(recordings.first)
        let duration = try await AVURLAsset(url: recording.audioURL).load(.duration).seconds
        #expect(duration > 7.5)
    }

    /// M1: dismissing the banner of a failed resume hands the session to
    /// recovery; a later sleep must not save only the completed segment.
    @Test func dismissingAFailedResumeThenSleepingLosesNothing() async throws {
        let fixture = try await SleepFixture()
        let model = fixture.model
        await model.startRecording()
        await model.pauseRecording()
        fixture.recorder.failStartAfterWriting = true
        await model.toggleRecording()
        #expect(model.workflowErrorMessage != nil)
        model.acknowledgeSessionFailure()
        await model.sessionHandoffTask?.value
        #expect(model.workflowErrorMessage == nil)
        #expect(!model.needsFinalizeBeforeQuit)
        #expect(!fixture.recorder.isRecording)
        await model.suspendForSystemSleep()
        await model.resumeAfterSystemWake()
        let recordings = try fixture.library.loadRecordings()
        #expect(recordings.count == 1)
        let recording = try #require(recordings.first)
        #expect(recording.metadata.segmentCount == 2)
        let duration = try await AVURLAsset(url: recording.audioURL).load(.duration).seconds
        #expect(duration > 7.5)
        #expect(try fixture.manifests.loadAll().isEmpty)
    }

    @Test func failedKeySaveDuringRecordingLeavesTheRecordingRunning() async throws {
        let fixture = try await SleepFixture()
        let model = fixture.model
        model.settingsPersistenceSuspended = true
        model.settings.rememberCredentials = false
        await model.startRecording()
        let recordingState = model.workflowState
        #expect(model.isRecording)
        // Whitespace only: rejected by the key store (no Keychain involved).
        model.elevenLabsKeyDraft = "   "
        #expect(!model.saveAPIKeys())
        #expect(model.workflowState == recordingState)
        #expect(model.isRecording)
        #expect(model.credentialStatusSeverity == .error)
        #expect(!model.credentialStatusMessage.isEmpty)
        #expect(model.statusMessage == model.credentialStatusMessage)
        // Onboarding stays open (not marked done) when the save fails.
        model.settings.hasCompletedOnboarding = false
        #expect(!Onboarding.complete(model, saveKeys: true))
        #expect(!model.settings.hasCompletedOnboarding)
        #expect(model.isRecording)
        await model.stopRecording()
        #expect(try fixture.library.loadRecordings().count == 1)
    }

    @Test func quitWhileRecordingSavesTheSessionFirst() async throws {
        let fixture = try await SleepFixture()
        let model = fixture.model
        #expect(!model.needsFinalizeBeforeQuit)
        await model.startRecording()
        #expect(model.needsFinalizeBeforeQuit)
        await model.finalizeBeforeQuit()
        #expect(model.workflowState == .saved)
        #expect(!model.needsFinalizeBeforeQuit)
        #expect(fixture.recorder.stopCount == 1)
        #expect(try fixture.library.loadRecordings().count == 1)
        #expect(try fixture.manifests.loadAll().isEmpty)
        let names = try FileManager.default.contentsOfDirectory(atPath: fixture.folder.path)
        #expect(!names.contains { $0.hasPrefix(".in-progress-") })
        // Nothing left to save: a second quit request returns at once.
        await model.finalizeBeforeQuit()
        #expect(fixture.recorder.stopCount == 1)
    }

    @Test func quitWhilePausedOrStartingSavesTheSessionOnce() async throws {
        let paused = try await SleepFixture()
        await paused.model.startRecording()
        await paused.model.pauseRecording()
        #expect(paused.model.needsFinalizeBeforeQuit)
        await paused.model.finalizeBeforeQuit()
        #expect(paused.model.workflowState == .saved)
        #expect(try paused.library.loadRecordings().count == 1)

        // Quit while the start is still in flight: waits for it, then saves.
        let starting = try await SleepFixture()
        let barrier = SleepTestBarrier()
        starting.recorder.startBarrier = barrier
        let start = Task { await starting.model.startRecording() }
        await barrier.waitUntilEntered()
        #expect(starting.model.needsFinalizeBeforeQuit)
        let quit = Task { await starting.model.finalizeBeforeQuit() }
        await settleActor()
        await barrier.release()
        await start.value
        await quit.value
        #expect(starting.recorder.stopCount == 1)
        #expect(starting.model.workflowState == .saved)
        #expect(try starting.library.loadRecordings().count == 1)
    }

    private func waitForSleepRequest(_ model: AppViewModel) async throws {
        for _ in 0..<1_000 {
            if model.sleepSafetyPending { return }
            await Task.yield()
        }
        try #require(model.sleepSafetyPending)
    }

    private func settleActor() async {
        for _ in 0..<20 { await Task.yield() }
    }
}

/// The ways out of the two session states that block Record: a recovery
/// pass and a save. Neither is ever failed by a timer.
@Suite("Save and recovery exits", .serialized)
@MainActor
struct SaveAndRecoveryExitsTests {
    @Test(.timeLimit(.minutes(1)))
    func aRecoveryPassCanBeSkippedAndRecordIsFreeAtOnce() async throws {
        let fixture = try await SleepFixture()
        let model = fixture.model
        model.loadRecordings()
        let pass = HeldRecoveryPass()
        model.recoveryRunner = { _, shouldStop in await pass.run(shouldStop) }
        model.recoverySkipOfferDelay = .milliseconds(50)

        let caller = Task { await model.recoverInterruptedRecordings() }
        #expect(await waitUntil { model.workflowState == .recovering })
        #expect(!model.canToggleRecording)
        #expect(!model.canSkipRecovery)
        #expect(await waitUntil { model.canSkipRecovery })
        #expect(model.secondaryRecordingButtonTitle == "Skip")
        #expect(model.canUseSecondaryRecordingAction)

        await model.useSecondaryRecordingAction()
        #expect(model.workflowState == .ready)
        #expect(model.canToggleRecording)
        #expect(!model.canSkipRecovery)
        #expect(model.secondaryRecordingButtonTitle == nil)
        await caller.value

        // No second pass while the skipped one has not come to rest.
        Task { await model.recoverInterruptedRecordings() }
        try await Task.sleep(for: .milliseconds(100))
        #expect(await pass.runs == 1)
        #expect(model.workflowState == .ready)

        // A recording made meanwhile is saved as usual.
        await model.startRecording()
        #expect(model.isRecording)
        await model.stopRecording()
        #expect(model.workflowState == .saved)
        let made = try #require(model.selectedRecording)

        // The skipped pass comes to rest, having finished the session it was
        // on: that recording is listed and offered. Nothing else changes.
        let capture = fixture.folder.appendingPathComponent("recovered-capture.m4a")
        try FileManager.default.copyItem(at: fixture.folder.appendingPathComponent("synthetic-source.m4a"), to: capture)
        let recovered = try fixture.library.finishRecording(
            temporaryAudioURL: capture, requestedName: "Recovered earlier", source: .microphone,
            startedAt: Date().addingTimeInterval(-600), endedAt: Date().addingTimeInterval(-570)
        )
        await pass.finish(with: [RecordingRecoveryResult(
            status: .recoveredSession(segmentCount: 1), recording: recovered,
            message: "", recoveredFiles: [], failedFiles: []
        )])
        #expect(await waitUntil { model.recordings.contains { $0.id == recovered.id } })
        #expect(await waitUntil { model.activityNotice?.openRecordingID == recovered.id })
        #expect(await pass.wasToldToStop)
        #expect(model.selectedRecording?.id == made.id)
        #expect(model.workflowState == .saved)

        // And a later pass runs again.
        await model.recoverInterruptedRecordings()
        #expect(await pass.runs == 2)
    }

    /// The usual pass at launch finds nothing: no offer, no notice.
    @Test func aPassThatEndsAtOnceNeverOffersSkip() async throws {
        let fixture = try await SleepFixture()
        let model = fixture.model
        model.recoverySkipOfferDelay = .milliseconds(50)

        await model.recoverInterruptedRecordings()
        try await Task.sleep(for: .milliseconds(200))

        #expect(!model.canSkipRecovery)
        #expect(model.recoveryMessage.isEmpty)
        #expect(model.workflowState == .ready)
    }

    /// A pass that is waited for to its end reports as before.
    @Test(.timeLimit(.minutes(1)))
    func aPassThatIsWaitedForReportsWhatItRecovered() async throws {
        let fixture = try await SleepFixture()
        let model = fixture.model
        let pass = HeldRecoveryPass()
        model.recoveryRunner = { _, shouldStop in await pass.run(shouldStop) }
        model.recoverySkipOfferDelay = .milliseconds(50)

        let caller = Task { await model.recoverInterruptedRecordings() }
        #expect(await waitUntil { model.canSkipRecovery })
        let capture = fixture.folder.appendingPathComponent("recovered-capture.m4a")
        try FileManager.default.copyItem(at: fixture.folder.appendingPathComponent("synthetic-source.m4a"), to: capture)
        let recovered = try fixture.library.finishRecording(
            temporaryAudioURL: capture, requestedName: "Recovered", source: .microphone,
            startedAt: Date().addingTimeInterval(-600), endedAt: Date().addingTimeInterval(-570)
        )
        await pass.finish(with: [RecordingRecoveryResult(
            status: .recoveredSession(segmentCount: 1), recording: recovered,
            message: "", recoveredFiles: [], failedFiles: []
        )])
        await caller.value

        #expect(!(await pass.wasToldToStop))
        #expect(!model.canSkipRecovery)
        #expect(model.workflowState == .saved)
        #expect(model.selectedRecording?.id == recovered.id)
        #expect(model.recoveryMessage == "1 interrupted recording recovered.")
    }

    /// A save that takes long names its step and offers the one way out
    /// (quitting). It is not stopped, and it ends as any save does.
    @Test(.timeLimit(.minutes(1)))
    func aSaveThatTakesLongNamesItsStepAndOffersToQuit() async throws {
        let fixture = try await SleepFixture()
        let model = fixture.model
        model.savingLongNoticeDelay = .milliseconds(80)
        var asked = 0
        model.quitWhileSavingHandler = { asked += 1 }
        await model.startRecording()
        let barrier = SleepTestBarrier()
        fixture.recorder.stopBarrier = barrier

        let stopping = Task { await model.stopRecording() }
        await barrier.waitUntilEntered()
        #expect(!model.savingTakesLong)
        #expect(await waitUntil { model.savingTakesLong })
        #expect(model.statusMessage == "Saving: closing the capture")
        #expect(!model.canToggleRecording)
        model.requestQuitWhileSaving()
        #expect(asked == 1)

        await barrier.release()
        await stopping.value
        #expect(model.workflowState == .saved)
        #expect(!model.savingTakesLong)
        #expect(try fixture.library.loadRecordings().count == 1)

        // A save of ordinary length never shows the notice.
        model.savingLongNoticeDelay = .seconds(30)
        fixture.recorder.stopBarrier = nil
        await model.startRecording()
        await model.stopRecording()
        try await Task.sleep(for: .milliseconds(150))
        #expect(!model.savingTakesLong)
        #expect(try fixture.library.loadRecordings().count == 2)
    }

    /// A quit that waits for the save offers the way out sooner.
    @Test(.timeLimit(.minutes(1)))
    func aQuitThatWaitsForTheSaveOffersTheWayOutSooner() async throws {
        let fixture = try await SleepFixture()
        let model = fixture.model
        model.quitWaitNoticeDelay = .milliseconds(80)
        await model.startRecording()
        let barrier = SleepTestBarrier()
        fixture.recorder.stopBarrier = barrier

        // The app hands the waiting Quit back at this moment, so that the
        // window answers again and the way out can be used.
        var handedBack = 0
        model.savingTakesLongHandler = { handedBack += 1 }
        model.quitIsWaitingForSave()
        let quit = Task { await model.finalizeBeforeQuit() }
        await barrier.waitUntilEntered()
        #expect(await waitUntil { model.savingTakesLong })
        #expect(handedBack == 1)

        await barrier.release()
        await quit.value
        #expect(model.workflowState == .saved)
        #expect(!model.savingTakesLong)
    }

    /// "Quit Now" while the save holds the library (a folder that hangs in
    /// "adding to the library"): the quit does not wait on it. Unsaved
    /// editor text is written when the library is free in time.
    @Test(.timeLimit(.minutes(1)))
    func quittingDuringASaveNeverWaitsOnTheLibrary() async throws {
        let fixture = try await SleepFixture()
        let model = fixture.model
        await model.startRecording()
        await model.stopRecording()
        let recording = try #require(model.selectedRecording)
        model.transcriptText = "Speaker 1:\nTyped before quitting."
        model.userEditedTranscript()
        #expect(model.hasUnsavedEdits)

        let holder = LibraryLockHolder()
        holder.hold()
        let started = Date()
        let written = model.prepareNotesForQuitWithoutWaiting(libraryWait: 0.2)
        #expect(!written)
        #expect(Date().timeIntervalSince(started) < 5)
        #expect(model.hasUnsavedEdits)
        #expect(!FileManager.default.fileExists(atPath: recording.transcriptURL.path))

        holder.release()
        #expect(model.prepareNotesForQuitWithoutWaiting(libraryWait: 5))
        #expect(!model.hasUnsavedEdits)
        #expect(try String(contentsOf: recording.transcriptURL, encoding: .utf8) == "Speaker 1:\nTyped before quitting.")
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

/// Holds `LibraryIO` on a thread of its own, as a library operation that
/// does not return would.
private final class LibraryLockHolder: @unchecked Sendable {
    private let held = DispatchSemaphore(value: 0)
    private let done = DispatchSemaphore(value: 0)
    private let released = DispatchSemaphore(value: 0)

    /// Returns once the lock is held.
    func hold() {
        Thread.detachNewThread { [held, done, released] in
            LibraryIO.begin()
            held.signal()
            done.wait()
            LibraryIO.end()
            released.signal()
        }
        held.wait()
    }

    /// Returns once the lock is free again.
    func release() {
        done.signal()
        released.wait()
    }
}

/// A recovery pass the test holds until `finish(with:)`.
private actor HeldRecoveryPass {
    private(set) var runs = 0
    private(set) var wasToldToStop = false
    private var held = true
    private var waiter: CheckedContinuation<[RecordingRecoveryResult], Never>?

    func run(_ shouldStop: @Sendable () -> Bool) async -> [RecordingRecoveryResult] {
        runs += 1
        guard held else { return [] }
        let results = await withCheckedContinuation { waiter = $0 }
        wasToldToStop = shouldStop()
        return results
    }

    /// Ends the held pass; later passes return at once.
    func finish(with results: [RecordingRecoveryResult]) {
        held = false
        waiter?.resume(returning: results)
        waiter = nil
    }
}

@MainActor
private final class SleepFixture {
    let folder: URL
    let recorder: SleepFixtureRecorder
    let model: AppViewModel
    var library: RecordingLibrary { RecordingLibrary(folderURL: folder) }
    var manifests: RecordingSessionManifestStore { RecordingSessionManifestStore(folderURL: folder) }

    init() async throws {
        _ = NSApplication.shared
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("msr-sleep-integration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let wave = folder.appendingPathComponent("synthetic-source.wav")
        try Self.writeSyntheticAudio(to: wave)
        let media = folder.appendingPathComponent("synthetic-source.m4a")
        try await AudioTrackMixer.mixToSingleM4A(inputs: [wave], outputURL: media)
        recorder = SleepFixtureRecorder(fixture: media)
        model = AppViewModel(recorder: recorder, recordingsFolderOverride: folder)
        model.selectedSource = .microphone
    }

    private static func writeSyntheticAudio(to url: URL) throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 192_000))
        buffer.frameLength = buffer.frameCapacity
        let samples = try #require(buffer.floatChannelData?[0])
        for frame in 0..<Int(buffer.frameLength) {
            samples[frame] = Float(0.15 * sin(2 * .pi * 440 * Double(frame) / 48_000))
        }
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
    }
}

private final class SleepFixtureRecorder: AudioRecording, @unchecked Sendable {
    private let lock = NSLock()
    private var recording = false
    private var starts = 0
    private var stops = 0
    private let fixture: URL
    var startBarrier: SleepTestBarrier?
    var stopBarrier: SleepTestBarrier?
    var failStop = false
    var failStartAfterWriting = false
    var onLevelUpdate: (@Sendable (Float) -> Void)?
    var onSourceLevelUpdate: (@Sendable (AudioSignalChannel, Float) -> Void)?
    var onCaptureFailure: (@Sendable (Error) -> Void)?
    var isRecording: Bool { lock.withLock { recording } }
    var startCount: Int { lock.withLock { starts } }
    var stopCount: Int { lock.withLock { stops } }

    init(fixture: URL) { self.fixture = fixture }

    func start(source: AudioSource, outputURL: URL) async throws {
        lock.withLock { starts += 1 }
        if let startBarrier { await startBarrier.enterAndWait() }
        try FileManager.default.copyItem(at: fixture, to: outputURL)
        lock.withLock { recording = true }
        if failStartAfterWriting { throw SleepFixtureError.startInterrupted }
    }

    func stop() async throws {
        lock.withLock { stops += 1 }
        if let stopBarrier { await stopBarrier.enterAndWait() }
        lock.withLock { recording = false }
        if failStop { throw SleepFixtureError.stopInterrupted }
    }
}

private enum SleepFixtureError: Error { case stopInterrupted, startInterrupted }

private actor SleepTestBarrier {
    private var entered = false
    private var released = false
    private var entryWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func enterAndWait() async {
        entered = true
        let waiters = entryWaiters
        entryWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
        if !released { await withCheckedContinuation { releaseWaiters.append($0) } }
    }

    func waitUntilEntered() async {
        if !entered { await withCheckedContinuation { entryWaiters.append($0) } }
    }

    func release() {
        released = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }
}
