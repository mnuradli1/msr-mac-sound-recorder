import Foundation
import MSRCore

/// Upload progress of one transcription request, from
/// `urlSession(_:task:didSendBodyData:totalBytesSent:totalBytesExpectedToSend:)`.
/// One tracker per request (pass it as the task delegate).
final class UploadProgressTracker: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    /// Bytes at the end of the body within which an upload counts as
    /// complete. A progress callback can still be in flight when the request
    /// fails, so "nearly all sent" is treated like "all sent" (ambiguous,
    /// never retried automatically) rather than like "not sent".
    static let completionMargin: Int64 = 64 * 1_024

    private let lock = NSLock()
    private let knownBodyBytes: Int64?
    private var sent: Int64 = 0
    private var expected: Int64 = NSURLSessionTransferSizeUnknown

    /// - Parameter bodyBytes: size of the request body, used when the task
    ///   does not report an expected total.
    init(bodyBytes: Int64?) {
        knownBodyBytes = bodyBytes
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        record(totalBytesSent: totalBytesSent, totalBytesExpectedToSend: totalBytesExpectedToSend)
    }

    /// The bookkeeping behind the delegate callback (testable without a network).
    func record(totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        lock.withLock {
            sent = max(sent, totalBytesSent)
            if totalBytesExpectedToSend > 0 { expected = totalBytesExpectedToSend }
        }
    }

    var bytesSent: Int64 { lock.withLock { sent } }

    /// The body size: as reported by the task, else as known up front; `nil` when neither.
    var bytesExpected: Int64? {
        lock.withLock { expected > 0 ? expected : knownBodyBytes.flatMap { $0 > 0 ? $0 : nil } }
    }

    /// Whether the whole body was handed to the network. Unknown size counts
    /// as complete, so an unknown state is never treated as retry-safe.
    var uploadCompleted: Bool {
        guard let total = bytesExpected else { return true }
        return bytesSent + Self.completionMargin >= total
    }
}

/// A transcription request that failed at the network level, with whether
/// its upload had completed. Before completion the provider cannot have
/// processed (or billed) it, so it is safe to retry; after completion it is
/// ambiguous. Cancellation is never wrapped (it stays `URLError(.cancelled)`
/// or `CancellationError`).
public struct TranscriptionUploadError: Error, LocalizedError, Sendable, Equatable {
    public let codeRawValue: Int
    public let uploadCompleted: Bool
    public let bytesSent: Int64
    public let bytesExpected: Int64?
    public let underlyingDescription: String

    public init(code: URLError.Code, uploadCompleted: Bool, bytesSent: Int64, bytesExpected: Int64?, underlyingDescription: String) {
        codeRawValue = code.rawValue
        self.uploadCompleted = uploadCompleted
        self.bytesSent = bytesSent
        self.bytesExpected = bytesExpected
        self.underlyingDescription = underlyingDescription
    }

    public var code: URLError.Code { URLError.Code(rawValue: codeRawValue) }

    public var failureKind: TranscriptionFailureKind {
        TranscriptionFailureKind.classify(urlErrorCode: code, uploadCompleted: uploadCompleted)
    }

    public var errorDescription: String? { underlyingDescription }

    /// Wraps a non-cancellation `URLError` with the tracker's progress;
    /// returns every other error unchanged.
    static func wrap(_ error: Error, tracker: UploadProgressTracker) -> Error {
        guard let urlError = error as? URLError, urlError.code != .cancelled else { return error }
        return TranscriptionUploadError(
            code: urlError.code,
            uploadCompleted: tracker.uploadCompleted,
            bytesSent: tracker.bytesSent,
            bytesExpected: tracker.bytesExpected,
            underlyingDescription: urlError.localizedDescription
        )
    }
}

/// The audio is beyond the provider's documented limits, even after compression.
public enum TranscriptionUploadLimitError: Error, LocalizedError, Sendable, Equatable {
    case tooLarge(bytes: Int64, limit: Int64, provider: AIProvider)
    case tooLong(seconds: TimeInterval, limit: TimeInterval, provider: AIProvider)

    public var errorDescription: String? {
        switch self {
        case let .tooLarge(bytes, limit, provider):
            let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
            let maximum = ByteCountFormatter.string(fromByteCount: limit, countStyle: .file)
            return "The audio to upload is \(size); \(provider.displayName) accepts files smaller than \(maximum). Trim the recording (Review → trim, Transcribe range) and transcribe it in parts."
        case let .tooLong(seconds, limit, provider):
            let hours = String(format: "%.1f", seconds / 3_600)
            let maximum = String(format: "%.0f", limit / 3_600)
            return "The audio is \(hours) hours long; \(provider.displayName) accepts up to \(maximum) hours per file. Trim the recording and transcribe it in parts."
        }
    }
}

/// Maps a transcription error to the kind the retry policy decides on.
public enum TranscriptionFailureClassifier {
    public static func kind(for error: Error) -> TranscriptionFailureKind {
        if let upload = error as? TranscriptionUploadError { return upload.failureKind }
        if error is TranscriptionUploadLimitError { return .fileTooLarge }
        if let urlError = error as? URLError {
            // Progress unknown: a dropped connection is ambiguous.
            return TranscriptionFailureKind.classify(urlErrorCode: urlError.code, uploadCompleted: true)
        }
        if case let .providerRejected(status, body)? = error as? ProviderError {
            if TranscriptionFailureKind.isBillingProblem(status: status, body: body) { return .billing }
            return status >= 500 ? .providerFailed : .providerRejected
        }
        return .other
    }
}
