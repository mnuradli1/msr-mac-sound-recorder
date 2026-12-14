import AVFoundation
import Foundation
import MSRCore

public struct TimedAudioInput: Sendable {
    public var url: URL
    public var offset: TimeInterval
    public init(url: URL, offset: TimeInterval = 0) {
        self.url = url
        self.offset = max(0, offset)
    }
}

/// Builds the finished M4A from capture files or segments. `.standard` quality
/// uses `AVAssetExportPresetAppleM4A` exactly as before 1.5; `.compact` and
/// `.voice` encode the same composition (and mix) with `AVAssetWriter` at the
/// quality's bit rate and channel count.
public enum AudioTrackMixer {
    public static func mixToSingleM4A(inputs: [URL], outputURL: URL, quality: RecordingQuality = .standard) async throws {
        try await mixToSingleM4A(inputs: inputs.map { TimedAudioInput(url: $0) }, outputURL: outputURL, quality: quality)
    }

    public static func mixToSingleM4A(inputs: [TimedAudioInput], outputURL: URL, quality: RecordingQuality = .standard) async throws {
        if FileManager.default.fileExists(atPath: outputURL.path) {
            try FileManager.default.removeItem(at: outputURL)
        }

        let composition = AVMutableComposition()
        let audioMix = AVMutableAudioMix()
        var inputParameters: [AVMutableAudioMixInputParameters] = []
        var insertedAnyTrack = false

        let headroom = Float(1 / sqrt(Double(max(1, inputs.count))))
        for input in inputs where FileManager.default.fileExists(atPath: input.url.path) {
            let asset = AVURLAsset(url: input.url)
            let tracks = try await asset.loadTracks(withMediaType: .audio)
            let duration = try await asset.load(.duration)

            for track in tracks {
                guard let compositionTrack = composition.addMutableTrack(
                    withMediaType: .audio,
                    preferredTrackID: kCMPersistentTrackID_Invalid
                ) else {
                    continue
                }
                try compositionTrack.insertTimeRange(
                    CMTimeRange(start: .zero, duration: duration),
                    of: track,
                    at: CMTime(seconds: input.offset, preferredTimescale: 48_000)
                )
                let parameters = AVMutableAudioMixInputParameters(track: compositionTrack)
                parameters.setVolume(headroom, at: .zero)
                inputParameters.append(parameters)
                insertedAnyTrack = true
            }
        }

        guard insertedAnyTrack else {
            throw AudioTrackMixerError.noAudioTracks
        }

        audioMix.inputParameters = inputParameters
        if quality != .standard {
            try await encode(composition, audioMix: audioMix, outputURL: outputURL, quality: quality)
            return
        }
        guard let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetAppleM4A) else {
            throw AudioTrackMixerError.exportSessionUnavailable
        }
        export.audioMix = audioMix
        export.outputURL = outputURL
        export.outputFileType = .m4a

        await withCheckedContinuation { continuation in
            export.exportAsynchronously {
                continuation.resume()
            }
        }

        if export.status != .completed {
            throw AudioTrackMixerError.exportFailed(export.error?.localizedDescription ?? "Audio export failed.")
        }
    }

    public static func concatenateToSingleM4A(inputs: [URL], outputURL: URL, quality: RecordingQuality = .standard) async throws {
        if FileManager.default.fileExists(atPath: outputURL.path) {
            try FileManager.default.removeItem(at: outputURL)
        }

        let composition = AVMutableComposition()
        guard let compositionTrack = composition.addMutableTrack(
            withMediaType: .audio,
            preferredTrackID: kCMPersistentTrackID_Invalid
        ) else {
            throw AudioTrackMixerError.exportSessionUnavailable
        }

        var cursor = CMTime.zero
        var insertedAnyTrack = false
        for input in inputs where FileManager.default.fileExists(atPath: input.path) {
            let asset = AVURLAsset(url: input)
            let tracks = try await asset.loadTracks(withMediaType: .audio)
            let duration = try await asset.load(.duration)
            guard let track = tracks.first, duration.seconds > 0 else {
                continue
            }
            try compositionTrack.insertTimeRange(
                CMTimeRange(start: .zero, duration: duration),
                of: track,
                at: cursor
            )
            cursor = cursor + duration
            insertedAnyTrack = true
        }

        guard insertedAnyTrack else {
            throw AudioTrackMixerError.noAudioTracks
        }

        if quality != .standard {
            try await encode(composition, audioMix: nil, outputURL: outputURL, quality: quality)
            return
        }
        guard let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetAppleM4A) else {
            throw AudioTrackMixerError.exportSessionUnavailable
        }
        export.outputURL = outputURL
        export.outputFileType = .m4a

        await withCheckedContinuation { continuation in
            export.exportAsynchronously {
                continuation.resume()
            }
        }

        if export.status != .completed {
            throw AudioTrackMixerError.exportFailed(export.error?.localizedDescription ?? "Audio export failed.")
        }
    }
}

