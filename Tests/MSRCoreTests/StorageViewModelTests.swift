import AppKit
import Foundation
import Testing
import MSRCore
import MSRServices
@testable import MSRMeetingRecorder

/// Issue #11 in the view model: recordings without audio, the confirmed
/// "Delete Audio, Keep Notes", sizes in the row facts, and the retention review.
@Suite("Storage management in the view model", .serialized)
@MainActor
struct StorageViewModelTests {
    @Test func confirmedRemovalKeepsTheRowAndRefusesAudioActions() throws {
        let fixture = try StorageModelFixture()
        let item = try fixture.addRecording(name: "Planning", transcript: "Speaker 1:\nWe agreed on the plan.")
        let model = fixture.makeModel()
        model.loadRecordings()
        let loaded = try #require(model.recordings.first { $0.id == item.id })
        model.select(loaded)
        let audioBytes = try #require(model.storageFacts(for: loaded)?.audioBytes)
        #expect(audioBytes > 0)

        model.requestDeleteAudio()
        #expect(model.storage.pendingAudioRemoval?.id == item.id)
        // Nothing happens before the confirmation.
        #expect(FileManager.default.fileExists(atPath: item.audioURL.path))
        #expect(model.deleteAudioMessage(for: loaded).contains(StorageController.formatBytes(audioBytes)))
        model.confirmDeleteAudio()

        #expect(model.storage.pendingAudioRemoval == nil)
        #expect(!FileManager.default.fileExists(atPath: item.audioURL.path))
        let row = try #require(model.recordings.first { $0.id == item.id })
        #expect(!row.hasAudio)
        #expect(model.selectedRecording?.hasAudio == false)
        #expect(model.rowBadges(for: row).contains(.noAudio))
        #expect(model.storageFacts(for: row)?.audioBytes == 0)
        #expect(model.activityNotice?.severity == .success)
        #expect(model.transcriptText.contains("We agreed on the plan."))
        // The app's own writes are absorbed: the folder watcher will not reload.
        #expect(model.libraryFolderSnapshot == LibraryFolderSnapshot.capture(folderURL: fixture.folder))

        // Playback, waveform, trim and transcription are refused with a reason.
        #expect(!model.canPlaySelectedRecording)
        #expect(!model.canTranscribeSelection)
        #expect(model.playbackDuration == 0)
        model.togglePlayback()
        #expect(!model.isPlaying)
        #expect(model.statusMessage == model.audioRemovedMessage(for: row))
        model.statusMessage = ""
        model.transcribeSelectedRange()
        #expect(model.statusMessage == model.audioRemovedMessage(for: row))
        #expect(model.transcriptionJobs.isEmpty)
        model.retryTranscription(recordingID: row.id)
        #expect(model.transcriptionJobs.isEmpty)

        // Export still works.
        model.updateExportPreview()
        #expect(model.exportPreview.contains("We agreed on the plan."))
        let exportURL = fixture.folder.appendingPathComponent("export.md")
        try TranscriptExporter.export(
            MeetingNotesExportInput(recording: row, transcript: model.transcriptText, segments: model.transcriptSegments, summary: model.summaryText),
            format: .markdown,
            to: exportURL
        )
        #expect(try String(contentsOf: exportURL, encoding: .utf8).contains("We agreed on the plan."))

        // A reload (index and full scan) keeps it; re-selecting raises no audio error.
        model.loadRecordings()
        let reloaded = try #require(model.recordings.first { $0.id == item.id })
        #expect(!reloaded.hasAudio)
        model.statusMessage = ""
        model.select(reloaded)
        #expect(!model.statusMessage.contains("Could not load audio"))
        #expect(model.reviewWaveform.isEmpty)
    }

