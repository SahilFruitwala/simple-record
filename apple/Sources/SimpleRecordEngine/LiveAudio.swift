@preconcurrency import AVFoundation
import CoreMedia
import Foundation
import SimpleRecordKit

/// System audio and the microphone mixed into one stereo 48 kHz stream and
/// encoded to AAC-LC in 1024-sample packets, for streams and the replay
/// buffer. Safe to call from any thread.
public final class LiveAudio: @unchecked Sendable {
    public struct Packet: Sendable {
        var data: [UInt8]
        /// Host-clock seconds of the first sample.
        var pts: Double
    }

    private let lock = NSLock()
    private var mixer = LiveMixer()
    private var encoder: AACEncoder
    private var bitrate: Int
    /// Each encoded packet, in order. Set it before the first `add`; it must
    /// not call back into this object.
    var onPacket: ((Packet) -> Void)?

    init(bitrate: Int = 160_000) throws {
        self.bitrate = bitrate
        encoder = try AACEncoder(bitrate: bitrate)
    }

    /// Changes the bitrate; the mix and its timeline go on.
    func setBitrate(_ b: Int) {
        lock.withLock {
            guard b != bitrate, let e = try? AACEncoder(bitrate: b) else { return }
            bitrate = b
            encoder = e
        }
    }

    /// Adds a buffer from the screen capture. `shift`: seconds from its
    /// timestamp to when it was heard.
    func add(_ sb: CMSampleBuffer, kind: ScreenCapture.AudioKind, shift: Double = 0) {
        guard let pcm = PCM.stereo(sb) else { return }
        let time = sb.presentationTimeStamp.seconds + shift
        lock.withLock {
            mixer.push(kind == .system ? .system : .microphone, at: time, rate: pcm.rate, pcm.samples)
            send(mixer.pull())
        }
    }

    /// Tells the mix the time (host seconds), so it runs on as silence when
    /// no source delivers. Call it regularly.
    func advance(to now: Double) {
        lock.withLock { send(mixer.pull(now: now)) }
    }

    private func send(_ mixed: (time: Double, samples: [Float])?) {
        guard let mixed else { return }
        for p in encoder.push(mixed.samples, at: mixed.time) { onPacket?(p) }
    }
}

/// Hands one buffer to an `AVAudioConverter`, once.
private final class ConverterFeed: @unchecked Sendable {
    private var buffer: AVAudioBuffer?
    init(_ b: AVAudioBuffer) { buffer = b }
    func take() -> AVAudioBuffer? {
        defer { buffer = nil }
        return buffer
    }
}

private let aacStereo: AVAudioFormat? = {
    var asbd = AudioStreamBasicDescription(mSampleRate: AudioDrift.rate, mFormatID: kAudioFormatMPEG4AAC,
                                           mFormatFlags: UInt32(MPEG4ObjectID.AAC_LC.rawValue), mBytesPerPacket: 0,
                                           mFramesPerPacket: 1024, mBytesPerFrame: 0, mChannelsPerFrame: 2,
                                           mBitsPerChannel: 0, mReserved: 0)
    return AVAudioFormat(streamDescription: &asbd)
}()

private let pcmStereo = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: AudioDrift.rate, channels: 2,
                                      interleaved: false)

/// 48 kHz interleaved stereo to AAC-LC packets timed on the host clock.
final class AACEncoder {
    private static let frames = 1024
    private let pcmFormat: AVAudioFormat
    private let aacFormat: AVAudioFormat
    private let converter: AVAudioConverter
    /// Samples the encoder puts out before the first one it was given: the
    /// packets are stamped this much earlier, so decoded sound is in place.
    private let priming: Int
    private var pending: [Float] = []
    /// Where the next sample is expected.
    private var expected: Double?
    /// Host time of the first sample, had the input had no gaps.
    private var start = 0.0
    private var packets = 0

    init(bitrate: Int) throws {
        guard let pcm = pcmStereo, let aac = aacStereo, let conv = AVAudioConverter(from: pcm, to: aac) else {
            throw EngineError("No AAC encoder")
        }
        conv.bitRate = bitrate
        pcmFormat = pcm
        aacFormat = aac
        converter = conv
        priming = Int(conv.primeInfo.leadingFrames)
    }

