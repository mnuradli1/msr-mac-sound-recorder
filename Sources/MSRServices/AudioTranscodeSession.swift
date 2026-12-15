import AVFoundation
import Foundation

/// Drives one reader → writer transcode (shared by the upload preparer and the
/// recording-quality encoder in `AudioTrackMixer`). Once writing has started, every call on the
/// reader, writer and input happens on `queue`: AVAssetWriter must not be cancelled
/// concurrently with `append`/`markAsFinished`/`finishWriting` (doing so crashes inside
/// MediaToolbox or raises an NSException), so cancellation is queued behind the pump,
/// and the waiter is only resumed once the queue has stopped touching the writer.
final class AudioTranscodeSession: @unchecked Sendable {
    let reader: AVAssetReader
    let writer: AVAssetWriter
    let input: AVAssetWriterInput
    let output: AVAssetReaderOutput
    private let queue = DispatchQueue(label: "app.msr.audio-compression")
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var finished = false
    private var cancelRequested = false
    /// `finishWriting` was called; only its completion handler may resume the waiter. Confined to `queue`.
    private var finishingWrite = false

    init(reader: AVAssetReader, writer: AVAssetWriter, input: AVAssetWriterInput, output: AVAssetReaderOutput) {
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
