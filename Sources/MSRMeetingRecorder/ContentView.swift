import AppKit
import SwiftUI
import MSRCore

/// Main window: compact title strip, recording bar, notices, history sidebar +
/// detail, and a slim status bar.
struct ContentView: View {
    @ObservedObject var viewModel: AppViewModel
    @FocusState private var recordingSearchFocused: Bool
    @State private var pendingDelete: RecordingItem?
    @State private var showingOnboarding = false

    var body: some View {
        VStack(spacing: 0) {
            RecordingBar(viewModel: viewModel)
            notices
            mainArea
            StatusBar(viewModel: viewModel)
                .modifier(StorageModals(viewModel: viewModel, storage: viewModel.storage))
        }
        .frame(minWidth: 980, minHeight: 640)
        // The transparent 28 pt title bar (traffic lights + native window title)
        // takes the chrome color, so it reads as one compact brand strip.
        .background(Theme.chromeBackground.ignoresSafeArea())
        .navigationTitle("MSR Meeting Recorder")
        .preferredColorScheme(preferredColorScheme)
        .environment(\.locale, preferredLocale)
        .background(WindowChromeConfigurator())
        .sheet(isPresented: $viewModel.showingRename) {
            renameSheet
        }
        .overlay(alignment: .bottomTrailing) {
            MiniRecordingIndicator(viewModel: viewModel, live: viewModel.live)
                .padding(.trailing, 16)
                .padding(.bottom, Theme.statusBarHeight + 12)
        }
        .confirmationDialog(
            deleteDialogTitle,
            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
            titleVisibility: .visible,
            presenting: pendingDelete
        ) { recording in
            Button("Delete", role: .destructive) {
                viewModel.delete(recording)
                pendingDelete = nil
            }
            Button("Cancel", role: .cancel) { pendingDelete = nil }
        } message: { _ in
            Text("The audio, transcript and summary files will be removed.")
        }
        // A sheet, not a dialog: recordings the provider may already have
        // processed need an opt-in checkbox (off by default).
        .sheet(isPresented: Binding(
            get: { viewModel.retryAllFailedConfirmation != nil },
            set: { if !$0 { viewModel.cancelRetryAllFailedTranscriptions() } }
        )) {
            if let summary = viewModel.retryAllFailedConfirmation {
                RetryAllFailedSheet(viewModel: viewModel, summary: summary)
            }
        }
        .confirmationDialog(
            Text("Replace Transcript"),
            isPresented: Binding(
                get: { viewModel.rangeTranscriptionConfirmation != nil },
                set: { if !$0 { viewModel.cancelRangeTranscription() } }
            ),
            titleVisibility: .visible,
            presenting: viewModel.rangeTranscriptionConfirmation
        ) { _ in
            Button("Replace", role: .destructive) { viewModel.confirmRangeTranscription() }
            Button("Cancel", role: .cancel) { viewModel.cancelRangeTranscription() }
        } message: { confirmation in
            Text(verbatim: viewModel.rangeTranscriptionMessage(confirmation))
        }
        .onReceive(NotificationCenter.default.publisher(for: .focusRecordingSearch)) { _ in
            recordingSearchFocused = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .clearRecordingSearch)) { _ in
            viewModel.clearRecordingSearch()
            recordingSearchFocused = false
        }
        .onReceive(NotificationCenter.default.publisher(for: .requestDeleteRecording)) { _ in
            requestDelete(viewModel.selectedRecording)
        }
        .onReceive(NotificationCenter.default.publisher(for: .showOnboarding)) { _ in
            showingOnboarding = true
        }
        .onAppear {
            if Onboarding.shouldPresentAtLaunch(settings: viewModel.settings, environment: ProcessInfo.processInfo.environment) {
                showingOnboarding = true
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResizeNotification)) { notification in
            if let window = notification.object as? NSWindow, window.isMainWindow {
                viewModel.persistWindowSize(window.frame.size)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            Task { await viewModel.importRecordings(from: urls) }
            return !urls.isEmpty
        }
    }

