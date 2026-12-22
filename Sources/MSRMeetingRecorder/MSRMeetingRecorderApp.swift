import AppKit
import SwiftUI
import MSRCore
import MSRServices

@main
struct MSRMeetingRecorderApp: App {
    @NSApplicationDelegateAdaptor(MSRApplicationDelegate.self) private var applicationDelegate
    @StateObject private var viewModel = AppViewModel()

    var body: some Scene {
        WindowGroup(id: Self.mainWindowID) {
            ContentView(viewModel: viewModel)
                .background(QuickRecorderInstaller(viewModel: viewModel))
                .background(MainWindowTagger())
                .task {
                    applicationDelegate.viewModel = viewModel
                    viewModel.quitWhileSavingHandler = { [weak applicationDelegate] in
                        applicationDelegate?.quitWhileSaving()
                    }
                    viewModel.savingTakesLongHandler = { [weak applicationDelegate] in
                        applicationDelegate?.handBackQuitWaitingForSave()
                    }
                    UISnapshotCapture.prepareIfRequested(viewModel: viewModel)
                    viewModel.startLocalAPI()
                    await viewModel.bootstrap()
                    await UIScenarioRunner.runIfRequested(viewModel: viewModel)
                    await UISnapshotCapture.runIfRequested(viewModel: viewModel)
                }
        }
        .defaultSize(width: viewModel.settings.windowWidth, height: viewModel.settings.windowHeight)
        .windowStyle(.titleBar)
        .windowToolbarStyle(.unified(showsTitle: true))
        .commands {
            CommandGroup(replacing: .newItem) {
                Button(viewModel.isRecording ? "Stop Recording" : "Start Recording") {
                    Task { await viewModel.toggleRecording() }
                }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(!viewModel.canToggleRecording)
            }

            CommandMenu("Recording") {
                Button("Search Recordings") {
                    NotificationCenter.default.post(name: .focusRecordingSearch, object: nil)
                }
                .keyboardShortcut("f", modifiers: [.command])

                // Clear Search / Close Find Bar (Esc), Find in Transcript… (⇧⌘F),
                // Find and Replace… (⌥⌘F), Find Next/Previous Match (⌘G / ⇧⌘G).
                TranscriptFindCommands(viewModel: viewModel, find: viewModel.transcriptFind)

                Divider()

                Button("Import Recording...") {
                    viewModel.importRecording()
                }
                .keyboardShortcut("i", modifiers: [.command])
                .disabled(!viewModel.canMutateRecordingLibrary)

                Divider()

                PlayPauseCommand(viewModel: viewModel, playback: viewModel.playback)

                Button("Rename") {
                    viewModel.startRename()
                }
                .keyboardShortcut("r", modifiers: [.command])
                .disabled(viewModel.selectedRecording == nil || !viewModel.canMutateRecordingLibrary)

                Button("Transcribe") {
                    Task { await viewModel.transcribeSelected() }
                }
                .keyboardShortcut("t", modifiers: [.command])
                .disabled(!viewModel.canTranscribeSelection)

                Button("Re-transcribe") {
                    Task { await viewModel.retranscribeSelected() }
                }
                .disabled(!viewModel.hasTranscript || !viewModel.canTranscribeSelection)

                Button("Retry All Failed Transcriptions…") {
                    viewModel.requestRetryAllFailedTranscriptions()
                }
                .disabled(!viewModel.hasFailedTranscriptions)

                Button("Summarize") {
                    Task { await viewModel.summarizeSelected() }
                }
                .disabled(viewModel.transcriptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !viewModel.canRunPrimaryAction)

                Menu("Save Transcript") {
                    Button("Save as .txt") {
                        viewModel.saveTranscript(format: .text)
                    }
                    Button("Save as .md") {
                        viewModel.saveTranscript(format: .markdown)
                    }
                }
                .disabled(!viewModel.hasTranscript)

                Button("Copy Transcript") { viewModel.copyTranscript() }
                    .disabled(!viewModel.hasTranscript)

                Button("Copy Summary") { viewModel.copySummary() }
                    .disabled(!viewModel.hasSummary)

                Button("Copy Meeting Notes") { viewModel.copyMeetingNotes() }
                    .keyboardShortcut("c", modifiers: [.command, .shift])
                    .disabled(!viewModel.canCopyMeetingNotes)

                Button("Save Notes") { viewModel.flushTranscriptEdits() }
                    .keyboardShortcut("s", modifiers: [.command])
                    .disabled(viewModel.selectedRecording == nil)

                Button("Save Notes to Folder") { viewModel.saveSelectedNotesToFolder() }
                    .disabled(!viewModel.canSaveNotesToFolder)

                Button("Export…") {
                    viewModel.selectedDetailTab = .export
                    viewModel.exportSelected()
                }
                .keyboardShortcut("e", modifiers: [.command])
                .disabled(viewModel.selectedRecording == nil)

                Divider()

                Button("Previous Recording") { viewModel.selectAdjacentRecording(offset: -1) }
                    .keyboardShortcut(.upArrow, modifiers: [.command])
                Button("Next Recording") { viewModel.selectAdjacentRecording(offset: 1) }
                    .keyboardShortcut(.downArrow, modifiers: [.command])

                Button("Review Tab") { viewModel.selectedDetailTab = .review }
                    .keyboardShortcut("1", modifiers: [.command])
                Button("Notes Tab") { viewModel.selectedDetailTab = .notes }
                    .keyboardShortcut("2", modifiers: [.command])
                Button("Export Tab") { viewModel.selectedDetailTab = .export }
                    .keyboardShortcut("3", modifiers: [.command])

                Divider()

                Button("Show in Finder") {
                    viewModel.showInFinder()
                }
                .disabled(viewModel.selectedRecording == nil)

                Button("Refresh History") {
                    Task { await viewModel.refreshLibrary() }
                }

                Divider()

                Button("Delete Audio, Keep Notes…") { viewModel.requestDeleteAudio() }
                    .disabled(!viewModel.canDeleteAudioOfSelection)

                Button("Delete Recording…") {
                    // ⌘⌫ means "delete to line start" while editing text; keep
                    // that behavior for the keystroke instead of deleting the
                    // recording. Choosing the item from the menu bar always asks.
                    if let textView = DeleteRecordingCommand.textViewToEdit(for: NSApp.currentEvent) {
                        textView.deleteToBeginningOfLine(nil)
                        return
                    }
                    // ContentView confirms, then calls `viewModel.delete(_:)`.
                    NotificationCenter.default.post(name: .requestDeleteRecording, object: nil)
                }
                .keyboardShortcut(.delete, modifiers: [.command])
                .disabled(viewModel.selectedRecording == nil || !viewModel.canMutateRecordingLibrary)
            }

            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") { viewModel.checkForUpdatesFromMenu() }
                Button("Export Diagnostics…") { viewModel.exportDiagnosticsWithSavePanel() }
            }
        }

