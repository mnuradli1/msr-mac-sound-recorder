import AppKit
import Foundation
import MSRCore

/// Developer hook for visual verification without screen-recording permission.
///
/// When `MSR_UI_SNAPSHOT_PATH` is set, the app waits for layout, renders a
/// window's content view into a PNG at that path, and then quits.
///
/// Optional environment variables:
/// - `MSR_UI_SNAPSHOT_DELAY`: seconds to wait before capturing (default 1.5).
/// - `MSR_UI_SNAPSHOT_APPEARANCE`: `light` or `dark` to force an appearance.
/// - `MSR_UI_SNAPSHOT_SIZE`: main window size as `WIDTHxHEIGHT` (default `1180x760`).
/// - `MSR_UI_SNAPSHOT_SELECT`: index into the visible recording list, or `none`
///   to show the empty "Ready to record" state.
/// - `MSR_UI_SNAPSHOT_TAB`: `review`, `notes` or `export`.
/// - `MSR_UI_SNAPSHOT_BILLING_PAUSE`: `1` shows the selected recording queued
///   behind a billing pause (banner with "Resume queue"), in memory only.
/// - `MSR_UI_SNAPSHOT_BUSY`: a list of `summary`, `folder`, `notes`, `saving`,
///   `recovery` shows the selected recording's summary in flight, the
///   recordings folder not responding, "Save all" in progress on a notes
///   folder that does not answer, a save that takes long, and a recovery
///   pass that can be skipped.
/// - `MSR_UI_SNAPSHOT_QUEUE_HOLD`: `key`, `offline`, `retry` or `storage` shows the
///   selected recording queued and held for that reason, in memory only.
/// - `MSR_UI_SNAPSHOT_SEARCH`: a recording search query to type before capture.
/// - `MSR_UI_SNAPSHOT_TRANSCRIPT_MODE`: `read` or `edit` for the Notes tab.
/// - `MSR_UI_SNAPSHOT_WINDOW`: `main` (default), `settings`, or `quick` (the
///   menu-bar quick recorder panel, drawn on a transparent margin with a shadow).
/// - `MSR_UI_SNAPSHOT_QUICK_RECORDING`: with `quick`, start a recording first and
///   capture the panel after this many seconds (needs `MSR_FAKE_RECORDER_CLIP`
///   to avoid real capture); the recording is stopped and saved afterwards.
/// - `MSR_UI_SNAPSHOT_SETTINGS_TAB`: `general`, `transcription`, `advanced` or `health`.
/// - `MSR_UI_SNAPSHOT_SETTINGS_SCROLL`: `bottom` scrolls the settings form to its end.
/// - `MSR_UI_SNAPSHOT_SPEAKER_POPOVER`: segment index whose speaker-name popover
///   opens in the Notes tab's Read mode; `MSR_UI_SNAPSHOT_SPEAKER_DRAFT` prefills it.
/// - `MSR_UI_SNAPSHOT_ONBOARDING`: `1` opens the first-run onboarding sheet and
///   captures that sheet instead of the window; `MSR_UI_SNAPSHOT_ONBOARDING_STEP`
///   (`1`...`4`) picks its step. Without it, snapshot runs never show the sheet.
/// - `MSR_UI_SNAPSHOT_LANGUAGE`: `en`, `id`, `ms`, `es`, `de` or `system` sets the
///   UI language (in memory only). `scripts/ui_snapshots.sh` copies the `*.lproj`
///   tables next to the debug executable so SwiftUI finds them in `Bundle.main`.
/// - `MSR_UI_SNAPSHOT_KEEP_RUNNING`: when set, the app stays open after capturing.
///
/// Pair it with `MSR_RECORDINGS_FOLDER` to point the app at a fixture library so
/// snapshots never touch the user's real recordings (see `scripts/make_ui_fixture.sh`
/// and `scripts/ui_snapshots.sh`).
@MainActor
enum UISnapshotCapture {
    nonisolated private static var environment: [String: String] { ProcessInfo.processInfo.environment }

    nonisolated static var isRequested: Bool {
        guard let path = environment["MSR_UI_SNAPSHOT_PATH"] else { return false }
        return !path.isEmpty
    }

    /// Settings tab to open first while snapshotting; `nil` outside snapshot runs.
    nonisolated static var requestedSettingsTab: String? {
        guard isRequested else { return nil }
        return environment["MSR_UI_SNAPSHOT_SETTINGS_TAB"]?.lowercased()
    }

