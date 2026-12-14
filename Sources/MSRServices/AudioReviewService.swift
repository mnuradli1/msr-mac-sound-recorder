import AVFoundation
import Foundation
import MSRCore

public struct PreparedTranscriptionAudio: Sendable {
    public var url: URL
    public var usedUncompressedFallback: Bool
    public var warning: String?
    public var isTemporary: Bool
    /// Whether the audio was transcoded to the compact upload format.
    public var compressed: Bool
    /// Size of the file that will be uploaded (`nil` when unknown).
    public var preparedBytes: Int64?

    public init(
        url: URL,
        usedUncompressedFallback: Bool = false,
        warning: String? = nil,
        isTemporary: Bool = false,
        compressed: Bool = false,
        preparedBytes: Int64? = nil
    ) {
        self.url = url
        self.usedUncompressedFallback = usedUncompressedFallback
        self.warning = warning
        self.isTemporary = isTemporary
        self.compressed = compressed
        self.preparedBytes = preparedBytes
    }

    public func cleanUp() {
        if isTemporary { try? FileManager.default.removeItem(at: url) }
    }
}

public enum AudioReviewError: Error, LocalizedError {
    case noAudioTrack
    case exportUnavailable
    case exportFailed(String)

    public var errorDescription: String? {
        switch self {
        case .noAudioTrack: "No readable audio track was found."
        case .exportUnavailable: "This audio cannot be exported on this Mac."
        case let .exportFailed(message): "Audio export failed: \(message)"
        }
    }
}

public enum TranscriptionAudioPreparer {
    /// Prepares `sourceURL` for upload: trims it to `trimRange`, and with
    /// `compressionEnabled` transcodes it to mono AAC at
    /// `policy.targetBitRate` when `policy.shouldCompress` says it pays off
    /// (uncompressed sources always; M4A/MP3 above 96 kbps and 2 minutes, such
    /// as the app's own ~245 kbps stereo recordings).
    ///
    /// When transcoding fails the original file is uploaded instead (with a
    /// warning); with a trim range the plain trim export is tried first. A
    /// cancelled task throws `CancellationError` and never falls back. With
    /// `limits`, audio longer or larger than the provider accepts (after
    /// compression) throws `TranscriptionUploadLimitError` before any upload.
    public static func prepare(
        sourceURL: URL,
        durationSeconds: TimeInterval,
        trimRange: AudioTrimRange?,
        compressionEnabled: Bool,
        policy: UploadCompressionPolicy = .default,
        limits: TranscriptionUploadLimits? = nil,
        provider: AIProvider = .elevenLabs
    ) async throws -> PreparedTranscriptionAudio {
        let normalizedTrim = trimRange?.normalized(for: durationSeconds)
        let needsTrim = normalizedTrim.map { $0.startSeconds > 0.01 || $0.endSeconds < durationSeconds - 0.1 } ?? false
        let uploadDuration: TimeInterval = needsTrim ? (normalizedTrim?.duration ?? durationSeconds) : durationSeconds
        if let limits, let maximum = limits.maximumDurationSeconds, !limits.allows(durationSeconds: uploadDuration) {
            throw TranscriptionUploadLimitError.tooLong(seconds: uploadDuration, limit: maximum, provider: provider)
        }
        let sourceBytes = fileSize(sourceURL) ?? 0
        let needsCompression = policy.shouldCompress(
            pathExtension: sourceURL.pathExtension,
            fileBytes: sourceBytes,
            durationSeconds: durationSeconds,
            compressionEnabled: compressionEnabled
        )
        guard needsTrim || needsCompression else {
            let prepared = PreparedTranscriptionAudio(url: sourceURL, preparedBytes: sourceBytes > 0 ? sourceBytes : nil)
            try checkSize(prepared, limits: limits, provider: provider)
            return prepared
        }

        let output = FileManager.default.temporaryDirectory.appendingPathComponent("msr-prepared-\(UUID().uuidString).m4a")
        var prepared: PreparedTranscriptionAudio
        do {
            if needsCompression {
                try await compressForUpload(
                    sourceURL: sourceURL,
                    destinationURL: output,
                    trimRange: needsTrim ? normalizedTrim : nil,
                    bitRate: policy.targetBitRate
                )
            } else {
                try await export(sourceURL: sourceURL, destinationURL: output, trimRange: needsTrim ? normalizedTrim : nil)
            }
            prepared = PreparedTranscriptionAudio(
                url: output, isTemporary: true, compressed: needsCompression, preparedBytes: fileSize(output)
            )
        } catch {
            try? FileManager.default.removeItem(at: output)
            // A cancelled job must stop here rather than fall back to uploading the original audio.
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            if needsTrim {
                // Compression failed: the plain trim export still uploads only the chosen range.
                guard needsCompression else { throw error }
                do {
                    try await export(sourceURL: sourceURL, destinationURL: output, trimRange: normalizedTrim)
                } catch {
                    try? FileManager.default.removeItem(at: output)
                    if error is CancellationError || Task.isCancelled { throw CancellationError() }
                    throw error
                }
                prepared = PreparedTranscriptionAudio(
                    url: output,
                    usedUncompressedFallback: true,
                    warning: "Upload compression failed; the trimmed range will be uploaded uncompressed.",
                    isTemporary: true,
                    preparedBytes: fileSize(output)
                )
            } else {
                prepared = PreparedTranscriptionAudio(
                    url: sourceURL,
                    usedUncompressedFallback: true,
                    warning: "Upload compression failed; the original audio will be uploaded.",
                    preparedBytes: sourceBytes > 0 ? sourceBytes : nil
                )
            }
        }
        do {
            try checkSize(prepared, limits: limits, provider: provider)
        } catch {
            prepared.cleanUp()
            throw error
        }
        return prepared
    }