    private var deleteDialogTitle: Text {
        if let pendingDelete {
            return Text("Delete “\(pendingDelete.displayName)”?")
        }
        return Text("Delete Recording")
    }

    private func requestDelete(_ recording: RecordingItem?) {
        guard let recording, viewModel.canMutateRecordingLibrary else { return }
        pendingDelete = recording
    }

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

    /// Session and recovery notices first (one at a time), then library and
    /// AI activity (`activityNotice`) stacked below, so a recovery or playback
    /// note never hides "Recording saved".
    private var notices: some View {
        VStack(spacing: 0) {
            if viewModel.savingTakesLong {
                stillSavingBanner
            }
            sessionNotices
            if let billing = viewModel.billingNotice {
                billingBanner(billing)
            }
            if viewModel.recordingsFolderNotResponding {
                folderNotRespondingBanner
            }
            if let notice = viewModel.activityNotice {
                activityBanner(notice)
            }
            UpdateNoticeBanner(controller: viewModel.distribution)
            AudioRetentionNoticeBanner(viewModel: viewModel, storage: viewModel.storage)
        }
    }

    /// The billing notice with "Resume queue": after fixing billing the user
    /// restarts the paused transcriptions right here. Laid out in a row (not
    /// an overlay) so the button never covers the wrapped message.
    private func billingBanner(_ message: String) -> some View {
        let tone: Tone = AppNoticeSeverity.error.tone
        return HStack(alignment: .center, spacing: 8) {
            Image(systemName: AppNoticeSeverity.error.iconName)
                .foregroundStyle(tone.accent)
            Text(message)
                .foregroundStyle(Theme.textPrimary)
                .lineLimit(3)
                .frame(maxWidth: .infinity, alignment: .leading)
            if !viewModel.billingPausedProviders.isEmpty {
                Button("Resume queue") { viewModel.resumeTranscriptionQueue() }
                    .controlSize(.small)
                    .fixedSize()
                    .help("Run the paused transcriptions again after fixing billing")
                    .accessibilityIdentifier("msr.notice.billing.resume")
            }
            Button { viewModel.clearBillingNotice() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .bold))
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("Dismiss")
            .accessibilityLabel("Dismiss notice")
        }
        .font(.system(size: 12.5, weight: .medium))
        .padding(.vertical, 8)
        .padding(.horizontal, Theme.gutter)
        .background(tone.background)
        .overlay(alignment: .bottom) {
            Rectangle().fill(tone.border).frame(height: 1)
        }
    }

    /// A save that takes long (or a quit waiting for one): says so and offers
    /// the one way out, quitting. The next launch recovers the recording.
    private var stillSavingBanner: some View {
        let tone: Tone = AppNoticeSeverity.info.tone
        return HStack(alignment: .center, spacing: 8) {
            Image(systemName: AppNoticeSeverity.info.iconName)
                .foregroundStyle(tone.accent)
            (Text("MSR is still saving the recording. Long recordings can take a few minutes. If it does not finish, you can quit: the recording is recovered the next time MSR opens.")
                + Text(viewModel.quitsWhenSaved ? " " + viewModel.L("MSR quits as soon as the save is done.") : ""))
                .foregroundStyle(Theme.textPrimary)
                .lineLimit(4)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Quit…") { viewModel.requestQuitWhileSaving() }
                .controlSize(.small)
                .fixedSize()
                .accessibilityIdentifier("msr.notice.saving.quit")
        }
        .font(.system(size: 12.5, weight: .medium))
        .padding(.vertical, 8)
        .padding(.horizontal, Theme.gutter)
        .background(tone.background)
        .overlay(alignment: .bottom) {
            Rectangle().fill(tone.border).frame(height: 1)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("msr.notice.saving")
    }

    /// The recordings folder does not answer (an unmounted or sleeping
    /// volume): says so and what to do. It clears itself when the folder answers.
    private var folderNotRespondingBanner: some View {
        let tone: Tone = AppNoticeSeverity.warning.tone
        return HStack(alignment: .center, spacing: 8) {
            Image(systemName: AppNoticeSeverity.warning.iconName)
                .foregroundStyle(tone.accent)
            Text("The recordings folder is not responding. If it is on an external or network drive, check that it is connected. The list updates when the folder answers.")
                .foregroundStyle(Theme.textPrimary)
                .lineLimit(3)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.system(size: 12.5, weight: .medium))
        .padding(.vertical, 8)
        .padding(.horizontal, Theme.gutter)
        .background(tone.background)
        .overlay(alignment: .bottom) {
            Rectangle().fill(tone.border).frame(height: 1)
        }
        .accessibilityIdentifier("msr.notice.folder")
    }

    private func activityBanner(_ notice: ActivityNotice) -> some View {
        NoticeBanner(message: notice.message, severity: notice.severity)
            .overlay(alignment: .trailing) {
                HStack(spacing: 6) {
                    if notice.openRecordingID != nil {
                        Button("Open") { viewModel.openActivityNoticeRecording() }
                            .controlSize(.small)
                            .accessibilityIdentifier("msr.notice.activity.open")
                    }
                    Button { viewModel.clearActivityNotice() } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 11, weight: .bold))
                            .frame(width: 24, height: 24)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("Dismiss")
                    .accessibilityLabel("Dismiss notice")
                }
                .padding(.trailing, Theme.gutter)
            }
    }

    @ViewBuilder
    private var sessionNotices: some View {
        if !viewModel.recoveryMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            NoticeBanner(message: viewModel.recoveryMessage, severity: viewModel.recoveryNoticeSeverity)
        } else if let errorMessage = viewModel.workflowErrorMessage {
            dismissibleNotice(errorMessage, severity: .error) { viewModel.acknowledgeSessionFailure() }
        } else if let notice = viewModel.autoTranscribeNotice {
            dismissibleNotice(notice, severity: .warning) { viewModel.clearAutoTranscribeNotice() }
        } else if viewModel.lastAutoTitleNotice != nil || viewModel.lastAutoSummaryNotice != nil {
            // Title and summary arrive together after one transcription; show both.
            VStack(spacing: 0) {
                if let notice = viewModel.lastAutoTitleNotice {
                    dismissibleNotice(notice, severity: .info) { viewModel.clearAutoTitleNotice() }
                }
                if let notice = viewModel.lastAutoSummaryNotice {
                    dismissibleNotice(
                        notice,
                        severity: viewModel.lastAutoSummaryFailed ? .warning : .success
                    ) { viewModel.clearAutoSummaryNotice() }
                }
            }
        }
    }

    private func dismissibleNotice(_ message: String, severity: AppNoticeSeverity, onDismiss: @escaping () -> Void) -> some View {
        NoticeBanner(message: message, severity: severity)
            .overlay(alignment: .trailing) {
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .bold))
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .padding(.trailing, Theme.gutter)
                .help("Dismiss")
                .accessibilityLabel("Dismiss notice")
            }
    }

    private var mainArea: some View {
        HSplitView {
            RecordingSidebar(
                viewModel: viewModel,
                searchFocused: $recordingSearchFocused,
                onRequestDelete: { requestDelete($0) }
            )
            .frame(minWidth: 260, idealWidth: 300, maxWidth: 440)

            detail
                .frame(minWidth: 600, maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxHeight: .infinity)
        // On its own view (not next to the rename sheet) so both sheets work.
        .sheet(isPresented: $showingOnboarding, onDismiss: {
            // Any way out (Finish, Skip, Esc) counts as having seen it once.
            if !viewModel.settings.hasCompletedOnboarding { Onboarding.complete(viewModel, saveKeys: false) }
        }) {
            OnboardingView(viewModel: viewModel) { showingOnboarding = false }
        }
    }

    @ViewBuilder
    private var detail: some View {
        Group {
            if let recording = viewModel.selectedRecording {
                RecordingDetailView(
                    viewModel: viewModel,
                    recording: recording,
                    onRequestDelete: { requestDelete($0) }
                )
            } else {
                ReadyStateView(viewModel: viewModel)
            }
        }
        .background(Theme.windowBackground)
    }

    private var renameSheet: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Rename Recording")
                .font(.headline)
            TextField("Recording name", text: $viewModel.renameDraft)
                .textFieldStyle(.roundedBorder)
                .frame(width: 360)
                .onSubmit { viewModel.applyRename() }
            HStack {
                Spacer()
                Button("Cancel") {
                    viewModel.showingRename = false
                }
                .keyboardShortcut(.cancelAction)
                Button("Save") {
                    viewModel.applyRename()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
    }
}

/// Floating "Recording 00:12" capsule. Observes `RecordingLiveState` for the
/// elapsed time, so the timer tick re-renders only this view.
private struct MiniRecordingIndicator: View {
    @ObservedObject var viewModel: AppViewModel
    @ObservedObject var live: RecordingLiveState

    var body: some View {
        if let text = viewModel.miniRecordingIndicatorText {
            HStack(spacing: 6) {
                Image(systemName: viewModel.isRecording ? "record.circle.fill" : "pause.circle.fill")
                    .font(.system(size: 12, weight: .bold))
                Text(text)
                    .font(.system(size: 12, weight: .semibold).monospacedDigit())
                    .lineLimit(1)
            }
            .foregroundStyle(Color.white)
            .padding(.horizontal, 12)
            .frame(height: 30)
            .background(viewModel.isRecording ? Theme.recording : Theme.warning, in: Capsule())
            .shadow(color: Color.black.opacity(0.18), radius: 10, y: 4)
            .accessibilityLabel(Text(text))
        }
    }
}

extension Notification.Name {
    static let focusRecordingSearch = Notification.Name("MSRFocusRecordingSearch")
    static let clearRecordingSearch = Notification.Name("MSRClearRecordingSearch")
    static let requestDeleteRecording = Notification.Name("MSRRequestDeleteRecording")
}

/// Keeps the native title bar compact and transparent: traffic lights and the
/// window title sit in a 28 pt strip directly above the recording bar.
private struct WindowChromeConfigurator: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            configure(view.window)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        configure(nsView.window)
    }

    private func configure(_ window: NSWindow?) {
        guard let window else { return }
        if window.titleVisibility != .visible { window.titleVisibility = .visible }
        if !window.titlebarAppearsTransparent { window.titlebarAppearsTransparent = true }
        if !window.styleMask.contains(.fullSizeContentView) { window.styleMask.insert(.fullSizeContentView) }
        if !window.isMovableByWindowBackground { window.isMovableByWindowBackground = true }
        if window.titlebarSeparatorStyle != .none { window.titlebarSeparatorStyle = .none }
    }
}

/// "Retry all failed" confirmation: what is sent where, and an opt-in for
/// recordings the provider may already have processed (and billed).
private struct RetryAllFailedSheet: View {
    @ObservedObject var viewModel: AppViewModel
    let summary: RetryAllFailedSummary

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: viewModel.retryAllFailedTitle(summary))
                .font(.headline)
            Text(verbatim: viewModel.retryAllFailedMessage(summary))
                .fixedSize(horizontal: false, vertical: true)
            if !summary.possiblyProcessedIDs.isEmpty {
                Toggle(isOn: Binding(
                    get: { viewModel.retryAllFailedConfirmation?.includePossiblyProcessed ?? false },
                    set: { viewModel.setRetryAllIncludesPossiblyProcessed($0) }
                )) {
                    Text(verbatim: viewModel.retryAllPossiblyProcessedLabel(summary))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .toggleStyle(.checkbox)
                .accessibilityIdentifier("msr.retryAll.includePossiblyProcessed")
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { viewModel.cancelRetryAllFailedTranscriptions() }
                    .keyboardShortcut(.cancelAction)
                Button("Retry All") { viewModel.confirmRetryAllFailedTranscriptions() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(summary.selectedIDs.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 420)
    }
}