        Settings {
            SettingsView(viewModel: viewModel)
                .preferredColorScheme(preferredColorScheme)
                .environment(\.locale, preferredLocale)
        }

        // The menu-bar quick recorder is an AppKit status item + panel
        // (`QuickRecorderController`), installed by `QuickRecorderInstaller`.
    }

    static let mainWindowID = "main"

    private var preferredColorScheme: ColorScheme? {
        switch viewModel.settings.theme {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }

    private var preferredLocale: Locale {
        viewModel.settings.language.locale
    }
}

/// Installs the menu-bar quick recorder as soon as the main window's content
/// exists, and hands it the scene's `openWindow` so "Open MSR" can re-create
/// the main window after it was closed.
private struct QuickRecorderInstaller: View {
    let viewModel: AppViewModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
            .onAppear {
                let openWindow = openWindow
                viewModel.installQuickRecorder {
                    // An existing main window (visible, hidden or minimized) is
                    // brought forward; only when none exists is one re-created.
                    // The panel and Settings windows are never candidates.
                    if !MainWindowLocator.bringForward() {
                        openWindow(id: MSRMeetingRecorderApp.mainWindowID)
                    }
                }
            }
    }
}

/// Finds the main window (the `WindowGroup(id: "main")` window hosting
/// `ContentView`) without relying on titles: the window `MainWindowTagger`
/// recorded from inside `ContentView`, else a window whose SwiftUI identifier
/// is the scene id ("main-AppWindow-1"). Never the Settings windows or the
/// quick-recorder panel.
@MainActor
enum MainWindowLocator {
    /// Cleared when that window closes (see `MainWindowTaggerView`).
    fileprivate static weak var tagged: NSWindow?

    static func isMainWindow(_ window: NSWindow) -> Bool {
        if let tagged, window === tagged { return true }
        guard let identifier = window.identifier?.rawValue else { return false }
        let id = MSRMeetingRecorderApp.mainWindowID
        return identifier == id || identifier.hasPrefix(id + "-")
    }

