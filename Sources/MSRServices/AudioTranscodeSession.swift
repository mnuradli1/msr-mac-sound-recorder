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
    /// Polls for a writer that failed while nobody was pumping. Confined to `queue`.
    private var statusWatch: DispatchSourceTimer?
    /// How often `statusWatch` looks.
    static let statusWatchInterval: TimeInterval = 5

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
            startStatusWatch()
        }
    }

    /// A writer that fails while its input is not ready never asks for data
    /// again, so `pump()` is never called and nobody would resume the waiter:
    /// the encode (a recording being saved, an upload being prepared) would
    /// hang forever. The watch only reads the writer's status and only acts
    /// on one that has already ended, so it cannot cut a slow encode short.
    func startStatusWatch(interval: TimeInterval = AudioTranscodeSession.statusWatchInterval) {
        queue.async { [self] in
            guard statusWatch == nil, !isFinished else { return }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + interval, repeating: interval)
            timer.setEventHandler { [weak self] in self?.failIfWriterEnded() }
            statusWatch = timer
            timer.resume()
        }
    }

    /// Must run on `queue`.
    private func stopStatusWatch() {
        statusWatch?.cancel()
        statusWatch = nil
    }

    /// Must run on `queue`. Ends the wait when the writer is no longer
    /// writing and no `finishWriting` completion is on its way.
    private func failIfWriterEnded() {
        guard !isFinished else { return stopStatusWatch() }
        guard !finishingWrite, writer.status == .failed || writer.status == .cancelled else { return }
        stopStatusWatch()
        cancelReaderAndWriter()
        finish(throwing: AudioReviewError.exportFailed(writer.error?.localizedDescription ?? "Audio encoding stopped unexpectedly"))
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
        // Not ready for more: normally the writer calls back when it is. A
        // writer that just failed never will.
        failIfWriterEnded()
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
