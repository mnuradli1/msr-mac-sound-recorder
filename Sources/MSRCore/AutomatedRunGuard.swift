import Foundation

/// Refuses scripted runs (`MSR_UI_SCENARIO`, `MSR_UI_SNAPSHOT_PATH`) that are
/// not pointed at a disposable fixture library. Those runs rename, edit and
/// delete recordings; against the user's real library they would destroy data.
///
/// A scripted run is allowed only when `MSR_RECORDINGS_FOLDER` is set, does
/// not resolve to the default `~/Music/MSR Recordings` folder, and already
/// contains the fixture sentinel file (`.msr-fixture`, written by the scripts
/// that create fixture folders). Ordinary launches (neither variable set) are
/// always allowed.
public enum AutomatedRunGuard {
    public static let sentinelFileName = ".msr-fixture"
    public static let scriptedRunVariables = ["MSR_UI_SCENARIO", "MSR_UI_SNAPSHOT_PATH"]

    public enum Decision: Equatable, Sendable {
        case notScripted
        case allowed(URL)
        case refused(String)
    }

    /// Pure decision. `sentinelExists` is asked about the resolved folder's sentinel path.
    public static func evaluate(
        environment: [String: String],
        defaultFolder: URL,
        sentinelExists: (URL) -> Bool
    ) -> Decision {
        let scripted = scriptedRunVariables.contains { !(environment[$0] ?? "").isEmpty }
        guard scripted else { return .notScripted }
        guard let override = environment["MSR_RECORDINGS_FOLDER"], !override.isEmpty else {
            return .refused("scripted run without MSR_RECORDINGS_FOLDER")
        }
        let folder = resolved(URL(fileURLWithPath: override, isDirectory: true))
        if folder.path == resolved(defaultFolder).path {
            return .refused("MSR_RECORDINGS_FOLDER is the default recordings folder")
        }
        let sentinel = folder.appendingPathComponent(sentinelFileName, isDirectory: false)
        guard sentinelExists(sentinel) else {
            return .refused("MSR_RECORDINGS_FOLDER has no \(sentinelFileName) sentinel")
        }
        return .allowed(folder)
    }

    /// `~/Music/MSR Recordings`, as the app resolves it without settings.
    public static var defaultRecordingsFolder: URL {
        let music = FileManager.default.urls(for: .musicDirectory, in: .userDomainMask).first
        return (music ?? FileManager.default.homeDirectoryForCurrentUser)
            .appendingPathComponent("MSR Recordings", isDirectory: true)
    }

    private static func resolved(_ url: URL) -> URL {
        url.standardizedFileURL.resolvingSymlinksInPath()
    }
}
