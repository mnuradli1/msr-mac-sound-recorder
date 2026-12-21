import AppKit
import Foundation
import MSRCore

/// Notes folder / Obsidian vault sync (issue #13): the view model's side of
/// `NotesSyncController`. Reports through `statusMessage` and one dismissible
/// `activityNotice`; never through `workflowState`.
extension AppViewModel {
    /// Called wherever the app wrote a transcript or summary, or renamed a
    /// recording or its speakers (via `refreshSearchDocument(for:)`).
    func notesSyncRecordingChanged(_ recording: RecordingItem) {
        wireNotesSyncIfNeeded()
        notesSync.noteChanged(recording, settings: settings)
    }

    // MARK: Quit

    /// Quit, step 1 (synchronous): saves unsaved editor text and fires every
    /// debounced note write now. Returns whether note writes are still
    /// pending (then `finishNotesBeforeQuit()` waits for them).
    func prepareNotesForQuit() -> Bool {
        flushPendingEdits()
        notesSync.flushPending()
        return !notesSync.isIdle
    }

    /// Quit, step 1 while a save is in flight (it may hold the library and
    /// never let go): as `prepareNotesForQuit`, but unsaved editor text is
    /// written only if the library is free within `libraryWait`. Returns
    /// whether the editor text was written (or there was none).
    @discardableResult
    func prepareNotesForQuitWithoutWaiting(libraryWait: TimeInterval = 1) -> Bool {
        var written = true
        if hasUnsavedEdits {
            if LibraryIO.begin(before: Date().addingTimeInterval(libraryWait)) {
                defer { LibraryIO.end() }
                flushPendingEdits()
            } else {
                written = false
            }
        }
        notesSync.flushPending()
        return written
    }

    /// Quit, step 2: waits for the note writes, at most `timeout` (a slow or
    /// unreachable folder never holds the quit longer). Returns whether
    /// everything was written.
    @discardableResult
    func finishNotesBeforeQuit(timeout: Duration = .seconds(2)) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while !notesSync.isIdle {
            if clock.now >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return true
    }

    /// "Stop" next to the "Save all existing notes…" progress.
    func stopSavingAllNotes() {
        notesSync.cancelBulk()
    }

    // MARK: Folder

    var notesFolderURL: URL? { notesSync.folderURL }

