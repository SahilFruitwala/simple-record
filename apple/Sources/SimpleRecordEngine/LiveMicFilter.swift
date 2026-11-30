@preconcurrency import AVFoundation
import CoreMedia
import SimpleRecordKit

/// Applies `MicFilters` to microphone buffers as they arrive, returning
/// filtered copies (the capture's buffers are left alone). Float PCM only;
/// anything else passes through.
final class LiveMicFilter: @unchecked Sendable {
    private var filters: [MicFilters] = []
    private var rate = 0.0

    func process(_ sb: CMSampleBuffer) -> CMSampleBuffer {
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
        if filters.count != channels || rate != format.sampleRate {
            rate = format.sampleRate
            filters = (0..<channels).map { _ in MicFilters(sampleRate: format.sampleRate) }
        }
        if let data = buf.floatChannelData {
            if format.isInterleaved {
                // One filter over interleaved samples would mix channels: run per channel.
                let p = data[0]
                for c in 0..<channels {
                    var ch = (0..<Int(frames)).map { p[$0 * channels + c] }
                    filters[c].process(&ch)
                    for i in 0..<Int(frames) { p[i * channels + c] = ch[i] }
                }
            } else {
                for c in 0..<channels {
                    filters[c].process(UnsafeMutableBufferPointer(start: data[c], count: Int(frames)))
                }
            }
        }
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
