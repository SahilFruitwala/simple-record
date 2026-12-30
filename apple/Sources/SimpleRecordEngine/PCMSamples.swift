import CoreAudio
import CoreMedia
import Foundation
import SimpleRecordKit

/// Uncompressed sound decoded from a capture's buffer to interleaved floats,
/// at the source's own rate. Everything the recorder writes goes through
/// this one format, whatever layout the device sends, so silence, trims and
/// easing work the same for all of them, and a device that changes its
/// format mid-recording doesn't break the track.
struct PCMSamples {
    var rate: Double
    let channels: Int
    var samples: [Float]

    var frames: Int { samples.count / channels }
    var seconds: Double { Double(frames) / rate }

    init(rate: Double, channels: Int, samples: [Float]) {
        self.rate = rate; self.channels = channels; self.samples = samples
    }

    /// Decodes `sb` to `channels` (1 or 2) channels, or nil if it isn't PCM
    /// this knows. Stereo to mono averages the first two channels; mono to
    /// stereo plays in both.
    init?(_ sb: CMSampleBuffer, channels: Int) {
        guard let asbd = sb.formatDescription?.audioStreamBasicDescription, asbd.mFormatID == kAudioFormatLinearPCM,
              asbd.mSampleRate > 0, asbd.mChannelsPerFrame > 0, asbd.mBytesPerFrame > 0,
              asbd.mFormatFlags & kAudioFormatFlagIsBigEndian == 0,
              let read = Self.reader(float: asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0, bits: Int(asbd.mBitsPerChannel))
        else { return nil }
        let planar = asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        let stride = Int(asbd.mBytesPerFrame)
        let width = planar ? stride : stride / Int(asbd.mChannelsPerFrame)
        guard width * 8 == Int(asbd.mBitsPerChannel) else { return nil }
        let count = sb.numSamples
        let have = Int(asbd.mChannelsPerFrame)
        var out = [Float](repeating: 0, count: count * channels)
        let decoded: Bool? = try? sb.withAudioBufferList { list, _ -> Bool in
            func channel(_ c: Int, _ add: (Int, Float) -> Void) -> Bool {
                let buffer = planar ? c : 0, first = planar ? 0 : c * width
                guard buffer < list.count, let data = list[buffer].mData,
                      Int(list[buffer].mDataByteSize) >= count * stride else { return false }
                let p = UnsafeRawPointer(data)
                for i in 0..<count { add(i, read(p, i * stride + first)) }
                return true
            }
            if channels == 1 {
                let gain: Float = have > 1 ? 0.5 : 1
                for c in 0..<min(have, 2) {
                    guard channel(c, { i, v in out[i] += v * gain }) else { return false }
                }
            } else {
                for c in 0..<channels {
                    guard channel(min(c, have - 1), { i, v in out[i * channels + c] = v }) else { return false }
                }
            }
            return true
        }
        guard decoded == true, count > 0 else { return nil }
        self.init(rate: asbd.mSampleRate, channels: channels, samples: out)
    }

    /// Reads one sample at a byte offset.
    private static func reader(float: Bool, bits: Int) -> ((UnsafeRawPointer, Int) -> Float)? {
        switch (float, bits) {
        case (true, 32): return { $0.loadUnaligned(fromByteOffset: $1, as: Float.self) }
        case (true, 64): return { Float($0.loadUnaligned(fromByteOffset: $1, as: Double.self)) }
        case (false, 16): return { Float($0.loadUnaligned(fromByteOffset: $1, as: Int16.self)) / 32768 }
        case (false, 32): return { Float($0.loadUnaligned(fromByteOffset: $1, as: Int32.self)) / 2_147_483_648 }
        case (false, 24):
            return { p, at in
                let low = UInt32(p.load(fromByteOffset: at, as: UInt8.self))
                let mid = UInt32(p.load(fromByteOffset: at + 1, as: UInt8.self))
                let high = UInt32(p.load(fromByteOffset: at + 2, as: UInt8.self))
                let v = Int32(bitPattern: low << 8 | mid << 16 | high << 24)
                return Float(v) / 2_147_483_648
            }
        default: return nil
        }
    }

    /// Frames `range`, clamped to what there is.
    func slice(_ range: Range<Int>) -> PCMSamples {
        let r = range.clamped(to: 0..<frames)
        return PCMSamples(rate: rate, channels: channels,
                          samples: Array(samples[(r.lowerBound * channels)..<(r.upperBound * channels)]))
    }

    /// The same sound stretched to `frames` frames.
    func stretched(to frames: Int) -> PCMSamples {
        PCMSamples(rate: rate, channels: channels, samples: AudioDrift.stretch(samples, channels: channels, to: frames))
    }

    /// The same sound at another rate. Linear, which is enough for the rare
    /// device that changes its rate during a recording.
    func converted(to rate: Double) -> PCMSamples {
        guard abs(rate - self.rate) > 0.5 else { return self }
        var out = stretched(to: max(1, Int((Double(frames) * rate / self.rate).rounded())))
        out.rate = rate
        return out
    }

    /// A sample buffer whose first sample is number `index` of a track that
    /// starts at `start`.
    func buffer(at index: Int64, from start: CMTime = .zero) -> CMSampleBuffer? {
        guard frames > 0, let format = Self.format(rate: rate, channels: channels) else { return nil }
        let bytes = samples.count * MemoryLayout<Float>.size
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: bytes, blockAllocator: nil,
                                                 customBlockSource: nil, offsetToData: 0, dataLength: bytes,
                                                 flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr,
              let block else { return nil }
        let copied = samples.withUnsafeBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(with: base, blockBuffer: block, offsetIntoDestination: 0, dataLength: bytes)
        }
        guard copied == noErr else { return nil }
        var out: CMSampleBuffer?
        let time = start + CMTime(value: index, timescale: CMTimeScale(rate.rounded()))
        guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block, formatDescription: format,
                                                                   sampleCount: frames, presentationTimeStamp: time,
                                                                   packetDescriptions: nil, sampleBufferOut: &out) == noErr
        else { return nil }
        return out
    }

    private static func format(rate: Double, channels: Int) -> CMAudioFormatDescription? {
        let frame = UInt32(channels * MemoryLayout<Float>.size)
        var asbd = AudioStreamBasicDescription(mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
                                               mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                                               mBytesPerPacket: frame, mFramesPerPacket: 1, mBytesPerFrame: frame,
                                               mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 32, mReserved: 0)
        var out: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0,
                                       magicCookie: nil, extensions: nil, formatDescriptionOut: &out)
        return out
    }
}
