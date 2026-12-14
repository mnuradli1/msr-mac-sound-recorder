import AppKit
import Foundation
import MSRCore

/// Walkthrough step 15: find in the transcript (#14) and find & replace (#15).
extension UIWalkthrough {
    func findAndHighlight() async throws -> String {
        let recording = try require(
            viewModel.filteredRecordings.first { FileManager.default.fileExists(atPath: $0.transcriptSegmentsURL.path) },
            "no fixture recording has transcript segments"
        )
        if viewModel.selectedRecording?.id != recording.id {
            _ = try await select(recording)
        }
        let window = try require(mainWindow(), "no main window")
        let find = viewModel.transcriptFind
        let onDisk = try String(contentsOf: recording.transcriptURL, encoding: .utf8)
        let original = viewModel.transcriptText
        try check(original == onDisk, "transcriptText differs from the transcript on disk before the step")

        let term = "release"
        let marker = "Wtmarkerzz"
        // Counted independently of the matcher: the fixture has the word in lower case only.
        let expected = original.components(separatedBy: term).count - 1
        try check(expected >= 2, "the fixture transcript has \(expected) '\(term)', expected at least 2")
        try check(!original.localizedCaseInsensitiveContains(marker), "the marker is already in the transcript")
        let shortcuts = Self.menuItems(withKeyEquivalents: ["f", "F", "g", "G"])

        // Find (Read mode): menu → field → count → next.
        try check(ax.performMainMenuItem(["Recording", "Find in Transcript…"]) == .performed, "Recording → Find in Transcript… not performed")
        let field = try require(await ax.waitFor(AXDriver.Query(identifier: "msr.notes.find.field"), timeout: 3),
                                "find field (msr.notes.find.field) not in AX tree")
        let typed = try require(
            await ax.setText(term, on: field, in: window) { find.findText == term },
            "could not type into the find field (\(ax.lastTextFailure))"
        )
        let first = "1 of \(expected) matches"
        try check(await ax.waitFor(AXDriver.Query(identifier: "msr.notes.find.count", exactText: first), timeout: 3) != nil,
                  "count did not read '\(first)' (controller: \(find.readMatches.count) read matches, text '\(find.countText ?? "nil")')")
        try check(!find.isEditMode, "find opened in Edit mode")
        try check(ax.performMainMenuItem(["Recording", "Find Next Match"]) == .performed, "Recording → Find Next Match not performed")
        let second = "2 of \(expected) matches"
        try check(await ax.waitFor(AXDriver.Query(identifier: "msr.notes.find.count", exactText: second), timeout: 2) != nil,
                  "count did not read '\(second)' after Find Next Match (index \(find.currentIndex))")

        // Find & replace (Edit mode): Replace All with a marker word.
        try check(ax.performMainMenuItem(["Recording", "Find and Replace in Transcript…"]) == .performed,
                  "Recording → Find and Replace in Transcript… not performed")
        try check(await ax.waitUntil(timeout: 2) { find.isEditMode }, "Find and Replace did not switch to Edit text")
        try await replaceAll(term: term, with: marker, expected: expected, in: window)
        try check(await ax.waitUntil(timeout: 2) { self.viewModel.transcriptText == original.replacingOccurrences(of: term, with: marker) },
                  "transcriptText after Replace All is not the fixture text with '\(term)' → '\(marker)'")
        try check(find.lastReplace?.count == expected, "Replace All replaced \(find.lastReplace?.count ?? 0), expected \(expected)")
        let replacedText = viewModel.transcriptText
        try check(await ax.waitUntil(timeout: 4) { (try? String(contentsOf: recording.transcriptURL, encoding: .utf8)) == replacedText },
                  "the transcript on disk did not change after Replace All (autosave)")
        let speakerLines = TranscriptMatcher.speakerLabelLineRanges(in: replacedText).count

        // Undo in the editor (what ⌘Z does) takes the whole Replace All back in one step.
        let editor = try require(TranscriptEditorLocator.editor(holding: replacedText), "no transcript editor holding the replaced text")
        let undoManager = try require(editor.undoManager, "the transcript editor has no undo manager")
        try check(undoManager.canUndo, "nothing to undo in the transcript editor after Replace All")
        let undoName = undoManager.undoMenuItemTitle
        undoManager.undo()
        try check(await ax.waitUntil(timeout: 2) { self.viewModel.transcriptText == original },
                  "editor undo ('\(undoName)') did not restore the transcript in one step")
        try check(await ax.waitUntil(timeout: 4) { (try? String(contentsOf: recording.transcriptURL, encoding: .utf8)) == onDisk },
                  "the transcript on disk was not restored after the editor undo")
        try await replaceAll(term: term, with: marker, expected: expected, in: window)
        try check(await ax.waitUntil(timeout: 2) { self.viewModel.transcriptText == replacedText }, "second Replace All differs from the first")

        // Replace back, restoring the fixture text on disk.
        try await replaceAll(term: marker, with: term, expected: expected, in: window)
        try check(await ax.waitUntil(timeout: 2) { self.viewModel.transcriptText == original }, "transcriptText not restored")
        try check(await ax.waitUntil(timeout: 4) { (try? String(contentsOf: recording.transcriptURL, encoding: .utf8)) == onDisk },
                  "the transcript on disk was not restored byte for byte")

        // Esc (Recording → Close Find Bar) closes the bar.
        try check(ax.performMainMenuItem(["Recording", "Close Find Bar"]) == .performed, "Recording → Close Find Bar not performed")
        try check(await ax.waitForAbsence(AXDriver.Query(identifier: "msr.notes.find.field"), timeout: 2), "find bar still open")
        return "find '\(term)' via \(typed.prefix(8)) → '\(first)', Find Next → '\(second)'; "
            + "Replace All (\(expected)) → '\(marker)' in transcriptText and on disk, \(speakerLines) speaker lines kept; "
            + "editor '\(undoName)' restored it in one step (disk too); "
            + "replaced back byte-identical; Close Find Bar. ⌘F/⌘G items: \(shortcuts)"
    }

