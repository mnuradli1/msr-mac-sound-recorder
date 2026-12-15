import AppKit
import SwiftUI
import MSRCore

/// Settings → General → Capture rows added in 1.5: recording quality with size
/// estimates (#12) and the apps excluded from system audio (#10). Both are
/// locked during a session and apply to the next recording.
struct CaptureOptionsSettingsRows: View {
    @ObservedObject var viewModel: AppViewModel
    @ObservedObject var captureOptions: CaptureOptionsController
    @State private var showingAddPopover = false

    private var locked: Bool { !viewModel.canChangeCaptureConfiguration }
    private var quality: RecordingQuality { viewModel.settings.recordingQuality }

    var body: some View {
        Picker("Recording quality", selection: $viewModel.settings.recordingQuality) {
            ForEach(RecordingQuality.allCases) { option in
                Text(verbatim: optionLabel(option)).tag(option)
            }
        }
        .disabled(locked)
        .accessibilityIdentifier("msr.settings.recordingQuality")
        Text(verbatim: estimateText(quality))
            .font(.caption)
            .foregroundStyle(.secondary)
            .accessibilityIdentifier("msr.settings.recordingQualityEstimate")

        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Exclude apps from system audio")
                Spacer()
                Button("Add…") {
                    captureOptions.refreshRunningChoices(excluding: viewModel.settings.excludedSystemAudioBundleIDs)
                    showingAddPopover = true
                }
                .controlSize(.small)
                .disabled(locked)
                .accessibilityIdentifier("msr.settings.excludedApps.add")
                .popover(isPresented: $showingAddPopover, arrowEdge: .bottom) { addPopover }
            }
            if viewModel.settings.excludedSystemAudioBundleIDs.isEmpty {
                Text("No apps excluded: all system audio is recorded.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(viewModel.settings.excludedSystemAudioBundleIDs, id: \.self) { bundleID in
                    excludedRow(bundleID)
                }
            }
            Text("An excluded app (and its helper processes) is left out when it is running as a recording starts or resumes and macOS screen capture can find it. Audio played through another app's process may still be recorded.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("msr.settings.excludedApps")
        .onAppear { captureOptions.loadInfo(for: viewModel.settings.excludedSystemAudioBundleIDs) }
        if locked {
            Text("Locked while recording: quality and excluded apps apply to the next recording.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func excludedRow(_ bundleID: String) -> some View {
        let info = captureOptions.appInfo[bundleID]
        return HStack(spacing: 8) {
            Group {
                if let icon = info?.icon {
                    Image(nsImage: icon).resizable()
                } else {
                    Image(systemName: "app.dashed").resizable().foregroundStyle(.secondary)
                }
            }
            .frame(width: 18, height: 18)
            Text(verbatim: info?.name ?? bundleID)
                .lineLimit(1)
                .help(Text(verbatim: bundleID))
            Spacer()
            Button {
                viewModel.removeExcludedApplication(bundleID: bundleID)
            } label: {
                Image(systemName: "minus.circle")
            }
            .buttonStyle(.borderless)
            .disabled(locked)
            .help("Remove from the list")
            .accessibilityLabel(Text("Remove \(info?.name ?? bundleID)"))
            .accessibilityIdentifier("msr.settings.excludedApps.remove.\(bundleID)")
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("msr.settings.excludedApps.row.\(bundleID)")
    }

    private var addPopover: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Running apps")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)
                .padding(.top, 10)
                .padding(.bottom, 4)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if captureOptions.runningChoices.isEmpty {
                        Text("No other apps are running.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                    }
                    ForEach(captureOptions.runningChoices) { app in
                        Button {
                            viewModel.addExcludedApplication(bundleID: app.bundleID, name: app.name, icon: app.icon)
                            showingAddPopover = false
                        } label: {
                            HStack(spacing: 8) {
                                if let icon = app.icon {
                                    Image(nsImage: icon).resizable().frame(width: 16, height: 16)
                                }
                                Text(verbatim: app.name).lineLimit(1)
                                Spacer()
                            }
                            .contentShape(Rectangle())
                            .padding(.horizontal, 12)
                            .padding(.vertical, 4)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .frame(maxHeight: 240)
            Divider()
            Button("Choose application…") {
                showingAddPopover = false
                DispatchQueue.main.async { viewModel.chooseExcludedApplication() }
            }
            .buttonStyle(.borderless)
            .padding(10)
            .accessibilityIdentifier("msr.settings.excludedApps.choose")
        }
        .frame(width: 260)
    }

    /// "Compact · AAC 96 kbps stereo · ≈ 43.2 MB per hour".
    private func optionLabel(_ option: RecordingQuality) -> String {
        Self.optionLabel(option, localize: viewModel.L)
    }

    /// "A 2-hour meeting is about 176.4 MB."
    private func estimateText(_ option: RecordingQuality) -> String {
        Self.estimateText(option, localize: viewModel.L)
    }

    static func optionLabel(_ option: RecordingQuality, localize: (String) -> String) -> String {
        let size = AppViewModel.estimatedSizeText(bytes: option.estimatedBytesPerHour)
        return String(format: localize("%@ · %@ · ≈ %@ per hour"), localize(option.displayName), localize(option.detail), size)
    }

    static func estimateText(_ option: RecordingQuality, localize: (String) -> String) -> String {
        let size = AppViewModel.estimatedSizeText(bytes: option.estimatedBytes(durationSeconds: 2 * 3_600))
        return String(format: localize("A 2-hour meeting is about %@."), size)
    }
}