    /// Transcript mode for the Notes tab while snapshotting; `nil` outside snapshot runs.
    nonisolated static var requestedTranscriptMode: String? {
        guard isRequested else { return nil }
        return environment["MSR_UI_SNAPSHOT_TRANSCRIPT_MODE"]?.lowercased()
    }

    /// Notes-tab speaker chip whose rename popover opens while snapshotting
    /// (`MSR_UI_SNAPSHOT_SPEAKER_POPOVER=<segment index>`); `nil` outside snapshot runs.
    nonisolated static var requestedSpeakerPopoverIndex: Int? {
        guard isRequested else { return nil }
        return environment["MSR_UI_SNAPSHOT_SPEAKER_POPOVER"].flatMap { Int($0) }
    }

    /// Text typed into that popover (`MSR_UI_SNAPSHOT_SPEAKER_DRAFT`); `nil` keeps the current name.
    nonisolated static var requestedSpeakerDraft: String? {
        guard isRequested else { return nil }
        return environment["MSR_UI_SNAPSHOT_SPEAKER_DRAFT"].flatMap { $0.isEmpty ? nil : $0 }
    }

    /// `MSR_UI_SNAPSHOT_ONBOARDING=1`: capture the onboarding sheet.
    nonisolated static var requestsOnboarding: Bool {
        isRequested && environment["MSR_UI_SNAPSHOT_ONBOARDING"] == "1"
    }

    /// Onboarding step (1...4) to open on while snapshotting; `nil` outside onboarding snapshot runs.
    nonisolated static var requestedOnboardingStep: Int? {
        guard requestsOnboarding else { return nil }
        return environment["MSR_UI_SNAPSHOT_ONBOARDING_STEP"].flatMap { Int($0) }
    }

    /// UI language for this snapshot run (`MSR_UI_SNAPSHOT_LANGUAGE=en|id|ms|es|de|system`);
    /// `nil` keeps the saved setting.
    nonisolated static var requestedLanguage: AppLanguage? {
        guard isRequested, let code = environment["MSR_UI_SNAPSHOT_LANGUAGE"]?.lowercased() else { return nil }
        if code == "system" { return .system }
        return AppLanguage.allCases.first { $0.localeIdentifier == code }
    }

    /// Runs before `bootstrap()` in snapshot runs only.
    ///
    /// A `swift run` build is unsigned, so reading the real app's Keychain items
    /// would block on a macOS access prompt. Snapshot runs therefore get
    /// in-memory placeholder session keys (never written to the Keychain:
    /// `rememberCredentials` is forced off first) so setup health never queries
    /// the Keychain.
    static func prepareIfRequested(viewModel: AppViewModel) {
        guard isRequested else { return }
        // Snapshot state (and the placeholder keys below) must never reach UserDefaults.
        viewModel.settingsPersistenceSuspended = true
        viewModel.settings.rememberCredentials = false
        viewModel.settings.localAPIEnabled = false
        if let language = requestedLanguage { viewModel.settings.language = language }
        // The first-run sheet would cover every other snapshot; only an
        // onboarding snapshot shows it (as on a first launch).
        viewModel.settings.hasCompletedOnboarding = !requestsOnboarding
        // 1.5 capture options: `MSR_UI_SNAPSHOT_EXCLUDED_APPS` (comma-separated bundle ids), `MSR_UI_SNAPSHOT_RECORDING_QUALITY`.
        if let ids = environment["MSR_UI_SNAPSHOT_EXCLUDED_APPS"] { viewModel.settings.excludedSystemAudioBundleIDs = ids.split(separator: ",").map(String.init) }
        if let quality = environment["MSR_UI_SNAPSHOT_RECORDING_QUALITY"].flatMap({ MSRCore.RecordingQuality(rawValue: $0) }) { viewModel.settings.recordingQuality = quality }
        // A key exported in the environment is real and already wins over the
        // Keychain, so only providers without one get a placeholder.
        if environment["ELEVENLABS_API_KEY"]?.isEmpty != false {
            viewModel.elevenLabsKeyDraft = "snapshot-placeholder-key"
        }
        // The text-model providers fall back to whichever key exists, so a
        // placeholder for one must never shadow a real key for the other
        // (it would be selected and then rejected with a 401).
        let hasOpenAIKey = environment["OPENAI_API_KEY"]?.isEmpty == false
        let hasDeepSeekKey = environment["DEEPSEEK_API_KEY"]?.isEmpty == false
        if !hasOpenAIKey, !hasDeepSeekKey {
            viewModel.openAIKeyDraft = "snapshot-placeholder-key"
            viewModel.deepSeekKeyDraft = "snapshot-placeholder-key"
        }
        viewModel.saveAPIKeys()
        viewModel.statusMessage = "Ready"
    }

