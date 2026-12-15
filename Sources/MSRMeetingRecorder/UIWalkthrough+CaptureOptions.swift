import AppKit
import Foundation
import MSRCore

/// Step 17 (1.5): Settings → General → Capture. Chooses a recording quality
/// through the pop-up and checks the size estimate, adds an excluded app via the
/// view model's entry point (the "Choose application…" open panel is not
/// driven), then records with the replay recorder and checks that the capture
/// settings were locked during the session and that the new recording's
/// metadata lists the excluded app. Every setting is restored afterwards.
extension UIWalkthrough {
    func captureSettings() async throws -> String {
        let title = Self.settingsTitle
        let savedQuality = viewModel.settings.recordingQuality
        let savedExclusions = viewModel.settings.excludedSystemAudioBundleIDs
        let savedSource = viewModel.selectedSource
        let savedAutoTranscribe = viewModel.settings.autoTranscribe
        let savedRunning = viewModel.captureOptions.runningApplications
        // Independent of what runs on this Mac: Finder counts as running for the session.
        viewModel.captureOptions.runningApplications = { savedRunning() + [(bundleID: "com.apple.finder", name: "Finder")] }
        defer {
            viewModel.captureOptions.runningApplications = savedRunning
            viewModel.settings.recordingQuality = savedQuality
            viewModel.settings.excludedSystemAudioBundleIDs = savedExclusions
            viewModel.selectedSource = savedSource
            viewModel.settings.autoTranscribe = savedAutoTranscribe
        }
        // A session left running by an earlier failed step must not fail this one too.
        if !viewModel.canChangeCaptureConfiguration {
            await viewModel.stopRecording()
            _ = await ax.waitUntil(timeout: 20) { self.viewModel.canChangeCaptureConfiguration }
        }
        try check(viewModel.canChangeCaptureConfiguration, "a session is still running before step 17 (\(viewModel.workflowState))")

        // Quality pop-up + estimate.
        var settings = try await openGeneralSettings()
        let target: RecordingQuality = savedQuality == .voice ? .compact : .voice
        let itemTitle = CaptureOptionsSettingsRows.optionLabel(target, localize: viewModel.L)
        var attempts = 0
        var outcome: AXDriver.MenuOutcome
        var method: String
        repeat {
            if attempts > 0 { try? await Task.sleep(for: .milliseconds(400)) }
            let popup = try await popUpButton(identifier: "msr.settings.recordingQuality", window: title)
            (outcome, method) = await ax.choose(itemTitle, fromMenuButton: popup)
            attempts += 1
        } while !outcome.opened && attempts < 3
        try check(outcome.opened, "the quality pop-up did not open via \(method)")
        try check(outcome.chosen, "no '\(itemTitle)' item in the quality menu (items: \(outcome.items))")
        try check(await ax.waitUntil(timeout: 2) { self.viewModel.settings.recordingQuality == target },
                  "recordingQuality is \(viewModel.settings.recordingQuality.rawValue) after choosing \(target.rawValue)")
        let expectedEstimate = CaptureOptionsSettingsRows.estimateText(target, localize: viewModel.L)
        let estimateQuery = AXDriver.Query(identifier: "msr.settings.recordingQualityEstimate")
        var estimateTexts: [String] = []
        for _ in 0..<10 {
            estimateTexts = await ax.find(estimateQuery, window: title)?.texts ?? []
            if estimateTexts.contains(expectedEstimate) { break }
            try? await Task.sleep(for: .milliseconds(200))
        }
        try check(estimateTexts.contains(expectedEstimate), "estimate shows \(estimateTexts), expected '\(expectedEstimate)'")

        // Excluded app via the testable entry point (no open panel).
        let finder = "com.apple.finder"
        viewModel.settings.excludedSystemAudioBundleIDs.removeAll { $0 == finder }
        try check(viewModel.addExcludedApplication(bundleID: finder), "addExcludedApplication(\(finder)) was refused")
        try check(viewModel.settings.excludedSystemAudioBundleIDs.contains(finder), "\(finder) is not in the settings list")
        let row = await ax.waitFor(AXDriver.Query(identifier: "msr.settings.excludedApps.row.\(finder)"), window: title, timeout: 3)
        try check(row != nil, "no row msr.settings.excludedApps.row.\(finder) in Settings")
        let finderName = "Finder"
        try await closeSettings(settings)

        // A session with system audio: settings locked, exclusion recorded.
        viewModel.settings.autoTranscribe = false
        viewModel.selectedSource = .micAndSystem
        let existing = Set(viewModel.recordings.map(\.id))
        await viewModel.startRecording()
        try check(await ax.waitUntil(timeout: 3) { self.viewModel.isRecording }, "recording did not start (\(viewModel.statusMessage))")
        try check(!viewModel.canChangeCaptureConfiguration, "capture configuration is editable during the session")
        settings = try await openGeneralSettings()
        let lockedPopup = try await popUpButton(identifier: "msr.settings.recordingQuality", window: title)
        try check(ax.bool(lockedPopup, kAXEnabledAttribute) == false, "the quality pop-up is enabled during the session")
        let add = try require(await ax.find(AXDriver.Query(identifier: "msr.settings.excludedApps.add"), window: title),
                              "Add… button not found")
        try check(ax.bool(add, kAXEnabledAttribute) == false, "Add… is enabled during the session")
        try check(!viewModel.addExcludedApplication(bundleID: "com.apple.TextEdit"), "an app was added during the session")
        let tooltip = viewModel.systemAudioExclusionSummary ?? ""
        try check(tooltip.contains(finderName), "System meter tooltip '\(tooltip)' does not list \(finderName)")
        try await closeSettings(settings)
        try? await Task.sleep(for: .seconds(1))
        await viewModel.stopRecording()
        try check(await ax.waitUntil(timeout: 20) {
            !self.viewModel.isRecording && self.viewModel.recordings.contains { !existing.contains($0.id) }
        }, "recording did not finish (\(viewModel.statusMessage))")
        let recording = try require(viewModel.recordings.first { !existing.contains($0.id) }, "new recording missing")
        let excluded = recording.metadata.excludedApplications ?? []
        try check(excluded.contains(finderName), "metadata excludedApplications is \(excluded), expected \(finderName)")
        let data = try Data(contentsOf: recording.metadataURL)
        let onDisk = (try JSONSerialization.jsonObject(with: data) as? [String: Any])?["excludedApplications"] as? [String] ?? []
        try check(onDisk == excluded, "on-disk excludedApplications \(onDisk) != \(excluded)")
        try check(viewModel.canChangeCaptureConfiguration, "capture configuration still locked after saving")

        return "quality \(savedQuality.rawValue) → \(target.rawValue) via pop-up (\(method)), estimate '\(expectedEstimate)'; "
            + "added \(finder) ('\(finderName)') → row listed; during the session quality pop-up + Add… disabled, add refused, "
            + "tooltip '\(tooltip)'; saved recording lists \(excluded) (on disk too); settings restored"
    }

    /// Opens Settings (gear) on the General tab; returns the window.
    private func openGeneralSettings() async throws -> NSWindow {
        if settingsWindow() == nil {
            let gear = try require(await ax.find(AXDriver.Query(identifier: "msr.recordingBar.settings")),
                                   "gear button not in AX tree")
            try check(await ax.press(gear), "AXPress on the gear failed")
        }
        var window: NSWindow?
        try check(await ax.waitUntil(timeout: 3) {
            window = self.settingsWindow()
            return window != nil
        }, "no window titled '\(Self.settingsTitle)' appeared")
        let segment = try await segment(in: "msr.settings.tabs", label: "General", window: Self.settingsTitle)
        try check(await ax.press(segment), "AXPress on General failed")
        _ = await ax.waitFor(AXDriver.Query(identifier: "msr.settings.recordingQuality"), window: Self.settingsTitle, timeout: 3)
        return try require(window, "settings window vanished")
    }
}
