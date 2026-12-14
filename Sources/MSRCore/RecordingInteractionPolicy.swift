import Foundation

public enum RecordingInteractionPolicy {
    /// Browsing the library (selection, search, sort, tabs, reading and
    /// editing notes) is always allowed, including during a recording
    /// session (1.4B): meetings last hours and the app must stay usable.
    public static func canSelectHistory(during state: RecordingWorkflowState) -> Bool {
        true
    }

    /// Recovery would treat the active session's capture files as orphans, so
    /// it never runs while a session is starting, running, paused or saving.
    public static func canRecoverInterruptedRecordings(during state: RecordingWorkflowState) -> Bool {
        !state.isBusy && !state.isRecording && !state.isPaused
    }

    /// Rename, delete and import of other recordings, transcription and
    /// summaries are allowed during a session; only a recovery pass (which
    /// publishes recordings itself) holds them back.
    public static func canMutateRecordingLibrary(during state: RecordingWorkflowState) -> Bool {
        !state.isRecovering
    }

    /// Playback is allowed during a session: system-audio capture excludes
    /// this app's own audio (`excludesCurrentProcessAudio`); the microphone
    /// can still hear the speakers, which the app points out once.
    public static func canPlayBack(during state: RecordingWorkflowState) -> Bool {
        true
    }

    /// The capture configuration (source picker, recordings folder,
    /// microphone device) is fixed from the start of a session until it is
    /// saved; a change applies to the next recording.
    public static func canChangeCaptureConfiguration(during state: RecordingWorkflowState) -> Bool {
        state.lockedSource == nil && !state.isBusy
    }

    public static func shouldApplyAsyncResult(targetID: UUID, selectedID: UUID?) -> Bool {
        targetID == selectedID
    }

    /// Whether a just-finished recording should be queued for transcription
    /// automatically.
    ///
    /// Returns `false` when the confidence report is shorter than
    /// `minimumDurationSeconds`, or has an `.error`-severity issue saying the
    /// audio is empty, silent or too short (`.emptyAudio`, `.silentAudio`,
    /// `.tooShort`). Warnings never block, so quiet but real meetings are still
    /// transcribed. Returns `true` when there is no report (analysis failed or
    /// was skipped): the user opted in, and a failed analysis is not evidence
    /// the audio is unusable.
    public static func shouldAutoTranscribe(
        report: RecordingConfidenceReport?,
        minimumDurationSeconds: TimeInterval = 3
    ) -> Bool {
        guard let report else { return true }
        guard report.durationSeconds >= minimumDurationSeconds else { return false }
        let blockingKinds: Set<RecordingConfidenceIssueKind> = [.emptyAudio, .silentAudio, .tooShort]
        return !report.issues.contains { $0.severity == .error && blockingKinds.contains($0.kind) }
    }
}