extension AudioTrackMixer {
    /// Encodes every audio track of `composition` (mixed with `audioMix`) to AAC
    /// at `quality`'s bit rate and channel count, 48 kHz. A stereo source written
    /// as mono keeps both channels (the reader downmixes them). Removes a partial
    /// output on failure. Like the `.standard` export session, it ignores task
    /// cancellation: a pause or stop always finishes its segment.
    static func encode(
        _ composition: AVAsset,
        audioMix: AVAudioMix?,
        outputURL: URL,
        quality: RecordingQuality
    ) async throws {
        guard let bitRate = quality.encoderBitRate, let channels = quality.encoderChannelCount else {
            throw AudioTrackMixerError.exportFailed("No encoder settings for \(quality.rawValue).")
        }
        let tracks = try await composition.loadTracks(withMediaType: .audio)
        guard !tracks.isEmpty else { throw AudioTrackMixerError.noAudioTracks }
        try? FileManager.default.removeItem(at: outputURL)

        let sampleRate: Double = 48_000
        var layout = AudioChannelLayout()
        layout.mChannelLayoutTag = channels == 1 ? kAudioChannelLayoutTag_Mono : kAudioChannelLayoutTag_Stereo
        let layoutData = Data(bytes: &layout, count: MemoryLayout<AudioChannelLayout>.size)

        let reader = try AVAssetReader(asset: composition)
        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: channels,
            AVChannelLayoutKey: layoutData,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ])
        output.audioMix = audioMix
        guard reader.canAdd(output) else { throw AudioTrackMixerError.exportSessionUnavailable }
        reader.add(output)

        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .m4a)
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: channels,
            AVChannelLayoutKey: layoutData,
            AVEncoderBitRateKey: bitRate
        ])
        input.expectsMediaDataInRealTime = false
        guard writer.canAdd(input) else { throw AudioTrackMixerError.exportSessionUnavailable }
        writer.add(input)
        guard writer.startWriting(), reader.startReading() else {
            let message = writer.error?.localizedDescription ?? reader.error?.localizedDescription ?? "Could not start the audio encoder."
            if writer.status == .writing { writer.cancelWriting() }
            try? FileManager.default.removeItem(at: outputURL)
            throw AudioTrackMixerError.exportFailed(message)
        }
        writer.startSession(atSourceTime: .zero)
        let session = AudioTranscodeSession(reader: reader, writer: writer, input: input, output: output)
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                session.install(continuation)
                session.start()
            }
        } catch {
            try? FileManager.default.removeItem(at: outputURL)
            throw AudioTrackMixerError.exportFailed(error.localizedDescription)
        }
    }
}

public enum AudioTrackMixerError: Error, LocalizedError {
    case noAudioTracks
    case exportSessionUnavailable
    case exportFailed(String)

    public var errorDescription: String? {
        switch self {
        case .noAudioTracks:
            return "No audio tracks were available to mix."
        case .exportSessionUnavailable:
            return "Could not create audio export session."
        case let .exportFailed(message):
            return message
        }
    }
}