    /// The open main window, whether visible, hidden (app hidden or ordered
    /// out) or minimized; `nil` once it was closed.
    static func existing() -> NSWindow? {
        if let tagged, NSApp.windows.contains(where: { $0 === tagged }) { return tagged }
        return NSApp.windows.first { window in
            window.sheetParent == nil && isMainWindow(window) && (window.isVisible || window.isMiniaturized)
        }
    }

    /// Unhides the app, then brings the existing main window forward.
    /// Returns `false` when there is none (the caller re-creates it).
    @discardableResult
    static func bringForward() -> Bool {
        NSApp.unhide(nil)
        guard let window = existing() else { return false }
        if window.isMiniaturized { window.deminiaturize(nil) }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        return true
    }
}

/// Zero-size background of `ContentView` that records its window for `MainWindowLocator`.
private struct MainWindowTagger: NSViewRepresentable {
    func makeNSView(context: Context) -> MainWindowTaggerView { MainWindowTaggerView() }
    func updateNSView(_ nsView: MainWindowTaggerView, context: Context) {}
}

private final class MainWindowTaggerView: NSView {
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self, name: NSWindow.willCloseNotification, object: nil)
        guard let window else { return }
        MainWindowLocator.tagged = window
        NotificationCenter.default.addObserver(
            self, selector: #selector(windowWillClose(_:)), name: NSWindow.willCloseNotification, object: window
        )
    }

    @objc private func windowWillClose(_ notification: Notification) {
        if MainWindowLocator.tagged === notification.object as? NSWindow {
            MainWindowLocator.tagged = nil
        }
    }
}

