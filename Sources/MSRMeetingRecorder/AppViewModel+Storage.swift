import Foundation
import MSRCore

/// Storage management (issue #11): recording sizes, "Delete Audio, Keep
/// Notes", and the optional retention rule. State lives in `StorageController`
/// (`storage`); every destructive step is explicit and confirmed.
extension AppViewModel {
    // MARK: Sizes

    /// Bytes on disk of `recording`, from the facts of the last library load
    /// (never touches the disk); `nil` before the first load.
    func storageFacts(for recording: RecordingItem) -> RecordingStorageFacts? {
        recordingRowFacts[recording.id]?.storage
    }

    /// Audio plus sidecars, for the size sort (0 when unknown).
    func storageBytes(for recording: RecordingItem) -> Int64 {
        storageFacts(for: recording)?.totalBytes ?? 0
    }

    /// "12.3 MB" for rows and the detail subtitle; `nil` while unknown.
    func recordingSizeText(for recording: RecordingItem) -> String? {
        guard let bytes = storageFacts(for: recording)?.totalBytes, bytes > 0 else { return nil }
        return StorageController.formatBytes(bytes)
    }

    /// Library total, audio total and recording count (Settings → Storage),
    /// summed from the in-memory facts.
    var libraryStorageTotals: (total: Int64, audio: Int64, count: Int) {
        var total: Int64 = 0
        var audio: Int64 = 0
        for recording in recordings {
            guard let facts = recordingRowFacts[recording.id]?.storage else { continue }
            total += facts.totalBytes
            audio += facts.audioBytes
        }
        return (total, audio, recordings.count)
    }

    /// Reads the free space of the recordings volume off the main actor.
    func refreshFreeSpace() {
        let folder = recordingsFolderURL
        let storage = self.storage
        Task {
            let bytes = await Task.detached(priority: .utility) { StorageController.availableCapacity(of: folder) }.value
            storage.freeBytes = bytes
        }
    }

    // MARK: Recordings without audio

    /// "Audio was removed on <date>; transcript and notes are kept."
    func audioRemovedMessage(for recording: RecordingItem) -> String {
        let date = recording.metadata.audioRemovedAt?.formatted(date: .abbreviated, time: .shortened) ?? ""
        return L("Audio was removed on %@; transcript and notes are kept.", date)
    }

    /// Transcribe, re-transcribe and transcribe-range need the audio.
    var canTranscribeSelection: Bool {
        canRunPrimaryAction && selectedRecording?.hasAudio == true
    }

    /// The next-step button: Summarize/Copy still work without audio.
    var canRunPrimaryButton: Bool {
        guard canRunPrimaryAction else { return false }
        return primaryAction != .transcribe || selectedRecording?.hasAudio != false
    }

    /// Why transcription is unavailable for the selection (`nil`: it is available).
    var transcribeUnavailableReason: String? {
        guard let selectedRecording, !selectedRecording.hasAudio else { return nil }
        return audioRemovedMessage(for: selectedRecording)
    }

    /// The waveform cache was written for `recording`: record the write as
    /// the app's own and refresh the recording's sizes.
    func noteWaveformStored(for recording: RecordingItem) {
        guard let current = recordings.first(where: { $0.id == recording.id }) else {
            return
        }
        applyWaveformCacheWrite(current)
    }

    // MARK: Delete Audio, Keep Notes

    /// Why the audio of `recording` cannot be removed right now (`nil`: it can).
    /// From memory by default (menus and buttons render with it); actions pass
    /// `readingDisk: true` to also consult the job files on disk.
    func audioRemovalBlockReason(for recording: RecordingItem, readingDisk: Bool = false) -> String? {
        guard canMutateRecordingLibrary else { return L("Finish the current recording task first.") }
        guard recording.hasAudio else { return audioRemovedMessage(for: recording) }
        let hasTranscriptText: Bool
        if recording.id == selectedRecording?.id {
            hasTranscriptText = hasTranscript
        } else {
            hasTranscriptText = (storageFacts(for: recording)?.transcriptBytes ?? 0) > 0
        }
        guard hasTranscriptText else {
            return L("The audio can only be removed from a recording that has a transcript.")
        }
        let pending: Bool = readingDisk
            ? hasPendingTranscriptionReadingDiskIfNeeded(for: recording.id)
            : hasPendingTranscriptionInMemory(for: recording.id)
        if pending {
            return L("Wait for the transcription to finish (or cancel it) before removing the audio.")
        }
        if summarizingRecordingIDs.contains(recording.id) {
            return L("Wait for the summary to finish before removing the audio.")
        }
        return nil
    }

