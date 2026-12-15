import SwiftUI
import MSRCore

/// The Notes tab's find bar (Recording → Find in Transcript… ⇧⌘F, Find and
/// Replace… ⌥⌘F), or, while only the sidebar search is active, a strip with
/// the search's match count and previous/next.
struct TranscriptFindBar: View {
    @ObservedObject var viewModel: AppViewModel
    @ObservedObject var find: TranscriptFindController
    @FocusState private var findFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if find.isBarOpen {
                findRow
                optionsRow
                if find.barMode == .replace, find.isEditMode {
                    replaceRow
                    replaceExtrasRow
                    if find.showsTimestampNotice {
                        Text("Replacing edits the transcript text: Read mode then shows it without timestamps or jump to audio.")
                            .font(.system(size: 11))
                            .foregroundStyle(Theme.textSecondary)
                            .lineLimit(2)
                            .accessibilityIdentifier("msr.notes.find.timestampNotice")
                    }
                }
            } else {
                searchRow
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Theme.surface)
        .clipShape(RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous)
                .strokeBorder(Theme.separator, lineWidth: 1)
        }
        .onChange(of: find.focusRequest) { _, _ in focusField() }
        .onAppear { if find.isBarOpen { focusField() } }
    }

    private func focusField() {
        DispatchQueue.main.async { findFocused = true }
    }

    // MARK: Rows

    private var findRow: some View {
        HStack(spacing: 8) {
            Button {
                find.barMode = find.barMode == .replace ? .find : .replace
            } label: {
                Image(systemName: find.barMode == .replace ? "chevron.down" : "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .frame(width: 14)
            }
            .buttonStyle(.borderless)
            .foregroundStyle(Theme.textSecondary)
            .help(find.barMode == .replace ? "Hide replace" : "Show replace")
            .accessibilityLabel(Text(find.barMode == .replace ? "Hide replace" : "Show replace"))
            .accessibilityIdentifier("msr.notes.find.toggleReplace")

            TextField("Find in transcript", text: $find.findText)
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
                .frame(minWidth: 60, maxWidth: 260)
                .focused($findFocused)
                .onSubmit { find.next() }
                .onExitCommand { find.close() }
                .accessibilityIdentifier("msr.notes.find.field")

            countLabel
            navigationButtons
            Spacer(minLength: 0)

            Button {
                find.close()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 12))
            }
            .buttonStyle(.borderless)
            .foregroundStyle(Theme.textTertiary)
            .help("Close (Esc)")
            .accessibilityLabel(Text("Close find bar"))
            .accessibilityIdentifier("msr.notes.find.close")
        }
    }

    /// Case and whole-word options, and "Jump to audio" for the current match.
    private var optionsRow: some View {
        HStack(spacing: 8) {
            Color.clear.frame(width: 14, height: 1)
            Toggle("Aa", isOn: $find.caseSensitive)
                .toggleStyle(.button)
                .controlSize(.small)
                .help("Match case (off: also ignores accents)")
                .accessibilityLabel(Text("Match case"))
                .accessibilityIdentifier("msr.notes.find.caseSensitive")
            Toggle("Whole word", isOn: $find.wholeWord)
                .toggleStyle(.button)
                .controlSize(.small)
                .help("Match whole words only")
                .accessibilityIdentifier("msr.notes.find.wholeWord")
            Spacer(minLength: 0)
            jumpButton
        }
    }

    private var replaceRow: some View {
        HStack(spacing: 8) {
            Color.clear.frame(width: 14, height: 1)
            TextField("Replace with", text: $find.replaceText)
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
                .frame(minWidth: 60, maxWidth: 260)
                .onExitCommand { find.close() }
                .accessibilityIdentifier("msr.notes.find.replaceField")

            Button("Replace") { find.replaceCurrent() }
                .controlSize(.small)
                .fixedSize()
                .disabled(!find.canReplace || find.editRanges.isEmpty)
                .help("Replace the current match")
                .accessibilityIdentifier("msr.notes.find.replace")
            Button {
                find.replaceAll()
            } label: {
                if find.editRanges.isEmpty {
                    Text("Replace All")
                } else {
                    Text("Replace All (\(find.editRanges.count))")
                }
            }
            .controlSize(.small)
            .fixedSize()
            .disabled(!find.canReplace || find.editRanges.isEmpty)
            .help("Replace every match; speaker name lines are left alone")
            .accessibilityIdentifier("msr.notes.find.replaceAll")
            Spacer(minLength: 0)
        }
    }

    /// Undo, "Rename speaker instead", or why replacing is off (only when there is one).
    @ViewBuilder
    private var replaceExtrasRow: some View {
        let busy = !find.canReplace && viewModel.isPrimaryActionBusy
        if find.canUndoReplace || find.matchingSpeakerLabel != nil || busy {
            HStack(spacing: 8) {
                Color.clear.frame(width: 14, height: 1)
                if find.canUndoReplace {
                    Button("Undo Replace") { find.undoReplace() }
                        .controlSize(.small)
                        .fixedSize()
                        .help("Restore the text from before the last replace")
                        .accessibilityIdentifier("msr.notes.find.undo")
                }
                if let label = find.matchingSpeakerLabel {
                    Button("Rename speaker instead") { find.renameSpeakerInstead() }
                        .controlSize(.small)
                        .fixedSize()
                        .disabled(!viewModel.canRenameSpeakers || find.replaceText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .help(Text("Rename the speaker \(label) everywhere, like clicking its name in Read mode"))
                        .accessibilityIdentifier("msr.notes.find.renameSpeaker")
                }
                if busy {
                    Text("Replace is available when transcription and summary are done.")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(2)
                }
                Spacer(minLength: 0)
            }
        }
    }

    /// Sidebar search active, find bar closed (Read mode).
    private var searchRow: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11))
                .foregroundStyle(Theme.textSecondary)
            Text("Search: \(viewModel.recordingSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines))")
                .font(.system(size: 12))
                .foregroundStyle(Theme.textSecondary)
                .lineLimit(1)
                .truncationMode(.tail)
            countLabel
            navigationButtons
            Spacer(minLength: 0)
            jumpButton
        }
    }

    // MARK: Shared

    @ViewBuilder
    private var countLabel: some View {
        if let text = find.countText {
            Text(verbatim: text)
                .font(.system(size: 11.5).monospacedDigit())
                .foregroundStyle(find.hasMatches ? Theme.textSecondary : Tone.danger.foreground)
                .lineLimit(1)
                .fixedSize()
                .accessibilityIdentifier("msr.notes.find.count")
        }
    }

    private var navigationButtons: some View {
        HStack(spacing: 2) {
            Button {
                find.previous()
            } label: {
                Image(systemName: "chevron.up")
            }
            .help("Previous match (⇧⌘G)")
            .accessibilityLabel(Text("Previous match"))
            .accessibilityIdentifier("msr.notes.find.previous")
            Button {
                find.next()
            } label: {
                Image(systemName: "chevron.down")
            }
            .help("Next match (⌘G)")
            .accessibilityLabel(Text("Next match"))
            .accessibilityIdentifier("msr.notes.find.next")

        }
        .buttonStyle(.borderless)
        .controlSize(.small)
        .foregroundStyle(Theme.textSecondary)
        .disabled(!find.hasMatches)
        .fixedSize()
    }

    /// Seeks playback to the current match's segment (Read mode, timed segments only).
    @ViewBuilder
    private var jumpButton: some View {
        if !find.isEditMode, let segment = find.currentSegment, let start = segment.startTime {
            Button {
                find.jumpToAudio()
            } label: {
                Label(formatClock(start), systemImage: "play.fill")
                    .labelStyle(.titleAndIcon)
                    .font(.system(size: 10.5, weight: .medium).monospacedDigit())
            }
            .buttonStyle(.borderless)
            .controlSize(.small)
            .foregroundStyle(Theme.textSecondary)
            .fixedSize()
            .help("Jump to audio")
            .accessibilityLabel(Text("Jump to audio \(formatClock(start))"))
            .accessibilityIdentifier("msr.notes.find.jumpToAudio")
        }
    }
}

