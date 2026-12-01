import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// The shared live encode: composed output frames to H.264 in real time
/// (constant bitrate, a keyframe every couple of seconds), as the replay
/// buffer and streams need.
final class LiveEncoder: @unchecked Sendable {
    let width: Int
    let height: Int
    let bitrate: Int
    let keyframe: Double
    /// The bitrate now (lowered from `bitrate` while the network is slow).
    private(set) var current: Int
    private var session: VTCompressionSession?
    /// Each encoded frame (on a VideoToolbox thread).
    var onSample: ((CMSampleBuffer) -> Void)?

    init(width: Int, height: Int, fps: Int, bitrate: Int, keyframeSeconds: Double = 2) throws {
        self.width = width
        self.height = height
        self.bitrate = bitrate
        self.keyframe = keyframeSeconds
        current = bitrate
        var s: VTCompressionSession?
        let spec = [kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true] as CFDictionary
        let status = VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height),
                                                codecType: kCMVideoCodecType_H264, encoderSpecification: spec,
                                                imageBufferAttributes: nil, compressedDataAllocator: nil,
                                                outputCallback: nil, refcon: nil, compressionSessionOut: &s)
        guard status == noErr, let s else { throw EngineError("Can't start the live encoder (\(status))") }
        func set(_ k: CFString, _ v: Any) { VTSessionSetProperty(s, key: k, value: v as CFTypeRef) }
        set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue!)
        set(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_High_AutoLevel)
        set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse!)
        set(kVTCompressionPropertyKey_AverageBitRate, bitrate)
        // Near-constant bitrate, as streaming services want: cap each second at 1.5x.
        set(kVTCompressionPropertyKey_DataRateLimits, [bitrate / 8 * 3 / 2, 1] as CFArray)
        set(kVTCompressionPropertyKey_ExpectedFrameRate, fps)
        set(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, keyframeSeconds)
        set(kVTCompressionPropertyKey_MaxKeyFrameInterval, Int(Double(fps) * keyframeSeconds))
        VTCompressionSessionPrepareToEncodeFrames(s)
        session = s
    }

    /// Changes the bitrate without restarting the encode.
    func setBitrate(_ b: Int) {
        guard let session, b != current else { return }
        current = b
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: b as CFTypeRef)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, value: [b / 8 * 3 / 2, 1] as CFArray)
    }

    func encode(_ pb: CVPixelBuffer, at time: CMTime) {
        guard let session else { return }
        VTCompressionSessionEncodeFrame(session, imageBuffer: pb, presentationTimeStamp: time, duration: .invalid,
                                        frameProperties: nil, infoFlagsOut: nil) { [weak self] status, _, sb in
            guard status == noErr, let sb else { return }
            self?.onSample?(sb)
        }
    }

    func stop() {
        guard let session else { return }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        VTCompressionSessionInvalidate(session)
        self.session = nil
    }

    deinit { stop() }
}

extension CMSampleBuffer {
    /// Not marked as depending on other frames: a keyframe.
    var isKeyframe: Bool {
        guard let a = CMSampleBufferGetSampleAttachmentsArray(self, createIfNecessary: false) as? [[CFString: Any]],
              let first = a.first else { return true }
        return !(first[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)
    }
}
