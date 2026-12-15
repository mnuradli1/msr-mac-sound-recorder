import Foundation
import MSRCore

/// The retention notice: "N recordings (X GB) are older than D days. Review…".
struct AudioRetentionNotice: Equatable {
    var candidates: [AudioRetentionCandidate]
    var days: Int

    var totalBytes: Int64 { candidates.reduce(0) { $0 + $1.audioBytes } }
}

/// The retention review sheet: candidates with checkboxes (all checked at first).
struct AudioRetentionReview: Equatable, Identifiable {
    let id = UUID()
    var candidates: [AudioRetentionCandidate]
    var days: Int
    var selectedIDs: Set<UUID>

    var selectedBytes: Int64 {
        candidates.filter { selectedIDs.contains($0.id) }.reduce(0) { $0 + $1.audioBytes }
    }
}

/// Storage management state (issue #11), owned by `AppViewModel` and kept
/// apart from it so these presentations and the free-space figure do not
/// re-render the whole window. Everything destructive goes through an explicit
/// confirmation (`pendingAudioRemoval`) or the review sheet (`retentionReview`);
/// nothing is ever removed without the user pressing a button.
@MainActor
final class StorageController: ObservableObject {
    /// Free space on the recordings volume (`volumeAvailableCapacityForImportantUsage`),
    /// read off the main actor when Settings shows it; `nil` until then.
    @Published var freeBytes: Int64?
    /// The recording waiting for "Delete Audio, Keep Notes" confirmation.
    @Published var pendingAudioRemoval: RecordingItem?
    /// Shown after a retention pass found candidates; never removes anything itself.
    @Published var retentionNotice: AudioRetentionNotice?
    @Published var retentionReview: AudioRetentionReview?

    /// Persisted so the pass runs at most once a day across launches.
    private static let lastPassKey = "app.msr.storage.retentionLastPass"
    /// Scenario/test hosts set this (with `AppViewModel.settingsPersistenceSuspended`).
    var persistenceSuspended = false
    private var inMemoryLastPass: Date?
    /// The hourly check (`AppViewModel.startAudioRetentionSchedule`); it holds
    /// the view model weakly and ends when the model is gone.
    var dailyTask: Task<Void, Never>?

    var lastRetentionPass: Date? {
        get {
            if persistenceSuspended { return inMemoryLastPass }
            return UserDefaults.standard.object(forKey: Self.lastPassKey) as? Date
        }
        set {
            inMemoryLastPass = newValue
            guard !persistenceSuspended else { return }
            UserDefaults.standard.set(newValue, forKey: Self.lastPassKey)
        }
    }

    /// Free space on the volume holding `folder`, off the main actor.
    nonisolated static func availableCapacity(of folder: URL) -> Int64? {
        let values = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }

    nonisolated static func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
