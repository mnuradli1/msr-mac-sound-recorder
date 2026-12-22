import AppKit
import Foundation
import MSRCore

private func msrUncaughtExceptionHandler(_ exception: NSException) {
    CrashLogService.recordException(exception)
}

enum CrashLogService {
    static func install() {
        NSSetUncaughtExceptionHandler(msrUncaughtExceptionHandler)
        rotate()
    }

    static func recordException(_ exception: NSException) {
        write(
            title: "Uncaught exception",
            // Exception reasons can contain user-provided note or transcript
            // fragments. Keep only the exception class and symbolized stack.
            details: "\(exception.name.rawValue)\n\(exception.callStackSymbols.joined(separator: "\n"))"
        )
    }

    static func record(_ error: Error, context: String) {
        // Error descriptions from networking and provider SDKs may echo request
        // material. Retain the diagnostic type without persisting user content.
        write(title: context, details: String(describing: type(of: error)))
    }

    private static func write(title: String, details: String) {
        let folder = logFolder
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let formatter = ISO8601DateFormatter()
        let stamp = formatter.string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let url = folder.appendingPathComponent("msr-\(stamp)-\(UUID().uuidString).log")
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "development"
        let safe = "MSR \(version)\n\(sanitized(title))\n\(sanitized(String(details.prefix(20_000))))\n"
        try? safe.write(to: url, atomically: true, encoding: .utf8)
        rotate()
    }

    /// The same rules the diagnostics bundle re-applies (`DiagnosticsRedactor`).
    private static func sanitized(_ value: String) -> String {
        DiagnosticsRedactor.redactSecrets(value)
    }

    /// Where crash logs are kept (`~/Library/Logs/MSR`).
    static var logFolder: URL {
        FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs/MSR", isDirectory: true)
    }

    private static func rotate() {
        let folder = logFolder
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        let sorted = urls.filter { $0.pathExtension == "log" }.sorted {
            let lhs = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let rhs = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return lhs > rhs
        }
        for url in sorted.dropFirst(10) { try? FileManager.default.removeItem(at: url) }
    }
}

@MainActor
final class MSRApplicationDelegate: NSObject, NSApplicationDelegate {
    /// The app's view model, handed over by the main scene at launch; read by
    /// `applicationShouldTerminate` (see `MSRMeetingRecorderApp.swift`).
    weak var viewModel: AppViewModel?
    /// A `.terminateLater` reply is pending while the session is being saved.
    var isFinalizingBeforeQuit = false
    /// The user chose to quit without waiting for the save.
    var quitWithoutWaiting = false
    /// A Quit that waited for the save was handed back because the save
    /// takes long: the app quits when the save is done.
    var quitsWhenSaved = false

    func applicationWillFinishLaunching(_ notification: Notification) {
        Self.refuseUnsafeScriptedRun()
        CrashLogService.install()
        guard let bundleID = Bundle.main.bundleIdentifier else { return }
        let existing = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .first { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }
        if let existing {
            existing.activate(options: [.activateAllWindows])
            NSApp.terminate(nil)
        }
    }

    /// Scenario and snapshot runs edit, rename and delete recordings: they
    /// exit before anything (library load, journal replay, crash log) runs
    /// unless `MSR_RECORDINGS_FOLDER` is a fixture folder (`AutomatedRunGuard`).
    private static func refuseUnsafeScriptedRun() {
        let decision = AutomatedRunGuard.evaluate(
            environment: ProcessInfo.processInfo.environment,
            defaultFolder: AutomatedRunGuard.defaultRecordingsFolder,
            sentinelExists: { FileManager.default.fileExists(atPath: $0.path) }
        )
        guard case let .refused(reason) = decision else { return }
        FileHandle.standardError.write(Data("MSR: refusing scripted run: \(reason)\n".utf8))
        exit(3)
    }
}
