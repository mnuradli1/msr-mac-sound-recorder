import AppKit
import Foundation
import MSRCore
import MSRServices
import UniformTypeIdentifiers

/// An application in the "Exclude apps from system audio" list or its Add menu.
struct CaptureAppInfo: Identifiable, Equatable {
    let bundleID: String
    let name: String
    let icon: NSImage?

    var id: String { bundleID }

    static func == (lhs: CaptureAppInfo, rhs: CaptureAppInfo) -> Bool {
        lhs.bundleID == rhs.bundleID && lhs.name == rhs.name
    }
}

/// 1.5 capture options (#10 app exclusions, #12 recording quality): cached app
/// names and icons for Settings, the running apps offered by "Add…", and the
/// exclusions resolved for the current session. Names and icons are looked up
/// when an app is added or Settings appears, never while a view renders.
@MainActor
final class CaptureOptionsController: ObservableObject {
    /// Bundle identifier → name and icon of apps in the exclusion list.
    @Published private(set) var appInfo: [String: CaptureAppInfo] = [:]
    /// Regular (Dock) apps running when "Add…" was last opened, sorted by name.
    @Published private(set) var runningChoices: [CaptureAppInfo] = []
    /// Names of the apps excluded from system audio in the current session.
    @Published private(set) var activeExclusionNames: [String] = []

    /// Running apps (any activation policy, so menu-bar apps chosen with the open
    /// panel resolve too) as (bundle identifier, name), used for the names in the
    /// manifest, metadata and tooltip. Uses `NSWorkspace`, never ScreenCaptureKit
    /// (no Screen Recording prompt); the capture engine resolves the same ids
    /// against `SCShareableContent` itself. Tests and the walkthrough replace it.
    var runningApplications: @MainActor () -> [(bundleID: String, name: String)] = {
        NSWorkspace.shared.runningApplications.compactMap { app in
            guard let id = app.bundleIdentifier else { return nil }
            return (id, app.localizedName ?? id)
        }
    }

    func setActiveExclusionNames(_ names: [String]) {
        if activeExclusionNames != names { activeExclusionNames = names }
    }

    /// Fills the name/icon cache for `bundleIDs` not cached yet.
    func loadInfo(for bundleIDs: [String]) {
        for id in bundleIDs where appInfo[id] == nil {
            appInfo[id] = Self.lookUp(bundleID: id, fallbackName: nil)
        }
    }

    func remember(bundleID: String, name: String?, icon: NSImage? = nil) {
        let looked = Self.lookUp(bundleID: bundleID, fallbackName: name)
        appInfo[bundleID] = CaptureAppInfo(bundleID: bundleID, name: name ?? looked.name, icon: icon ?? looked.icon)
    }

    /// Refreshes `runningChoices` (call when the Add menu opens).
    func refreshRunningChoices(excluding configured: [String]) {
        let configuredKeys = Set(configured.map { $0.lowercased() })
        var seen = Set<String>()
        var choices: [CaptureAppInfo] = []
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            guard let id = app.bundleIdentifier, id != Bundle.main.bundleIdentifier,
                  !configuredKeys.contains(id.lowercased()), seen.insert(id.lowercased()).inserted else { continue }
            choices.append(CaptureAppInfo(bundleID: id, name: app.localizedName ?? id, icon: app.icon))
        }
        runningChoices = choices.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Display name and icon for an installed or running app; the bundle id when unknown.
    static func lookUp(bundleID: String, fallbackName: String?) -> CaptureAppInfo {
        if let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first {
            return CaptureAppInfo(bundleID: bundleID, name: fallbackName ?? running.localizedName ?? bundleID, icon: running.icon)
        }
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            return CaptureAppInfo(bundleID: bundleID, name: fallbackName ?? appName(at: url), icon: NSWorkspace.shared.icon(forFile: url.path))
        }
        return CaptureAppInfo(bundleID: bundleID, name: fallbackName ?? bundleID, icon: nil)
    }

    static func appName(at url: URL) -> String {
        let bundle = Bundle(url: url)
        let display = bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
        let name = bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String
        return display ?? name ?? url.deletingPathExtension().lastPathComponent
    }
}

