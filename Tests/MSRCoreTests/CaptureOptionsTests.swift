import AVFoundation
import Foundation
import Testing
@testable import MSRCore
@testable import MSRServices
@testable import MSRMeetingRecorder

/// 1.5 capture options: app exclusions (#10) and recording quality (#12).
/// Only synthesized tones, temporary folders and the replay recorder: no
/// microphone, no ScreenCaptureKit, no audio playback.
@Suite("Capture options: exclusions and recording quality")
struct CaptureOptionsPureTests {
    // MARK: Exclusions

    @Test func resolveSplitsRunningAndMissingAppsIgnoringCaseAndDuplicates() {
        let running: [(bundleID: String, name: String)] = [
            ("com.tinyspeck.slackmacgap", "Slack"),
            ("com.apple.Music", "Music"),
            ("com.apple.music", "Music (second process)"),
            ("com.apple.finder", "Finder")
        ]
        let resolved = SystemAudioExclusion.resolveExcludedApplications(
            running: running,
            excluded: ["COM.APPLE.MUSIC", "com.tinyspeck.slackmacgap", "com.spotify.client"]
        )
        #expect(resolved.matched.map(\.name) == ["Music", "Slack"])
        #expect(resolved.matched.map(\.bundleID) == ["com.apple.Music", "com.tinyspeck.slackmacgap"])
        #expect(resolved.missing == ["com.spotify.client"])

        let nothing = SystemAudioExclusion.resolveExcludedApplications(running: running, excluded: [])
        #expect(nothing.matched.isEmpty && nothing.missing.isEmpty)
        let unnamed = SystemAudioExclusion.resolveExcludedApplications(running: [("a.b", " ")], excluded: ["a.b"])
        #expect(unnamed.matched.first?.name == "a.b")
    }

