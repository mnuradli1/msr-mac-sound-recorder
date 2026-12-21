import Foundation

/// Why a transcription attempt failed, as far as retrying is concerned.
/// Stored in `TranscriptionJob.lastFailureKind` (raw value).
public enum TranscriptionFailureKind: String, Codable, Sendable, CaseIterable {
    /// A network failure before the upload was fully sent (no connection,
    /// host not found, DNS, or a dropped/timed-out connection while the body
    /// was still uploading). The provider cannot have processed or billed it.
    case networkBeforeUploadCompleted = "network-before-upload-completed"
    /// A network failure after the whole body was sent: the provider may have
    /// received (and billed) it. Never retried automatically.
    case networkAfterUploadCompleted = "network-after-upload-completed"
    /// The provider rejected the request (HTTP 4xx: key, quota, size…).
    case providerRejected = "provider-rejected"
    /// The provider failed (HTTP 5xx) after receiving the upload.
    case providerFailed = "provider-failed"
    /// The app quit (or crashed) after the upload had started: the provider
    /// may have transcribed and billed it. Never retried automatically, and
    /// left out of "Retry all failed" unless the user opts in.
    case interruptedAfterUpload = "interrupted-after-upload"
    /// The audio exceeds the provider's documented limits.
    case fileTooLarge = "file-too-large"
    /// The provider account cannot be billed (unpaid invoice, exhausted
    /// quota): every request will fail the same way until it is fixed, so the
    /// queue pauses that provider instead of failing each job in turn.
    case billing
    case other

    /// `URLError` codes raised before a connection to the provider existed:
    /// nothing was sent, whatever the upload progress says.
    public static let connectionNeverOpenedCodes: Set<URLError.Code> = [
        .notConnectedToInternet, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed,
        .dataNotAllowed, .internationalRoamingOff
    ]

    /// `URLError` codes that can end a request at any point of the upload;
    /// only safe to retry when the body was not fully sent.
    public static let connectionDroppedCodes: Set<URLError.Code> = [.networkConnectionLost, .timedOut]

    /// Classifies a network failure. `uploadCompleted` is whether every body
    /// byte was handed to the network (`didSendBodyData` reached the expected
    /// total); pass `true` when unknown, which makes the failure ambiguous.
    /// Every retry-safe result requires `uploadCompleted == false`: the code
    /// set only narrows which failures qualify, it never overrides progress.
    public static func classify(urlErrorCode code: URLError.Code, uploadCompleted: Bool) -> TranscriptionFailureKind {
        guard connectionNeverOpenedCodes.contains(code) || connectionDroppedCodes.contains(code) else { return .other }
        return uploadCompleted ? .networkAfterUploadCompleted : .networkBeforeUploadCompleted
    }

    /// Kinds that may have been processed (and billed) by the provider:
    /// "Retry all failed" leaves them out unless the user opts in.
    public var mayHaveBeenProcessed: Bool {
        self == .networkAfterUploadCompleted || self == .interruptedAfterUpload
    }

    /// Whether a provider rejection is a billing problem: HTTP 402, or a body
    /// naming `payment_required`, `payment_issue` or `quota_exceeded` (ElevenLabs
    /// answers a past-due subscription with HTTP 401 `payment_required`).
    public static func isBillingProblem(status: Int, body: String) -> Bool {
        guard (400..<500).contains(status) else { return false }
        if status == 402 { return true }
        let lowered = body.lowercased()
        return ["payment_required", "payment_issue", "quota_exceeded"].contains { lowered.contains($0) }
    }

    /// Only failures that cannot have reached the provider are retried automatically.
    public var isRetrySafe: Bool { self == .networkBeforeUploadCompleted }
}

/// What the queue does after a failed attempt.
public enum TranscriptionRetryDecision: Equatable, Sendable {
    /// Keep the job queued and run it again at `at`; `retryNumber` is the
    /// job's `automaticRetryCount` after this decision (1-based).
    case retry(at: Date, retryNumber: Int)
    /// Mark the job failed; `automaticRetries` were made before.
    case fail(automaticRetries: Int)
}

/// Why a queued transcription job is not being started. The queue runner,
/// the row chip, the Notes overlay and the next-step button all read this
/// one answer, so a job is never held for a reason the screen does not name.
public enum TranscriptionQueueHold: Equatable, Sendable {
    /// Not held: it runs now, or as soon as the job ahead of it finishes.
    case none
    /// Its provider is paused after a billing failure (Resume lifts it).
    case billingPaused
    /// Its provider has no API key right now (adding one releases it).
    case missingCredential
    /// The queue could not save a job's state to the recordings folder and
    /// stopped rather than run jobs it cannot record.
    case storageUnavailable
    /// Waiting for an automatic retry while the network is down.
    case offline
    /// Waiting for an automatic retry that is due at `until`.
    case waitingForRetry(until: Date)

    public var isHeld: Bool { self != .none }
}

/// Bounded automatic retry of transcriptions that failed before their upload
/// completed (pure; the view model's queue applies it).
public enum TranscriptionRetryPolicy {
    /// Delay before automatic retry 1, 2 and 3.
    public static let backoff: [TimeInterval] = [30, 120, 600]

    public static var maximumAutomaticRetries: Int { backoff.count }