    private static func checkSize(_ prepared: PreparedTranscriptionAudio, limits: TranscriptionUploadLimits?, provider: AIProvider) throws {
        guard let limits, let bytes = prepared.preparedBytes, !limits.allows(bytes: bytes) else { return }
        throw TranscriptionUploadLimitError.tooLarge(bytes: bytes, limit: limits.maximumBytes, provider: provider)
    }

    static func fileSize(_ url: URL) -> Int64? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int64
    }

    public static func saveTrimmedCopy(sourceURL: URL, destinationURL: URL, range: AudioTrimRange) async throws {
        try await export(sourceURL: sourceURL, destinationURL: destinationURL, trimRange: range)
    }

    private static func export(sourceURL: URL, destinationURL: URL, trimRange: AudioTrimRange?) async throws {
        try? FileManager.default.removeItem(at: destinationURL)
        let asset = AVURLAsset(url: sourceURL)
        guard let exporter = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
            throw AudioReviewError.exportUnavailable
        }
        exporter.outputURL = destinationURL
        exporter.outputFileType = .m4a
        if let trimRange {
            exporter.timeRange = CMTimeRange(
                start: CMTime(seconds: trimRange.startSeconds, preferredTimescale: 600),
                duration: CMTime(seconds: trimRange.duration, preferredTimescale: 600)
            )
        }
        await exporter.export()
        guard exporter.status == .completed else {
            throw AudioReviewError.exportFailed(exporter.error?.localizedDescription ?? "Unknown export error")
        }
    }

    /// Transcodes to mono AAC at `bitRate` (both channels of a stereo source
    /// are mixed down, so neither side of a call is lost).
    static func compressForUpload(
        sourceURL: URL,
        destinationURL: URL,
        trimRange: AudioTrimRange?,
        bitRate: Int
    ) async throws {
        try? FileManager.default.removeItem(at: destinationURL)
        let asset = AVURLAsset(url: sourceURL)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
            throw AudioReviewError.noAudioTrack
        }
        let reader = try AVAssetReader(asset: asset)
        if let trimRange {
            reader.timeRange = CMTimeRange(
                start: CMTime(seconds: trimRange.startSeconds, preferredTimescale: 600),
                duration: CMTime(seconds: trimRange.duration, preferredTimescale: 600)
            )
        }
        let formatDescriptions = try await track.load(.formatDescriptions)
        let stream = formatDescriptions.first.flatMap { CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee }
        // The AAC encoder rejects some bit rates below ~44.1 kHz ("Cannot Encode Media"), so low-rate
        // sources (16/22.05 kHz phone or conferencing exports) are resampled by the reader before
        // encoding. Mono AAC accepts 32–256 kbps at 44.1 and 48 kHz (`applicableEncodeBitRates`).
        let sourceRate = stream?.mSampleRate ?? 44_100
        let sampleRate = sourceRate < 44_100 ? 44_100 : min(48_000, sourceRate)
        let channels = 1
        var monoLayout = AudioChannelLayout()
        monoLayout.mChannelLayoutTag = kAudioChannelLayoutTag_Mono
        let layoutData = Data(bytes: &monoLayout, count: MemoryLayout<AudioChannelLayout>.size)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: channels,
            AVChannelLayoutKey: layoutData,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ])
        guard reader.canAdd(output) else { throw AudioReviewError.exportUnavailable }
        reader.add(output)

        let writer = try AVAssetWriter(outputURL: destinationURL, fileType: .m4a)
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: channels,
            AVChannelLayoutKey: layoutData,
            AVEncoderBitRateKey: bitRate
        ])
        guard writer.canAdd(input) else { throw AudioReviewError.exportUnavailable }
        writer.add(input)
        guard writer.startWriting(), reader.startReading() else {
            throw AudioReviewError.exportFailed(writer.error?.localizedDescription ?? reader.error?.localizedDescription ?? "Could not start audio preparation")
        }
        writer.startSession(atSourceTime: reader.timeRange.start)
        let session = AudioCompressionSession(reader: reader, writer: writer, input: input, output: output)

        do {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    session.install(continuation)
                    session.start()
                }
            } onCancel: {
                session.cancel()
            }
        } catch {
            try? FileManager.default.removeItem(at: destinationURL)
            throw error
        }
    }
}

