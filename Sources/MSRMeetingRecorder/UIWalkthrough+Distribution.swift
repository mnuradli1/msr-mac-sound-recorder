import AppKit
import Foundation
import MSRCore
import MSRServices

extension UIWalkthrough {
    /// Step 14: Export Diagnostics to a temporary path (no save panel; an empty
    /// crash-log folder so the user's logs are never read), checks the zip
    /// lists `summary.json`, then runs "Check for Updates" against a stubbed
    /// "up to date" result (no network) and finds the notice in the AX tree.
    func diagnosticsAndUpdate() async throws -> String {
        let main = try require(mainWindow(), "no main window")
        try check(main.attachedSheet == nil, "a sheet is still attached to the main window")

        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("msr-walkthrough-diagnostics-\(UUID().uuidString)", isDirectory: true)
        let logs = folder.appendingPathComponent("logs", isDirectory: true)
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let zip = folder.appendingPathComponent("diagnostics.zip")
        let names = try await viewModel.exportDiagnostics(to: zip, crashLogFolder: logs)
        try check(FileManager.default.fileExists(atPath: zip.path), "diagnostics zip was not written")
        let listed = try Self.zipEntries(zip)
        try check(listed.contains("summary.json"), "zip lists \(listed), no summary.json")
        try check(listed == names, "zip lists \(listed), export reported \(names)")
        let expectedSaved = viewModel.L("Diagnostics saved: %@", zip.lastPathComponent)
        try check(viewModel.statusMessage == expectedSaved, "status is '\(viewModel.statusMessage)', expected '\(expectedSaved)'")
        viewModel.clearActivityNotice()

        let distribution = viewModel.distribution
        let version = distribution.currentVersion
        let release = ReleaseInfo(tagName: "v\(version)", htmlURL: UpdateChecker.releasesPage)
        distribution.updateOutcomeOverride = .success(.upToDate(current: version, latest: release))
        defer {
            distribution.updateOutcomeOverride = nil
            distribution.dismissUpdateNotice()
        }
        await viewModel.checkForUpdates(userInitiated: true)
        let expected = viewModel.L("You're up to date (MSR %@).", version)
        try check(distribution.updateNotice?.message == expected,
                  "update notice is '\(distribution.updateNotice?.message ?? "none")', expected '\(expected)'")
        let notice = try require(await ax.waitFor(AXDriver.Query(text: expected), timeout: 5),
                                 "'\(expected)' not in the AX tree")
        let dismiss = try require(await ax.find(AXDriver.Query(identifier: "msr.notice.update.dismiss")),
                                  "update notice has no dismiss button (msr.notice.update.dismiss)")
        try check(await ax.find(AXDriver.Query(identifier: "msr.notice.update.download")) == nil,
                  "an up-to-date notice offers Download")
        try check(await ax.press(dismiss), "AXPress on the dismiss button failed")
        try check(await ax.waitUntil(timeout: 2) { distribution.updateNotice == nil }, "update notice still shown after dismiss")
        return "zip \(listed.count) entries (\(listed.prefix(5).joined(separator: ", ")), …); "
            + "update notice '\(notice.texts.first ?? expected)' in AX tree, dismissed"
    }

    /// `unzip -Z1`: the archive's entry names, in order.
    private static func zipEntries(_ zip: URL) throws -> [String] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        process.arguments = ["-Z1", zip.path]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
    }
}