    static func runIfRequested(viewModel: AppViewModel) async {
        let environment = environment
        guard let path = environment["MSR_UI_SNAPSHOT_PATH"], !path.isEmpty else { return }

        if let appearance = environment["MSR_UI_SNAPSHOT_APPEARANCE"] {
            switch appearance.lowercased() {
            case "dark":
                NSApp.appearance = NSAppearance(named: .darkAqua)
            case "light":
                NSApp.appearance = NSAppearance(named: .aqua)
            default:
                break
            }
        }

        if let mainWindow = mainWindow() {
            let size = parseSize(environment["MSR_UI_SNAPSHOT_SIZE"]) ?? NSSize(width: 1_180, height: 760)
            var frame = mainWindow.frame
            frame.origin.y += frame.height - size.height
            frame.size = size
            mainWindow.setFrame(frame, display: true)
        }

        applyState(to: viewModel, environment: environment)
        if requestsOnboarding {
            Onboarding.present()
        }

        let delay = Double(environment["MSR_UI_SNAPSHOT_DELAY"] ?? "") ?? 1.5
        try? await Task.sleep(for: .seconds(max(0, delay)))

        defer {
            if environment["MSR_UI_SNAPSHOT_KEEP_RUNNING"] == nil {
                NSApp.terminate(nil)
            }
        }

        if environment["MSR_UI_SNAPSHOT_WINDOW"]?.lowercased() == "quick" {
            await captureQuickRecorder(viewModel: viewModel, environment: environment, to: path)
            return
        }

        let window: NSWindow?
        if environment["MSR_UI_SNAPSHOT_WINDOW"]?.lowercased() == "settings" {
            viewModel.openSettingsWindow()
            try? await Task.sleep(for: .seconds(1))
            window = NSApp.windows.first { $0.title == "MSR Settings" && $0.isVisible }
            if let window {
                scrollToBottomIfRequested(window)
                try? await Task.sleep(for: .milliseconds(400))
            }
        } else if requestsOnboarding || environment["MSR_UI_SNAPSHOT_RETENTION_REVIEW"] == "1" {
            window = mainWindow()?.attachedSheet
            if window == nil {
                FileHandle.standardError.write(Data("MSR snapshot: onboarding sheet is not open\n".utf8))
            }
        } else {
            window = mainWindow()
        }

        // Capture the theme frame so the title bar (traffic lights, title) is
        // included; a sheet has no title bar, so only its content.
        let isSheet = window?.sheetParent != nil
        guard let window, let view = isSheet ? window.contentView : (window.contentView?.superview ?? window.contentView) else {
            FileHandle.standardError.write(Data("MSR snapshot: no window found\n".utf8))
            return
        }
        capture(view: view, window: window, to: path)
    }

    private static func applyState(to viewModel: AppViewModel, environment: [String: String]) {
        if let query = environment["MSR_UI_SNAPSHOT_SEARCH"], !query.isEmpty {
            viewModel.recordingSearchQuery = query
            viewModel.scheduleRecordingSearch()
        }

        if let selection = environment["MSR_UI_SNAPSHOT_SELECT"]?.lowercased() {
            if selection == "none" {
                viewModel.stopPlayback()
                viewModel.selectedRecording = nil
                viewModel.transcriptText = ""
                viewModel.summaryText = ""
                viewModel.transcriptSegments = []
            } else if let index = Int(selection) {
                let items = viewModel.filteredRecordings
                if items.indices.contains(index) {
                    viewModel.select(items[index])
                }
            }
        }

        // `BILLING_PAUSE=1`: the selected recording queued behind a billing pause.
        if environment["MSR_UI_SNAPSHOT_BILLING_PAUSE"] == "1" { viewModel.applyBillingPauseSnapshotOverride() }
        // `QUEUE_HOLD=key|offline|retry|storage`: the selected recording queued and held.
        if let hold = environment["MSR_UI_SNAPSHOT_QUEUE_HOLD"], !hold.isEmpty {
            viewModel.applyQueueHoldSnapshotOverride(hold)
        }

        // `BUSY=summary,folder,notes`: busy states with their way out.
        if let busy = environment["MSR_UI_SNAPSHOT_BUSY"], !busy.isEmpty {
            viewModel.applyBusySnapshotOverride(busy)
        }

        // Storage: `RETENTION_DAYS=<n>` runs a retention pass (notice);
        // `RETENTION_REVIEW=1` also opens the review sheet and captures it.
        if let days = environment["MSR_UI_SNAPSHOT_RETENTION_DAYS"].flatMap({ Int($0) }) {
            viewModel.storage.persistenceSuspended = true
            viewModel.settings.audioRetentionDays = days
            viewModel.runAudioRetentionPass(force: true)
            if environment["MSR_UI_SNAPSHOT_RETENTION_REVIEW"] == "1" { viewModel.openRetentionReview() }
        }

        if let tabName = environment["MSR_UI_SNAPSHOT_TAB"]?.lowercased(),
           let tab = RecordingDetailTab.allCases.first(where: { $0.rawValue.lowercased() == tabName }) {
            viewModel.selectedDetailTab = tab
        }

        if let term = environment["MSR_UI_SNAPSHOT_FIND"], !term.isEmpty {
            let find = viewModel.transcriptFind
            find.open(environment["MSR_UI_SNAPSHOT_FIND_MODE"] == "replace" ? .replace : .find)
            find.findText = term
            find.replaceText = environment["MSR_UI_SNAPSHOT_REPLACE"] ?? ""
        }
    }

