import SwiftUI
import MSRCore

/// The update-check banner under the recording bar (observes the
/// `DistributionController` directly, so the main view does not re-render).
struct UpdateNoticeBanner: View {
    @ObservedObject var controller: DistributionController

    var body: some View {
        if let notice = controller.updateNotice {
            NoticeBanner(message: notice.message, severity: notice.severity)
                .accessibilityIdentifier("msr.notice.update")
                .overlay(alignment: .trailing) {
                    HStack(spacing: 6) {
                        if notice.downloadURL != nil {
                            Button("Download") { controller.openDownload() }
                                .controlSize(.small)
                                .accessibilityIdentifier("msr.notice.update.download")
                        }
                        if notice.releaseNotesURL != nil {
                            Button("Release notes") { controller.openReleaseNotes() }
                                .controlSize(.small)
                                .accessibilityIdentifier("msr.notice.update.releaseNotes")
                        }
                        Button { controller.dismissUpdateNotice() } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 11, weight: .bold))
                                .frame(width: 24, height: 24)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                        .help("Dismiss")
                        .accessibilityLabel("Dismiss notice")
                        .accessibilityIdentifier("msr.notice.update.dismiss")
                    }
                    .padding(.trailing, Theme.gutter)
                }
        }
    }
}

/// Settings → Advanced: automatic update check, Check now, the running
/// version, and Export Diagnostics.
struct DistributionSettingsSections: View {
    @ObservedObject var viewModel: AppViewModel
    @ObservedObject var controller: DistributionController

    var body: some View {
        Section {
            Toggle("Check for updates automatically", isOn: $viewModel.settings.automaticUpdateCheck)
                .accessibilityIdentifier("msr.settings.automaticUpdateCheck")
            HStack {
                Text("Current version: \(controller.currentVersion)")
                    .font(.callout.monospacedDigit())
                    .accessibilityIdentifier("msr.settings.currentVersion")
                Spacer()
                if controller.isCheckingForUpdates {
                    ProgressView().controlSize(.small)
                }
                Button("Check now") { viewModel.checkForUpdatesFromMenu() }
                    .disabled(controller.isCheckingForUpdates)
                    .accessibilityIdentifier("msr.settings.checkForUpdates")
            }
            if let result = controller.lastUpdateResult {
                Text(verbatim: result)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("msr.settings.updateResult")
            }
        } header: {
            Text("Updates")
        } footer: {
            Text("When on, MSR asks GitHub for the latest release at most once a day at launch. Nothing about you or your recordings is sent. Off by default.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        Section {
            HStack {
                Text("Diagnostics bundle")
                Spacer()
                if controller.isExportingDiagnostics {
                    ProgressView().controlSize(.small)
                }
                Button("Export Diagnostics…") { viewModel.exportDiagnosticsWithSavePanel() }
                    .disabled(controller.isExportingDiagnostics)
                    .accessibilityIdentifier("msr.settings.exportDiagnostics")
            }
        } header: {
            Text("Diagnostics")
        } footer: {
            Text("A zip for bug reports: versions, settings, setup health, transcription job states, crash logs and recent status messages. No audio, transcripts, summaries, recording titles or API keys.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }
}
