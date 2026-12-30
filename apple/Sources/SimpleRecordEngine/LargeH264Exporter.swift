@preconcurrency import AVFoundation
import CoreMedia
import Foundation

/// H.264 exports AVAssetExportSession can't do in full: above 2560x1440 it
/// halves 60 fps to 30 without a word. Reads the same composition it would,
/// and encodes with AVAssetWriter, which has no such limit.
enum LargeH264Exporter {
    static func isNeeded(size: CGSize, fps: Int) -> Bool {
        fps > 30 && size.width * size.height > 2560 * 1440
    }

    static func export(_ comp: ProjectComposition, size: CGSize, fps: Int, to url: URL, as type: AVFileType,
                       progress: @escaping @Sendable (Double) -> Void) async throws {
        let duration = try await comp.asset.load(.duration)
        let reader = try AVAssetReader(asset: comp.asset)
        let writer = try AVAssetWriter(outputURL: url, fileType: type)

        let picture = AVAssetReaderVideoCompositionOutput(videoTracks: try await comp.asset.loadTracks(withMediaType: .video),
                                                          videoSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ])
        picture.videoComposition = comp.video
        picture.alwaysCopiesSampleData = false
        let rate = (Double(size.width * size.height) * Double(fps) * 0.1).rounded()
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: Int(size.width),
            AVVideoHeightKey: Int(size.height),
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: Int(rate),
                AVVideoExpectedSourceFrameRateKey: fps,
                AVVideoMaxKeyFrameIntervalDurationKey: 2,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
            ] as [String: Any],
        ])
        var made = [Track(output: picture, input: video)]

        let sounds = try await comp.asset.loadTracks(withMediaType: .audio)
        if !sounds.isEmpty {
            let mix = AVAssetReaderAudioMixOutput(audioTracks: sounds, audioSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 48000,
                AVNumberOfChannelsKey: 2,
                AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ])
            mix.audioMix = comp.audioMix
            mix.audioTimePitchAlgorithm = .spectral
            made.append(Track(output: mix, input: AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48000,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 256_000,
            ])))
        }
        let tracks = made
        for t in tracks {
            guard reader.canAdd(t.output), writer.canAdd(t.input) else { throw EngineError("Can't export H.264 at this size") }
            t.input.expectsMediaDataInRealTime = false
            reader.add(t.output)
            writer.add(t.input)
        }
        guard reader.startReading() else { throw reader.error ?? EngineError("Can't read the recording") }
        guard writer.startWriting() else {
            reader.cancelReading()
            throw writer.error ?? EngineError("Can't write \(url.lastPathComponent)")
        }
        writer.startSession(atSourceTime: .zero)

        let total = max(duration.seconds, 0.001)
        await withTaskCancellationHandler {
            await withTaskGroup(of: Void.self) { group in
                for (i, t) in tracks.enumerated() {
                    group.addTask {
                        await t.copy { if i == 0 { progress(min($0 / total, 1)) } }
                    }
                }
            }
        } onCancel: {
            // Not `cancelReading`: during a read on another thread it can
            // leave that read waiting for ever.
            for t in tracks { t.stop() }
        }

        guard !Task.isCancelled, reader.status == .completed, writer.status == .writing else {
            let failure = reader.error ?? writer.error
            reader.cancelReading()
            writer.cancelWriting()
            try Task.checkCancellation()
            throw failure ?? EngineError("The export stopped early")
        }
        writer.endSession(atSourceTime: duration)
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? EngineError("Couldn't finish \(url.lastPathComponent)") }
    }

    /// One track on its way from the composition to the file, on a queue of
    /// its own.
    private final class Track: @unchecked Sendable {
        let output: AVAssetReaderOutput
        let input: AVAssetWriterInput
        private let queue = DispatchQueue(label: "export.track", qos: .userInitiated)
        private var done = false
        private let lock = NSLock()
        private var stopped = false

        init(output: AVAssetReaderOutput, input: AVAssetWriterInput) { self.output = output; self.input = input }

        /// Ends the copying before the next buffer.
        func stop() { lock.withLock { stopped = true } }

        /// Copies until there's no more, it's stopped or either side failed.
        func copy(at time: @escaping @Sendable (Double) -> Void) async {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                input.requestMediaDataWhenReady(on: queue) {
                    while !self.done, self.input.isReadyForMoreMediaData {
                        let more = autoreleasepool { () -> Bool in
                            guard !self.lock.withLock({ self.stopped }), let sb = self.output.copyNextSampleBuffer() else { return false }
                            time(sb.presentationTimeStamp.seconds)
                            return self.input.append(sb)
                        }
                        if !more {
                            self.done = true
                            self.input.markAsFinished()
                            c.resume()
                        }
                    }
                }
            }
        }
    }
}