    /// Adds samples that start at host time `time`; returns the packets they
    /// complete.
    func push(_ samples: [Float], at time: Double) -> [LiveAudio.Packet] {
        if expected.map({ abs($0 - time) > 0.005 }) ?? true {
            // The timeline jumped: go on from there.
            pending = []
            start = time - Double(packets * Self.frames) / AudioDrift.rate
        }
        expected = time + Double(samples.count / 2) / AudioDrift.rate
        pending += samples
        var out: [LiveAudio.Packet] = []
        var used = 0
        while pending.count - used >= Self.frames * 2 {
            encode(pending[used..<(used + Self.frames * 2)], into: &out)
            used += Self.frames * 2
        }
        pending.removeFirst(used)
        return out
    }

    private func encode(_ block: ArraySlice<Float>, into packetsOut: inout [LiveAudio.Packet]) {
        guard let pcm = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: AVAudioFrameCount(Self.frames)),
              let data = pcm.floatChannelData else { return }
        pcm.frameLength = AVAudioFrameCount(Self.frames)
        let first = block.startIndex
        for i in 0..<Self.frames {
            data[0][i] = block[first + i * 2]
            data[1][i] = block[first + i * 2 + 1]
        }
        let feed = ConverterFeed(pcm)
        while true {
            let out = AVAudioCompressedBuffer(format: aacFormat, packetCapacity: 1,
                                              maximumPacketSize: converter.maximumOutputPacketSize)
            var error: NSError?
            let status = converter.convert(to: out, error: &error) { _, state in
                guard let b = feed.take() else { state.pointee = .noDataNow; return nil }
                state.pointee = .haveData
                return b
            }
            guard status != .error, out.packetCount > 0 else { return }
            let size = Int(out.packetDescriptions?[0].mDataByteSize ?? out.byteLength)
            let bytes = Array(UnsafeBufferPointer(start: out.data.assumingMemoryBound(to: UInt8.self), count: size))
            let pts = start + Double(packets * Self.frames - priming) / AudioDrift.rate
            packets += 1
            packetsOut.append(LiveAudio.Packet(data: bytes, pts: pts))
        }
    }
}

/// Decodes `AACEncoder`'s packets. The first two or so of a run are the
/// decoder's warm-up and don't sound right.
final class AACDecoder {
    private let pcmFormat: AVAudioFormat
    private let aacFormat: AVAudioFormat
    private let converter: AVAudioConverter

    init() throws {
        guard let pcm = pcmStereo, let aac = aacStereo, let conv = AVAudioConverter(from: aac, to: pcm) else {
            throw EngineError("No AAC decoder")
        }
        pcmFormat = pcm
        aacFormat = aac
        converter = conv
    }

    /// Interleaved stereo that starts at the packet's `pts`.
    func decode(_ p: LiveAudio.Packet) -> [Float] {
        guard !p.data.isEmpty, let out = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: 1024) else { return [] }
        let packet = AVAudioCompressedBuffer(format: aacFormat, packetCapacity: 1, maximumPacketSize: p.data.count)
        p.data.withUnsafeBytes { bytes in
            if let from = bytes.baseAddress { packet.data.copyMemory(from: from, byteCount: bytes.count) }
        }
        packet.byteLength = UInt32(p.data.count)
        packet.packetCount = 1
        packet.packetDescriptions?[0] = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0,
                                                                     mDataByteSize: UInt32(p.data.count))
        let feed = ConverterFeed(packet)
        var error: NSError?
        let status = converter.convert(to: out, error: &error) { _, state in
            guard let b = feed.take() else { state.pointee = .noDataNow; return nil }
            state.pointee = .haveData
            return b
        }
        guard status != .error, let data = out.floatChannelData else { return [] }
        let n = Int(out.frameLength)
        var samples = [Float](repeating: 0, count: n * 2)
        for i in 0..<n {
            samples[i * 2] = data[0][i]
            samples[i * 2 + 1] = data[1][i]
        }
        return samples
    }
}

