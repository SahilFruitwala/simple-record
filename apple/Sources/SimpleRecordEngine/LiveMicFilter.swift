@preconcurrency import AVFoundation
import CoreMedia
import SimpleRecordKit

/// Applies `MicFilters` to microphone buffers as they arrive, returning
/// filtered copies (the capture's buffers are left alone). Float PCM only;
/// anything else passes through. Settings and mute can change at any time
/// from any thread; they apply from the next buffer.
final class LiveMicFilter: @unchecked Sendable {
    private let lock = NSLock()
    private var wanted = MicFilterSettings()
    private var wantMuted = false
    private var chain: MicFilters?

    func set(_ settings: MicFilterSettings, muted: Bool) {
        lock.withLock { wanted = settings; wantMuted = muted }
    }

    /// How late filtered audio is, in seconds.
    var latency: Double {
        lock.withLock { chain?.latency ?? 0 }
    }

    func process(_ sb: CMSampleBuffer) -> CMSampleBuffer {
        let (settings, muted) = lock.withLock { (wanted, wantMuted) }
        guard settings.any || muted else { return sb }
        guard let fmt = sb.formatDescription,
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fmt)?.pointee,
              asbd.mFormatID == kAudioFormatLinearPCM, asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              asbd.mBitsPerChannel == 32 else { return sb }
        let format = AVAudioFormat(cmAudioFormatDescription: fmt)
        let frames = AVAudioFrameCount(sb.numSamples)
        guard frames > 0, let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return sb }
        buf.frameLength = frames
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sb, at: 0, frameCount: Int32(frames),
                                                           into: buf.mutableAudioBufferList) == noErr else { return sb }
        let channels = Int(format.channelCount)
        let n = Int(frames)
        lock.lock()
        if chain == nil || chain!.sampleRate != format.sampleRate {
            chain = MicFilters(sampleRate: format.sampleRate, settings: settings)
        }
        chain!.settings = settings
        chain!.muted = muted
        if let data = buf.floatChannelData, channels > 0 {
            if format.isInterleaved {
                // De-interleave the first two channels, filter, put them back.
                let p = data[0]
                var l = (0..<n).map { p[$0 * channels] }
                var r = channels > 1 ? (0..<n).map { p[$0 * channels + 1] } : []
                l.withUnsafeMutableBufferPointer { lp in
                    if channels > 1 {
                        r.withUnsafeMutableBufferPointer { rp in chain!.process(lp, rp) }
                    } else {
                        chain!.process(lp, nil)
                    }
                }
                for i in 0..<n {
                    p[i * channels] = l[i]
                    if channels > 1 { p[i * channels + 1] = r[i] }
                    // Any further channels follow the left one.
                    for c in 2..<max(channels, 2) { p[i * channels + c] = l[i] }
                }
            } else {
                let left = UnsafeMutableBufferPointer(start: data[0], count: n)
                let right = channels > 1 ? UnsafeMutableBufferPointer(start: data[1], count: n) : nil
                chain!.process(left, right)
                for c in 2..<max(channels, 2) { data[c].update(from: data[0], count: n) }
            }
        }
        lock.unlock()
        var out: CMSampleBuffer?
        guard CMAudioSampleBufferCreateWithPacketDescriptions(allocator: nil, dataBuffer: nil, dataReady: false,
                                                              makeDataReadyCallback: nil, refcon: nil, formatDescription: fmt,
                                                              sampleCount: CMItemCount(frames),
                                                              presentationTimeStamp: sb.presentationTimeStamp,
                                                              packetDescriptions: nil, sampleBufferOut: &out) == noErr,
              let out,
              CMSampleBufferSetDataBufferFromAudioBufferList(out, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
                                                             flags: 0, bufferList: buf.audioBufferList) == noErr
        else { return sb }
        return out
    }
}
