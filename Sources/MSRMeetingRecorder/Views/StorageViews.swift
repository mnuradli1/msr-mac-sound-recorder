import SwiftUI
import MSRCore

/// The "Delete Audio, Keep Notes" confirmation and the retention review
/// sheet. Attached to a view of its own (not next to the delete dialog or the
/// other sheets) so every presentation keeps working.
struct StorageModals: ViewModifier {
    @ObservedObject var viewModel: AppViewModel
    @ObservedObject var storage: StorageController

    func body(content: Content) -> some View {
        content
            .alert(
                storage.pendingAudioRemoval.map { viewModel.deleteAudioTitle(for: $0) } ?? "",
                isPresented: Binding(
                    get: { storage.pendingAudioRemoval != nil },
                    set: { if !$0 { viewModel.cancelDeleteAudio() } }
                ),
                presenting: storage.pendingAudioRemoval
            ) { _ in
                Button("Delete Audio", role: .destructive) { viewModel.confirmDeleteAudio() }
                Button("Cancel", role: .cancel) { viewModel.cancelDeleteAudio() }
            } message: { recording in
                Text(verbatim: viewModel.deleteAudioMessage(for: recording))
            }
            .sheet(item: Binding(
                get: { storage.retentionReview },
                set: { if $0 == nil { viewModel.cancelRetentionReview() } }
            )) { _ in
                AudioRetentionReviewSheet(viewModel: viewModel, storage: storage)
            }
    }
}

/// "N recordings (X GB) are older than D days. Review…" (dismissible).
struct AudioRetentionNoticeBanner: View {
    @ObservedObject var viewModel: AppViewModel
    @ObservedObject var storage: StorageController

    var body: some View {
        if let notice = storage.retentionNotice {
            NoticeBanner(message: viewModel.retentionNoticeText(notice), severity: .info)
                .overlay(alignment: .trailing) {
                    HStack(spacing: 6) {
                        Button("Review…") { viewModel.openRetentionReview() }
                            .controlSize(.small)
                            .accessibilityIdentifier("msr.notice.retention.review")
                        Button { viewModel.dismissRetentionNotice() } label: {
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
    }
}

/// The retention review: every candidate with a checkbox (all checked), the
/// total, and "Remove audio", the only control that removes anything.
struct AudioRetentionReviewSheet: View {
    @ObservedObject var viewModel: AppViewModel
    @ObservedObject var storage: StorageController

    var body: some View {
        if let review = storage.retentionReview {
            content(review)
        }
    }

    private func content(_ review: AudioRetentionReview) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Remove old audio?")
                .font(.headline)
            Text(verbatim: viewModel.L("These recordings are older than %d days and have a transcript. Removing the audio keeps the transcript, summary and notes, but it cannot be undone.", review.days))
                .font(.system(size: 12.5))
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)

            List {
                ForEach(review.candidates) { candidate in
                    Toggle(isOn: binding(for: candidate.id)) {
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: candidate.displayName)
                                    .font(.system(size: 12.5, weight: .medium))
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                Text(verbatim: candidate.since.formatted(date: .abbreviated, time: .omitted))
                                    .font(.system(size: 11))
                                    .foregroundStyle(Theme.textSecondary)
                            }
                            Spacer(minLength: 8)
                            Text(verbatim: StorageController.formatBytes(candidate.audioBytes))
                                .font(.system(size: 11.5).monospacedDigit())
                                .foregroundStyle(Theme.textSecondary)
                        }
                    }
                    .toggleStyle(.checkbox)
                    .accessibilityIdentifier("msr.retention.row.\(candidate.id.uuidString)")
                }
            }
            .listStyle(.bordered(alternatesRowBackgrounds: true))
            .frame(height: min(280, CGFloat(review.candidates.count) * 50 + 14))

            HStack {
                Text(verbatim: viewModel.L("%d selected · %@", review.selectedIDs.count, StorageController.formatBytes(review.selectedBytes)))
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundStyle(Theme.textSecondary)
                    .accessibilityIdentifier("msr.retention.total")
                Spacer()
                Button("Cancel") { viewModel.cancelRetentionReview() }
                    .keyboardShortcut(.cancelAction)
                Button("Remove audio", role: .destructive) { viewModel.confirmRetentionReview() }
                    .disabled(review.selectedIDs.isEmpty)
                    .accessibilityIdentifier("msr.retention.remove")
            }
        }
        .padding(20)
        .frame(width: 480)
        .background(Theme.windowBackground)
    }

    private func binding(for id: UUID) -> Binding<Bool> {
        Binding(
            get: { storage.retentionReview?.selectedIDs.contains(id) ?? false },
            set: { isOn in
                if isOn {
                    storage.retentionReview?.selectedIDs.insert(id)
                } else {
                    storage.retentionReview?.selectedIDs.remove(id)
                }
            }
        )
    }
}

/// Settings → General → Storage: totals from the in-memory facts, free space
/// (read off the main actor on appear), and the retention rule.
struct StorageSettingsRows: View {
    @ObservedObject var viewModel: AppViewModel
    @ObservedObject var storage: StorageController

    var body: some View {
        let totals = viewModel.libraryStorageTotals
        LabeledContent("Library size") {
            Text(verbatim: StorageController.formatBytes(totals.total))
                .monospacedDigit()
                .accessibilityIdentifier("msr.settings.storage.total")
        }
        LabeledContent("Audio") {
            Text(verbatim: StorageController.formatBytes(totals.audio))
                .monospacedDigit()
                .accessibilityIdentifier("msr.settings.storage.audio")
        }
        LabeledContent("Recordings") {
            Text(verbatim: "\(totals.count)")
                .monospacedDigit()
                .accessibilityIdentifier("msr.settings.storage.count")
        }
        LabeledContent("Free space") {
            Text(verbatim: storage.freeBytes.map(StorageController.formatBytes) ?? "–")
                .monospacedDigit()
                .accessibilityIdentifier("msr.settings.storage.free")
        }
        .onAppear { viewModel.refreshFreeSpace() }
        Picker("Remove audio after", selection: Binding(
            get: { viewModel.settings.audioRetentionDays ?? 0 },
            set: { viewModel.settings.audioRetentionDays = $0 > 0 ? $0 : nil }
        )) {
            Text("Off (keep audio)").tag(0)
            ForEach(AudioRetention.dayChoices, id: \.self) { days in
                Text(verbatim: viewModel.L("%d days", days)).tag(days)
            }
        }
        .accessibilityIdentifier("msr.settings.storage.retention")
        .onChange(of: viewModel.settings.audioRetentionDays) { _, _ in
            viewModel.runAudioRetentionPass(force: true)
        }
        Text("Older recordings with a transcript are listed for review; audio is only removed after you confirm. Transcripts, summaries and notes are always kept.")
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}
