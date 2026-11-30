@preconcurrency import AVFoundation
import CoreMedia
import Foundation

/// System audio and the microphone mixed into one stereo 48 kHz stream and
/// encoded to AAC-LC in 1024-sample packets, for streams.
public final class LiveAudio: @unchecked Sendable {
    public struct Packet: Sendable {
        var data: [UInt8]
        /// Host-clock seconds of the first sample.
        var pts: Double
    }

    private let lock = NSLock()
    private var system: [Float] = [] // interleaved stereo
    private var mic: [Float] = []
    private var clock: Double?       // host time of the next sample out
    private let rate = 48000.0
    private let pcmFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 2, interleaved: false)!
    private let converter: AVAudioConverter
    private let aacFormat: AVAudioFormat
    /// Each encoded packet (on the audio queue).
    var onPacket: ((Packet) -> Void)?

    init(bitrate: Int = 160_000) throws {
        var asbd = AudioStreamBasicDescription(mSampleRate: 48000, mFormatID: kAudioFormatMPEG4AAC,
                                               mFormatFlags: UInt32(MPEG4ObjectID.AAC_LC.rawValue), mBytesPerPacket: 0,
                                               mFramesPerPacket: 1024, mBytesPerFrame: 0, mChannelsPerFrame: 2,
                                               mBitsPerChannel: 0, mReserved: 0)
        guard let aac = AVAudioFormat(streamDescription: &asbd),
              let conv = AVAudioConverter(from: pcmFormat, to: aac) else { throw EngineError("No AAC encoder") }
        conv.bitRate = bitrate
        aacFormat = aac
        converter = conv
    }

    /// Adds a buffer from the screen capture (system audio or microphone).
    func add(_ sb: CMSampleBuffer, kind: ScreenCapture.AudioKind) {
        guard let fmt = sb.formatDescription,
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fmt)?.pointee,
              asbd.mFormatID == kAudioFormatLinearPCM, abs(asbd.mSampleRate - rate) < 1 else { return }
        let float = asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0
        let nonInterleaved = asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        let channels = Int(asbd.mChannelsPerFrame)
        guard float, channels > 0 else { return }
        var stereo: [Float] = []
        try? sb.withAudioBufferList { list, _ in
            let frames = sb.numSamples
            stereo = [Float](repeating: 0, count: frames * 2)
            func sample(_ ch: Int, _ i: Int) -> Float {
                if nonInterleaved {
                    let b = list[min(ch, list.count - 1)]
                    guard let p = b.mData?.assumingMemoryBound(to: Float.self) else { return 0 }
                    return i < Int(b.mDataByteSize) / 4 ? p[i] : 0
                }
                guard let p = list[0].mData?.assumingMemoryBound(to: Float.self) else { return 0 }
                return p[i * channels + min(ch, channels - 1)]
            }
            for i in 0..<frames {
                stereo[i * 2] = sample(0, i)
                stereo[i * 2 + 1] = sample(channels > 1 ? 1 : 0, i)
            }
        }
        lock.lock()
        if clock == nil { clock = sb.presentationTimeStamp.seconds }
        if kind == .system { system += stereo } else { mic += stereo }
        // Whichever source is running sets the pace; the other is mixed in
        // as far as it has arrived. A source that stops sending is dropped.
        var blocks: [([Float], Double)] = []
        let need = 1024 * 2
        while system.count >= need || mic.count >= need {
            var out = [Float](repeating: 0, count: need)
            for (i, v) in system.prefix(need).enumerated() { out[i] += v }
            for (i, v) in mic.prefix(need).enumerated() { out[i] += v }
            system.removeFirst(min(need, system.count))
            mic.removeFirst(min(need, mic.count))
            for i in out.indices { out[i] = max(-1, min(1, out[i])) }
            blocks.append((out, clock ?? 0))
            clock = (clock ?? 0) + 1024 / rate
        }
        // Keep the queues short if one source lags far behind.
        if system.count > need * 8 { system.removeFirst(system.count - need * 2) }
        if mic.count > need * 8 { mic.removeFirst(mic.count - need * 2) }
        lock.unlock()
        for (block, pts) in blocks { encode(block, pts: pts) }
    }

    private func encode(_ interleaved: [Float], pts: Double) {
        guard let pcm = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: 1024),
              let l = pcm.floatChannelData?[0], let r = pcm.floatChannelData?[1] else { return }
        pcm.frameLength = 1024
        for i in 0..<1024 { l[i] = interleaved[i * 2]; r[i] = interleaved[i * 2 + 1] }
        let out = AVAudioCompressedBuffer(format: aacFormat, packetCapacity: 1, maximumPacketSize: converter.maximumOutputPacketSize)
        var fed = false
        var err: NSError?
        let status = converter.convert(to: out, error: &err) { _, outStatus in
            if fed { outStatus.pointee = .noDataNow; return nil }
            fed = true
            outStatus.pointee = .haveData
            return pcm
        }
        guard status != .error, out.packetCount > 0 else { return }
        let size = Int(out.packetDescriptions?[0].mDataByteSize ?? out.byteLength)
        let bytes = Array(UnsafeBufferPointer(start: out.data.assumingMemoryBound(to: UInt8.self), count: size))
        onPacket?(Packet(data: bytes, pts: pts))
    }
}
