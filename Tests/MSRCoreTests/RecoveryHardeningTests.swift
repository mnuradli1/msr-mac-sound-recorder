import AVFoundation
import Foundation
import Testing
import MSRCore
import MSRServices

@Suite("Recording recovery hardening")
struct RecoveryHardeningTests {
    @Test func corruptManifestDoesNotBlockValidManifest() async throws {
        let folder = try RecoveryTestFolder()
        let segment = try await folder.makeSegment(named: ".in-progress-microphone-valid.m4a", duration: 0.4)
        let store = RecordingSessionManifestStore(folderURL: folder.url)
        let valid = makeManifest(id: "44444444-4444-4444-4444-444444444444", name: "Valid Session", segments: [segment])
        try store.save(valid)
        let corruptID = UUID(uuidString: "55555555-5555-5555-5555-555555555555")!
        try Data("{ this is not json".utf8).write(to: store.url(for: corruptID))

        let results = try await RecordingRecoveryService(folderURL: folder.url).recoverInterruptedRecordings(now: Date(timeIntervalSince1970: 2_000))
        let recordings = try RecordingLibrary(folderURL: folder.url).loadRecordings()

        #expect(recordings.map(\.displayName) == ["Valid Session"])
        #expect(results.contains { $0.status == .recoveredSession(segmentCount: 1) })
        #expect(results.contains { $0.status == .failed("Session manifest was unreadable.") })
        #expect(!FileManager.default.fileExists(atPath: store.url(for: corruptID).path))
        #expect(FileManager.default.fileExists(atPath: folder.failedURL(store.url(for: corruptID).lastPathComponent).path))
        #expect(!FileManager.default.fileExists(atPath: store.url(for: valid.id).path))
    }

    @Test func unreadableMiddleSegmentIsSkippedAndNoted() async throws {
        let folder = try RecoveryTestFolder()
        let first = try await folder.makeSegment(named: ".in-progress-micAndSystem-a.m4a", duration: 0.5, frequency: 440)
        let middle = folder.url.appendingPathComponent(".in-progress-micAndSystem-b.m4a")
        try Data((0..<4_096).map { UInt8(truncatingIfNeeded: $0 &* 31) }).write(to: middle)
        let last = try await folder.makeSegment(named: ".in-progress-micAndSystem-c.m4a", duration: 0.7, frequency: 660)
        let store = RecordingSessionManifestStore(folderURL: folder.url)
        let manifest = makeManifest(
            id: "66666666-6666-6666-6666-666666666666",
            name: "Partial Session",
            source: .micAndSystem,
            segments: [first, middle, last],
            accumulatedActiveDuration: 120
        )
        try store.save(manifest)

        let results = try await RecordingRecoveryService(folderURL: folder.url).recoverInterruptedRecordings(now: Date(timeIntervalSince1970: 2_000))
        let recording = try #require(try RecordingLibrary(folderURL: folder.url).loadRecordings().first)

        #expect(results.count == 1)
        #expect(results.first?.status == .recoveredSession(segmentCount: 2))
        #expect(results.first?.failedFiles == [middle.lastPathComponent])
        #expect(recording.metadata.recoveryNote == "Recovered 2 of 3 segments; 1 unreadable segment was moved to recovery-failed.")
        #expect(recording.metadata.segmentCount == 2)
        #expect(recording.source == .micAndSystem)
        // Duration reflects the readable audio, not the manifest's 120 s (which includes the
        // lost segment). The exact length of the re-encoded AAC varies by macOS version
        // (0.8–1.6 s for two 0.6 s segments on the macOS 14 CI runner), so the segment
        // exclusion is proven by `segmentCount`, `failedFiles` and the note above, and the
        // duration is only checked to be real audio rather than the manifest value.
        let realAudioRange = 0.5...5.0
        #expect(realAudioRange.contains(recording.durationSeconds))
        let asset = AVURLAsset(url: recording.audioURL)
        let recoveredDuration = try await asset.load(.duration).seconds
        #expect(realAudioRange.contains(recoveredDuration))
        #expect(abs(recording.durationSeconds - recoveredDuration) < 0.5)
        #expect(FileManager.default.fileExists(atPath: folder.failedURL(middle.lastPathComponent).path))
        for consumed in [first, middle, last] {
            #expect(!FileManager.default.fileExists(atPath: consumed.path))
        }
        #expect(!FileManager.default.fileExists(atPath: store.url(for: manifest.id).path))
    }