    /// Popovers (e.g. the speaker-name popover) are child windows that a
    /// view-hierarchy render does not include; draw them on top at their
    /// position relative to `window`. Returns `nil` when there are none.
    private static func compositingChildWindows(of window: NSWindow, onto base: NSBitmapImageRep) -> NSBitmapImageRep? {
        let children = (window.childWindows ?? []).filter { $0.isVisible }
        guard !children.isEmpty else { return nil }
        let size = NSSize(width: base.pixelsWide, height: base.pixelsHigh)
        let scale = size.width / max(1, window.frame.width)
        guard let output = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: base.pixelsWide, pixelsHigh: base.pixelsHigh,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ), let context = NSGraphicsContext(bitmapImageRep: output) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        base.draw(in: NSRect(origin: .zero, size: size))
        for child in children {
            child.displayIfNeeded()
            // Only the content: the popover's private frame view does not render
            // through `cacheDisplay`, so a plain rounded panel stands in for it.
            guard let content = child.contentView,
                  let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) else { continue }
            content.cacheDisplay(in: content.bounds, to: rep)
            let inWindow = content.convert(content.bounds, to: nil)
            let rect = NSRect(
                x: (child.frame.minX + inWindow.minX - window.frame.minX) * scale,
                y: (child.frame.minY + inWindow.minY - window.frame.minY) * scale,
                width: inWindow.width * scale,
                height: inWindow.height * scale
            )
            child.effectiveAppearance.performAsCurrentDrawingAppearance {
                let panel = NSBezierPath(roundedRect: rect, xRadius: 10 * scale, yRadius: 10 * scale)
                NSGraphicsContext.saveGraphicsState()
                let shadow = NSShadow()
                shadow.shadowColor = NSColor.black.withAlphaComponent(0.28)
                shadow.shadowBlurRadius = 14 * scale
                shadow.shadowOffset = NSSize(width: 0, height: -4 * scale)
                shadow.set()
                NSColor.windowBackgroundColor.setFill()
                panel.fill()
                NSGraphicsContext.restoreGraphicsState()
                NSColor.separatorColor.setStroke()
                panel.lineWidth = scale
                panel.stroke()
            }
            rep.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        }
        NSGraphicsContext.restoreGraphicsState()
        return output
    }

    /// `MSR_UI_SNAPSHOT_SETTINGS_SCROLL=bottom` scrolls the settings form to its end.
    private static func scrollToBottomIfRequested(_ window: NSWindow) {
        guard environment["MSR_UI_SNAPSHOT_SETTINGS_SCROLL"]?.lowercased() == "bottom",
              let content = window.contentView else { return }
        var stack = [content]
        while let view = stack.popLast() {
            if let scrollView = view as? NSScrollView, let document = scrollView.documentView,
               document.frame.height > scrollView.contentView.bounds.height {
                let y = document.isFlipped ? document.frame.height - scrollView.contentView.bounds.height : 0
                scrollView.contentView.scroll(to: NSPoint(x: 0, y: y))
                scrollView.reflectScrolledClipView(scrollView.contentView)
                return
            }
            stack.append(contentsOf: view.subviews)
        }
    }

    private static func mainWindow() -> NSWindow? {
        let candidates = NSApp.windows.filter { $0.canBecomeMain && $0.title != "MSR Settings" && $0.sheetParent == nil }
        return candidates.first(where: { $0.isVisible }) ?? candidates.first
    }

    private static func parseSize(_ value: String?) -> NSSize? {
        guard let value else { return nil }
        let parts = value.lowercased().split(separator: "x").compactMap { Double($0) }
        guard parts.count == 2, parts[0] > 0, parts[1] > 0 else { return nil }
        return NSSize(width: parts[0], height: parts[1])
    }

    /// `MSR_UI_SNAPSHOT_WINDOW=quick`: opens the quick-recorder panel (optionally
    /// while recording) and renders it. The panel's menu material does not
    /// render through `cacheDisplay`, so a rounded window-background panel
    /// with a shadow stands in for it, as for popovers.
    private static func captureQuickRecorder(viewModel: AppViewModel, environment: [String: String], to path: String) async {
        let recordSeconds = Double(environment["MSR_UI_SNAPSHOT_QUICK_RECORDING"] ?? "")
        if let recordSeconds {
            await viewModel.toggleRecording()
            try? await Task.sleep(for: .seconds(max(0, recordSeconds)))
        }
        viewModel.showQuickRecorder()
        try? await Task.sleep(for: .milliseconds(600))
        // Every exit of the render (panel missing, bitmap failure, written)
        // comes back here, so the recording started above is always stopped;
        // a `defer` could not await the save.
        renderQuickRecorderPanel(viewModel: viewModel, to: path)
        if recordSeconds != nil, viewModel.isRecording {
            await viewModel.toggleRecording()
        }
    }

    private static func renderQuickRecorderPanel(viewModel: AppViewModel, to path: String) {
        defer {
            viewModel.hideQuickRecorder()
        }
        guard let panel = viewModel.quickRecorder?.panelWindow,
              let content = panel.contentView?.subviews.first else {
            FileHandle.standardError.write(Data("MSR snapshot: quick recorder panel not shown\n".utf8))
            return
        }
        panel.displayIfNeeded()
        let scale = panel.backingScaleFactor
        let margin: CGFloat = 16
        let panelSize = content.bounds.size
        let size = NSSize(width: panelSize.width + margin * 2, height: panelSize.height + margin * 2)
        guard let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds),
              let output = NSBitmapImageRep(
                  bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale),
                  bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                  colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
              ),
              let context = NSGraphicsContext(bitmapImageRep: output) else {
            FileHandle.standardError.write(Data("MSR snapshot: could not create bitmap\n".utf8))
            return
        }
        content.cacheDisplay(in: content.bounds, to: rep)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        let rect = NSRect(x: margin * scale, y: margin * scale, width: panelSize.width * scale, height: panelSize.height * scale)
        panel.effectiveAppearance.performAsCurrentDrawingAppearance {
            let radius = QuickRecorderContainerView.cornerRadius * scale
            let shape = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
            NSGraphicsContext.saveGraphicsState()
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.25)
            shadow.shadowBlurRadius = 12 * scale
            shadow.shadowOffset = NSSize(width: 0, height: -3 * scale)
            shadow.set()
            NSColor.windowBackgroundColor.setFill()
            shape.fill()
            NSGraphicsContext.restoreGraphicsState()
            NSColor.separatorColor.setStroke()
            shape.lineWidth = scale
            shape.stroke()
        }
        rep.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        NSGraphicsContext.restoreGraphicsState()

        if let data = output.representation(using: .png, properties: [:]) {
            do {
                try data.write(to: URL(fileURLWithPath: path))
                FileHandle.standardError.write(Data("MSR snapshot: wrote \(path) (\(Int(size.width))x\(Int(size.height)))\n".utf8))
            } catch {
                FileHandle.standardError.write(Data("MSR snapshot: write failed: \(error.localizedDescription)\n".utf8))
            }
        }
    }

    private static func capture(view: NSView, window: NSWindow, to path: String) {
        window.displayIfNeeded()
        let bounds = view.bounds
        guard var representation = view.bitmapImageRepForCachingDisplay(in: bounds) else {
            FileHandle.standardError.write(Data("MSR snapshot: could not create bitmap\n".utf8))
            return
        }
        view.cacheDisplay(in: bounds, to: representation)
        if let composited = compositingChildWindows(of: window, onto: representation) {
            representation = composited
        }
        guard let data = representation.representation(using: .png, properties: [:]) else {
            FileHandle.standardError.write(Data("MSR snapshot: could not encode PNG\n".utf8))
            return
        }
        do {
            try data.write(to: URL(fileURLWithPath: path))
            FileHandle.standardError.write(Data("MSR snapshot: wrote \(path) (\(Int(bounds.width))x\(Int(bounds.height)))\n".utf8))
        } catch {
            FileHandle.standardError.write(Data("MSR snapshot: write failed: \(error.localizedDescription)\n".utf8))
        }
    }
}
