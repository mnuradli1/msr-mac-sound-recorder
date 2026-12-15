import Foundation

/// Encoding of the finished recording (the M4A produced from the sleep-safe PCM
/// capture files when a segment stops, and when segments are joined). The PCM
/// capture itself never changes.
///
/// A session keeps the quality it started with (`RecordingSessionManifest.recordingQuality`);
/// crash recovery rebuilds with that same quality, or `.standard` for sessions
/// recorded before this setting existed.
public enum RecordingQuality: String, Codable, CaseIterable, Identifiable, Sendable {
    /// `AVAssetExportPresetAppleM4A`, unchanged since 1.0: about 245 kbps stereo AAC.
    case standard
    /// AAC at 96 kbps, stereo.
    case compact
    /// AAC at 64 kbps, mono (both channels are mixed down, so neither side of a call is lost).
    case voice

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .standard: "Standard"
        case .compact: "Compact"
        case .voice: "Voice"
        }
    }

    /// Short description shown next to the name in Settings.
    public var detail: String {
        switch self {
        case .standard: "AAC ~245 kbps stereo"
        case .compact: "AAC 96 kbps stereo"
        case .voice: "AAC 64 kbps mono"
        }
    }

    /// Explicit encoder bit rate; `nil` keeps the Apple M4A export preset.
    public var encoderBitRate: Int? {
        switch self {
        case .standard: nil
        case .compact: 96_000
        case .voice: 64_000
        }
    }

    /// Channels written by the explicit encoder (`nil` for `.standard`: the preset decides).
    public var encoderChannelCount: Int? {
        switch self {
        case .standard: nil
        case .compact: 2
        case .voice: 1
        }
    }

    /// Average bit rate used for size estimates. `.standard` uses what the
    /// preset produces in practice for the app's stereo recordings (240–250 kbps).
    public var nominalBitRate: Int {
        encoderBitRate ?? 245_000
    }

    /// Estimated file size: bit rate × seconds / 8.
    public func estimatedBytes(durationSeconds: TimeInterval) -> Int64 {
        let seconds: Double = durationSeconds.isFinite ? max(0, durationSeconds) : 0
        let bytes: Double = Double(nominalBitRate) * seconds / 8
        return Int64(bytes.rounded())
    }

    public var estimatedBytesPerHour: Int64 { estimatedBytes(durationSeconds: 3_600) }
}

/// A running application as seen by whoever resolves the exclusion list
/// (`NSWorkspace` in the app, `SCShareableContent` in the capture engine).
public struct RunningApplicationInfo: Equatable, Hashable, Sendable {
    public var bundleID: String
    public var name: String

    public init(bundleID: String, name: String) {
        self.bundleID = bundleID
        self.name = name
    }
}

/// Exclusion of specific applications from system-audio capture.
///
/// Exclusions are resolved against the applications running when each capture
/// segment starts (start and every resume). An excluded app that is not running
/// at that moment is not excluded for that segment, even if it launches later.
public enum SystemAudioExclusion {
    /// Splits `excluded` bundle identifiers into the running applications that
    /// match (one entry per bundle identifier, sorted by name) and the
    /// identifiers with no running application (sorted). Matching ignores case.
    public static func resolveExcludedApplications(
        running: [(bundleID: String, name: String)],
        excluded: Set<String>
    ) -> (matched: [RunningApplicationInfo], missing: [String]) {
        let wanted = Dictionary(
            excluded.map { ($0.lowercased(), $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var matchedByKey: [String: RunningApplicationInfo] = [:]
        for app in running {
            let key = app.bundleID.lowercased()
            guard wanted[key] != nil, matchedByKey[key] == nil else { continue }
            let name = app.name.trimmingCharacters(in: .whitespacesAndNewlines)
            matchedByKey[key] = RunningApplicationInfo(bundleID: app.bundleID, name: name.isEmpty ? app.bundleID : name)
        }
        let matched = matchedByKey.values.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
        let missing = wanted
            .filter { matchedByKey[$0.key] == nil }
            .map(\.value)
            .sorted()
        return (matched, missing)
    }

    /// What the ScreenCaptureKit filter should be for a segment.
    public enum FilterPlan: Equatable, Sendable {
        /// The 1.0 filter: the whole display, no exclusions (used whenever nothing matched).
        case allSystemAudio
        /// Exclude these bundle identifiers (all running at segment start).
        case excluding([String])
    }

    /// `.excluding` lists every running bundle identifier that is excluded
    /// (`isExcluded`). Nothing matched (or nothing excluded) keeps the 1.0 filter.
    public static func filterPlan(
        running: [(bundleID: String, name: String)],
        excluded: Set<String>
    ) -> FilterPlan {
        guard !excluded.isEmpty else { return .allSystemAudio }
        var seen = Set<String>()
        var bundleIDs: [String] = []
        for app in running where isExcluded(bundleID: app.bundleID, by: excluded) && seen.insert(app.bundleID).inserted {
            bundleIDs.append(app.bundleID)
        }
        return bundleIDs.isEmpty ? .allSystemAudio : .excluding(bundleIDs.sorted())
    }

    /// Ignoring case: the excluded identifier itself, or one of its helper
    /// processes, `<id>.helper` and `<id>.helper.<anything>` (Chrome's
    /// `com.google.Chrome.helper.Renderer` plays a tab's audio). The `.`
    /// boundary means `com.apple.Safari` never matches
    /// `com.apple.SafariTechnologyPreview`, and installed web apps such as
    /// `com.google.Chrome.app.*` are not excluded with their browser.
    public static func isExcluded(bundleID: String, by excluded: Set<String>) -> Bool {
        let candidate = bundleID.lowercased()
        guard !candidate.isEmpty else { return false }
        return excluded.contains { entry in
            let id = entry.lowercased()
            guard !id.isEmpty else { return false }
            if candidate == id { return true }
            let helper = id + ".helper"
            return candidate == helper || candidate.hasPrefix(helper + ".")
        }
    }

    /// The bundle identifiers among `applied` that belong to `excludedID`
    /// (itself or a helper), for recording which exclusions really took effect.
    public static func appliedNames(
        matched: [RunningApplicationInfo],
        applied: [String]?
    ) -> [String] {
        guard let applied else { return matched.map(\.name) }
        let appliedSet = Set(applied.map { $0.lowercased() })
        return matched.filter { info in
            appliedSet.contains { isExcluded(bundleID: $0, by: [info.bundleID]) }
        }.map(\.name)
    }

    /// Whether `source` captures system audio at all (exclusions only matter then).
    public static func applies(to source: AudioSource) -> Bool {
        source != .microphone
    }

    /// Adds names not yet in `existing`, keeping order (union across segments).
    public static func merged(_ existing: [String]?, with names: [String]) -> [String]? {
        var result = existing ?? []
        for name in names where !result.contains(name) { result.append(name) }
        return result.isEmpty ? existing : result
    }
}
