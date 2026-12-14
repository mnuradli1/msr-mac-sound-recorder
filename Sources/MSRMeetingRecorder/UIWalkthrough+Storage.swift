import AppKit
import ApplicationServices
import Foundation
import MSRCore

/// Step 16 (issue #11): Settings → General storage totals, then "Delete
/// Audio, Keep Notes" on a fixture recording with a transcript. It removes
/// that recording's audio from the fixture, so it is registered last.
extension UIWalkthrough {
    /// "Weekly product sync" in `scripts/make_ui_fixture.sh` (transcript, segments, summary).
    private static let storageFixtureID = UUID(uuidString: "6F1C2A8E-4B3D-4E5F-9A1B-2C3D4E5F6A01")!

    func storageManagement() async throws -> String {
        let totals = try await checkStorageSettings()

        let target = try require(
            viewModel.recordings.first { $0.id == Self.storageFixtureID && $0.hasAudio }
                ?? viewModel.recordings.first { $0.hasAudio && (viewModel.storageFacts(for: $0)?.transcriptBytes ?? 0) > 0 },
            "no fixture recording with audio and a transcript"
        )
        if viewModel.selectedRecording?.id != target.id {
            _ = try await select(target)
        }
        let audioURL = target.audioURL
        try check(FileManager.default.fileExists(atPath: audioURL.path), "fixture audio missing before the step")

        // The testable entry point (the ⋯ menu, the row's context menu and
        // Recording → Delete Audio, Keep Notes… call it), then the alert.
        viewModel.requestDeleteAudio(target)
        try check(viewModel.storage.pendingAudioRemoval?.id == target.id,
                  "no confirmation requested (status '\(viewModel.statusMessage)')")
        try check(FileManager.default.fileExists(atPath: audioURL.path), "audio removed before the confirmation")
        let confirm = try require(
            await ax.waitFor(AXDriver.Query(role: kAXButtonRole, exactText: "Delete Audio"), timeout: 3),
            "no alert with a 'Delete Audio' button appeared"
        )
        try check(await ax.press(confirm), "AXPress on Delete Audio failed")
        try check(await ax.waitUntil(timeout: 3) {
            !FileManager.default.fileExists(atPath: audioURL.path)
                && self.viewModel.recordings.first { $0.id == target.id }?.hasAudio == false
        }, "audio file still on disk or the recording still has audio")

        // The row stays, with the "no audio" badge.
        let rowID = "msr.sidebar.row.\(target.id.uuidString)"
        let row = try require(await ax.waitFor(AXDriver.Query(identifier: rowID), timeout: 3), "row \(rowID) is gone")
        let updated = try require(viewModel.recordings.first { $0.id == target.id }, "recording left the library")
        try check(viewModel.rowBadges(for: updated).contains(.noAudio), "row has no .noAudio badge")
        let nodes = await ax.snapshot()
        let rowTexts = ([row] + ax.descendants(of: row, in: nodes)).flatMap(\.texts)
        let badgeShown = rowTexts.contains { $0.localizedCaseInsensitiveContains("Audio removed") }
        for kept in [updated.metadataURL, updated.transcriptURL] {
            try check(FileManager.default.fileExists(atPath: kept.path), "\(kept.lastPathComponent) was removed")
        }

        // The transcript still opens.
        let notes = try await segment(in: "msr.detail.tabs", label: RecordingDetailTab.notes.rawValue)
        try check(await ax.press(notes), "AXPress on Notes failed")
        try check(await ax.waitUntil(timeout: 2) { self.viewModel.selectedDetailTab == .notes }, "Notes tab not selected")
        try check(!viewModel.transcriptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  "transcript is empty after removing the audio")

        // The Review tab says the audio was removed.
        let review = try await segment(in: "msr.detail.tabs", label: RecordingDetailTab.review.rawValue)
        try check(await ax.press(review), "AXPress on Review failed")
        let state = try require(
            await ax.waitFor(AXDriver.Query(identifier: "msr.review.audioRemoved"), timeout: 3),
            "Review tab does not show the removed-audio state"
        )
        try check(state.texts.contains { $0.contains("Audio was removed") }, "removed-audio text is '\(state.texts)'")
        try check(!viewModel.canPlaySelectedRecording && !viewModel.canTranscribeSelection,
                  "playback or transcription still enabled")
        return "\(totals); '\(target.displayName.prefix(30))' → Delete Audio (alert) → audio gone, row kept"
            + " (badge \(badgeShown ? "in AX" : "in facts")), transcript opens, Review shows removed state"
    }

    /// Settings → General: the library total is shown and equals the sizes
    /// of every recording's files on disk (formatted the same way).
    private func checkStorageSettings() async throws -> String {
        let title = Self.settingsTitle
        if settingsWindow() == nil {
            let gear = try require(await ax.find(AXDriver.Query(identifier: "msr.recordingBar.settings")),
                                   "gear button not in AX tree")
            try check(await ax.press(gear), "AXPress on the gear failed")
        }
        var window: NSWindow?
        try check(await ax.waitUntil(timeout: 3) {
            window = self.settingsWindow()
            return window != nil
        }, "no settings window")
        let general = try await segment(in: "msr.settings.tabs", label: "General", window: title)
        try check(await ax.press(general), "AXPress on General failed")
        let query = AXDriver.Query(identifier: "msr.settings.storage.total")
        _ = try require(await ax.waitFor(query, window: title, timeout: 3), "storage total not in Settings → General")

        var shown = ""
        var expected = ""
        // Recomputed from disk each time: the waveform cache is written asynchronously.
        let deadline = Date().addingTimeInterval(5)
        while true {
            expected = StorageController.formatBytes(bytesOnDisk())
            shown = await ax.find(query, window: title)?.texts.first ?? ""
            if !shown.isEmpty, shown == expected { break }
            if Date() >= deadline { break }
            try? await Task.sleep(for: .milliseconds(200))
        }
        try check(!shown.isEmpty, "library total text is empty")
        try check(shown == expected, "library total '\(shown)' != recomputed '\(expected)'")
        let free = await ax.find(AXDriver.Query(identifier: "msr.settings.storage.free"), window: title)?.texts.first ?? "?"
        if let window { try await closeSettings(window) }
        return "Settings total '\(shown)' = disk, free '\(free)'"
    }

    /// Every file of every listed recording (`RecordingStorageFacts.fileNames`), from disk.
    private func bytesOnDisk() -> Int64 {
        var total: Int64 = 0
        for recording in viewModel.recordings {
            for name in RecordingStorageFacts.fileNames(for: recording) {
                let path = recording.folderURL.appendingPathComponent(name).path
                total += FileStamp(path: path)?.size ?? 0
            }
        }
        return total
    }
}