/// Drives one reader → writer transcode. Once writing has started, every call on the
/// reader, writer and input happens on `queue`: AVAssetWriter must not be cancelled
/// concurrently with `append`/`markAsFinished`/`finishWriting` (doing so crashes inside
/// MediaToolbox or raises an NSException), so cancellation is queued behind the pump,
/// and the waiter is only resumed once the queue has stopped touching the writer.
private final class AudioCompressionSession: @unchecked Sendable {
    let reader: AVAssetReader
    let writer: AVAssetWriter
    let input: AVAssetWriterInput
    let output: AVAssetReaderTrackOutput
    private let queue = DispatchQueue(label: "app.msr.audio-compression")
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var finished = false
    private var cancelRequested = false
    /// `finishWriting` was called; only its completion handler may resume the waiter. Confined to `queue`.
    private var finishingWrite = false

    init(reader: AVAssetReader, writer: AVAssetWriter, input: AVAssetWriterInput, output: AVAssetReaderTrackOutput) {
        self.reader = reader
        self.writer = writer
        self.input = input
        self.output = output
    }

    var isFinished: Bool { lock.withLock { finished } }
    private var isCancelled: Bool { lock.withLock { cancelRequested } }

    /// Starts pulling samples on `queue`. Call after `install(_:)`.
    func start() {
        queue.async { [self] in
            guard !isFinished else { return }
            // `onCancel` can run before the operation when the task is already cancelled;
            // asking a cancelled writer input for media data throws an NSException.
            guard !isCancelled else { return stopForCancellation() }
            guard writer.status == .writing else {
                cancelReaderAndWriter()
                return finish(throwing: AudioReviewError.exportFailed(writer.error?.localizedDescription ?? "Audio preparation could not start"))
            }
            input.requestMediaDataWhenReady(on: queue) { [self] in pump() }
        }
    }

    /// Safe from any thread (the task-cancellation handler); the actual cancel joins `queue`.
    func cancel() {
        lock.withLock { cancelRequested = true }
        queue.async { [self] in stopForCancellation() }
    }

    /// Must run on `queue`.
    private func stopForCancellation() {
        guard !finishingWrite else { return }
        cancelReaderAndWriter()
        finish(throwing: CancellationError())
    }