    func chooseNotesFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = L("Choose")
        panel.message = L("Choose the folder (or Obsidian vault) for meeting notes")
        panel.directoryURL = notesSync.folderURL
        guard panel.runModal() == .OK, let url = panel.url else { return }
        useNotesFolder(url)
    }

    /// Sets the notes folder without a panel (the panel, tests and the
    /// walkthrough). `persist: false` keeps the user's saved folder untouched.
    func useNotesFolder(_ url: URL, persist: Bool = true) {
        wireNotesSyncIfNeeded()
        notesSync.setFolder(url, persist: persist)
        notesSync.updateSettings(settings)
        objectWillChange.send()
        statusMessage = L("Meeting notes will be saved to %@", url.lastPathComponent)
    }

    func revealNotesFolder() {
        guard let url = notesSync.folderURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    /// Example file name for the current template (Settings preview).
    func notesFileNameExample(template: String? = nil) -> String {
        let title = selectedRecording?.displayName ?? L("Weekly Sync")
        let date = selectedRecording?.startedAt ?? Date()
        return NotesFileNameTemplate.resolve(template ?? settings.notesFileNameTemplate, title: title, date: date) + ".md"
    }

    // MARK: Manual actions

    /// "Save Notes to Folder" is available: a folder is set and the selected
    /// recording has a transcript or a summary (memory only; safe while rendering).
    var canSaveNotesToFolder: Bool {
        notesSync.folderURL != nil && selectedRecording != nil && (hasTranscript || hasSummary)
    }

    func saveSelectedNotesToFolder() {
        guard let recording = selectedRecording, notesSync.folderURL != nil else {
            statusMessage = L("Choose a notes folder in Settings first.")
            return
        }
        // Unsaved editor text goes to disk first: the note is built from the files.
        flushTranscriptEdits()
        flushSummaryEdits()
        wireNotesSyncIfNeeded()
        notesSync.saveNow(selectedRecording ?? recording, settings: settings)
        statusMessage = L("Saving notes to folder…")
    }

    /// Recordings "Save all existing notes…" would write: those with a summary
    /// (or, when notes follow the transcript, a transcript). From row facts.
    var notesSyncEligibleRecordings: [RecordingItem] {
        let trigger = settings.notesSyncWhen
        return recordings.filter { recording in
            guard let facts = recordingRowFacts[recording.id] else { return false }
            return trigger.isMet(hasTranscript: facts.hasTranscript, hasSummary: facts.hasSummary)
        }
    }

    func saveAllNotesToFolder() {
        guard notesSync.folderURL != nil else {
            statusMessage = L("Choose a notes folder in Settings first.")
            return
        }
        let eligible = notesSyncEligibleRecordings
        guard !eligible.isEmpty else {
            statusMessage = L("No recordings have notes to save yet.")
            return
        }
        wireNotesSyncIfNeeded()
        notesSync.saveAll(eligible, settings: settings)
    }

    func retryNotesSync() {
        wireNotesSyncIfNeeded()
        notesSync.updateSettings(settings)
        notesSync.retryNow()
    }

    // MARK: Events

    func wireNotesSyncIfNeeded() {
        guard notesSync.onEvent == nil else { return }
        notesSync.onEvent = { [weak self] event in
            self?.handleNotesSyncEvent(event)
        }
    }

    func notesSyncFailureText(_ failure: NotesSyncFailure) -> String {
        switch failure {
        case .folderUnavailable(let name):
            L("The notes folder \u{201C}%@\u{201D} is not available. Notes will be saved when it is back.", name)
        case .writeFailed(let reason):
            L("Meeting notes could not be saved to the folder: %@", reason)
        }
    }

    private func handleNotesSyncEvent(_ event: NotesSyncEvent) {
        switch event {
        case .wrote(_, let fileName, let mode):
            // Automatic writes stay quiet while a session runs (its status wins)
            // and during "Save all" (progress wins); a manual save always reports.
            guard mode == .manual || (!isRecordingSessionActive && notesSync.bulkProgress == nil) else { return }
            statusMessage = L("Notes saved to %@", fileName)
        case .unchanged(_, let fileName):
            statusMessage = fileName.map { L("Notes in %@ are already up to date.", $0) }
                ?? L("No notes to save: the recording has no transcript or summary yet.")
        case .conflict(let id, let fileName, let copyName):
            activityNotice = ActivityNotice(
                severity: .warning,
                message: L("\u{201C}%@\u{201D} was changed in the notes folder, so it was kept. The new notes are in \u{201C}%@\u{201D}.", fileName, copyName),
                openRecordingID: id
            )
        case .failing(let failure):
            activityNotice = ActivityNotice(severity: .warning, message: notesSyncFailureText(failure))
        case .recovered:
            statusMessage = L("Notes folder available again; notes saved.")
        case .bulkProgress(let done, let total):
            statusMessage = L("Saving notes to folder: %d of %d", done, total)
        case .bulkFinished(let written, let total):
            statusMessage = L("Saved notes for %d of %d recordings to the folder.", written, total)
        case .bulkStopped(let written, let total):
            statusMessage = L("Stopped. Saved notes for %d of %d recordings to the folder.", written, total)
        }
    }

    // MARK: Snapshots

    /// `MSR_UI_SNAPSHOT_NOTES_FOLDER` (snapshot runs only): shows the Notes
    /// settings with that folder chosen and the sync on, persisting nothing.
    func applyNotesSnapshotOverridesIfRequested() {
        guard UISnapshotCapture.isRequested,
              let path = ProcessInfo.processInfo.environment["MSR_UI_SNAPSHOT_NOTES_FOLDER"], !path.isEmpty,
              notesSync.folderURL == nil else { return }
        settingsPersistenceSuspended = true
        notesSync.setFolder(URL(fileURLWithPath: path, isDirectory: true), persist: false)
        settings.notesSyncEnabled = true
        let busy = ProcessInfo.processInfo.environment["MSR_UI_SNAPSHOT_BUSY"] ?? ""
        if busy.split(separator: ",").contains("notes") { notesSync.applyBusySnapshotState() }
    }
}