    @Test func removalDropsAFailedJobAndRecoveryLeavesTheRecordingAlone() async throws {
        let fixture = try StorageModelFixture()
        let item = try fixture.addRecording(name: "Failed once", transcript: "Old transcript")
        var job = TranscriptionJob.queue(
            recordingID: item.id, recordingName: item.displayName, audioFileName: item.audioURL.lastPathComponent,
            provider: .elevenLabs, replacingExistingTranscript: true
        )
        job.markFailed("Network down")
        try TranscriptionJobStore(folderURL: fixture.folder).save(job)
        let model = fixture.makeModel()
        model.loadRecordings()
        #expect(model.job(for: item.id)?.status == .failed)
        model.requestDeleteAudio(try #require(model.recordings.first { $0.id == item.id }))
        model.confirmDeleteAudio()
        for _ in 0..<100 where model.job(for: item.id) != nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(model.job(for: item.id) == nil)
        #expect(!model.hasFailedTranscriptions)

        // The interrupted-recording pass finds nothing to do and changes nothing.
        let before = try #require(LibraryFolderSnapshot.capture(folderURL: fixture.folder))
        let results = try await RecordingRecoveryService(folderURL: fixture.folder).recoverInterruptedRecordings()
        #expect(results.isEmpty)
        #expect(LibraryFolderSnapshot.capture(folderURL: fixture.folder) == before)
        let reloaded = try RecordingLibrary(folderURL: fixture.folder).loadRecordings()
        #expect(reloaded.first { $0.id == item.id }?.hasAudio == false)
    }

    @Test func removalIsRefusedWithoutATranscript() throws {
        let fixture = try StorageModelFixture()
        let item = try fixture.addRecording(name: "Empty", transcript: nil)
        let model = fixture.makeModel()
        model.loadRecordings()
        model.select(try #require(model.recordings.first { $0.id == item.id }))
        #expect(!model.canDeleteAudioOfSelection)
        model.requestDeleteAudio()
        #expect(model.storage.pendingAudioRemoval == nil)
        #expect(model.statusMessage == "The audio can only be removed from a recording that has a transcript.")
        #expect(FileManager.default.fileExists(atPath: item.audioURL.path))
    }

    @Test func rowFactSizesMatchTheFilesAndSortBySize() throws {
        let fixture = try StorageModelFixture()
        let small = try fixture.addRecording(name: "Small", transcript: "Hi", audioBytes: 1_000)
        let large = try fixture.addRecording(name: "Large", transcript: "Hello", audioBytes: 50_000)
        let model = fixture.makeModel()
        model.loadRecordings()
        for item in [small, large] {
            let expected = fixture.bytesOnDisk(of: item)
            #expect(model.storageFacts(for: item)?.totalBytes == expected)
            #expect(model.recordingSizeText(for: item) == StorageController.formatBytes(expected))
        }
        let totals = model.libraryStorageTotals
        #expect(totals.count == 2)
        #expect(totals.audio == 51_000)
        #expect(totals.total == fixture.bytesOnDisk(of: small) + fixture.bytesOnDisk(of: large))
        model.settings.sortOrder = .sizeLargest
        #expect(model.filteredRecordings.map(\.displayName) == ["Large", "Small"])
        model.settings.sortOrder = .sizeSmallest
        #expect(model.filteredRecordings.map(\.displayName) == ["Small", "Large"])
    }

    @Test func retentionPassOnlyProposesAndTheReviewRemoves() throws {
        let fixture = try StorageModelFixture()
        let old = try fixture.addRecording(name: "Old", transcript: "Old notes", endedDaysAgo: 120)
        let oldNoTranscript = try fixture.addRecording(name: "Old bare", transcript: nil, endedDaysAgo: 120)
        let recent = try fixture.addRecording(name: "Recent", transcript: "New notes", endedDaysAgo: 3)
        let model = fixture.makeModel()
        model.storage.persistenceSuspended = true
        model.loadRecordings()

        // Off by default: nothing is proposed.
        #expect(model.settings.audioRetentionDays == nil)
        #expect(model.runAudioRetentionPass(force: true) == nil)
        #expect(model.storage.retentionNotice == nil)

        model.settings.audioRetentionDays = 30
        let candidates = try #require(model.runAudioRetentionPass(force: true))
        #expect(candidates.map(\.id) == [old.id])
        #expect(model.storage.retentionNotice?.candidates.count == 1)
        // A second pass the same day does not run.
        #expect(model.runAudioRetentionPass() == nil)
        // Nothing was removed by the pass.
        for item in [old, oldNoTranscript, recent] {
            #expect(FileManager.default.fileExists(atPath: item.audioURL.path))
        }

        model.openRetentionReview()
        #expect(model.storage.retentionReview?.selectedIDs == [old.id])
        model.confirmRetentionReview()
        #expect(model.storage.retentionReview == nil)
        #expect(model.storage.retentionNotice == nil)
        #expect(!FileManager.default.fileExists(atPath: old.audioURL.path))
        #expect(FileManager.default.fileExists(atPath: old.transcriptURL.path))
        #expect(FileManager.default.fileExists(atPath: oldNoTranscript.audioURL.path))
        #expect(FileManager.default.fileExists(atPath: recent.audioURL.path))
        #expect(model.recordings.first { $0.id == old.id }?.hasAudio == false)
    }

    @Test func reviewSkipsARecordingThatStartedPlayingOrHasAJob() throws {
        let fixture = try StorageModelFixture()
        let old = try fixture.addRecording(name: "Old", transcript: "Old notes", endedDaysAgo: 120)
        let model = fixture.makeModel()
        model.storage.persistenceSuspended = true
        model.loadRecordings()
        model.settings.audioRetentionDays = 30
        model.runAudioRetentionPass(force: true)
        model.openRetentionReview()
        // A transcription was queued after the review opened.
        let job = TranscriptionJob.queue(
            recordingID: old.id, recordingName: old.displayName, audioFileName: old.audioURL.lastPathComponent,
            provider: .elevenLabs, replacingExistingTranscript: true
        )
        try TranscriptionJobStore(folderURL: fixture.folder).save(job)
        model.loadRecordings()
        model.confirmRetentionReview()
        #expect(FileManager.default.fileExists(atPath: old.audioURL.path))
        #expect(model.activityNotice?.severity == .warning)
    }
}

@MainActor
private final class StorageModelFixture {
    static let clip = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Fixtures/meeting-en.m4a")
    let folder: URL

    init() throws {
        _ = NSApplication.shared
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("msr-storage-vm-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    func makeModel() -> AppViewModel {
        let model = AppViewModel(recorder: FileReplayRecorder(clipURL: Self.clip), recordingsFolderOverride: folder)
        model.settingsPersistenceSuspended = true
        model.playbackMuted = true
        return model
    }

    /// A recording with the real clip as audio (or `audioBytes` of filler).
    func addRecording(name: String, transcript: String?, audioBytes: Int? = nil, endedDaysAgo: Double = 0) throws -> RecordingItem {
        let capture = folder.appendingPathComponent("capture-\(UUID().uuidString).m4a")
        if let audioBytes {
            try Data(repeating: 1, count: audioBytes).write(to: capture)
        } else {
            try FileManager.default.copyItem(at: Self.clip, to: capture)
        }
        let ended = Date().addingTimeInterval(-endedDaysAgo * 86_400)
        let library = RecordingLibrary(folderURL: folder)
        let item = try library.finishRecording(
            temporaryAudioURL: capture, requestedName: name, source: .microphone,
            startedAt: ended.addingTimeInterval(-5), endedAt: ended
        )
        if let transcript { try library.writeTranscript(transcript, for: item) }
        return item
    }

    func bytesOnDisk(of item: RecordingItem) -> Int64 {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.filter { $0.hasPrefix(item.storageBaseName) }.reduce(Int64(0)) { total, name in
            let size = (try? FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent(name).path))?[.size] as? Int64
            return total + (size ?? 0)
        }
    }
}
