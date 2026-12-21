import Foundation

public enum TranscriptionJobStatus: String, Codable, Equatable, Sendable {
    case queued
    case running
    case completed
    case failed
    case cancelled
}

/// Why a transcription job was queued.
public enum TranscriptionJobOrigin: String, Codable, Sendable {
    /// The user asked for it (Transcribe / Re-transcribe).
    case manual
    /// Queued by auto-transcribe right after a recording finished.
    case automatic
}

public struct TranscriptionJob: Codable, Equatable, Sendable {
    public var id: UUID
    public var recordingID: UUID
    public var recordingName: String
    public var audioFileName: String
    public var provider: AIProvider
    public var status: TranscriptionJobStatus
    public var attemptCount: Int
    public var startedAt: Date
    public var queuedAt: Date
    public var updatedAt: Date
    public var completedAt: Date?
    public var transcriptFileName: String?
    public var errorMessage: String?
    public var replacingExistingTranscript: Bool
    public var trimStartSeconds: TimeInterval?
    public var trimEndSeconds: TimeInterval?
    public var transcriptContentSHA256: String?
    public var publicationStartedAt: Date?
    public var usedUncompressedAudioFallback: Bool
    public var audioPreparationWarning: String?
    /// Who queued the job. Jobs saved before this field existed decode as `.manual`.
    public var origin: TranscriptionJobOrigin
    /// Whether the recording should be auto-titled from the transcript once this
    /// job completes (captured when the job is queued, so a later settings change
    /// does not retroactively apply). Decodes as `false` when absent.
    public var autoTitleRequested: Bool
    /// Whether a summary should be generated once this job's transcript is
    /// published (captured at queue time, like `autoTitleRequested`). Decodes
    /// as `false` when absent.
    public var autoSummarizeRequested: Bool
    /// The transcription language hint (`TranscriptionLanguage.languageCode`)
    /// captured when the job was queued; `nil` lets the provider auto-detect.
    /// Jobs saved before this field existed decode as `nil`.
    public var languageCode: String?
    /// Automatic retries made after retry-safe network failures (1.4B). Jobs
    /// saved before this field existed decode as `0`.
    public var automaticRetryCount: Int
    /// When a job waiting for an automatic retry may run again; `nil` means
    /// "now" for queued jobs. Only set by the 1.4B queue for failures it
    /// classified as retry-safe, so older failed jobs are never retried.
    public var nextAttemptAt: Date?
    /// `TranscriptionFailureKind.rawValue` of the last failure, when known.
    public var lastFailureKind: String?
    /// Size of the audio actually uploaded (after compression or trimming).
    public var preparedBytes: Int64?
    /// When the current attempt began sending audio to the provider (saved
    /// before the request is made). A job still `.running` with this set at
    /// launch may have been processed and billed: it is failed, not re-queued.
    public var uploadStartedAt: Date?
    /// When the provider had the whole request body (or answered), for the
    /// current attempt.
    public var uploadCompletedAt: Date?
    /// Automatic retries that did not count toward
    /// `TranscriptionRetryPolicy.maximumAutomaticRetries` (connection never
    /// opened right after a network path change). Decodes as `0` when absent.
    public var uncountedRetryCount: Int

    /// Shown (localized at display time) for a job the app quit on after its
    /// upload had started.
    public static let stoppedBeforeUploadMessage = "The transcription stopped before anything was sent. Press Retry to try again."
    public static let stoppedAfterUploadMessage = "The transcription stopped after the upload started. It may have been transcribed and billed. Press Retry to send it again."
    public static let interruptedAfterUploadMessage = "The app quit while the provider was processing this recording. It may have been transcribed and billed. Press Retry to send it again."