    @Test func allSegmentsUnreadableFailsTheSession() async throws {
        let folder = try RecoveryTestFolder()
        let garbage = folder.url.appendingPathComponent(".in-progress-microphone-bad.m4a")
        try Data("not audio".utf8).write(to: garbage)
        let store = RecordingSessionManifestStore(folderURL: folder.url)
        let manifest = makeManifest(id: "77777777-7777-7777-7777-777777777777", name: "Lost Session", segments: [garbage])
        try store.save(manifest)

        let results = try await RecordingRecoveryService(folderURL: folder.url).recoverInterruptedRecordings()

        #expect(results.count == 1)
        #expect(results.first?.status == .failed("Session manifest contained unreadable segment files."))
        #expect(try RecordingLibrary(folderURL: folder.url).loadRecordings().isEmpty)
        #expect(FileManager.default.fileExists(atPath: folder.failedURL(garbage.lastPathComponent).path))
    }

    @Test func completedFinalRecordingCleansLeftoverSegments() async throws {
        let folder = try RecoveryTestFolder()
        let first = try await folder.makeSegment(named: ".in-progress-micAndSystem-done-1.m4a", duration: 0.4)
        let second = try await folder.makeSegment(named: ".in-progress-micAndSystem-done-2.m4a", duration: 0.4)
        let micSide = try await folder.makeSegment(named: "..in-progress-micAndSystem-done-2-mic-AAA.m4a", duration: 0.4)
        let systemSide = try await folder.makeSegment(named: "..in-progress-micAndSystem-done-2-system-BBB.m4a", duration: 0.4)
        let published = try await folder.makeSegment(named: ".final-published.m4a", duration: 0.8)
        let finalID = UUID(uuidString: "88888888-8888-8888-8888-888888888888")!
        let library = RecordingLibrary(folderURL: folder.url)
        let recording = try library.finishRecording(
            temporaryAudioURL: published,
            requestedName: "Already Published",
            source: .micAndSystem,
            startedAt: Date(timeIntervalSince1970: 500),
            endedAt: Date(timeIntervalSince1970: 501),
            recordingID: finalID
        )
        var manifest = makeManifest(
            id: "99999999-9999-9999-9999-999999999999",
            name: "Already Published",
            source: .micAndSystem,
            segments: [first, second]
        )
        manifest.finalRecordingID = finalID
        manifest.state = .finalizing
        manifest.microphoneFileName = micSide.lastPathComponent
        manifest.systemFileName = systemSide.lastPathComponent
        let store = RecordingSessionManifestStore(folderURL: folder.url)
        try store.save(manifest)

        let results = try await RecordingRecoveryService(folderURL: folder.url).recoverInterruptedRecordings()
        let recordings = try RecordingLibrary(folderURL: folder.url).loadRecordings()

        #expect(results.count == 1)
        #expect(results.first?.recording?.id == recording.id)
        #expect(recordings.map(\.id) == [recording.id])
        #expect(!recordings.contains { $0.displayName.hasPrefix("Recovered Meeting") })
        for leftover in [first, second, micSide, systemSide] {
            #expect(!FileManager.default.fileExists(atPath: leftover.path))
        }
        #expect(FileManager.default.fileExists(atPath: recording.audioURL.path))
        #expect(!FileManager.default.fileExists(atPath: store.url(for: manifest.id).path))
    }

    @Test func throwingSessionIsIsolatedFromOtherManifestsAndLeftovers() async throws {
        let folder = try RecoveryTestFolder()
        let poisoned = try await folder.makeSegment(named: ".in-progress-microphone-poison.m4a", duration: 0.4)
        let healthy = try await folder.makeSegment(named: ".in-progress-microphone-healthy.m4a", duration: 0.4)
        let leftover = try await folder.makeSegment(named: ".in-progress-system-\(UUID().uuidString).m4a", duration: 0.4)
        let store = RecordingSessionManifestStore(folderURL: folder.url)
        let poisonedManifest = makeManifest(id: "AAAAAAAA-0000-0000-0000-000000000001", name: "Poisoned", segments: [poisoned], startedAt: 100)
        let healthyManifest = makeManifest(id: "AAAAAAAA-0000-0000-0000-000000000002", name: "Healthy", segments: [healthy], startedAt: 200)
        try store.save(poisonedManifest)
        try store.save(healthyManifest)

        let service = RecordingRecoveryService(folderURL: folder.url, fileManager: PoisonedMoveFileManager())
        let results = try await service.recoverInterruptedRecordings(now: Date(timeIntervalSince1970: 2_000))
        let recordings = try RecordingLibrary(folderURL: folder.url).loadRecordings()

        #expect(results.count == 3)
        let failure = try #require(results.first { $0.message == "Could not recover Poisoned." })
        guard case let .failed(reason) = failure.status else {
            Issue.record("poisoned session should fail, got \(failure.status)")
            return
        }
        #expect(reason.hasPrefix("Session recovery failed:"))
        #expect(results.contains { $0.status == .recoveredSession(segmentCount: 1) && $0.recording?.displayName == "Healthy" })
        #expect(results.contains { $0.status == .recoveredSingleSource(.system) })
        #expect(Set(recordings.map(\.source)) == [.microphone, .system])
        #expect(recordings.count == 2)
        #expect(FileManager.default.fileExists(atPath: folder.failedURL(poisoned.lastPathComponent).path))
        #expect(FileManager.default.fileExists(atPath: folder.failedURL(store.url(for: poisonedManifest.id).lastPathComponent).path))
        #expect(!FileManager.default.fileExists(atPath: leftover.path))
    }