    var canDeleteAudioOfSelection: Bool {
        guard let selectedRecording else { return false }
        return audioRemovalBlockReason(for: selectedRecording) == nil
    }

    /// "Delete Audio, Keep Notes…": asks for confirmation (`storage.pendingAudioRemoval`),
    /// or says in the status bar why it is not possible.
    func requestDeleteAudio(_ recording: RecordingItem? = nil) {
        guard let target = recording ?? selectedRecording else { return }
        if let reason = audioRemovalBlockReason(for: target, readingDisk: true) {
            statusMessage = reason
            return
        }
        storage.pendingAudioRemoval = target
    }

    func cancelDeleteAudio() {
        storage.pendingAudioRemoval = nil
    }

    func deleteAudioTitle(for recording: RecordingItem) -> String {
        L("Delete the audio of “%@”?", recording.displayName)
    }

    func deleteAudioMessage(for recording: RecordingItem) -> String {
        let bytes = storageFacts(for: recording)?.audioBytes ?? 0
        return L("This frees %@. The transcript, summary and notes are kept, but the audio cannot be played, trimmed or transcribed again. This cannot be undone.", StorageController.formatBytes(bytes))
    }

    /// The confirmed removal of `storage.pendingAudioRemoval`.
    func confirmDeleteAudio() {
        guard let target = storage.pendingAudioRemoval else { return }
        storage.pendingAudioRemoval = nil
        if let reason = audioRemovalBlockReason(for: target, readingDisk: true) {
            reportLibraryOutcome(.failure(reason))
            return
        }
        let freed = storageFacts(for: target)?.audioBytes ?? 0
        do {
            let updated = try removeAudio(of: target)
            dropTranscriptionJobs(of: [updated.id])
            reportLibraryOutcome(.success(L("Audio removed")))
            activityNotice = ActivityNotice(
                severity: .success,
                message: L("Removed the audio of “%@” (%@ freed). The transcript and notes are kept.", updated.displayName, StorageController.formatBytes(freed))
            )
        } catch {
            reportLibraryOutcome(.failure(error.localizedDescription))
        }
    }

    /// Removes the audio (no confirmation: callers confirm first) and puts
    /// the updated recording into the in-memory library.
    @discardableResult
    func removeAudio(of recording: RecordingItem) throws -> RecordingItem {
        let isSelected = recording.id == selectedRecording?.id
        if isSelected {
            flushPendingEdits()
            stopPlayback()
        }
        let updated = try library().deleteAudioKeepingNotes(recording)
        applyUpdatedRecording(updated, ownWrites: [updated.metadataURL, updated.audioURL, updated.waveformURL])
        if selectedRecording?.id == updated.id {
            // Drops the player (it still had the file open) and the waveform.
            preparePlayback(for: updated)
            loadSelectedSidecars()
        }
        if storage.freeBytes != nil { refreshFreeSpace() }
        return updated
    }

    /// A recording without audio can never be transcribed again: its job
    /// files (a failed one would show "Needs retry" forever) are deleted and
    /// the jobs reloaded, off the main actor, as `delete` does.
    func dropTranscriptionJobs(of recordingIDs: [UUID]) {
        guard !recordingIDs.isEmpty else { return }
        let jobsFolder = recordingsFolderURL
        Task {
            await refreshLibrary(beforeLoad: {
                let store = TranscriptionJobStore(folderURL: jobsFolder)
                for id in recordingIDs { try? store.delete(recordingID: id) }
            })
        }
    }

    // MARK: Retention rule

