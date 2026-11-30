@preconcurrency import AVFoundation
import CoreMedia
import Foundation
import SimpleRecordKit

/// One movie file: a hardware-encoded video track and any number of AAC
/// audio tracks, through AVAssetWriter. Not thread-safe: call it from one
/// queue.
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
    private var started: CMTime?
    public private(set) var lastVideoTime: CMTime = .invalid
    public private(set) var framesWritten = 0
    public private(set) var framesDropped = 0

    public init(url: URL, width: Int, height: Int, fps: Int, codec: VideoCodec, megabits: Double,
                container: Container = .mov, audioTracks: [AudioTrack] = [], realTime: Bool = true,
                passthroughAudio: [CMFormatDescription] = []) throws {
        self.url = url
        try? FileManager.default.removeItem(at: url)
        writer = try AVAssetWriter(outputURL: url, fileType: container == .mp4 ? .mp4 : .mov)
        writer.shouldOptimizeForNetworkUse = false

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
            var props: [String: Any] = [
                AVVideoAverageBitRateKey: Int(megabits * 1_000_000),
                AVVideoExpectedSourceFrameRateKey: fps,
                AVVideoMaxKeyFrameIntervalKey: fps * 2,
                AVVideoAllowFrameReorderingKey: !realTime,
            ]
            if codec == .h264 { props[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel }
            settings[AVVideoCompressionPropertiesKey] = props
        case .prores:
            settings[AVVideoCodecKey] = AVVideoCodecType.proRes422
        }
        video = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        video.expectsMediaDataInRealTime = realTime
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: nil)
        guard writer.canAdd(video) else { throw EngineError("Can't write \(codec.label) at \(width)x\(height)") }
        writer.add(video)

        for t in audioTracks {
            var layout = AudioChannelLayout()
            layout.mChannelLayoutTag = t.channels == 1 ? kAudioChannelLayoutTag_Mono : kAudioChannelLayoutTag_Stereo
            let s: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48000,
                AVNumberOfChannelsKey: t.channels,
                AVEncoderBitRateKey: t.channels == 1 ? 128_000 : 192_000,
                AVChannelLayoutKey: Data(bytes: &layout, count: MemoryLayout<AudioChannelLayout>.size),
            ]
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: s)
            input.expectsMediaDataInRealTime = realTime
            input.metadata = [Self.title(t.name)]
            if writer.canAdd(input) {
                writer.add(input)
                audio.append(input)
            }
        }
        for hint in passthroughAudio {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: hint)
            input.expectsMediaDataInRealTime = realTime
            if writer.canAdd(input) {
                writer.add(input)
                audio.append(input)
            }
        }
        guard writer.startWriting() else {
            throw writer.error ?? EngineError("Can't write \(url.lastPathComponent)")
        }
    }

    private static func title(_ name: String) -> AVMetadataItem {
        let m = AVMutableMetadataItem()
        m.identifier = .commonIdentifierTitle
        m.value = name as NSString
        return m
    }

    public var isStarted: Bool { started != nil }
    public var sessionStart: CMTime? { started }

    /// Appends a frame shown from `time`. The first frame starts the file.
    @discardableResult
    public func append(_ pb: CVPixelBuffer, at time: CMTime) -> Bool {
        if started == nil {
            writer.startSession(atSourceTime: time)
            started = time
        }
        guard time > lastVideoTime || !lastVideoTime.isValid else { return false }
        guard video.isReadyForMoreMediaData else {
            framesDropped += 1
            return false
        }
        if adaptor.append(pb, withPresentationTime: time) {
            lastVideoTime = time
            framesWritten += 1
            return true
        }
        return false
    }

    /// Appends sound to audio track `track`. Sound before the first frame
    /// is dropped.
    public func appendAudio(_ sb: CMSampleBuffer, track: Int) {
        guard let start = started, track < audio.count else { return }
        guard sb.presentationTimeStamp >= start else { return }
        let input = audio[track]
        if input.isReadyForMoreMediaData { input.append(sb) }
    }

    /// For offline writing: true when track `track` (-1 for video) takes more.
    public func isReady(track: Int) -> Bool {
        track < 0 ? video.isReadyForMoreMediaData : audio[track].isReadyForMoreMediaData
    }

    public func startSessionIfNeeded(at time: CMTime) {
        if started == nil {
            writer.startSession(atSourceTime: time)
            started = time
        }
    }

    private var videoFinished = false

    /// No more video (sound may still come).
    public func finishVideo() {
        guard !videoFinished else { return }
        videoFinished = true
        video.markAsFinished()
    }

    public func finish(at end: CMTime? = nil) async throws {
        guard started != nil else {
            writer.cancelWriting()
            throw EngineError("Nothing was recorded")
        }
        finishVideo()
        audio.forEach { $0.markAsFinished() }
        if let end { writer.endSession(atSourceTime: end) }
        await writer.finishWriting()
        if writer.status == .failed { throw writer.error ?? EngineError("Couldn't finish \(url.lastPathComponent)") }
    }

    public func cancel() {
        writer.cancelWriting()
    }
}

extension CMSampleBuffer {
    /// The same sound shifted `offset` earlier (to close a pause).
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