    // MARK: - A pass that is told to stop, and a save that was interrupted

    /// "Skip" in the app: the pass stops before the next session or leftover
    /// file. What it did not reach stays exactly as it was and is recovered
    /// by the next pass.
    @Test func aPassToldToStopLeavesTheRestForTheNextPass() async throws {
        let folder = try RecoveryTestFolder()
        let first = try await folder.makeSegment(named: ".in-progress-microphone-first.m4a", duration: 0.4)
        let second = try await folder.makeSegment(named: ".in-progress-microphone-second.m4a", duration: 0.4)
        let leftover = try await folder.makeSegment(named: ".in-progress-system-\(UUID().uuidString).m4a", duration: 0.4)
        let store = RecordingSessionManifestStore(folderURL: folder.url)
        try store.save(makeManifest(id: "BBBBBBBB-0000-0000-0000-000000000001", name: "First", segments: [first], startedAt: 100))
        try store.save(makeManifest(id: "BBBBBBBB-0000-0000-0000-000000000002", name: "Second", segments: [second], startedAt: 200))
        let service = RecordingRecoveryService(folderURL: folder.url)

        // Asked once at the start and before each session: stop at the second session.
        let asked = CallCounter()
        let stopped = try await service.recoverInterruptedRecordings(shouldStop: { asked.next() > 2 })

        #expect(stopped.count == 1)
        #expect(try RecordingLibrary(folderURL: folder.url).loadRecordings().count == 1)
        #expect(try store.loadAll().count == 1)
        #expect(FileManager.default.fileExists(atPath: leftover.path))
        #expect(!FileManager.default.fileExists(atPath: folder.failedURL(leftover.lastPathComponent).path))

        // Told to stop once the sessions are done: the leftover file stays too.
        let third = CallCounter()
        let sessionsOnly = try await service.recoverInterruptedRecordings(shouldStop: { third.next() > 2 })
        #expect(sessionsOnly.count == 1)
        #expect(try store.loadAll().isEmpty)
        #expect(FileManager.default.fileExists(atPath: leftover.path))

        let rest = try await service.recoverInterruptedRecordings()
        #expect(rest.count == 1)
        #expect(try RecordingLibrary(folderURL: folder.url).loadRecordings().count == 3)
        #expect(!FileManager.default.fileExists(atPath: leftover.path))
    }

    /// Told to stop while its first reads of the folder were still waiting:
    /// what they return may already show the next recording, so the pass
    /// acts on nothing.
    @Test func aPassToldToStopBeforeItBeganActsOnNothing() async throws {
        let folder = try RecoveryTestFolder()
        let segment = try await folder.makeSegment(named: ".in-progress-microphone-live.m4a", duration: 0.4)
        let joined = folder.url.appendingPathComponent(".final-\(UUID().uuidString).m4a")
        try Data(repeating: 0, count: 64).write(to: joined)
        let unreadable = folder.url.appendingPathComponent(".session-\(UUID().uuidString).json")
        try Data("not a manifest".utf8).write(to: unreadable)
        let store = RecordingSessionManifestStore(folderURL: folder.url)
        try store.save(makeManifest(id: "EEEEEEEE-0000-0000-0000-000000000001", name: "Live", segments: [segment]))

        let results = try await RecordingRecoveryService(folderURL: folder.url).recoverInterruptedRecordings(shouldStop: { true })

        #expect(results.isEmpty)
        #expect(try store.loadAll().count == 1)
        for url in [segment, joined, unreadable] {
            #expect(FileManager.default.fileExists(atPath: url.path))
        }
        #expect(try RecordingLibrary(folderURL: folder.url).loadRecordings().isEmpty)
    }

