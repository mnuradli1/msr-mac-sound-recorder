import AppKit
import Foundation
import MSRCore

/// Walkthrough step `18-notes-folder` (issue #13): turns the notes folder sync
/// on for a temporary folder (no open panel, nothing persisted), saves the
/// notes of a fixture recording that has a summary through Recording → Save
/// Notes to Folder, then checks the automatic update after a summary edit and
/// that a note changed outside MSR is never overwritten.
@MainActor
enum NotesFolderWalkthroughStep {
    struct Failure: LocalizedError {
        let detail: String
        var errorDescription: String? { detail }
    }

    static func run(viewModel: AppViewModel) async throws -> String {
        let previousSettings = viewModel.settings
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("msr-walkthrough-notes-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var restoreSummary: (() -> Void)?
        defer {
            viewModel.settings.notesSyncEnabled = false
            restoreSummary?()
            viewModel.notesSync.clearFolder(persist: false)
            viewModel.settings = previousSettings
            try? FileManager.default.removeItem(at: folder)
        }

        viewModel.settings.notesSyncEnabled = true
        viewModel.settings.notesSyncWhen = .summaryReady
        viewModel.settings.notesFileNameTemplate = NotesFileNameTemplate.defaultTemplate
        viewModel.useNotesFolder(folder, persist: false)

        _ = await waitUntil(timeout: 5) {
            viewModel.recordings.contains { viewModel.recordingRowFacts[$0.id]?.hasSummary == true }
        }
        let recording = try require(
            viewModel.recordings.first { viewModel.recordingRowFacts[$0.id]?.hasSummary == true },
            "no fixture recording has a summary"
        )
        viewModel.select(recording)
        try check(viewModel.selectedRecording?.id == recording.id, "could not select '\(recording.displayName)'")
        let originalSummary = viewModel.summaryText
        try check(!originalSummary.isEmpty, "summary of '\(recording.displayName)' did not load")
        let originalSummaryOnDisk = try String(contentsOf: recording.summaryURL, encoding: .utf8)
        restoreSummary = {
            // A user edit: only dirty-tracked text is written.
            viewModel.summaryText = originalSummary
            viewModel.userEditedSummary()
            viewModel.flushSummaryEdits()
        }

        // 1. Manual save from the Recording menu.
        try check(viewModel.canSaveNotesToFolder, "canSaveNotesToFolder is false")
        // SwiftUI rebuilds the command menus on the next update; allow it a moment.
        var menu = AXDriver.MenuResult.missing("not tried")
        _ = await waitUntil(timeout: 3) {
            menu = AXDriver().performMainMenuItem(["Recording", "Save Notes to Folder"])
            return menu == .performed
        }
        try check(menu == .performed, "Recording → Save Notes to Folder: \(menu)")
        await viewModel.notesSync.waitUntilIdle()
        let noteURL = try require(viewModel.notesSync.noteURL(for: recording.id), "no note recorded for '\(recording.displayName)'")
        let first = try require(try? String(contentsOf: noteURL, encoding: .utf8), "\(noteURL.lastPathComponent) was not written")
        try check(first.hasPrefix("---\ntitle: "), "note lacks YAML front matter")
        try check(first.contains("msr_id: \(recording.id.uuidString)"), "front matter lacks msr_id")
        try check(first.contains("## Summary") && first.contains("## Transcript"), "note lacks Summary/Transcript")
        try check(!first.contains("_No transcript yet._"), "note has no transcript")

        // 2. A summary edit through the editor's autosave updates the note.
        let firstMarker = "- Walkthrough note edit \(Int.random(in: 1_000...9_999))"
        try await editSummary(viewModel, recording: recording, to: originalSummary + "\n" + firstMarker)
        let updated = try String(contentsOf: noteURL, encoding: .utf8)
        try check(updated.contains(firstMarker), "note was not updated after the summary edit")

        // 3. The user edits the note in the folder; the next edit leaves it alone.
        let external = updated + "\nEdited in Obsidian.\n"
        try external.write(to: noteURL, atomically: true, encoding: .utf8)
        let secondMarker = "- Walkthrough second edit \(Int.random(in: 1_000...9_999))"
        try await editSummary(viewModel, recording: recording, to: originalSummary + "\n" + secondMarker)
        let after = try String(contentsOf: noteURL, encoding: .utf8)
        try check(after == external, "the externally edited note was overwritten")
        let copyURL = folder.appendingPathComponent(NotesFileNameTemplate.conflictFileName(for: noteURL.lastPathComponent))
        let copy = try require(try? String(contentsOf: copyURL, encoding: .utf8), "no '\(copyURL.lastPathComponent)' was written")
        try check(copy.contains(secondMarker), "conflict copy lacks the latest summary")

        // 4. "Save All Existing Notes…" (the action behind its confirmation).
        let eligible = viewModel.notesSyncEligibleRecordings.count
        try check(eligible >= 1, "no recording is eligible for Save All")
        viewModel.saveAllNotesToFolder()
        await viewModel.notesSync.waitUntilIdle()
        try check(viewModel.notesSync.bulkProgress == nil, "Save All did not finish")
        try check(viewModel.statusMessage.hasPrefix("Saved notes for"), "status after Save All: '\(viewModel.statusMessage)'")
        try check((try? String(contentsOf: noteURL, encoding: .utf8)) == external, "Save All overwrote the externally edited note")

        // The fixture summary is restored through the user-edit path, byte for byte.
        restoreSummary?()
        restoreSummary = nil
        try check((try? String(contentsOf: recording.summaryURL, encoding: .utf8)) == originalSummaryOnDisk,
                  "the fixture summary on disk was not restored")
        return "Save Notes to Folder → \(noteURL.lastPathComponent) (front matter + transcript); summary edit → note updated; "
            + "external edit kept, update in '\(copyURL.lastPathComponent)'; Save All (\(eligible)) → '\(viewModel.statusMessage)'"
    }

    /// Types `text` into the summary the way the editor does (autosave), then
    /// waits for the summary file and the debounced note write.
    private static func editSummary(_ viewModel: AppViewModel, recording: RecordingItem, to text: String) async throws {
        // The editor binding's path: dirty-tracked, then autosaved.
        viewModel.summaryText = text
        viewModel.userEditedSummary()
        let saved = await waitUntil(timeout: 5) {
            ((try? String(contentsOf: recording.summaryURL, encoding: .utf8)) ?? "") == text
        }
        if !saved { viewModel.flushSummaryEdits() }
        try check(((try? String(contentsOf: recording.summaryURL, encoding: .utf8)) ?? "") == text, "summary edit was not saved")
        await viewModel.notesSync.waitUntilIdle()
    }

    private static func waitUntil(timeout: TimeInterval, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return true
    }

    private static func check(_ condition: Bool, _ detail: @autoclosure () -> String) throws {
        if !condition { throw Failure(detail: detail()) }
    }

    private static func require<T>(_ value: T?, _ detail: @autoclosure () -> String) throws -> T {
        guard let value else { throw Failure(detail: detail()) }
        return value
    }
}
