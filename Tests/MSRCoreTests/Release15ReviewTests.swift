import Foundation
import Testing
import MSRCore
import MSRServices
@testable import MSRMeetingRecorder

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