    @Test func filterPlanKeepsTheOriginalFilterUnlessAnExcludedAppRuns() {
        let running: [(bundleID: String, name: String)] = [
            ("com.google.Chrome", "Google Chrome"),
            ("com.google.Chrome.helper", "Google Chrome Helper"),
            ("com.google.Chromecast", "Not a helper"),
            ("com.apple.Music", "Music")
        ]
        #expect(SystemAudioExclusion.filterPlan(running: running, excluded: []) == .allSystemAudio)
        #expect(SystemAudioExclusion.filterPlan(running: running, excluded: ["com.spotify.client"]) == .allSystemAudio)
        #expect(SystemAudioExclusion.filterPlan(running: [], excluded: ["com.apple.Music"]) == .allSystemAudio)
        #expect(SystemAudioExclusion.filterPlan(running: running, excluded: ["com.apple.music"]) == .excluding(["com.apple.Music"]))
        // The app and its `.helper` processes (dot boundary), never look-alikes.
        #expect(SystemAudioExclusion.filterPlan(running: running, excluded: ["com.google.Chrome"])
            == .excluding(["com.google.Chrome", "com.google.Chrome.helper"]))
        #expect(!SystemAudioExclusion.isExcluded(bundleID: "", by: [""]))
    }

    @Test func helperMatchNeedsADotBoundary() {
        let excluded: Set<String> = ["com.apple.Safari", "com.google.Chrome"]
        #expect(SystemAudioExclusion.isExcluded(bundleID: "com.apple.Safari", by: excluded))
        #expect(!SystemAudioExclusion.isExcluded(bundleID: "com.apple.SafariTechnologyPreview", by: excluded))
        #expect(SystemAudioExclusion.isExcluded(bundleID: "com.google.Chrome.helper", by: excluded))
        #expect(SystemAudioExclusion.isExcluded(bundleID: "com.google.Chrome.helper.Renderer", by: excluded))
        #expect(!SystemAudioExclusion.isExcluded(bundleID: "com.google.Chrome.helperX", by: excluded))
        #expect(!SystemAudioExclusion.isExcluded(bundleID: "com.google.Chrome.app.abcdef", by: excluded))
        #expect(!SystemAudioExclusion.isExcluded(bundleID: "com.google.Chromecast", by: excluded))
    }

    @Test func metadataKeepsOnlyAppliedExclusions() {
        let matched = [RunningApplicationInfo(bundleID: "com.apple.Music", name: "Music"),
                       RunningApplicationInfo(bundleID: "com.google.Chrome", name: "Google Chrome")]
        // Unknown (fake recorders): as before, every matched app.
        #expect(SystemAudioExclusion.appliedNames(matched: matched, applied: nil) == ["Music", "Google Chrome"])
        // ScreenCaptureKit resolved only Chrome's helper: only Chrome is recorded.
        #expect(SystemAudioExclusion.appliedNames(matched: matched, applied: ["com.google.Chrome.helper"]) == ["Google Chrome"])
        #expect(SystemAudioExclusion.appliedNames(matched: matched, applied: []) == [])
    }

    @Test func exclusionsOnlyApplyToSourcesWithSystemAudioAndMergeAcrossSegments() {
        #expect(!SystemAudioExclusion.applies(to: .microphone))
        #expect(SystemAudioExclusion.applies(to: .system))
        #expect(SystemAudioExclusion.applies(to: .micAndSystem))
        #expect(SystemAudioExclusion.merged(nil, with: []) == nil)
        #expect(SystemAudioExclusion.merged(nil, with: ["Music"]) == ["Music"])
        #expect(SystemAudioExclusion.merged(["Music"], with: ["Slack", "Music"]) == ["Music", "Slack"])
    }

    // MARK: Quality

    @MainActor
    @Test func sizeEstimateIsBitRateTimesSecondsOverEight() {
        for quality in RecordingQuality.allCases {
            #expect(quality.estimatedBytesPerHour == Int64(quality.nominalBitRate * 3_600 / 8))
            #expect(quality.estimatedBytes(durationSeconds: 7_200) == 2 * quality.estimatedBytesPerHour)
        }
        #expect(RecordingQuality.standard.estimatedBytesPerHour == 110_250_000)
        #expect(RecordingQuality.compact.estimatedBytesPerHour == 43_200_000)
        #expect(RecordingQuality.voice.estimatedBytesPerHour == 28_800_000)
        #expect(RecordingQuality.voice.estimatedBytes(durationSeconds: -5) == 0)
        #expect(RecordingQuality.voice.estimatedBytes(durationSeconds: .infinity) == 0)
        #expect(RecordingQuality.standard.encoderBitRate == nil)
        #expect(RecordingQuality.voice.encoderChannelCount == 1)
        #expect(RecordingQuality.compact.encoderChannelCount == 2)
        // The 2-hour line in Settings.
        let text = CaptureOptionsSettingsRows.estimateText(.voice) { $0 }
        #expect(text == "A 2-hour meeting is about \(ByteCountFormatter.string(fromByteCount: 57_600_000, countStyle: .file)).")
        #expect(CaptureOptionsSettingsRows.optionLabel(.compact) { $0 }.hasPrefix("Compact · AAC 96 kbps stereo · ≈ "))
    }

    @Test func legacySettingsManifestsAndMetadataDecodeWithDefaults() throws {
        let legacy = Data(#"{"provider":"elevenlabs","recordingsFolderPath":"/tmp/demo"}"#.utf8)
        let settings = try JSONDecoder().decode(AppSettings.self, from: legacy)
        #expect(settings.excludedSystemAudioBundleIDs.isEmpty)
        #expect(settings.recordingQuality == .standard)
        #expect(AppSettings.default.recordingQuality == .standard)
        #expect(AppSettings.default.excludedSystemAudioBundleIDs.isEmpty)

        var changed = AppSettings.default
        changed.recordingQuality = .voice
        changed.excludedSystemAudioBundleIDs = ["com.apple.Music"]
        #expect(try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(changed)) == changed)
        let future = Data(#"{"provider":"elevenlabs","recordingQuality":"lossless","excludedSystemAudioBundleIDs":7}"#.utf8)
        let fallback = try JSONDecoder().decode(AppSettings.self, from: future)
        #expect(fallback.recordingQuality == .standard)
        #expect(fallback.excludedSystemAudioBundleIDs.isEmpty)

        let manifestJSON = Data("""
        {"id":"\(UUID().uuidString)","source":"micAndSystem","requestedName":"Old","startedAt":0,"updatedAt":0,
         "accumulatedActiveDuration":0,"completedSegments":[]}
        """.utf8)
        let manifest = try JSONDecoder().decode(RecordingSessionManifest.self, from: manifestJSON)
        #expect(manifest.recordingQuality == nil)
        #expect(manifest.effectiveRecordingQuality == .standard)
        #expect(manifest.excludedApplications == nil)
        var updated = manifest
        updated.recordingQuality = .compact
        updated.excludedApplications = ["Music"]
        let roundTripped = try JSONDecoder().decode(RecordingSessionManifest.self, from: JSONEncoder().encode(updated))
        #expect(roundTripped.recordingQuality == .compact)
        #expect(roundTripped.excludedApplications == ["Music"])
        #expect(roundTripped.schemaVersion == manifest.schemaVersion)
    }

    @Test func excludedApplicationsSurviveMetadataRewrites() throws {
        let folder = try CaptureTestFolder()
        let library = RecordingLibrary(folderURL: folder.url)
        let audio = folder.url.appendingPathComponent("capture.m4a")
        try FileManager.default.copyItem(at: SessionFixture.clip, to: audio)
        let recording = try library.finishRecording(
            temporaryAudioURL: audio, requestedName: "Excluded", source: .micAndSystem,
            startedAt: Date(timeIntervalSince1970: 10), endedAt: Date(timeIntervalSince1970: 40),
            excludedApplications: ["Music", "Slack"]
        )
        #expect(recording.metadata.excludedApplications == ["Music", "Slack"])
        #expect(recording.metadata.schemaVersion == RecordingMetadata.currentSchemaVersion)
        let renamed = try library.rename(recording, to: "Renamed")
        let withTranscript = try library.writeTranscript("Speaker 1:\nHello.", for: renamed)
        _ = withTranscript
        let reloaded = try #require(try library.loadRecordings().first { $0.id == recording.id })
        #expect(reloaded.displayName == "Renamed")
        #expect(reloaded.metadata.excludedApplications == ["Music", "Slack"])

        let plainAudio = folder.url.appendingPathComponent("plain.m4a")
        try FileManager.default.copyItem(at: SessionFixture.clip, to: plainAudio)
        let plain = try library.finishRecording(
            temporaryAudioURL: plainAudio, requestedName: "Plain", source: .micAndSystem,
            startedAt: Date(), endedAt: Date(), excludedApplications: []
        )
        #expect(plain.metadata.excludedApplications == nil)
        let json = try String(contentsOf: plain.metadataURL, encoding: .utf8)
        #expect(!json.contains("excludedApplications"))
    }
}

/// Encodes synthesized tones with each quality and reads the result back.
@Suite("Recording quality encoding", .serialized)
struct RecordingQualityEncodingTests {
    /// Bit rate from bytes and duration, as the upload policy computes it.
    private static func averageBitRate(_ url: URL) async throws -> (bitRate: Int, duration: Double) {
        let duration = try await AVURLAsset(url: url).load(.duration).seconds
        let bytes = try #require(TranscriptionAudioPreparer.fileSize(url))
        return (UploadCompressionPolicy.averageBitRate(fileBytes: bytes, durationSeconds: duration), duration)
    }

    @Test(.timeLimit(.minutes(2)))
    func eachQualityHasItsBitRateChannelsAndAccurateDuration() async throws {
        let folder = try CaptureTestFolder()
        let system = folder.url.appendingPathComponent("tone.system.caf")
        try CaptureTone.write(to: system, seconds: 60, channels: 2)
        var report: [String] = []
        for quality in RecordingQuality.allCases {
            let output = folder.url.appendingPathComponent("out-\(quality.rawValue).m4a")
            try await AudioTrackMixer.mixToSingleM4A(inputs: [system], outputURL: output, quality: quality)
            let file = try AVAudioFile(forReading: output)
            let (bitRate, duration) = try await Self.averageBitRate(output)
            report.append("\(quality.rawValue): \(bitRate) bps, \(file.fileFormat.channelCount) ch, \(duration) s")
            #expect(abs(duration - 60) < 0.3, "\(quality) duration \(duration)")
            #expect(file.fileFormat.sampleRate == 48_000)
            switch quality {
            case .standard:
                #expect(file.fileFormat.channelCount == 2)
                #expect(bitRate > 150_000, "\(report)")
            case .compact:
                #expect(file.fileFormat.channelCount == 2)
                #expect(bitRate > 80_000 && bitRate < 112_000, "\(report)")
            case .voice:
                #expect(file.fileFormat.channelCount == 1)
                #expect(bitRate > 50_000 && bitRate < 76_000, "\(report)")
            }

            // Everything downstream reads the file: confidence analysis + waveform, the cache scanner.
            let (confidence, waveform) = try await RecordingConfidenceAnalyzer.analyzeWithWaveform(
                audioURL: output, source: .system, expectedChannels: [.system: 0.3], minimumDuration: 3, waveformBuckets: 96
            )
            #expect(abs(confidence.durationSeconds - 60) < 0.3)
            #expect(confidence.peakLevel > 0.05)
            #expect(!confidence.hasWarnings, "\(quality): \(confidence.issues)")
            #expect(waveform.count == 96 && waveform.allSatisfy { $0 > 0.01 })
            let levels = try await AudioLevelScanner.scan(url: output, bucketCount: 32)
            #expect(levels.buckets.count == 32)

            // Upload preparation (1.4B policy): `.voice` is small enough already.
            let policy = UploadCompressionPolicy.default
            let bytes = try #require(TranscriptionAudioPreparer.fileSize(output))
            let compresses = policy.shouldCompress(
                pathExtension: "m4a", fileBytes: bytes * 3, durationSeconds: duration * 3, compressionEnabled: true
            )
            switch quality {
            case .standard: #expect(compresses)
            case .voice: #expect(!compresses, "\(report)")
            // 96 kbps AAC measures ~100 kbps with the container, just above the policy's
            // 96 kbps threshold: uploads are halved to 48 kbps mono, as for standard files.
            case .compact: #expect(compresses, "\(report)")
            }
        }
        print("recording quality encodings: \(report.joined(separator: "; "))")
    }

    @Test(.timeLimit(.minutes(1)))
    func voiceMonoKeepsBothStereoChannels() async throws {
        let folder = try CaptureTestFolder()
        // 2 s left-only tone, then 2 s right-only tone.
        let source = folder.url.appendingPathComponent("sides.caf")
        try CaptureTone.writeLeftThenRight(to: source, secondsPerSide: 2)
        let output = folder.url.appendingPathComponent("sides-voice.m4a")
        try await AudioTrackMixer.mixToSingleM4A(inputs: [source], outputURL: output, quality: .voice)
        let (left, right) = try CaptureTone.rmsOfHalves(output)
        #expect(left > 0.03, "left-only half was lost: rms \(left)")
        #expect(right > 0.03, "right-only half was lost: rms \(right)")
        #expect(abs(left - right) < max(left, right) * 0.5, "sides unbalanced: \(left) vs \(right)")
    }

    @Test(.timeLimit(.minutes(1)))
    func micAndSystemMixAndSegmentConcatenationUseTheQuality() async throws {
        let folder = try CaptureTestFolder()
        let system = folder.url.appendingPathComponent("seg.system.caf")
        let mic = folder.url.appendingPathComponent("seg.mic.caf")
        try CaptureTone.write(to: system, seconds: 4, channels: 2)
        try CaptureTone.write(to: mic, seconds: 4, channels: 1, frequency: 330)
        let first = folder.url.appendingPathComponent("first.m4a")
        let second = folder.url.appendingPathComponent("second.m4a")
        try await AudioTrackMixer.mixToSingleM4A(
            inputs: [TimedAudioInput(url: system), TimedAudioInput(url: mic, offset: 0.2)], outputURL: first, quality: .voice
        )
        try await AudioTrackMixer.mixToSingleM4A(inputs: [mic], outputURL: second, quality: .voice)
        let firstFile = try AVAudioFile(forReading: first)
        #expect(firstFile.fileFormat.channelCount == 1)
        let firstDuration = try await AVURLAsset(url: first).load(.duration).seconds
        #expect(abs(firstDuration - 4.2) < 0.3)

        // Pause/resume: the segments are joined with the same quality.
        for quality in [RecordingQuality.voice, .compact] {
            let joined = folder.url.appendingPathComponent("joined-\(quality.rawValue).m4a")
            try await AudioTrackMixer.concatenateToSingleM4A(inputs: [first, second], outputURL: joined, quality: quality)
            let file = try AVAudioFile(forReading: joined)
            #expect(Int(file.fileFormat.channelCount) == quality.encoderChannelCount)
            let (bitRate, duration) = try await Self.averageBitRate(joined)
            #expect(abs(duration - (firstDuration + 4)) < 0.3)
            #expect(bitRate < quality.nominalBitRate + 30_000, "\(quality): \(bitRate)")
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func recoveryRebuildsWithTheSessionQualityAndLegacySessionsWithStandard() async throws {
        for quality in [RecordingQuality?.some(.voice), nil] {
            let folder = try CaptureTestFolder()
            let output = folder.url.appendingPathComponent(".in-progress-micAndSystem-\(UUID().uuidString).m4a")
            try CaptureTone.write(to: DurableCaptureFiles.rawURL(for: output, channel: .system), seconds: 3, channels: 2)
            try CaptureTone.write(to: DurableCaptureFiles.rawURL(for: output, channel: .microphone), seconds: 3, channels: 1)
            let startedAt = Date(timeIntervalSince1970: 1_000)
            var manifest = RecordingSessionManifest(
                source: .micAndSystem, requestedName: "Recovered quality", startedAt: startedAt,
                activeSegment: RecordingSessionSegment(fileName: output.lastPathComponent, startedAt: startedAt),
                microphoneFileName: DurableCaptureFiles.rawURL(for: output, channel: .microphone).lastPathComponent,
                systemFileName: DurableCaptureFiles.rawURL(for: output, channel: .system).lastPathComponent
            )
            manifest.recordingQuality = quality
            manifest.excludedApplications = quality == nil ? nil : ["Music"]
            try RecordingSessionManifestStore(folderURL: folder.url).save(manifest)

            let results = try await RecordingRecoveryService(folderURL: folder.url).recoverInterruptedRecordings()
            let recording = try #require(results.compactMap(\.recording).first)
            let file = try AVAudioFile(forReading: recording.audioURL)
            let duration = try await AVURLAsset(url: recording.audioURL).load(.duration).seconds
            #expect(abs(duration - 3) < 0.3)
            if quality == .voice {
                #expect(file.fileFormat.channelCount == 1)
                #expect(recording.metadata.excludedApplications == ["Music"])
            } else {
                #expect(file.fileFormat.channelCount == 2, "a legacy session is rebuilt with the standard preset")
                #expect(recording.metadata.excludedApplications == nil)
            }
        }
    }

    /// Like the standard export, a stop-time encode finishes even when its task is cancelled.
    @Test(.timeLimit(.minutes(1)))
    func aCancelledTaskStillFinishesTheEncode() async throws {
        let folder = try CaptureTestFolder()
        let source = folder.url.appendingPathComponent("long.caf")
        try CaptureTone.write(to: source, seconds: 20, channels: 2)
        let output = folder.url.appendingPathComponent("cancelled.m4a")
        let task = Task { try await AudioTrackMixer.mixToSingleM4A(inputs: [source], outputURL: output, quality: .voice) }
        task.cancel()
        try await task.value
        let duration = try await AVURLAsset(url: output).load(.duration).seconds
        #expect(abs(duration - 20) < 0.3)
    }
}

/// The view model passes the options to the recorder and records the
/// resolved exclusions (replay recorder: nothing is captured).
@Suite("Capture options in a session", .serialized)
@MainActor
struct CaptureOptionsSessionTests {
    @Test(.timeLimit(.minutes(1)))
    func sessionRecordsResolvedExclusionsAndLocksTheSettings() async throws {
        let fixture = try SessionFixture()
        let spy = SpyRecorder(clipURL: SessionFixture.clip)
        let model = AppViewModel(recorder: spy, recordingsFolderOverride: fixture.folder)
        model.settingsPersistenceSuspended = true
        model.settings.autoTranscribe = false
        model.captureOptions.runningApplications = {
            [("com.apple.Music", "Music"), ("com.tinyspeck.slackmacgap", "Slack"), ("com.apple.finder", "Finder")]
        }
        #expect(model.addExcludedApplication(bundleID: "com.tinyspeck.slackmacgap", name: "Slack"))
        #expect(model.addExcludedApplication(bundleID: "com.apple.Music", name: "Music"))
        #expect(model.addExcludedApplication(bundleID: "com.example.not-running", name: "Not Running"))
        #expect(!model.addExcludedApplication(bundleID: "COM.APPLE.MUSIC"), "duplicates are ignored")
        model.settings.recordingQuality = .voice
        model.selectedSource = .micAndSystem
        #expect(model.systemAudioExclusionSummary == nil, "the tooltip lists exclusions of a running session only")

        await model.startRecording()
        #expect(model.isRecording)
        #expect(spy.quality == .voice)
        #expect(spy.excluded == ["com.tinyspeck.slackmacgap", "com.apple.Music", "com.example.not-running"])
        #expect(!model.canChangeCaptureConfiguration)
        #expect(!model.addExcludedApplication(bundleID: "com.apple.finder"), "locked during the session")
        model.removeExcludedApplication(bundleID: "com.apple.Music")
        #expect(model.settings.excludedSystemAudioBundleIDs.count == 3, "locked during the session")
        #expect(model.systemAudioExclusionSummary == "System audio excluded: Music, Slack")

        await model.stopRecording()
        let recording = try #require(model.recordings.first)
        #expect(recording.metadata.excludedApplications == ["Music", "Slack"])
        let onDisk = try #require(try RecordingLibrary(folderURL: fixture.folder).loadRecordings().first { $0.id == recording.id })
        #expect(onDisk.metadata.excludedApplications == ["Music", "Slack"])
        #expect(model.canChangeCaptureConfiguration)
        model.removeExcludedApplication(bundleID: "com.apple.Music")
        #expect(!model.settings.excludedSystemAudioBundleIDs.contains("com.apple.Music"))

        // A microphone-only recording has no system audio to exclude.
        model.selectedSource = .microphone
        let before = Set(model.recordings.map(\.id))
        await model.startRecording()
        #expect(spy.excluded.isEmpty)
        await model.stopRecording()
        let micOnly = try #require(model.recordings.first { !before.contains($0.id) })
        #expect(micOnly.metadata.excludedApplications == nil)
    }
}

// MARK: - Helpers

/// Forwards to the replay recorder and remembers the options it was given.
final class SpyRecorder: AudioRecording, @unchecked Sendable {
    private let inner: FileReplayRecorder
    private let lock = NSLock()
    private var storedExcluded: [String] = []
    private var storedQuality: RecordingQuality = .standard

    init(clipURL: URL) { inner = FileReplayRecorder(clipURL: clipURL) }

    var excluded: [String] { lock.withLock { storedExcluded } }
    var quality: RecordingQuality { lock.withLock { storedQuality } }
    var isRecording: Bool { inner.isRecording }
    var captureArtifacts: RecordingCaptureArtifacts? { inner.captureArtifacts }
    var onLevelUpdate: (@Sendable (Float) -> Void)? {
        get { inner.onLevelUpdate }
        set { inner.onLevelUpdate = newValue }
    }
    var onSourceLevelUpdate: (@Sendable (AudioSignalChannel, Float) -> Void)? {
        get { inner.onSourceLevelUpdate }
        set { inner.onSourceLevelUpdate = newValue }
    }
    func start(source: AudioSource, outputURL: URL) async throws { try await inner.start(source: source, outputURL: outputURL) }
    func stop() async throws { try await inner.stop() }
    func setExcludedApplicationBundleIDs(_ bundleIDs: [String]) { lock.withLock { storedExcluded = bundleIDs } }
    func setRecordingQuality(_ quality: RecordingQuality) { lock.withLock { storedQuality = quality } }
}

final class CaptureTestFolder {
    let url: URL
    init() throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("msr-capture-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }
    deinit { try? FileManager.default.removeItem(at: url) }
}

enum CaptureTone {
    /// 48 kHz float PCM CAF (like the capture files): a tone plus light noise on every channel.
    static func write(to url: URL, seconds: Double, channels: AVAudioChannelCount, frequency: Double = 440) throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: channels))
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let chunk: AVAudioFrameCount = 48_000
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk))
        var remaining = Int(48_000 * seconds)
        var offset = 0
        var seed: UInt64 = 11
        while remaining > 0 {
            let count = min(Int(chunk), remaining)
            buffer.frameLength = AVAudioFrameCount(count)
            for channel in 0..<Int(channels) {
                let data = try #require(buffer.floatChannelData?[channel])
                for frame in 0..<count {
                    seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                    let noise = Float(Int64(bitPattern: seed >> 11) % 1_000) / 20_000
                    let phase = 2 * Double.pi * (frequency + Double(channel) * 110) * Double(offset + frame) / 48_000
                    data[frame] = Float(0.25 * sin(phase)) + noise
                }
            }
            try file.write(from: buffer)
            remaining -= count
            offset += count
        }
    }

    /// Stereo: the first half has signal only on the left, the second only on the right.
    static func writeLeftThenRight(to url: URL, secondsPerSide: Double) throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let frames = AVAudioFrameCount(48_000 * secondsPerSide)
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        for side in 0..<2 {
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
            buffer.frameLength = frames
            for channel in 0..<2 {
                let data = try #require(buffer.floatChannelData?[channel])
                for frame in 0..<Int(frames) {
                    data[frame] = channel == side ? Float(0.3 * sin(2 * Double.pi * 440 * Double(frame) / 48_000)) : 0
                }
            }
            try file.write(from: buffer)
        }
    }

    /// RMS of the first and second half of a (mono or stereo) file, skipping 0.3 s around the middle.
    static func rmsOfHalves(_ url: URL) throws -> (Float, Float) {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        let frames = Int(buffer.frameLength)
        let middle = frames / 2
        let guardFrames = Int(format.sampleRate * 0.3)
        func rms(_ range: Range<Int>) -> Float {
            var sum: Float = 0
            var count = 0
            for channel in 0..<Int(format.channelCount) {
                guard let data = buffer.floatChannelData?[channel] else { continue }
                for frame in range { sum += data[frame] * data[frame]; count += 1 }
            }
            return count == 0 ? 0 : (sum / Float(count)).squareRoot()
        }
        return (rms(guardFrames..<(middle - guardFrames)), rms((middle + guardFrames)..<(frames - guardFrames)))
    }
}
