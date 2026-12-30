@preconcurrency import AVFoundation
import CoreMedia
import Foundation
import SimpleRecordKit

/// The last N seconds of the live outputs, kept in memory as encoded (H.264
/// and the mixed sound in AAC), saved to an MP4 on demand without stopping.
public final class ReplayBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var ring: ReplayRing<CMSampleBuffer, LiveAudio.Packet>

    /// Sound kept before the first frame: enough to warm the decoder up.
    private static let lead = 0.2

    public init(seconds: Double) { ring = ReplayRing(seconds: seconds, audioLead: Self.lead) }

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

    func audio(_ p: LiveAudio.Packet) {
        lock.lock(); ring.add(audio: p, RingTiming(pts: p.pts, size: p.data.count)); lock.unlock()
    }

    private func snapshot() -> ([CMSampleBuffer], [LiveAudio.Packet]) {
        lock.lock(); defer { lock.unlock() }
        return (ring.video.map(\.1), ring.audio.map(\.1))
    }

    public func clear() { lock.lock(); ring.clear(); lock.unlock() }

    /// Writes what's kept to `url`: the video as encoded, and one track of
    /// system audio and microphone together, since most players only play
    /// the first.
    public func save(to url: URL) async throws {
        let (video, audio) = snapshot()
        guard let first = video.first, let format = first.formatDescription, let last = video.last else {
            throw EngineError("Nothing in the replay buffer yet")
        }
        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        do {
            try await Self.write(video, audio, format: format, from: first.presentationTimeStamp, last: last, with: writer)
        } catch {
            if writer.status == .writing { writer.cancelWriting() }
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    private static func write(_ video: [CMSampleBuffer], _ audio: [LiveAudio.Packet], format: CMFormatDescription,
                              from start: CMTime, last: CMSampleBuffer, with writer: AVAssetWriter) async throws {
        let picture = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: format)
        picture.mediaTimeScale = 60000
        // As if in real time: otherwise one track waits for the other to
        // fill the interleaving window, and it is all in memory already.
        picture.expectsMediaDataInRealTime = true
        guard writer.canAdd(picture) else { throw EngineError("Can't write the replay") }
        writer.add(picture)
        // The sound is encoded again: the writer then notes the encoder's
        // delay in a way every player reads the same, where AAC cut out of
        // the middle of a stream is placed differently by each.
        var sound: AVAssetWriterInput?
        if !audio.isEmpty {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: AudioDrift.rate,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 192_000,
            ])
            input.expectsMediaDataInRealTime = true
            if writer.canAdd(input) {
                writer.add(input)
                sound = input
            }
        }
        guard writer.startWriting() else { throw writer.error ?? EngineError("Can't write the replay") }
        writer.startSession(atSourceTime: start)
        let length = last.duration.isNumeric && last.duration > .zero ? last.duration : CMTime(value: 1, timescale: 30)
        let end = last.presentationTimeStamp + length

        // Both tracks in time order, so the writer never waits on one for the other.
        var clip = try ClipAudio(audio, from: start.seconds)
        var next = sound == nil ? nil : clip.next()
        for sb in video {
            while let s = next, let sound, s.time <= sb.presentationTimeStamp {
                try await append(s.buffer, to: sound, of: writer)
                next = clip.next()
            }
            try await append(sb, to: picture, of: writer)
        }
        while let s = next, let sound, s.time < end {
            try await append(s.buffer, to: sound, of: writer)
            next = clip.next()
        }
        picture.markAsFinished()
        sound?.markAsFinished()
        writer.endSession(atSourceTime: end)
        await writer.finishWriting()
        if writer.status != .completed { throw writer.error ?? EngineError("Couldn't save the replay") }
    }

    private static func append(_ sb: CMSampleBuffer, to input: AVAssetWriterInput, of writer: AVAssetWriter) async throws {
        var waited = 0
        while !input.isReadyForMoreMediaData {
            guard writer.status == .writing, waited < 5000 else {
                throw writer.error ?? EngineError("Couldn't save the replay (the disk didn't keep up)")
            }
            try await Task.sleep(nanoseconds: 2_000_000)
            waited += 1
        }
        guard input.append(sb) else { throw writer.error ?? EngineError("Couldn't save the replay") }
    }
}

/// A replay's sound decoded as it is written, laid end to end from the
/// clip's start: the writer ignores holes, so they are filled with silence.
private struct ClipAudio {
    private let packets: [LiveAudio.Packet]
    private let decoder: AACDecoder
    private var index: Int
    /// The next sample to give out (48 kHz, host time).
    private var cursor: Int
    private var ready: (at: Int, samples: [Float])?

    init(_ packets: [LiveAudio.Packet], from start: Double) throws {
        self.packets = packets
        decoder = try AACDecoder()
        // A few packets early, for the decoder's warm-up.
        index = packets.firstIndex { $0.pts >= start - 0.15 } ?? packets.count
        cursor = Int((start * AudioDrift.rate).rounded())
    }

    mutating func next() -> (time: CMTime, buffer: CMSampleBuffer)? {
        while true {
            if ready == nil {
                guard index < packets.count else { return nil }
                let p = packets[index]
                index += 1
                let pcm = decoder.decode(p)
                let at = Int((p.pts * AudioDrift.rate).rounded())
                // A sample of rounding is not an overlap.
                let skip = cursor - at > 1 ? cursor - at : 0
                guard skip < pcm.count / 2 else { continue }
                ready = (at + skip, Array(pcm.dropFirst(skip * 2)))
            }
            guard let r = ready else { return nil }
            var samples = r.samples
            if r.at - cursor > 1 {
                samples = [Float](repeating: 0, count: min(r.at - cursor, 4096) * 2)
            } else {
                ready = nil
            }
            let time = CMTime(value: CMTimeValue(cursor), timescale: CMTimeScale(AudioDrift.rate))
            cursor += samples.count / 2
            if let b = PCM.buffer(samples, at: time) { return (time, b) }
        }
    }
}