    /// A pass that was skipped may still be finishing a step when the next
    /// recording starts. That recording's capture file appeared after the
    /// pass began, so the pass never takes it for a leftover.
    @Test func aFileThatAppearsAfterThePassBeganIsNeverTakenForALeftover() async throws {
        let folder = try RecoveryTestFolder()
        let elsewhere = try RecoveryTestFolder()
        let segment = try await folder.makeSegment(named: ".in-progress-microphone-old.m4a", duration: 0.4)
        let capture = try await elsewhere.makeSegment(named: "capture.m4a", duration: 0.4)
        let store = RecordingSessionManifestStore(folderURL: folder.url)
        try store.save(makeManifest(id: "CCCCCCCC-0000-0000-0000-000000000001", name: "Old", segments: [segment]))
        let live = folder.url.appendingPathComponent(".in-progress-microphone-live.m4a")
        // Its session record, caught half written.
        let liveRecord = folder.url.appendingPathComponent(".session-\(UUID().uuidString).json")

        // The new recording starts right after the pass has looked at the folder.
        let results = try await RecordingRecoveryService(folderURL: folder.url).recoverInterruptedRecordings(shouldStop: {
            if !FileManager.default.fileExists(atPath: live.path) {
                try? FileManager.default.copyItem(at: capture, to: live)
                try? Data("{".utf8).write(to: liveRecord)
            }
            return false
        })

        #expect(results.count == 1)
        #expect(results.first?.recording?.displayName == "Old")
        #expect(FileManager.default.fileExists(atPath: live.path))
        #expect(FileManager.default.fileExists(atPath: liveRecord.path))
        try FileManager.default.removeItem(at: liveRecord)
        #expect(try RecordingLibrary(folderURL: folder.url).loadRecordings().count == 1)

        // Left behind for real (the app closed), the next pass recovers it.
        let next = try await RecordingRecoveryService(folderURL: folder.url).recoverInterruptedRecordings()
        #expect(next.count == 1)
        #expect(!FileManager.default.fileExists(atPath: live.path))
        #expect(try RecordingLibrary(folderURL: folder.url).loadRecordings().count == 2)
    }

    /// "Quit anyway" during a save, at each point the save writes down: the
    /// next launch publishes one recording, whole, under the id the save had
    /// chosen, and a second pass changes nothing.
    @Test(arguments: InterruptedSave.allCases)
    func aSaveInterruptedAtAnyCheckpointRecoversOneWholeRecording(_ point: InterruptedSave) async throws {
        let folder = try RecoveryTestFolder()
        let first = try await folder.makeSegment(named: ".in-progress-microphone-part-1.m4a", duration: 0.4)
        let second = try await folder.makeSegment(named: ".in-progress-microphone-part-2.m4a", duration: 0.4)
        let finalID = UUID()
        var manifest = makeManifest(id: "DDDDDDDD-0000-0000-0000-000000000001", name: "Interrupted", segments: [first, second])
        manifest.state = .finalizing
        manifest.finalRecordingID = finalID
        var joined: URL?
        switch point {
        case .captureStillOpen:
            // 0.1: the last segment is still the active one.
            manifest.activeSegment = manifest.completedSegments.removeLast()
            manifest.finalizationProgress = 0.1
        case .captureClosed:
            manifest.finalizationProgress = 0.3
        case .joining:
            // The joined file exists but is not published (here: cut short).
            manifest.finalizationProgress = 0.3
            let url = folder.url.appendingPathComponent(".final-\(UUID().uuidString).m4a")
            try Data(repeating: 0, count: 2_048).write(to: url)
            joined = url
        case .checked:
            // 0.75: joined and analyzed, not yet published.
            manifest.finalizationProgress = 0.75
            joined = try await folder.makeSegment(named: ".final-\(UUID().uuidString).m4a", duration: 0.8)
        case .publishing, .audioMoved:
            // Inside the publication: its journal is written; the joined
            // audio is still under its temporary name, or already moved
            // (the metadata is not written in either case).
            manifest.finalizationProgress = 0.75
            let url = try await folder.makeSegment(named: ".final-\(UUID().uuidString).m4a", duration: 0.8)
            joined = url
            let key = RecordingLibrary.storageKey(for: finalID)
            let metadata = RecordingMetadata(
                id: finalID, storageKey: key, displayName: "Interrupted", source: .microphone,
                audioFileName: "\(key).m4a", startedAt: manifest.startedAt,
                endedAt: manifest.startedAt.addingTimeInterval(0.8), durationSeconds: 0.8,
                createdAt: manifest.startedAt, updatedAt: manifest.startedAt
            )
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let metadataObject = try #require(JSONSerialization.jsonObject(with: encoder.encode(metadata)) as? [String: Any])
            try JSONSerialization.data(withJSONObject: ["metadata": metadataObject, "sourcePath": url.path])
                .write(to: folder.url.appendingPathComponent(".publish-\(finalID.uuidString).json"))
            if point == .audioMoved {
                try FileManager.default.moveItem(at: url, to: folder.url.appendingPathComponent("\(key).m4a"))
            }
        }
        let store = RecordingSessionManifestStore(folderURL: folder.url)
        try store.save(manifest)
        let service = RecordingRecoveryService(folderURL: folder.url)

        let results = try await service.recoverInterruptedRecordings()

        let recordings = try RecordingLibrary(folderURL: folder.url).loadRecordings()
        #expect(results.count == 1)
        #expect(recordings.map(\.id) == [finalID])
        let recording = try #require(recordings.first)
        #expect(recording.displayName == "Interrupted")
        let seconds = try await AVURLAsset(url: recording.audioURL).load(.duration).seconds
        #expect(abs(seconds - 0.8) < 0.15)
        #expect(try store.loadAll().isEmpty)
        for url in [first, second] + (joined.map { [$0] } ?? []) {
            #expect(!FileManager.default.fileExists(atPath: url.path))
        }
        #expect(!FileManager.default.fileExists(atPath: folder.url.appendingPathComponent("recovery-failed").path))
        #expect(!FileManager.default.fileExists(atPath: folder.url.appendingPathComponent(".publish-\(finalID.uuidString).json").path))

        let again = try await service.recoverInterruptedRecordings()
        #expect(again.isEmpty)
        #expect(try RecordingLibrary(folderURL: folder.url).loadRecordings().map(\.id) == [finalID])
    }