    public init(
        id: UUID = UUID(),
        recordingID: UUID,
        recordingName: String,
        audioFileName: String,
        provider: AIProvider,
        status: TranscriptionJobStatus,
        attemptCount: Int,
        startedAt: Date,
        queuedAt: Date? = nil,
        updatedAt: Date,
        completedAt: Date? = nil,
        transcriptFileName: String? = nil,
        errorMessage: String? = nil,
        replacingExistingTranscript: Bool = false,
        trimStartSeconds: TimeInterval? = nil,
        trimEndSeconds: TimeInterval? = nil,
        transcriptContentSHA256: String? = nil,
        publicationStartedAt: Date? = nil,
        usedUncompressedAudioFallback: Bool = false,
        audioPreparationWarning: String? = nil,
        origin: TranscriptionJobOrigin = .manual,
        autoTitleRequested: Bool = false,
        autoSummarizeRequested: Bool = false,
        languageCode: String? = nil,
        automaticRetryCount: Int = 0,
        nextAttemptAt: Date? = nil,
        lastFailureKind: String? = nil,
        preparedBytes: Int64? = nil,
        uploadStartedAt: Date? = nil,
        uploadCompletedAt: Date? = nil,
        uncountedRetryCount: Int = 0
    ) {
        self.id = id
        self.recordingID = recordingID
        self.recordingName = recordingName
        self.audioFileName = audioFileName
        self.provider = provider
        self.status = status
        self.attemptCount = attemptCount
        self.startedAt = startedAt
        self.queuedAt = queuedAt ?? startedAt
        self.updatedAt = updatedAt
        self.completedAt = completedAt
        self.transcriptFileName = transcriptFileName
        self.errorMessage = errorMessage
        self.replacingExistingTranscript = replacingExistingTranscript
        self.trimStartSeconds = trimStartSeconds
        self.trimEndSeconds = trimEndSeconds
        self.transcriptContentSHA256 = transcriptContentSHA256
        self.publicationStartedAt = publicationStartedAt
        self.usedUncompressedAudioFallback = usedUncompressedAudioFallback
        self.audioPreparationWarning = audioPreparationWarning
        self.origin = origin
        self.autoTitleRequested = autoTitleRequested
        self.autoSummarizeRequested = autoSummarizeRequested
        self.languageCode = languageCode
        self.automaticRetryCount = automaticRetryCount
        self.nextAttemptAt = nextAttemptAt
        self.lastFailureKind = lastFailureKind
        self.preparedBytes = preparedBytes
        self.uploadStartedAt = uploadStartedAt
        self.uploadCompletedAt = uploadCompletedAt
        self.uncountedRetryCount = uncountedRetryCount
    }