    /// Runs a pass now if one is due, then checks hourly while the app runs
    /// (a pass itself runs at most once a day). Called once after bootstrap.
    func startAudioRetentionSchedule() {
        storage.persistenceSuspended = settingsPersistenceSuspended
        runAudioRetentionPass()
        storage.dailyTask?.cancel()
        storage.dailyTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3_600))
                guard !Task.isCancelled, let self else { return }
                self.runAudioRetentionPass()
            }
        }
    }

    /// Recordings a pass must leave alone right now: the selection while it
    /// plays or has unsaved edits, and any recording being summarized.
    var audioRetentionExcludedIDs: Set<UUID> {
        var excluded = summarizingRecordingIDs
        if let id = selectedRecording?.id, playback.isPlaying || hasUnsavedEdits {
            excluded.insert(id)
        }
        return excluded
    }

    /// Computes the retention candidates and shows the notice. Never removes
    /// anything. Skipped when the rule is off, during a session transition
    /// (start, pause, save, recovery), or (unless `force`) when a pass ran
    /// less than a day ago. Returns the candidates when it ran.
    @discardableResult
    func runAudioRetentionPass(force: Bool = false, now: Date = Date()) -> [AudioRetentionCandidate]? {
        guard let days = settings.audioRetentionDays, days > 0 else {
            storage.retentionNotice = nil
            return nil
        }
        guard !workflowState.isBusy else { return nil }
        guard force || AudioRetention.isPassDue(lastPass: storage.lastRetentionPass, now: now) else { return nil }
        storage.lastRetentionPass = now
        let candidates = AudioRetention.candidates(
            recordings: recordings,
            facts: recordingRowFacts.mapValues(\.storage),
            jobs: transcriptionJobs,
            excluded: audioRetentionExcludedIDs,
            now: now,
            days: days
        )
        storage.retentionNotice = candidates.isEmpty ? nil : AudioRetentionNotice(candidates: candidates, days: days)
        return candidates
    }

    func retentionNoticeText(_ notice: AudioRetentionNotice) -> String {
        let size = StorageController.formatBytes(notice.totalBytes)
        if notice.candidates.count == 1 {
            return L("1 recording (%@) is older than %d days.", size, notice.days)
        }
        return L("%d recordings (%@) are older than %d days.", notice.candidates.count, size, notice.days)
    }

    func dismissRetentionNotice() {
        storage.retentionNotice = nil
    }

    func openRetentionReview() {
        guard let notice = storage.retentionNotice else { return }
        storage.retentionReview = AudioRetentionReview(
            candidates: notice.candidates,
            days: notice.days,
            selectedIDs: Set(notice.candidates.map(\.id))
        )
    }

    func cancelRetentionReview() {
        storage.retentionReview = nil
    }

    /// "Remove audio" in the review sheet: the only place the retention rule
    /// deletes anything. Each checked recording is checked again (job,
    /// playback, unsaved edits, transcript) and skipped if it no longer qualifies.
    func confirmRetentionReview() {
        guard let review = storage.retentionReview else { return }
        storage.retentionReview = nil
        storage.retentionNotice = nil
        var removed: [UUID] = []
        var skipped = 0
        var freed: Int64 = 0
        let excluded = audioRetentionExcludedIDs
        for candidate in review.candidates where review.selectedIDs.contains(candidate.id) {
            guard let recording = recordings.first(where: { $0.id == candidate.id }),
                  !excluded.contains(recording.id),
                  audioRemovalBlockReason(for: recording, readingDisk: true) == nil else {
                skipped += 1
                continue
            }
            let bytes = storageFacts(for: recording)?.audioBytes ?? candidate.audioBytes
            do {
                try removeAudio(of: recording)
                removed.append(recording.id)
                freed += bytes
            } catch {
                skipped += 1
            }
        }
        dropTranscriptionJobs(of: removed)
        var message = L("Removed the audio of %d recordings (%@ freed). Transcripts and notes are kept.", removed.count, StorageController.formatBytes(freed))
        if skipped > 0 { message += " " + L("%d skipped.", skipped) }
        reportLibraryOutcome(.success(message))
        activityNotice = ActivityNotice(severity: skipped > 0 ? .warning : .success, message: message)
    }
}