    private func makeManifest(
        id: String,
        name: String,
        source: AudioSource = .microphone,
        segments: [URL],
        accumulatedActiveDuration: TimeInterval = 0,
        startedAt: TimeInterval = 500
    ) -> RecordingSessionManifest {
        RecordingSessionManifest(
            id: UUID(uuidString: id)!,
            state: .paused,
            source: source,
            requestedName: name,
            startedAt: Date(timeIntervalSince1970: startedAt),
            updatedAt: Date(timeIntervalSince1970: startedAt + 60),
            accumulatedActiveDuration: accumulatedActiveDuration,
            completedSegments: segments.enumerated().map { index, url in
                RecordingSessionSegment(
                    fileName: url.lastPathComponent,
                    startedAt: Date(timeIntervalSince1970: startedAt + Double(index) * 10),
                    endedAt: Date(timeIntervalSince1970: startedAt + Double(index) * 10 + 5)
                )
            },
            pauseReason: .systemSleep
        )
    }
}

/// Where a save was when the app quit.
enum InterruptedSave: CaseIterable, Sendable {
    case captureStillOpen, captureClosed, joining, checked, publishing, audioMoved
}

private final class CallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        count += 1
        return count
    }
}

/// Simulates a filesystem failure while publishing one specific session, to prove per-manifest isolation.
private final class PoisonedMoveFileManager: FileManager, @unchecked Sendable {
    override func moveItem(at srcURL: URL, to dstURL: URL) throws {
        if srcURL.lastPathComponent.contains("poison"), !dstURL.path.contains("/recovery-failed/") {
            throw CocoaError(.fileWriteNoPermission)
        }
        try super.moveItem(at: srcURL, to: dstURL)
    }
}

private final class RecoveryTestFolder: @unchecked Sendable {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("msr-recovery-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: url) }

    func failedURL(_ name: String) -> URL {
        url.appendingPathComponent("recovery-failed", isDirectory: true).appendingPathComponent(name)
    }

    /// Synthesizes a sine tone and converts it to an AAC .m4a segment like the recorder produces.
    func makeSegment(named name: String, duration: TimeInterval, frequency: Double = 440) async throws -> URL {
        let wav = url.appendingPathComponent("\(UUID().uuidString).wav")
        try Self.writeToneWAV(to: wav, duration: duration, frequency: frequency)
        let output = url.appendingPathComponent(name)
        try await AudioTrackMixer.mixToSingleM4A(inputs: [wav], outputURL: output)
        try FileManager.default.removeItem(at: wav)
        return output
    }

    private static func writeToneWAV(to url: URL, duration: TimeInterval, frequency: Double) throws {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(duration * format.sampleRate)),
              let channel = buffer.floatChannelData?[0] else {
            throw CocoaError(.featureUnsupported)
        }
        buffer.frameLength = buffer.frameCapacity
        for frame in 0..<Int(buffer.frameLength) {
            channel[frame] = Float(0.2 * sin(2 * Double.pi * frequency * Double(frame) / format.sampleRate))
        }
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
    }
}
