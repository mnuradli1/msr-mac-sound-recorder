import SwiftUI
import MSRCore

/// Settings → General → Notes: save meeting notes to a folder (an Obsidian
/// vault works). Everything shown comes from memory; no disk reads here.
struct NotesFolderSettingsSection: View {
    @ObservedObject var viewModel: AppViewModel
    @ObservedObject var notesSync: NotesSyncController
    @State private var confirmingSaveAll = false

    var body: some View {
        Section {
            Toggle("Save meeting notes to a folder", isOn: $viewModel.settings.notesSyncEnabled)
                .disabled(notesSync.folderURL == nil && !viewModel.settings.notesSyncEnabled)
                .accessibilityIdentifier("msr.settings.notesSync")
                .onChange(of: viewModel.settings) { _, settings in notesSync.updateSettings(settings) }
            LabeledContent("Notes folder") {
                HStack(spacing: 6) {
                    folderText
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .foregroundStyle(notesSync.folderURL == nil ? .secondary : .primary)
                        .help(notesSync.folderURL?.path ?? "")
                        .accessibilityIdentifier("msr.settings.notesFolderPath")
                    Button("Choose…") { viewModel.chooseNotesFolder() }
                        .accessibilityIdentifier("msr.settings.notesFolderChoose")
                    Button {
                        viewModel.revealNotesFolder()
                    } label: {
                        Image(systemName: "folder")
                    }
                    .disabled(notesSync.folderURL == nil)
                    .help("Reveal folder")
                    .accessibilityLabel("Reveal folder")
                    .accessibilityIdentifier("msr.settings.notesFolderReveal")
                }
            }
            Picker("Write notes", selection: $viewModel.settings.notesSyncWhen) {
                ForEach(NotesSyncTrigger.allCases) { trigger in
                    Text(LocalizedStringKey(trigger.displayName)).tag(trigger)
                }
            }
            .accessibilityIdentifier("msr.settings.notesSyncWhen")
            LabeledContent("File name") {
                VStack(alignment: .trailing, spacing: 3) {
                    TextField("File name", text: $viewModel.settings.notesFileNameTemplate, prompt: Text(NotesFileNameTemplate.defaultTemplate))
                        .labelsHidden()
                        .multilineTextAlignment(.trailing)
                        .accessibilityIdentifier("msr.settings.notesFileNameTemplate")
                    Text(viewModel.notesFileNameExample())
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .accessibilityIdentifier("msr.settings.notesFileNameExample")
                }
            }
            if let failure = notesSync.attention {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(viewModel.notesSyncFailureText(failure))
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("Retry") { viewModel.retryNotesSync() }
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("msr.settings.notesAttention")
            }
            if notesSync.folderNotResponding {
                HStack(alignment: .firstTextBaseline) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text("The notes folder is not responding. Notes are saved when it answers again; you can also choose another folder.")
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("msr.settings.notesNotResponding")
            }
            HStack {
                if let progress = notesSync.bulkProgress {
                    ProgressView(value: Double(progress.done), total: Double(max(progress.total, 1)))
                        .frame(width: 120)
                    Text("\(progress.done) of \(progress.total)")
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    Button("Stop") { viewModel.stopSavingAllNotes() }
                        .controlSize(.small)
                        .accessibilityIdentifier("msr.settings.notesSaveAllStop")
                }
                Spacer()
                Button("Save All Existing Notes…") { confirmingSaveAll = true }
                    .disabled(notesSync.folderURL == nil || notesSync.bulkProgress != nil)
                    .accessibilityIdentifier("msr.settings.notesSaveAll")
                    .confirmationDialog(saveAllTitle, isPresented: $confirmingSaveAll, titleVisibility: .visible) {
                        Button("Save Notes") { viewModel.saveAllNotesToFolder() }
                            .disabled(viewModel.notesSyncEligibleRecordings.isEmpty)
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("Notes you changed in the folder are kept; MSR writes its version next to them.")
                    }
            }
        } header: {
            Text("Notes")
        } footer: {
            Text("Each meeting is saved as a Markdown note with YAML front matter (date, duration, speakers, tags). Works with an Obsidian vault folder. A note you edit in the folder is never overwritten: MSR saves its update next to it.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private var folderText: Text {
        if let url = notesSync.folderURL { return Text(verbatim: url.path) }
        return Text("No folder chosen")
    }

    private var saveAllTitle: String {
        let count = viewModel.notesSyncEligibleRecordings.count
        return count == 1
            ? viewModel.L("Save notes for 1 recording to the folder?")
            : viewModel.L("Save notes for %d recordings to the folder?", count)
    }
}
