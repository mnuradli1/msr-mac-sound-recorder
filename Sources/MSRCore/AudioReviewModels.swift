import Foundation

public struct AudioTrimRange: Codable, Equatable, Sendable {
    public var startSeconds: TimeInterval
    public var endSeconds: TimeInterval

    public init(startSeconds: TimeInterval, endSeconds: TimeInterval) {
        self.startSeconds = max(0, startSeconds)
        self.endSeconds = max(self.startSeconds, endSeconds)
    }

    public var duration: TimeInterval { max(0, endSeconds - startSeconds) }

    public func normalized(for duration: TimeInterval) -> AudioTrimRange {
        AudioTrimRange(
            startSeconds: min(max(0, startSeconds), max(0, duration)),
            endSeconds: min(max(startSeconds, endSeconds), max(0, duration))
        )
    }
}

public struct AudioUploadEstimate: Equatable, Sendable {
    public var durationSeconds: TimeInterval
    public var originalBytes: Int64
    public var uploadBytes: Int64
    public var willCompress: Bool

    public init(durationSeconds: TimeInterval, originalBytes: Int64, uploadBytes: Int64, willCompress: Bool) {
        self.durationSeconds = durationSeconds
        self.originalBytes = originalBytes
        self.uploadBytes = uploadBytes
        self.willCompress = willCompress
    }
}

/// When an upload is transcoded before transcription, and to what.
///
/// Uncompressed sources (WAV, CAF, AIFF…) are always transcoded when upload
/// compression is on. Already-compressed M4A/MP3 are transcoded only when it
/// pays off: above `minimumSourceBitRate` and longer than
/// `minimumDurationSeconds`. The app records AAC stereo at about 245 kbps, so
/// a 2.5 h meeting is about 275 MB as recorded and about 55 MB as mono 48 kbps.
public struct UploadCompressionPolicy: Equatable, Sendable {
    /// Mono AAC bit rate of the transcoded upload (supported by the AAC
    /// encoder for mono at 44.1 and 48 kHz).
    public var targetBitRate: Int
    public var minimumSourceBitRate: Int
    public var minimumDurationSeconds: TimeInterval

    public init(targetBitRate: Int = 48_000, minimumSourceBitRate: Int = 96_000, minimumDurationSeconds: TimeInterval = 120) {
        self.targetBitRate = targetBitRate
        self.minimumSourceBitRate = minimumSourceBitRate
        self.minimumDurationSeconds = minimumDurationSeconds
    }

    public static let `default` = UploadCompressionPolicy()

    /// Containers that are already compressed; everything else is treated as uncompressed.
    public static let compressedExtensions: Set<String> = ["m4a", "mp3", "aac", "mp4"]

    /// Average bit rate of a file (bytes × 8 / duration); 0 when unknown.
    public static func averageBitRate(fileBytes: Int64, durationSeconds: TimeInterval) -> Int {
        guard fileBytes > 0, durationSeconds.isFinite, durationSeconds > 0 else { return 0 }
        let bitsPerSecond: Double = Double(fileBytes) * 8 / durationSeconds
        return Int(bitsPerSecond.rounded())
    }

    public func shouldCompress(
        pathExtension: String,
        fileBytes: Int64,
        durationSeconds: TimeInterval,
        compressionEnabled: Bool
    ) -> Bool {
        guard compressionEnabled else { return false }
        let ext = pathExtension.lowercased()
        guard Self.compressedExtensions.contains(ext) else { return true }
        guard durationSeconds > minimumDurationSeconds else { return false }
        let bitRate = Self.averageBitRate(fileBytes: fileBytes, durationSeconds: durationSeconds)
        return bitRate > minimumSourceBitRate
    }

    /// Estimated size of the transcoded upload for `durationSeconds` of audio.
    public func estimatedCompressedBytes(durationSeconds: TimeInterval) -> Int64 {
        let bytes: Double = max(0, durationSeconds) * Double(targetBitRate) / 8
        return Int64(bytes.rounded())
    }
}

/// Documented upload limits of the transcription providers.
///
/// - ElevenLabs Speech to Text (`POST /v1/speech-to-text`): the file must be
///   smaller than 5.0 GB; standard (single-channel) mode accepts up to 15 hours
///   (https://elevenlabs.io/docs/api-reference/speech-to-text/convert,
///   https://elevenlabs.io/docs/capabilities/speech-to-text).
/// - OpenAI Transcriptions (`gpt-4o-transcribe`): files up to 25 MB
///   (https://platform.openai.com/docs/guides/speech-to-text); no duration
///   limit is documented beyond that.
public struct TranscriptionUploadLimits: Equatable, Sendable {
    /// Uploads must be strictly smaller than this.
    public var maximumBytes: Int64
    public var maximumDurationSeconds: TimeInterval?

    public init(maximumBytes: Int64, maximumDurationSeconds: TimeInterval?) {
        self.maximumBytes = maximumBytes
        self.maximumDurationSeconds = maximumDurationSeconds
    }

    public static func limits(for provider: AIProvider) -> TranscriptionUploadLimits {
        switch provider {
        case .elevenLabs:
            return TranscriptionUploadLimits(maximumBytes: 5_000_000_000, maximumDurationSeconds: 15 * 3_600)
        case .openAI:
            return TranscriptionUploadLimits(maximumBytes: 25 * 1_024 * 1_024, maximumDurationSeconds: nil)
        }
    }

    public func allows(bytes: Int64) -> Bool { bytes < maximumBytes }

    public func allows(durationSeconds: TimeInterval) -> Bool {
        guard let maximumDurationSeconds else { return true }
        return durationSeconds <= maximumDurationSeconds
    }
}

public enum AudioUploadEstimator {
    public static func estimate(
        audioURL: URL,
        durationSeconds: TimeInterval,
        trimRange: AudioTrimRange? = nil,
        compressionEnabled: Bool,
        policy: UploadCompressionPolicy = .default
    ) -> AudioUploadEstimate {
        let values = try? audioURL.resourceValues(forKeys: [.fileSizeKey])
        let originalBytes = Int64(values?.fileSize ?? 0)
        let selectedDuration = trimRange?.normalized(for: durationSeconds).duration ?? durationSeconds
        let willCompress = policy.shouldCompress(
            pathExtension: audioURL.pathExtension,
            fileBytes: originalBytes,
            durationSeconds: durationSeconds,
            compressionEnabled: compressionEnabled
        )
        let proportionalOriginal = durationSeconds > 0
            ? Int64(Double(originalBytes) * max(0, selectedDuration) / durationSeconds)
            : originalBytes
        let compressed = policy.estimatedCompressedBytes(durationSeconds: selectedDuration)
        return AudioUploadEstimate(
            durationSeconds: selectedDuration,
            originalBytes: originalBytes,
            uploadBytes: willCompress ? compressed : proportionalOriginal,
            willCompress: willCompress
        )
    }
}