    private func replaceAll(term: String, with replacement: String, expected: Int, in window: NSWindow) async throws {
        let find = viewModel.transcriptFind
        let field = try require(await ax.waitFor(AXDriver.Query(identifier: "msr.notes.find.field"), timeout: 2), "find field gone")
        _ = try require(await ax.setText(term, on: field, in: window) { find.findText == term },
                        "could not set the find field to '\(term)' (\(ax.lastTextFailure))")
        let replaceField = try require(await ax.waitFor(AXDriver.Query(identifier: "msr.notes.find.replaceField"), timeout: 3),
                                       "replace field (msr.notes.find.replaceField) not in AX tree")
        _ = try require(await ax.setText(replacement, on: replaceField, in: window) { find.replaceText == replacement },
                        "could not set the replace field to '\(replacement)' (\(ax.lastTextFailure))")
        let label = "Replace All (\(expected))"
        let button = try require(
            await ax.waitFor(AXDriver.Query(identifier: "msr.notes.find.replaceAll", exactText: label), timeout: 3),
            "no '\(label)' button (edit matches: \(find.editRanges.count))"
        )
        try check(await ax.press(button), "AXPress on \(label) failed")
    }

    /// Main-menu items with these key equivalents ("Menu › Item ⌘key"), to spot clashes.
    private static func menuItems(withKeyEquivalents keys: Set<String>) -> String {
        var found: [String] = []
        func visit(_ menu: NSMenu, path: String) {
            for item in menu.items {
                if keys.contains(item.keyEquivalent) {
                    found.append("\(path) › \(item.title) \(item.keyEquivalentModifierMask.rawValue)+\(item.keyEquivalent)")
                }
                if let submenu = item.submenu { visit(submenu, path: path.isEmpty ? item.title : "\(path) › \(item.title)") }
            }
        }
        if let menu = NSApp.mainMenu { visit(menu, path: "") }
        return found.joined(separator: "; ")
    }
}
