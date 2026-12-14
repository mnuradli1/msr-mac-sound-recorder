import Foundation
import MSRCore

public enum TranscriptionErrorMessage {
    public static func message(for error: Error) -> String {
        if error is CancellationError {
            return "Transcription cancelled"
        }
        if let providerError = error as? ProviderError {
            return message(for: providerError)
        }
        if let uploadError = error as? TranscriptionUploadError {
            return message(for: uploadError)
        }
        if let limitError = error as? TranscriptionUploadLimitError {
            return limitError.errorDescription ?? "The audio exceeds the provider's upload limits."
        }
        if let urlError = error as? URLError {
            return message(for: urlError)
        }
        if error is DecodingError {
            return "Provider returned an unexpected response format. Retry once; if it keeps failing, the provider API may have changed."
        }
        return "Transcription failed: \(error.localizedDescription)"
    }

    private static func message(for error: ProviderError) -> String {
        switch error {
        case let .missingAPIKey(name) where name == ProviderError.textModelKeyNames:
            return "Summaries and titles need an OpenAI or DeepSeek API key (\(name)). Add one in Settings, then retry."
        case .missingAPIKey:
            return "Transcription needs an API key. Add it in Settings, then retry."
        case let .audioFileMissing(path):
            return "Audio file was not found: \(path). Show the recording in Finder and confirm it still exists."
        case .invalidResponse:
            return "Provider returned an invalid transcription response. Retry once, then check provider status if it keeps failing."
        case let .providerRejected(status, providerMessage):
            return rejectionMessage(status: status, providerMessage: providerMessage)
        case .responseTooLarge:
            return "Provider response exceeded the 64 MB safety limit."
        }
    }

    private static func rejectionMessage(status: Int, providerMessage: String) -> String {
        // ElevenLabs answers a past-due subscription with HTTP 401
        // `payment_required`: the key is fine, the account is not.
        if TranscriptionFailureKind.isBillingProblem(status: status, body: providerMessage) {
            return billingMessage
        }
        switch status {
        case 401, 403:
            return "API key was rejected by the provider (HTTP \(status)). Check or replace the key in Settings, then retry."
        case 402:
            return "Provider account is out of credits/quota (HTTP 402). Top up or upgrade the plan, then retry."
        case 413:
            return "Provider rejected the upload because the audio file is too large (HTTP 413). Trim the recording or turn on upload compression, then retry."
        case 429:
            return "Provider rate limited the transcription request (HTTP 429). Wait a minute, then retry."
        case 500...599:
            return "Transcription provider outage (HTTP \(status)); try again later."
        default:
            return "Provider rejected the transcription request with HTTP \(status): \(providerMessage)"
        }
    }

    /// Shown (and stored on the job) for `TranscriptionFailureKind.billing`.
    public static let billingMessage = "ElevenLabs rejected the request because of a billing problem (unpaid invoice or exhausted quota). Fix billing in your ElevenLabs account, then retry."

    /// `message` for a job that failed after `count` automatic retries.
    public static func afterAutomaticRetries(_ message: String, count: Int) -> String {
        guard count > 0 else { return message }
        let times = count == 1 ? "once" : "\(count) times"
        return "\(message) Retried automatically \(times); press Retry to try again."
    }

    private static func message(for error: TranscriptionUploadError) -> String {
        if error.uploadCompleted, TranscriptionFailureKind.connectionDroppedCodes.contains(error.code) {
            // The provider may have received (and billed) the upload: never claim a retry.
            return "The audio was uploaded, but the connection ended before the provider answered. It may still have been processed, so it was not retried automatically. Press Retry to send it again."
        }
        switch error.code {
        case .timedOut:
            return "Transcription upload timed out before the audio was fully sent. Check the connection and retry."
        case .networkConnectionLost:
            return "The connection dropped before the audio was fully uploaded. Check the connection and retry."
        default:
            return message(for: URLError(error.code))
        }
    }

    private static func message(for error: URLError) -> String {
        switch error.code {
        case .cancelled:
            return "Transcription cancelled"
        case .timedOut:
            return "Transcription upload timed out. Check the connection and retry the same recording."
        case .notConnectedToInternet, .networkConnectionLost, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed:
            return "Network connection failed during transcription. Check the connection and retry."
        default:
            return "Network error during transcription: \(error.localizedDescription)"
        }
    }
}