    /// Upper bound on attempts of one job (the first one, counted retries and
    /// retries that did not count, see `countsTowardRetryBudget`).
    public static let maximumTotalAttempts = 8
    /// A path change never brings a waiting retry closer than this…
    public static let pathChangeMinimumDelay: TimeInterval = 5
    /// …nor closer than this to the job's previous attempt.
    public static let pathChangeAttemptSpacing: TimeInterval = 20
    /// A "never connected" failure this soon after a path change is blamed
    /// on the flapping network, not on the job: it does not use up a retry.
    public static let pathChangeGrace: TimeInterval = 10

    public static func decision(
        for kind: TranscriptionFailureKind,
        automaticRetryCount: Int,
        now: Date
    ) -> TranscriptionRetryDecision {
        let made = max(0, automaticRetryCount)
        guard kind.isRetrySafe, made < maximumAutomaticRetries else {
            return .fail(automaticRetries: made)
        }
        return .retry(at: now.addingTimeInterval(backoff[made]), retryNumber: made + 1)
    }

    /// `decision(for:automaticRetryCount:now:)` for a failure that may not
    /// count toward the retry budget (`countsTowardRetryBudget`). A retry that
    /// does not count keeps `retryNumber == automaticRetryCount`. Either way
    /// no job makes more than `maximumTotalAttempts` attempts.
    public static func decision(
        for kind: TranscriptionFailureKind,
        automaticRetryCount: Int,
        uncountedRetryCount: Int,
        countsTowardBudget: Bool,
        now: Date
    ) -> TranscriptionRetryDecision {
        let made = max(0, automaticRetryCount)
        let attempts = 1 + made + max(0, uncountedRetryCount)
        guard kind.isRetrySafe, attempts < maximumTotalAttempts else { return .fail(automaticRetries: made) }
        if countsTowardBudget { return decision(for: kind, automaticRetryCount: made, now: now) }
        let delay = backoff[min(made, backoff.count - 1)]
        return .retry(at: now.addingTimeInterval(delay), retryNumber: made)
    }

    /// Whether a failure uses up one of the `maximumAutomaticRetries`: not
    /// when the connection never opened within `pathChangeGrace` of a
    /// network path change (the network was flapping, the job is fine).
    public static func countsTowardRetryBudget(
        kind: TranscriptionFailureKind,
        urlErrorCode: URLError.Code?,
        failedAt: Date,
        lastPathChangeAt: Date?
    ) -> Bool {
        guard kind == .networkBeforeUploadCompleted,
              let code = urlErrorCode,
              TranscriptionFailureKind.connectionNeverOpenedCodes.contains(code),
              let changed = lastPathChangeAt else { return true }
        let elapsed = failedAt.timeIntervalSince(changed)
        return !(elapsed >= 0 && elapsed <= pathChangeGrace)
    }

    /// When a waiting retry may run after a network path change (or wake):
    /// brought forward, but never earlier than
    /// `max(now + pathChangeMinimumDelay, lastAttemptAt + pathChangeAttemptSpacing)`;
    /// a retry already due sooner keeps its time.
    public static func retryDateAfterPathChange(
        current: Date,
        lastAttemptAt: Date?,
        now: Date,
        minimumDelay: TimeInterval = pathChangeMinimumDelay,
        attemptSpacing: TimeInterval = pathChangeAttemptSpacing
    ) -> Date {
        let soonest = now.addingTimeInterval(minimumDelay)
        let spaced = lastAttemptAt.map { $0.addingTimeInterval(attemptSpacing) } ?? soonest
        let floor = max(soonest, spaced)
        return min(current, floor)
    }

    /// A queued job the queue may start at `now`. Failed jobs are never
    /// runnable, whatever their fields say: only the user re-queues them
    /// (this is what keeps jobs that failed before 1.4B from being retried).
    public static func isRunnable(_ job: TranscriptionJob, now: Date) -> Bool {
        guard job.status == .queued else { return false }
        guard let next = job.nextAttemptAt else { return true }
        return next <= now
    }

    /// Why the queue does not start `job` at `now` (`.none`: it may start).
    /// Jobs that are not queued are never held. A billing pause and a missing
    /// key come first: they need the user, whatever the retry timer says.
    public static func hold(
        for job: TranscriptionJob,
        now: Date,
        billingPaused: Bool,
        credentialAvailable: Bool,
        networkAvailable: Bool,
        storageAvailable: Bool = true
    ) -> TranscriptionQueueHold {
        guard job.status == .queued else { return .none }
        if billingPaused { return .billingPaused }
        if !credentialAvailable { return .missingCredential }
        if !storageAvailable { return .storageUnavailable }
        guard let next = job.nextAttemptAt else { return .none }
        if !networkAvailable { return .offline }
        return next > now ? .waitingForRetry(until: next) : .none
    }

    /// A queued job waiting for an automatic retry.
    public static func isWaitingForRetry(_ job: TranscriptionJob) -> Bool {
        job.status == .queued && job.nextAttemptAt != nil
    }

    /// The earliest future retry among queued jobs, so the queue can sleep
    /// until then instead of polling; `nil` when none waits.
    public static func nextWakeDate(for jobs: [TranscriptionJob], now: Date) -> Date? {
        jobs.compactMap { job -> Date? in
            guard job.status == .queued, let next = job.nextAttemptAt, next > now else { return nil }
            return next
        }.min()
    }
}