    enum CodingKeys: String, CodingKey {
        case id
        case recordingID
        case recordingName
        case audioFileName
        case provider
        case status
        case attemptCount
        case startedAt
        case queuedAt
        case updatedAt
        case completedAt
        case transcriptFileName
        case errorMessage
        case replacingExistingTranscript
        case trimStartSeconds
        case trimEndSeconds
        case transcriptContentSHA256
        case publicationStartedAt
        case usedUncompressedAudioFallback
        case audioPreparationWarning
        case origin
        case autoTitleRequested
        case autoSummarizeRequested
        case languageCode
        case automaticRetryCount
        case nextAttemptAt
        case lastFailureKind
        case preparedBytes
        case uploadStartedAt
        case uploadCompletedAt
        case uncountedRetryCount
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        recordingID = try container.decode(UUID.self, forKey: .recordingID)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? recordingID
        recordingName = try container.decode(String.self, forKey: .recordingName)
        audioFileName = try container.decode(String.self, forKey: .audioFileName)
        provider = try container.decode(AIProvider.self, forKey: .provider)
        status = try container.decode(TranscriptionJobStatus.self, forKey: .status)
        attemptCount = try container.decode(Int.self, forKey: .attemptCount)
        startedAt = try container.decode(Date.self, forKey: .startedAt)
        queuedAt = try container.decodeIfPresent(Date.self, forKey: .queuedAt) ?? startedAt
        updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        completedAt = try container.decodeIfPresent(Date.self, forKey: .completedAt)
        transcriptFileName = try container.decodeIfPresent(String.self, forKey: .transcriptFileName)
        errorMessage = try container.decodeIfPresent(String.self, forKey: .errorMessage)
        replacingExistingTranscript = try container.decodeIfPresent(Bool.self, forKey: .replacingExistingTranscript) ?? false
        trimStartSeconds = try container.decodeIfPresent(TimeInterval.self, forKey: .trimStartSeconds)
        trimEndSeconds = try container.decodeIfPresent(TimeInterval.self, forKey: .trimEndSeconds)
        transcriptContentSHA256 = try container.decodeIfPresent(String.self, forKey: .transcriptContentSHA256)
        publicationStartedAt = try container.decodeIfPresent(Date.self, forKey: .publicationStartedAt)
        usedUncompressedAudioFallback = try container.decodeIfPresent(Bool.self, forKey: .usedUncompressedAudioFallback) ?? false
        audioPreparationWarning = try container.decodeIfPresent(String.self, forKey: .audioPreparationWarning)
        origin = (try? container.decodeIfPresent(TranscriptionJobOrigin.self, forKey: .origin)) ?? .manual
        autoTitleRequested = try container.decodeIfPresent(Bool.self, forKey: .autoTitleRequested) ?? false
        autoSummarizeRequested = try container.decodeIfPresent(Bool.self, forKey: .autoSummarizeRequested) ?? false
        languageCode = try container.decodeIfPresent(String.self, forKey: .languageCode)
        automaticRetryCount = try container.decodeIfPresent(Int.self, forKey: .automaticRetryCount) ?? 0
        nextAttemptAt = try container.decodeIfPresent(Date.self, forKey: .nextAttemptAt)
        lastFailureKind = try container.decodeIfPresent(String.self, forKey: .lastFailureKind)
        preparedBytes = try container.decodeIfPresent(Int64.self, forKey: .preparedBytes)
        uploadStartedAt = try container.decodeIfPresent(Date.self, forKey: .uploadStartedAt)
        uploadCompletedAt = try container.decodeIfPresent(Date.self, forKey: .uploadCompletedAt)
        uncountedRetryCount = try container.decodeIfPresent(Int.self, forKey: .uncountedRetryCount) ?? 0
    }

    public static func start(
        recordingID: UUID,
        recordingName: String,
        audioFileName: String,
        provider: AIProvider,
        previousAttemptCount: Int = 0,
        at date: Date = Date()
    ) -> TranscriptionJob {
        TranscriptionJob(
            recordingID: recordingID,
            recordingName: recordingName,
            audioFileName: audioFileName,
            provider: provider,
            status: .running,
            attemptCount: previousAttemptCount + 1,
            startedAt: date,
            updatedAt: date
        )
    }

    public static func queue(
        recordingID: UUID,
        recordingName: String,
        audioFileName: String,
        provider: AIProvider,
        replacingExistingTranscript: Bool = false,
        previousAttemptCount: Int = 0,
        trimStartSeconds: TimeInterval? = nil,
        trimEndSeconds: TimeInterval? = nil,
        origin: TranscriptionJobOrigin = .manual,
        autoTitleRequested: Bool = false,
        autoSummarizeRequested: Bool = false,
        languageCode: String? = nil,
        at date: Date = Date()
    ) -> TranscriptionJob {
        TranscriptionJob(
            recordingID: recordingID,
            recordingName: recordingName,
            audioFileName: audioFileName,
            provider: provider,
            status: .queued,
            attemptCount: previousAttemptCount + 1,
            startedAt: date,
            updatedAt: date,
            replacingExistingTranscript: replacingExistingTranscript,
            trimStartSeconds: trimStartSeconds.flatMap { $0 > 0 ? $0 : nil },
            trimEndSeconds: trimEndSeconds.flatMap { $0 > 0 ? $0 : nil },
            origin: origin,
            autoTitleRequested: autoTitleRequested,
            autoSummarizeRequested: autoSummarizeRequested,
            languageCode: languageCode
        )
    }