/// PCM sample buffers as interleaved float samples, and back.
enum PCM {
    /// The first two channels of `sb` (mono on both sides), whatever its
    /// sample type; nil if it isn't PCM.
    static func stereo(_ sb: CMSampleBuffer) -> (rate: Double, samples: [Float])? {
        guard let fmt = sb.formatDescription,
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fmt)?.pointee,
              asbd.mFormatID == kAudioFormatLinearPCM, asbd.mSampleRate > 0,
              asbd.mFormatFlags & kAudioFormatFlagIsBigEndian == 0 else { return nil }
        let frames = sb.numSamples
        let channels = max(Int(asbd.mChannelsPerFrame), 1)
        let float = asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0
        let planar = asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        // Bytes from one sample of a channel to the next, and of one sample.
        let stride = Int(asbd.mBytesPerFrame)
        let width = planar ? stride : stride / channels
        guard frames > 0, width > 0 else { return nil }

        func read(_ p: UnsafeRawPointer, _ at: Int) -> Float {
            switch (float, width) {
            case (true, 4): return p.loadUnaligned(fromByteOffset: at, as: Float.self)
            case (true, 8): return Float(p.loadUnaligned(fromByteOffset: at, as: Double.self))
            case (false, 2): return Float(p.loadUnaligned(fromByteOffset: at, as: Int16.self)) / 32768
            case (false, 4): return Float(Double(p.loadUnaligned(fromByteOffset: at, as: Int32.self)) / 2_147_483_648)
            case (false, 3):
                let lo = UInt32(p.load(fromByteOffset: at, as: UInt8.self))
                let mid = UInt32(p.load(fromByteOffset: at + 1, as: UInt8.self))
                let hi = UInt32(p.load(fromByteOffset: at + 2, as: UInt8.self))
                return Float(Double(Int32(bitPattern: lo << 8 | mid << 16 | hi << 24)) / 2_147_483_648)
            default: return 0
            }
        }

        var out = [Float](repeating: 0, count: frames * 2)
        try? sb.withAudioBufferList { list, _ in
            guard list.count > 0 else { return }
            for side in 0..<2 {
                let ch = min(side, channels - 1)
                let buffer = list[planar ? min(ch, list.count - 1) : 0]
                guard let raw = buffer.mData else { continue }
                let base = UnsafeRawPointer(raw)
                let offset = planar ? 0 : ch * width
                let have = min(frames, Int(buffer.mDataByteSize) / stride)
                for i in 0..<have { out[i * 2 + side] = read(base, i * stride + offset) }
            }
        }
        return (asbd.mSampleRate, out)
    }

    /// Interleaved float samples as a sample buffer that starts at `time`.
    static func buffer(_ samples: [Float], channels: Int = 2, rate: Double = AudioDrift.rate, at time: CMTime) -> CMSampleBuffer? {
        guard channels > 0, samples.count >= channels else { return nil }
        let frame = UInt32(channels * 4)
        var asbd = AudioStreamBasicDescription(mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
                                               mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                                               mBytesPerPacket: frame, mFramesPerPacket: 1, mBytesPerFrame: frame,
                                               mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 32, mReserved: 0)
        var made: CMAudioFormatDescription?
        guard CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0,
                                             magicCookie: nil, extensions: nil, formatDescriptionOut: &made) == noErr,
              let format = made else { return nil }
        let bytes = samples.count * 4
        var memory: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: bytes, blockAllocator: nil,
                                                 customBlockSource: nil, offsetToData: 0, dataLength: bytes,
                                                 flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &memory) == noErr,
              let block = memory else { return nil }
        let copied = samples.withUnsafeBytes { p -> OSStatus in
            guard let from = p.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(with: from, blockBuffer: block, offsetIntoDestination: 0, dataLength: bytes)
        }
        guard copied == noErr else { return nil }
        var out: CMSampleBuffer?
        let status = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: samples.count / channels,
            presentationTimeStamp: time, packetDescriptions: nil, sampleBufferOut: &out)
        return status == noErr ? out : nil
    }
}
