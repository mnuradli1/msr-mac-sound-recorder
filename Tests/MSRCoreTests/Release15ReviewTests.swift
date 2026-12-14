import Foundation
import Testing
import MSRCore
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