/// Recording → Find in Transcript…, Find and Replace…, Find Next/Previous
/// Match, and Esc (closes the find bar, else clears the search). Observes the
/// find controller, which the scene itself does not.
struct TranscriptFindCommands: View {
    @ObservedObject var viewModel: AppViewModel
    @ObservedObject var find: TranscriptFindController

    var body: some View {
        Button(find.isBarOpen ? "Close Find Bar" : "Clear Search") {
            if find.isBarOpen {
                find.close()
            } else {
                NotificationCenter.default.post(name: .clearRecordingSearch, object: nil)
            }
        }
        .keyboardShortcut(.cancelAction)
        .disabled(!viewModel.isSearchingRecordings && !find.isBarOpen)

        Button("Find in Transcript…") { find.open(.find) }
            .keyboardShortcut("f", modifiers: [.command, .shift])
            .disabled(viewModel.selectedRecording == nil || !viewModel.hasTranscript)
        Button("Find and Replace in Transcript…") { find.open(.replace) }
            .keyboardShortcut("f", modifiers: [.command, .option])
            .disabled(viewModel.selectedRecording == nil || !viewModel.hasTranscript)
        Button("Find Next Match") { find.next() }
            .keyboardShortcut("g", modifiers: [.command])
            .disabled(!find.isActive || !find.hasMatches)
        Button("Find Previous Match") { find.previous() }
            .keyboardShortcut("g", modifiers: [.command, .shift])
            .disabled(!find.isActive || !find.hasMatches)
    }
}