extension AppViewModel {
    // MARK: Session

    /// Applies the capture options to the segment about to start (start and every
    /// resume): the session's quality (fixed at session start and kept in the
    /// manifest, so recovery encodes the same way) and the app exclusions,
    /// resolved against the apps running now and merged into the manifest.
    /// Returns the running apps the exclusions resolved to; after the
    /// recorder started, `recordAppliedExclusions` keeps only those it applied.
    @discardableResult
    func applyCaptureOptions(to manifest: inout RecordingSessionManifest, recorder: AudioRecording, newSession: Bool) -> [RunningApplicationInfo] {
        if newSession || manifest.recordingQuality == nil {
            manifest.recordingQuality = settings.recordingQuality
        }
        recorder.setRecordingQuality(manifest.effectiveRecordingQuality)
        let excluded = SystemAudioExclusion.applies(to: manifest.source) ? settings.excludedSystemAudioBundleIDs : []
        recorder.setExcludedApplicationBundleIDs(excluded)
        if newSession { manifest.excludedApplications = nil }
        let resolved = SystemAudioExclusion.resolveExcludedApplications(
            running: captureOptions.runningApplications(),
            excluded: Set(excluded)
        )
        captureOptions.setActiveExclusionNames(manifest.excludedApplications ?? [])
        return resolved.matched
    }

    /// After `recorder.start`: adds to the manifest (and so the recording's
    /// metadata) only the apps ScreenCaptureKit actually excluded.
    func recordAppliedExclusions(_ matched: [RunningApplicationInfo], recorder: AudioRecording, into manifest: inout RecordingSessionManifest) {
        let names: [String] = SystemAudioExclusion.appliedNames(matched: matched, applied: recorder.appliedExcludedApplicationBundleIDs)
        manifest.excludedApplications = SystemAudioExclusion.merged(manifest.excludedApplications, with: names)
        captureOptions.setActiveExclusionNames(manifest.excludedApplications ?? [])
    }

    /// The System meter tooltip line: the apps excluded in the running (or
    /// paused) session; `nil` outside a session or when nothing is excluded.
    var systemAudioExclusionSummary: String? {
        guard isRecording || workflowState.isPaused else { return nil }
        let names = captureOptions.activeExclusionNames
        guard !names.isEmpty else { return nil }
        return L("System audio excluded: %@", names.joined(separator: ", "))
    }

    // MARK: Settings

    /// Adds an app to the exclusion list (Settings "Add…", "Choose application…",
    /// and the walkthrough). Ignored during a session or for an app already listed.
    @discardableResult
    func addExcludedApplication(bundleID: String, name: String? = nil, icon: NSImage? = nil) -> Bool {
        let id = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canChangeCaptureConfiguration, !id.isEmpty,
              !settings.excludedSystemAudioBundleIDs.contains(where: { $0.caseInsensitiveCompare(id) == .orderedSame })
        else { return false }
        captureOptions.remember(bundleID: id, name: name, icon: icon)
        settings.excludedSystemAudioBundleIDs.append(id)
        scheduleSettingsSave()
        return true
    }

    func removeExcludedApplication(bundleID: String) {
        guard canChangeCaptureConfiguration else { return }
        settings.excludedSystemAudioBundleIDs.removeAll { $0 == bundleID }
        scheduleSettingsSave()
    }

    /// "Choose application…": an open panel on /Applications; adds the chosen app's bundle id.
    func chooseExcludedApplication() {
        guard canChangeCaptureConfiguration else { return }
        let panel = NSOpenPanel()
        panel.title = L("Choose an app to exclude from system audio")
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        panel.allowedContentTypes = [.applicationBundle]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.treatsFilePackagesAsDirectories = false
        guard panel.runModal() == .OK, let url = panel.url,
              let bundleID = Bundle(url: url)?.bundleIdentifier else { return }
        addExcludedApplication(
            bundleID: bundleID,
            name: CaptureOptionsController.appName(at: url),
            icon: NSWorkspace.shared.icon(forFile: url.path)
        )
    }

    /// The Settings size line for `quality` ("≈ 110 MB per hour").
    nonisolated static func estimatedSizeText(bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
