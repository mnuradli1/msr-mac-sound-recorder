import Foundation

/// How many bytes one recording takes on disk, computed from a folder listing
/// the library load already took (no extra `stat` per file).
public struct RecordingStorageFacts: Equatable, Sendable {
    /// The audio file alone; 0 when it is missing or was removed.
    public var audioBytes: Int64
    /// The audio plus every sidecar (`sidecarFileNames(for:)`).
    public var totalBytes: Int64
    /// The transcript text file (0 when there is none); a cheap "has a
    /// non-empty transcript" signal for retention. The library re-checks the
    /// text itself before it removes any audio.
    public var transcriptBytes: Int64

    public static let zero = RecordingStorageFacts(audioBytes: 0, totalBytes: 0, transcriptBytes: 0)

    public init(audioBytes: Int64, totalBytes: Int64, transcriptBytes: Int64) {
        self.audioBytes = audioBytes
        self.totalBytes = totalBytes
        self.transcriptBytes = transcriptBytes
    }

    /// Every file of `recording` counted in `totalBytes`: the audio, the
    /// metadata, transcript, segments, summary and waveform cache, each with
    /// its `DurableFile` backup (`.bak`). These are exactly the files a
    /// delete removes.
    public static func fileNames(for recording: RecordingItem) -> [String] {
        let primary = [
            recording.audioURL, recording.metadataURL, recording.transcriptURL,
            recording.transcriptSegmentsURL, recording.summaryURL, recording.waveformURL
        ]
        return primary.flatMap { [$0.lastPathComponent, DurableFile.backupURL(for: $0).lastPathComponent] }
    }

    /// The facts of `recording`, given the size of a file in its folder by
    /// name (`nil`: no such file). An audio-removed recording counts 0 audio
    /// bytes even if a stray file is still there.
    public static func make(for recording: RecordingItem, sizeOf: (String) -> Int64?) -> RecordingStorageFacts {
        let audioName = recording.audioURL.lastPathComponent
        let audio: Int64 = recording.hasAudio ? max(0, sizeOf(audioName) ?? 0) : 0
        var total: Int64 = 0
        for name in fileNames(for: recording) where name != audioName {
            total += max(0, sizeOf(name) ?? 0)
        }
        let transcript: Int64 = max(0, sizeOf(recording.transcriptURL.lastPathComponent) ?? 0)
        return RecordingStorageFacts(audioBytes: audio, totalBytes: total + audio, transcriptBytes: transcript)
    }
}

/// A recording the retention rule would remove the audio of (after review).
public struct AudioRetentionCandidate: Equatable, Identifiable, Sendable {
    public var id: UUID
    public var displayName: String
    /// The date the age is counted from (`AudioRetention.ageReference(for:)`).
    public var since: Date
    public var audioBytes: Int64

    public init(id: UUID, displayName: String, since: Date, audioBytes: Int64) {
        self.id = id
        self.displayName = displayName
        self.since = since
        self.audioBytes = audioBytes
    }
}

/// The optional audio retention rule (`AppSettings.audioRetentionDays`).
/// It only ever proposes candidates; the user reviews them and removes the
/// audio explicitly ("Remove audio"), via `deleteAudioKeepingNotes`.
public enum AudioRetention {
    /// The choices offered in Settings besides Off (`nil`).
    public static let dayChoices: [Int] = [30, 90, 180, 365]

    /// When the recording's age starts: the import date for imported files
    /// (an old file imported yesterday is one day old here), else the end of
    /// the recording.
    public static func ageReference(for recording: RecordingItem) -> Date {
        recording.metadata.importedAt ?? recording.endedAt
    }

    /// Recordings whose audio the rule would remove, oldest first.
    ///
    /// A recording qualifies only when ALL hold: it still has its audio
    /// (`hasAudio`, more than 0 audio bytes in `facts`); its transcript file
    /// is non-empty (`facts.transcriptBytes > 0`); it is at least `days` old
    /// (`ageReference(for:)` at or before `now - days`); it is not in
    /// `excluded` (selected with unsaved edits, playing); and it has no
    /// queued or running transcription job. A recording without facts is
    /// skipped. `days <= 0` returns nothing.
    public static func candidates(
        recordings: [RecordingItem],
        facts: [UUID: RecordingStorageFacts],
        jobs: [TranscriptionJob],
        excluded: Set<UUID> = [],
        now: Date,
        days: Int
    ) -> [AudioRetentionCandidate] {
        guard days > 0 else { return [] }
        let cutoff = now.addingTimeInterval(-TimeInterval(days) * 86_400)
        var busy = Set<UUID>()
        for job in jobs where job.status == .queued || job.status == .running {
            busy.insert(job.recordingID)
        }
        var result: [AudioRetentionCandidate] = []
        for recording in recordings {
            guard recording.hasAudio,
                  !excluded.contains(recording.id),
                  !busy.contains(recording.id),
                  let fact = facts[recording.id],
                  fact.audioBytes > 0,
                  fact.transcriptBytes > 0 else { continue }
            let since = ageReference(for: recording)
            guard since <= cutoff else { continue }
            result.append(AudioRetentionCandidate(
                id: recording.id,
                displayName: recording.displayName,
                since: since,
                audioBytes: fact.audioBytes
            ))
        }
        return result.sorted { $0.since < $1.since }
    }

    /// Whether a pass is due: never ran, or the last one was at least a day ago.
    public static func isPassDue(lastPass: Date?, now: Date) -> Bool {
        guard let lastPass else { return true }
        return now.timeIntervalSince(lastPass) >= 86_400 || now < lastPass
    }
}