    public mutating func markRunning(at date: Date = Date()) {
        status = .running
        startedAt = date
        updatedAt = date
        completedAt = nil
        transcriptFileName = nil
        transcriptContentSHA256 = nil
        publicationStartedAt = nil
        usedUncompressedAudioFallback = false
        audioPreparationWarning = nil
        errorMessage = nil
        nextAttemptAt = nil
        preparedBytes = nil
        uploadStartedAt = nil
        uploadCompletedAt = nil
    }

    public mutating func markPublishing(
        transcriptFileName: String,
        contentSHA256: String,
        at date: Date = Date()
    ) {
        status = .running
        updatedAt = date
        self.transcriptFileName = transcriptFileName
        transcriptContentSHA256 = contentSHA256
        publicationStartedAt = date
        completedAt = nil
        errorMessage = nil
    }

    public mutating func markFailed(_ message: String, failureKind: String? = nil, at date: Date = Date()) {
        status = .failed
        updatedAt = date
        completedAt = nil
        transcriptFileName = nil
        transcriptContentSHA256 = nil
        publicationStartedAt = nil
        errorMessage = message
        nextAttemptAt = nil
        if let failureKind { lastFailureKind = failureKind }
    }

    /// A retry-safe failure (the upload never completed): the job goes back
    /// to `.queued` and may run again at `retryAt` (`TranscriptionRetryPolicy`).
    /// `countsTowardBudget: false` bumps `uncountedRetryCount` instead of
    /// `automaticRetryCount`.
    public mutating func markWaitingForAutomaticRetry(
        _ message: String,
        failureKind: String,
        retryAt: Date,
        countsTowardBudget: Bool = true,
        at date: Date = Date()
    ) {
        status = .queued
        updatedAt = date
        completedAt = nil
        transcriptFileName = nil
        transcriptContentSHA256 = nil
        publicationStartedAt = nil
        errorMessage = message
        if countsTowardBudget { automaticRetryCount += 1 } else { uncountedRetryCount += 1 }
        uploadStartedAt = nil
        uploadCompletedAt = nil
        nextAttemptAt = retryAt
        lastFailureKind = failureKind
    }

    public mutating func markCompleted(transcriptFileName: String, at date: Date = Date()) {
        status = .completed
        updatedAt = date
        completedAt = date
        self.transcriptFileName = transcriptFileName
        errorMessage = nil
        nextAttemptAt = nil
    }

    /// Launch: a job left `.running` by the previous run. Re-queued only when
    /// its upload never started, or when its transcript was already received
    /// (`transcriptContentSHA256`: the queue publishes it from disk without
    /// calling the provider). Otherwise the provider may have transcribed
    /// and billed it: failed as `interruptedAfterUpload`, for the user to retry.
    public mutating func markInterruptedIfRunning(at date: Date = Date()) {
        guard status == .running else { return }
        if transcriptContentSHA256 == nil, uploadStartedAt != nil || uploadCompletedAt != nil {
            markFailed(
                Self.interruptedAfterUploadMessage,
                failureKind: TranscriptionFailureKind.interruptedAfterUpload.rawValue,
                at: date
            )
            return
        }
        status = .queued
        updatedAt = date
        completedAt = nil
        usedUncompressedAudioFallback = false
        audioPreparationWarning = nil
        errorMessage = "The app closed while this job was running; it was queued again."
    }

    /// The queue's worker ended while this job still said `.running` (its
    /// last state could not be saved, or the attempt returned without one):
    /// nothing is working on it any more, so it must not keep saying so.
    /// A transcript already received is re-queued (published from disk, no
    /// provider call). Everything else fails and waits for the user's Retry;
    /// it is never re-sent automatically, because after the upload started
    /// the provider may have transcribed and billed it.
    public mutating func markStoppedUnexpectedly(at date: Date = Date()) {
        guard status == .running else { return }
        if transcriptContentSHA256 != nil {
            markInterruptedIfRunning(at: date)
            return
        }
        if uploadStartedAt != nil || uploadCompletedAt != nil {
            markFailed(
                Self.stoppedAfterUploadMessage,
                failureKind: TranscriptionFailureKind.interruptedAfterUpload.rawValue,
                at: date
            )
        } else {
            markFailed(Self.stoppedBeforeUploadMessage, failureKind: TranscriptionFailureKind.other.rawValue, at: date)
        }
    }

