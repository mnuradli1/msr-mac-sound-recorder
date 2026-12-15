import AppKit
import Foundation
import Testing
@testable import MSRCore
@testable import MSRMeetingRecorder
import MSRServices

/// The Notes tab's find controller: debounced off-main matching, Replace All
/// through the transcript autosave path, one-level undo (#14, #15).
@Suite("Transcript find controller", .serialized)
@MainActor
struct TranscriptFindControllerTests {
    private static let clip = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Fixtures/meeting-en.m4a")
    private static let transcript = "[00:00] Adli:\nRapat dimulai. Agenda rapat hari ini.\n\n[00:05] Speaker 2:\nRAPAT selesai jam tiga."

    private let folder: URL

    init() throws {
        _ = NSApplication.shared
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("msr-find-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    private func makeModel() async throws -> (AppViewModel, RecordingItem) {
        let capture = folder.appendingPathComponent("capture-\(UUID().uuidString).m4a")
        try FileManager.default.copyItem(at: Self.clip, to: capture)
        let library = RecordingLibrary(folderURL: folder)
        var recording = try library.finishRecording(
            temporaryAudioURL: capture, requestedName: "Rapat", source: .microphone,
            startedAt: Date(), endedAt: Date().addingTimeInterval(5)
        )
        recording = try library.writeTranscript(Self.transcript, for: recording)
        let model = AppViewModel(recorder: FileReplayRecorder(clipURL: Self.clip), recordingsFolderOverride: folder)
        model.settingsPersistenceSuspended = true
        await model.refreshLibrary()
        model.select(try #require(model.recordings.first { $0.id == recording.id }))
        #expect(model.transcriptText == Self.transcript)
        return (model, recording)
    }

    private func waitUntil(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<100 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(30))
        }
        return condition()
    }

    @Test func sidebarSearchHighlightsThenTheFindBarTakesOver() async throws {
        let (model, _) = try await makeModel()
        defer { try? FileManager.default.removeItem(at: folder) }
        let find = model.transcriptFind
        model.recordingSearchQuery = "rapat"
        #expect(await waitUntil { find.readMatches.count == 3 })
        #expect(find.isActive)
        #expect(find.countText == "1 of 3 matches")
        find.next()
        #expect(find.countText == "2 of 3 matches")
        #expect(find.scrollRequest?.segment == 0)
        find.previous()
        find.previous()
        #expect(find.countText == "3 of 3 matches")
        #expect(find.scrollRequest?.segment == 1)

        find.open(.find)
        find.findText = "rapat"
        find.caseSensitive = true
        #expect(await waitUntil { find.readMatches.count == 1 })
        #expect(find.countText == "1 of 1 matches")
        find.close()
        #expect(await waitUntil { find.readMatches.count == 3 })
        model.recordingSearchQuery = ""
        #expect(await waitUntil { find.readMatches.isEmpty && !find.isActive })
    }

    @Test func replaceAllGoesThroughAutosaveAndCanBeUndone() async throws {
        let (model, recording) = try await makeModel()
        defer { try? FileManager.default.removeItem(at: folder) }
        let find = model.transcriptFind
        find.open(.replace)
        find.isEditMode = true
        find.findText = "rapat"
        find.replaceText = "pertemuan"
        #expect(await waitUntil { find.editRanges.count == 3 })
        #expect(find.canReplace)

        find.replaceAll()
        #expect(await waitUntil { find.lastReplace != nil })
        let expected = "[00:00] Adli:\npertemuan dimulai. Agenda pertemuan hari ini.\n\n[00:05] Speaker 2:\npertemuan selesai jam tiga."
        #expect(model.transcriptText == expected)
        #expect(find.lastReplace?.count == 3)
        #expect(await waitUntil { (try? String(contentsOf: recording.transcriptURL, encoding: .utf8)) == expected })
        // Read mode follows the edited text (untimed segments).
        #expect(model.readModeSegments.map(\.speaker) == ["Adli", "Speaker 2"])

        #expect(find.canUndoReplace)
        find.undoReplace()
        #expect(model.transcriptText == Self.transcript)
        #expect(!find.canUndoReplace)
        #expect(await waitUntil { (try? String(contentsOf: recording.transcriptURL, encoding: .utf8)) == Self.transcript })
    }