/// Quit while a recording session is active or paused finalizes it first
/// (the same non-cancellable save as Stop), then lets the app terminate.
extension MSRApplicationDelegate {
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let viewModel else { return .terminateNow }
        // A Quit while a save has been running for long, "Quit…" in the
        // still-saving notice, or a second Quit (from the Dock or a script;
        // the keyboard and the window do not reach the app while a reply is
        // pending) while the first waits for the save: the way out of a save
        // that never ends. The next launch recovers the recording. "Keep
        // Saving" changes nothing: the app still quits when the save is done.
        if isFinalizingBeforeQuit || viewModel.savingTakesLong || quitWithoutWaiting {
            guard quitWithoutWaiting || Self.confirmQuitWhileSaving(viewModel) else { return .terminateCancel }
            quitWithoutWaiting = true
            let replyPending = isFinalizingBeforeQuit
            isFinalizingBeforeQuit = true
            replyAfterNotes(viewModel)
            return replyPending ? .terminateCancel : .terminateLater
        }
        // An upload the provider may be processing would need sending (and
        // billing) again after a relaunch: ask first. Automated runs
        // (scenarios, snapshots) never block on a dialog.
        if viewModel.transcriptionUploadInFlight, !Self.isAutomatedRun, !Self.confirmQuitDuringTranscription(viewModel) {
            return .terminateCancel
        }
        // Unsaved editor text and debounced note-folder writes (#13) are
        // written now; the quit waits for them at most ~2 s. With a session
        // to save, the editor text never waits on a library the save may be
        // holding: it is written again once the save is done (below).
        let notesPending: Bool
        if viewModel.needsFinalizeBeforeQuit {
            viewModel.prepareNotesForQuitWithoutWaiting()
            notesPending = true
        } else {
            notesPending = viewModel.prepareNotesForQuit()
        }
        guard viewModel.needsFinalizeBeforeQuit || notesPending else { return .terminateNow }
        isFinalizingBeforeQuit = true
        if viewModel.needsFinalizeBeforeQuit { viewModel.quitIsWaitingForSave() }
        Task { @MainActor in
            await viewModel.finalizeBeforeQuit()
            // Finalizing may have changed notes again (a saved recording).
            _ = viewModel.prepareNotesForQuit()
            await viewModel.finishNotesBeforeQuit()
            if self.isFinalizingBeforeQuit {
                self.isFinalizingBeforeQuit = false
                NSApp.reply(toApplicationShouldTerminate: true)
            } else if self.quitsWhenSaved {
                // The Quit was handed back while the save ran long.
                self.quitsWhenSaved = false
                self.quitWithoutWaiting = true
                Self.requestTermination()
            }
        }
        return .terminateLater
    }

    /// The save a Quit waits for is taking long. While the reply is pending
    /// the app answers neither the keyboard nor its window, so the way out
    /// the notice offers could not be used: the Quit is handed back (the
    /// window works again) and carried out when the save is done.
    func handBackQuitWaitingForSave() {
        guard isFinalizingBeforeQuit, !quitWithoutWaiting else { return }
        isFinalizingBeforeQuit = false
        quitsWhenSaved = true
        viewModel?.quitsWhenSaved = true
        NSApp.reply(toApplicationShouldTerminate: false)
    }

    private static var isAutomatedRun: Bool {
        let environment = ProcessInfo.processInfo.environment
        return ["MSR_UI_SCENARIO", "MSR_UI_SNAPSHOT_PATH"].contains { !(environment[$0] ?? "").isEmpty }
    }

    /// "Quit…" in the still-saving notice: asks, then quits without waiting
    /// for the save, whether or not a Quit is already waiting for it.
    func quitWhileSaving() {
        guard let viewModel, Self.confirmQuitWhileSaving(viewModel) else { return }
        quitWithoutWaiting = true
        if isFinalizingBeforeQuit {
            // A Quit is already waiting: answer it.
            replyAfterNotes(viewModel)
        } else {
            Self.requestTermination()
        }
    }

    /// Quits without waiting for the save: editor text and note writes get
    /// their bounded chance (never a wait on the library), then the pending
    /// `applicationShouldTerminate` is answered.
    private func replyAfterNotes(_ viewModel: AppViewModel) {
        viewModel.prepareNotesForQuitWithoutWaiting()
        Task { @MainActor in
            await viewModel.finishNotesBeforeQuit()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
    }

    /// "Quit before the recording is saved?" — `true` to quit now. Automated
    /// runs never block on a dialog: `MSR_UI_SCENARIO_QUIT_ANSWER=quit` answers.
    private static func confirmQuitWhileSaving(_ viewModel: AppViewModel) -> Bool {
        if isAutomatedRun {
            return ProcessInfo.processInfo.environment["MSR_UI_SCENARIO_QUIT_ANSWER"] == "quit"
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = viewModel.L("Quit before the recording is saved?")
        var detail = viewModel.L("MSR is still saving. If you quit now, the recording is recovered the next time MSR opens.")
        if viewModel.transcriptionUploadInFlight {
            // The question a quit during an upload asks, in the same dialog.
            detail += " " + viewModel.L("A transcription is in progress. Quit anyway?") + " " + viewModel.L("It may need to be sent again.")
        }
        alert.informativeText = detail
        alert.addButton(withTitle: viewModel.L("Keep Saving"))
        alert.addButton(withTitle: viewModel.L("Quit Now"))
        return alert.runModal() == .alertSecondButtonReturn
    }

    /// "A transcription is in progress. Quit anyway?" — `true` to quit.
    private static func confirmQuitDuringTranscription(_ viewModel: AppViewModel) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = viewModel.L("A transcription is in progress. Quit anyway?")
        alert.informativeText = viewModel.L("It may need to be sent again.")
        alert.addButton(withTitle: viewModel.L("Quit"))
        alert.addButton(withTitle: viewModel.L("Cancel"))
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// `NSApp.terminate` from a run-loop callout, as a menu click does. Called
    /// from inside a main-actor job (a main-queue block, e.g. a `Task`), the
    /// `.terminateLater` wait would hold the main queue and the finalization
    /// task above could never run.
    static func requestTermination() {
        // Common modes: also while a first Quit waits (`.terminateLater`
        // runs the loop in the modal-panel mode).
        RunLoop.main.perform(inModes: [.common]) {
            MainActor.assumeIsolated { NSApp.terminate(nil) }
        }
    }
}

/// Recording → Play/Pause. Observes `PlaybackState` for the title, which the
/// scene itself (observing only `AppViewModel`) would not see change.
private struct PlayPauseCommand: View {
    @ObservedObject var viewModel: AppViewModel
    @ObservedObject var playback: PlaybackState

    var body: some View {
        Button(playback.isPlaying ? "Pause" : "Play") {
            viewModel.togglePlayback()
        }
        .keyboardShortcut(.space, modifiers: [.option])
        .disabled(!viewModel.canPlaySelectedRecording)
    }
}

/// Routing for Recording → Delete Recording… (⌘⌫).
enum DeleteRecordingCommand {
    /// The editable text view that should get "delete to line start" instead
    /// of the recording being deleted: only when the command came from a
    /// keystroke typed into a text view. A menu-bar click (a mouse event, or
    /// no key event) always asks to delete the recording, even while a text
    /// field such as the search field still has focus.
    @MainActor
    static func textViewToEdit(for event: NSEvent?) -> NSTextView? {
        guard let event, event.type == .keyDown else { return nil }
        let window = event.window ?? NSApp.keyWindow
        guard let textView = window?.firstResponder as? NSTextView, textView.isEditable else { return nil }
        return textView
    }
}
