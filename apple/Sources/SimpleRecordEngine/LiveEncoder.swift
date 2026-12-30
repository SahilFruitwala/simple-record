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
    let fps: Int
    /// The bitrate asked for; `current` may be lower.
    let bitrate: Int
    let keyframe: Double
    /// Each encoded frame, in order (on a VideoToolbox thread).
    private let onSample: @Sendable (CMSampleBuffer) -> Void

    private let lock = NSLock()
    private var session: VTCompressionSession?
    private var rate: Int
    /// The encoder took a constant bitrate (else an average with a cap).
    private let constant: Bool
    private var wantKeyframe = true
    /// The last frame, repeated where none was composed in time.
    private var last: CVPixelBuffer?
    /// Errors in a row. A lock of its own: the encoder may report from
    /// inside `encode`.
    private let errorLock = NSLock()
    private var errors = 0

    init(width: Int, height: Int, fps: Int, bitrate: Int, keyframeSeconds: Double = 2,
         onSample: @escaping @Sendable (CMSampleBuffer) -> Void) throws {
        self.width = width
        self.height = height
        self.fps = fps
        self.bitrate = bitrate
        self.keyframe = keyframeSeconds
        self.onSample = onSample
        rate = bitrate
        var made: VTCompressionSession?
        let spec = [kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true] as CFDictionary
        let status = VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height),
                                                codecType: kCMVideoCodecType_H264, encoderSpecification: spec,
                                                imageBufferAttributes: nil, compressedDataAllocator: nil,
                                                outputCallback: nil, refcon: nil, compressionSessionOut: &made)
        guard status == noErr, let s = made else { throw EngineError("Can't start the live encoder (\(status))") }
        Self.set(s, kVTCompressionPropertyKey_RealTime, kCFBooleanTrue!)
        Self.set(s, kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_High_AutoLevel)
        Self.set(s, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse!)
        Self.set(s, kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, kCFBooleanFalse!)
        Self.set(s, kVTCompressionPropertyKey_MaximizePowerEfficiency, kCFBooleanFalse!)
        // Said in the bitstream, so players and services don't guess.
        Self.set(s, kVTCompressionPropertyKey_ColorPrimaries, kCMFormatDescriptionColorPrimaries_ITU_R_709_2)
        Self.set(s, kVTCompressionPropertyKey_TransferFunction, kCMFormatDescriptionTransferFunction_ITU_R_709_2)
        Self.set(s, kVTCompressionPropertyKey_YCbCrMatrix, kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2)
        Self.set(s, kVTCompressionPropertyKey_ExpectedFrameRate, fps)
        Self.set(s, kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, keyframeSeconds)
        Self.set(s, kVTCompressionPropertyKey_MaxKeyFrameInterval, Int((Double(fps) * keyframeSeconds).rounded()))
        // Constant bitrate is what streaming services want.
        constant = Self.set(s, kVTCompressionPropertyKey_ConstantBitRate, bitrate) == noErr
        if !constant { _ = Self.setAverage(s, bitrate) }
        VTCompressionSessionPrepareToEncodeFrames(s)
        session = s
    }

    @discardableResult
    private static func set(_ s: VTCompressionSession, _ key: CFString, _ value: Any) -> OSStatus {
        VTSessionSetProperty(s, key: key, value: value as CFTypeRef)
    }

    /// An average bitrate with each second capped at 1.5x.
    private static func setAverage(_ s: VTCompressionSession, _ b: Int) -> Bool {
        let ok = set(s, kVTCompressionPropertyKey_AverageBitRate, b) == noErr
        set(s, kVTCompressionPropertyKey_DataRateLimits, [b / 8 * 3 / 2, 1] as CFArray)
        return ok
    }

    /// The bitrate now (lowered from `bitrate` while the network is slow).
    var current: Int { lock.withLock { rate } }

    /// The encoder keeps failing (its hardware session was lost): make a new one.
    var failed: Bool { errorLock.withLock { errors >= 5 } }

    private func note(_ status: OSStatus) {
        errorLock.withLock { errors = status == noErr ? 0 : errors + 1 }
    }

    /// Changes the bitrate without restarting the encode.
    func setBitrate(_ b: Int) {
        lock.withLock {
            guard let session, b != rate else { return }
            let ok = constant ? Self.set(session, kVTCompressionPropertyKey_ConstantBitRate, b) == noErr
                : Self.setAverage(session, b)
            if ok { rate = b }
        }
    }

    /// Makes the next frame a keyframe (an output just connected).
    func forceKeyframe() { lock.withLock { wantKeyframe = true } }

    /// Encodes a frame shown at host time `time`, first repeating the last
    /// one at the `missed` times before it.
    func encode(_ pb: CVPixelBuffer, at time: Double, missed: [Double] = []) {
        CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(pb, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(pb, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        lock.withLock {
            guard let session else { return }
            if let last { for t in missed { submit(last, at: t, to: session) } }
            submit(pb, at: time, to: session)
            last = pb
        }
    }

    private func submit(_ pb: CVPixelBuffer, at time: Double, to session: VTCompressionSession) {
        var options: CFDictionary?
        if wantKeyframe { options = [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary }
        wantKeyframe = false
        // Held until the encoder is done with it: the pool gives a buffer
        // out again as soon as nobody holds it.
        let frame = Unchecked(pb)
        let deliver = onSample
        let status = VTCompressionSessionEncodeFrame(
            session, imageBuffer: pb, presentationTimeStamp: CMTime(value: CMTimeValue((time * 60000).rounded()), timescale: 60000),
            duration: CMTime(value: CMTimeValue(60000 / max(fps, 1)), timescale: 60000),
            frameProperties: options, infoFlagsOut: nil) { [weak self] status, _, sb in
            withExtendedLifetime(frame) {}
            self?.note(status)
            if status == noErr, let sb { deliver(sb) }
        }
        if status != noErr { note(status) }
    }

    /// Delivers what is still being encoded and ends the encode.
    func stop() {
        lock.withLock {
            guard let session else { return }
            VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(session)
            self.session = nil
            last = nil
        }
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