    public mutating func markCancelled(at date: Date = Date()) {
        status = .cancelled
        updatedAt = date
        completedAt = nil
        transcriptFileName = nil
        transcriptContentSHA256 = nil
        publicationStartedAt = nil
        errorMessage = "Transcription was cancelled."
        nextAttemptAt = nil
    }
}

public final class TranscriptionJobStore {
    private let folderURL: URL
    private let fileManager: FileManager

    public init(folderURL: URL, fileManager: FileManager = .default) {
        self.folderURL = folderURL
        self.fileManager = fileManager
    }

    public func url(for jobID: UUID) -> URL {
        folderURL.appendingPathComponent(".transcription-\(jobID.uuidString).json")
    }

    public func save(_ job: TranscriptionJob) throws {
        LibraryIO.begin(); defer { LibraryIO.end() }
        try fileManager.createDirectory(at: folderURL, withIntermediateDirectories: true)
        let data = try Self.makeEncoder().encode(job)
        try DurableFile.write(data, to: url(for: job.id), fileManager: fileManager)
    }

    public func load(jobID: UUID) throws -> TranscriptionJob {
        let data = try Data(contentsOf: url(for: jobID))
        return try Self.makeDecoder().decode(TranscriptionJob.self, from: data)
    }

    public func load(recordingID: UUID) throws -> TranscriptionJob {
        guard let job = try loadAll().first(where: { $0.recordingID == recordingID }) else {
            throw CocoaError(.fileNoSuchFile)
        }
        return job
    }

    public func loadIfExists(recordingID: UUID) -> TranscriptionJob? {
        try? load(recordingID: recordingID)
    }

    public func loadAll() throws -> [TranscriptionJob] {
        LibraryIO.begin(); defer { LibraryIO.end() }
        try fileManager.createDirectory(at: folderURL, withIntermediateDirectories: true)
        let urls = try fileManager.contentsOfDirectory(
            at: folderURL,
            includingPropertiesForKeys: nil,
            options: []
        )
        return urls
            .filter { Self.isJobFileName($0.lastPathComponent) }
            .map { url in
                DurableFile.readRecoveringBackup(
                    TranscriptionJob.self,
                    from: url,
                    decoder: Self.makeDecoder(),
                    fileManager: fileManager
                )
            }
            .compactMap { $0 }
            .sorted(by: Self.isNewer)
    }

    /// Newest-first order. Dates are stored to the second, so a retry queued
    /// in the same second as the failure it follows ties on `updatedAt`: the
    /// job with more attempts, then the unfinished one, is the newer job.
    /// Without this the older (failed) job could be shown for the recording.
    public static func isNewer(_ lhs: TranscriptionJob, _ rhs: TranscriptionJob) -> Bool {
        if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
        if lhs.attemptCount != rhs.attemptCount { return lhs.attemptCount > rhs.attemptCount }
        let lhsPending: Bool = lhs.status == .queued || lhs.status == .running
        let rhsPending: Bool = rhs.status == .queued || rhs.status == .running
        if lhsPending != rhsPending { return lhsPending }
        return lhs.queuedAt > rhs.queuedAt
    }

    public func delete(recordingID: UUID) throws {
        LibraryIO.begin(); defer { LibraryIO.end() }
        for job in try loadAll() where job.recordingID == recordingID {
            try delete(jobID: job.id)
        }
    }

    public func delete(jobID: UUID) throws {
        LibraryIO.begin(); defer { LibraryIO.end() }
        for url in [url(for: jobID), DurableFile.backupURL(for: url(for: jobID))]
        where fileManager.fileExists(atPath: url.path) {
            try fileManager.removeItem(at: url)
        }
    }

    public static func isJobFileName(_ fileName: String) -> Bool {
        fileName.hasPrefix(".transcription-") && fileName.hasSuffix(".json")
    }

    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
