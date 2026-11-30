@preconcurrency import AVFoundation
import CoreMedia
import Foundation
import SimpleRecordKit

/// The last N seconds of the composed output, kept in memory as encoded
/// video and raw audio, saved to an MP4 on demand without stopping.
public final class ReplayBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var ring: ReplayRing<CMSampleBuffer, (CMSampleBuffer, ScreenCapture.AudioKind)>

    public init(seconds: Double) { ring = ReplayRing(seconds: seconds) }

    public var seconds: Double {
        get { lock.lock(); defer { lock.unlock() }; return ring.seconds }
        set { lock.lock(); ring.seconds = newValue; lock.unlock() }
    }

    /// Seconds kept now.
    public var span: Double { lock.lock(); defer { lock.unlock() }; return ring.span }

    /// Bytes held in memory now.
    public var bytes: Int { lock.lock(); defer { lock.unlock() }; return ring.bytes }

    func video(_ sb: CMSampleBuffer) {
        let t = RingTiming(pts: sb.presentationTimeStamp.seconds, key: sb.isKeyframe, size: sb.totalSampleSize)
        lock.lock(); ring.add(video: sb, t); lock.unlock()
    }

    func audio(_ sb: CMSampleBuffer, kind: ScreenCapture.AudioKind) {
        let t = RingTiming(pts: sb.presentationTimeStamp.seconds, size: sb.totalSampleSize)
        lock.lock(); ring.add(audio: (sb, kind), t); lock.unlock()
    }

    private func snapshot() -> ([CMSampleBuffer], [(CMSampleBuffer, ScreenCapture.AudioKind)]) {
        lock.lock(); defer { lock.unlock() }
        return (ring.video.map(\.1), ring.audio.map(\.1))
    }

    public func clear() { lock.lock(); ring.clear(); lock.unlock() }

    /// Writes what's kept to `url` (H.264 as encoded, audio to AAC, one
    /// track per source).
    public func save(to url: URL) async throws {
        let (video, audio) = snapshot()
        guard let first = video.first, let format = first.formatDescription else {
            throw EngineError("Nothing in the replay buffer yet")
        }
        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let vIn = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: format)
        vIn.expectsMediaDataInRealTime = false
        writer.add(vIn)
        var aIns: [ScreenCapture.AudioKind: AVAssetWriterInput] = [:]
        for kind in [ScreenCapture.AudioKind.system, .microphone] {
            guard let sample = audio.first(where: { $0.1 == kind })?.0, let fmt = sample.formatDescription,
                  let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fmt)?.pointee else { continue }
            let channels = min(Int(asbd.mChannelsPerFrame), 2)
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: asbd.mSampleRate,
                AVNumberOfChannelsKey: channels,
                AVEncoderBitRateKey: channels == 1 ? 96_000 : 160_000,
            ], sourceFormatHint: fmt)
            input.expectsMediaDataInRealTime = false
            if writer.canAdd(input) { writer.add(input); aIns[kind] = input }
        }
        guard writer.startWriting() else { throw writer.error ?? EngineError("Can't write the replay") }
        let start = first.presentationTimeStamp
        writer.startSession(atSourceTime: start)
        // Interleaved by time, so the writer never waits on one track for another.
        var items: [(CMTime, AVAssetWriterInput, CMSampleBuffer)] = video.map { ($0.presentationTimeStamp, vIn, $0) }
        for (sb, kind) in audio where sb.presentationTimeStamp >= start {
            if let input = aIns[kind] { items.append((sb.presentationTimeStamp, input, sb)) }
        }
        items.sort { $0.0 < $1.0 }
        for (_, input, sb) in items {
            var waited = 0
            while !input.isReadyForMoreMediaData, waited < 2000 {
                try await Task.sleep(nanoseconds: 1_000_000)
                waited += 1
            }
            input.append(sb)
        }
        vIn.markAsFinished()
        aIns.values.forEach { $0.markAsFinished() }
        if let last = video.last { writer.endSession(atSourceTime: last.presentationTimeStamp + CMTime(value: 1, timescale: 30)) }
        await writer.finishWriting()
        if writer.status != .completed { throw writer.error ?? EngineError("Couldn't save the replay") }
    }
}