    @Test func singleReplaceMovesPastAReplacementThatStillMatches() async throws {
        let (model, _) = try await makeModel()
        defer { try? FileManager.default.removeItem(at: folder) }
        let find = model.transcriptFind
        find.open(.replace)
        find.isEditMode = true
        find.findText = "rapat"
        find.replaceText = "RAPAT"
        #expect(await waitUntil { find.editRanges.count == 3 })
        find.replaceCurrent()
        #expect(await waitUntil { model.transcriptText.hasPrefix("[00:00] Adli:\nRAPAT dimulai. Agenda rapat") && find.currentIndex == 1 })
        find.replaceCurrent()
        #expect(await waitUntil { model.transcriptText.contains("Agenda RAPAT hari") && find.currentIndex == 2 })
        // The third match is already "RAPAT": the text stays, the index still moves on (wraps).
        let before = model.transcriptText
        find.replaceCurrent()
        #expect(await waitUntil { find.currentIndex == 0 && !find.isReplacing })
        #expect(model.transcriptText == before)
        #expect(find.editRanges.count == 3)
    }

    /// 1.5 review, finding 10: the index restarts on a Read/Edit switch, and
    /// Replace re-finds in the live text instead of using stale ranges.
    @Test func replaceUsesLiveMatchesAndModeSwitchResetsTheIndex() async throws {
        let (model, _) = try await makeModel()
        defer { try? FileManager.default.removeItem(at: folder) }
        let find = model.transcriptFind
        find.open(.replace)
        find.isEditMode = true
        find.findText = "rapat"
        find.replaceText = "meeting"
        #expect(await waitUntil { find.editRanges.count == 3 })
        find.next(); find.next()
        #expect(find.currentIndex == 2)
        find.isEditMode = false
        #expect(find.currentIndex == 0)
        find.isEditMode = true
        #expect(find.currentIndex == 0)
        #expect(find.showsTimestampNotice)

        // The text changes and Replace is pressed before the debounced search ran.
        find.next()
        let highlighted = find.editRanges[1]
        model.transcriptText = "Rapat kecil.\n\n" + model.transcriptText
        find.replaceCurrent()
        #expect(!find.isReplacing)
        #expect(model.transcriptText.hasPrefix("Rapat kecil."), "replaced at a stale index")
        #expect(!model.transcriptText.contains("meeting"))
        #expect(find.editRanges.count == 4)
        #expect(find.editRanges[find.currentIndex].lowerBound >= highlighted.lowerBound)
    }

    @Test func replaceAllIsDroppedWhenTheTextChangedMeanwhile() async throws {
        let (model, _) = try await makeModel()
        defer { try? FileManager.default.removeItem(at: folder) }
        let find = model.transcriptFind
        find.open(.replace)
        find.isEditMode = true
        find.findText = "rapat"
        find.replaceText = "x"
        #expect(await waitUntil { find.editRanges.count == 3 })
        find.replaceAll()
        model.transcriptText += " Typed while replacing."
        #expect(await waitUntil { !find.isReplacing })
        #expect(model.transcriptText.hasSuffix("Typed while replacing."))
        #expect(model.transcriptText.contains("Rapat dimulai"))
        #expect(find.lastReplace == nil)
    }

    @Test func speakerLabelFindOffersRenameInstead() async throws {
        let (model, _) = try await makeModel()
        defer { try? FileManager.default.removeItem(at: folder) }
        let find = model.transcriptFind
        find.open(.replace)
        find.findText = "Adli"
        #expect(await waitUntil { find.matchingSpeakerLabel == "Adli" })
        // The label line is not a replaceable match.
        #expect(find.editRanges.isEmpty)
        find.replaceText = "Budi"
        find.renameSpeakerInstead()
        #expect(model.transcriptText.hasPrefix("[00:00] Budi:\n"))
        #expect(model.selectedRecording?.speakerNames["Adli"] == "Budi")
    }
}
