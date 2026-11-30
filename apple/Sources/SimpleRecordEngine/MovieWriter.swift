@preconcurrency import AVFoundation
import CoreMedia
import Foundation
import SimpleRecordKit

/// One movie file of raw media: a hardware-encoded video track and any
/// number of AAC audio tracks, through AVAssetWriter. Use it from one queue.
public final class MovieWriter: @unchecked Sendable {
    public struct AudioTrack: Sendable {
        public var name: String
        public var channels: Int
        public init(name: String, channels: Int) { self.name = name; self.channels = channels }
    }

    public let url: URL
    private let writer: AVAssetWriter
    private let video: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private var audio: [AVAssetWriterInput] = []
    private var start: CMTime?
    private var lastVideo: CMTime = .invalid
    public private(set) var framesDropped = 0

    public init(url: URL, width: Int, height: Int, fps: Int, codec: VideoCodec, megabits: Double,
                audioTracks: [AudioTrack] = []) throws {
        self.url = url
        try? FileManager.default.removeItem(at: url)
        writer = try AVAssetWriter(outputURL: url, fileType: .mov)

        var settings: [String: Any] = [
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
        ]
        switch codec {
        case .hevc, .h264:
            settings[AVVideoCodecKey] = codec == .hevc ? AVVideoCodecType.hevc : AVVideoCodecType.h264
            settings[AVVideoCompressionPropertiesKey] = [
                AVVideoAverageBitRateKey: Int(megabits * 1_000_000),
                AVVideoExpectedSourceFrameRateKey: fps,
                AVVideoMaxKeyFrameIntervalKey: fps,
                AVVideoAllowFrameReorderingKey: false,
            ] as [String: Any]
        case .prores:
            settings[AVVideoCodecKey] = AVVideoCodecType.proRes422
        }
        video = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        video.expectsMediaDataInRealTime = true
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: nil)
        guard writer.canAdd(video) else { throw EngineError("Can't write \(codec.label) at \(width)x\(height)") }
        writer.add(video)

        for t in audioTracks {
            var layout = AudioChannelLayout()
            layout.mChannelLayoutTag = t.channels == 1 ? kAudioChannelLayoutTag_Mono : kAudioChannelLayoutTag_Stereo
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48000,
                AVNumberOfChannelsKey: t.channels,
                AVEncoderBitRateKey: t.channels == 1 ? 128_000 : 192_000,
                AVChannelLayoutKey: Data(bytes: &layout, count: MemoryLayout<AudioChannelLayout>.size),
            ])
            input.expectsMediaDataInRealTime = true
            let title = AVMutableMetadataItem()
            title.identifier = .commonIdentifierTitle
            title.value = t.name as NSString
            input.metadata = [title]
            if writer.canAdd(input) {
                writer.add(input)
                audio.append(input)
            }
        }
        guard writer.startWriting() else {
            throw writer.error ?? EngineError("Can't write \(url.lastPathComponent)")
        }
    }

    /// The file's time zero. Media before it is dropped.
    public func start(at time: CMTime) {
        guard start == nil else { return }
        writer.startSession(atSourceTime: time)
        start = time
    }

    /// Appends a frame shown from `time` (frames may come at any rate).
    public func append(_ pb: CVPixelBuffer, at time: CMTime) {
        guard let start, time >= start, !lastVideo.isValid || time > lastVideo else { return }
        guard video.isReadyForMoreMediaData else { framesDropped += 1; return }
        if adaptor.append(pb, withPresentationTime: time) { lastVideo = time }
    }

    public func appendAudio(_ sb: CMSampleBuffer, track: Int) {
        guard let start, track < audio.count, sb.presentationTimeStamp >= start else { return }
        if audio[track].isReadyForMoreMediaData { audio[track].append(sb) }
    }

    public func finish(at end: CMTime) async throws {
        guard start != nil else {
            writer.cancelWriting()
            throw EngineError("Nothing was recorded")
        }
        video.markAsFinished()
        audio.forEach { $0.markAsFinished() }
        writer.endSession(atSourceTime: end)
        await writer.finishWriting()
        if writer.status == .failed { throw writer.error ?? EngineError("Couldn't finish \(url.lastPathComponent)") }
    }
}

extension CMSampleBuffer {
    /// The same media shifted `offset` earlier (to close a pause).
    func shifted(by offset: CMTime) -> CMSampleBuffer? {
        guard offset != .zero else { return self }
        var count: CMItemCount = 0
        CMSampleBufferGetSampleTimingInfoArray(self, entryCount: 0, arrayToFill: nil, entriesNeededOut: &count)
        var timing = [CMSampleTimingInfo](repeating: CMSampleTimingInfo(), count: count)
        CMSampleBufferGetSampleTimingInfoArray(self, entryCount: count, arrayToFill: &timing, entriesNeededOut: &count)
        for i in timing.indices {
            timing[i].presentationTimeStamp = timing[i].presentationTimeStamp - offset
            if timing[i].decodeTimeStamp.isValid { timing[i].decodeTimeStamp = timing[i].decodeTimeStamp - offset }
        }
        var out: CMSampleBuffer?
        CMSampleBufferCreateCopyWithNewTiming(allocator: nil, sampleBuffer: self, sampleTimingEntryCount: count,
                                              sampleTimingArray: &timing, sampleBufferOut: &out)
        return out
    }
}