    /// Must run on `queue`.
    private func pump() {
        while input.isReadyForMoreMediaData, !isFinished {
            if isCancelled { return stopForCancellation() }
            if let sample = output.copyNextSampleBuffer() {
                if !input.append(sample) {
                    cancelReaderAndWriter()
                    finish(throwing: AudioReviewError.exportFailed(writer.error?.localizedDescription ?? "Could not encode audio"))
                    return
                }
                continue
            }
            // `nil` means end of data *or* a reader failure/cancellation; only the former may be published.
            switch reader.status {
            case .failed:
                cancelReaderAndWriter()
                finish(throwing: reader.error ?? CocoaError(.fileReadCorruptFile))
            case .cancelled:
                cancelReaderAndWriter()
                finish(throwing: CancellationError())
            default:
                guard writer.status == .writing else {
                    finish(throwing: AudioReviewError.exportFailed(writer.error?.localizedDescription ?? "Audio preparation was cancelled"))
                    return
                }
                finishingWrite = true
                input.markAsFinished()
                writer.finishWriting { [self] in
                    if writer.status == .completed {
                        finish(throwing: nil)
                    } else {
                        finish(throwing: AudioReviewError.exportFailed(writer.error?.localizedDescription ?? reader.error?.localizedDescription ?? "Audio preparation did not complete"))
                    }
                }
            }
            return
        }
    }

    /// Cancels whichever side is still active; never touches a writer that already completed or failed.
    /// Must run on `queue`.
    private func cancelReaderAndWriter() {
        if reader.status == .reading { reader.cancelReading() }
        if writer.status == .writing { writer.cancelWriting() }
    }

    func install(_ continuation: CheckedContinuation<Void, Error>) {
        let alreadyFinished = lock.withLock {
            self.continuation = continuation
            return finished
        }
        // Cancellation can win the race before the continuation exists.
        if alreadyFinished { finish(throwing: CancellationError(), force: true) }
    }

    /// Resumes the waiter exactly once; later calls are ignored.
    private func finish(throwing error: Error?, force: Bool = false) {
        let waiter: CheckedContinuation<Void, Error>? = lock.withLock {
            guard force || !finished else { return nil }
            finished = true
            let waiter = continuation
            continuation = nil
            return waiter
        }
        guard let waiter else { return }
        if let error {
            waiter.resume(throwing: error)
        } else {
            waiter.resume()
        }
    }
}

/// Review-waveform peaks per audio file, kept in memory for `capacity` files.
/// The library's on-disk cache (`RecordingLibraryServing.loadWaveformCache`)
/// is checked by the caller first; this is the fallback analysis.
public actor WaveformAnalyzer {
    /// Buckets shown by the review strip.
    public static let defaultBucketCount = 96

    private var cache: [String: [Float]] = [:]
    private var order: [String] = []
    private let capacity: Int

    public init(capacity: Int = 64) { self.capacity = max(1, capacity) }

    /// Peak magnitude per bucket (0...1), from `AudioLevelScanner` (one decode,
    /// in parallel ranges for long files). Cancellable.
    public func samples(for url: URL, bucketCount: Int = WaveformAnalyzer.defaultBucketCount) async throws -> [Float] {
        let key = "\(url.path)#\(bucketCount)"
        if let cached = cache[key] { return cached }
        let result = try await AudioLevelScanner.scan(url: url, bucketCount: bucketCount).buckets
        remember(result, forKey: key)
        return result
    }

    /// Seeds the memory cache, e.g. with peaks read from the disk cache.
    public func remember(_ samples: [Float], for url: URL, bucketCount: Int = WaveformAnalyzer.defaultBucketCount) {
        remember(samples, forKey: "\(url.path)#\(bucketCount)")
    }

    public func clear() {
        cache.removeAll()
        order.removeAll()
    }

    private func remember(_ samples: [Float], forKey key: String) {
        cache[key] = samples
        order.removeAll { $0 == key }
        order.append(key)
        while order.count > capacity, let oldest = order.first {
            order.removeFirst()
            cache.removeValue(forKey: oldest)
        }
    }
}
