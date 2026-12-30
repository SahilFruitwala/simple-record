@preconcurrency import AVFoundation
import CoreMedia
import Foundation
import SimpleRecordKit

/// One movie file of raw media: a hardware-encoded video track and any
/// number of AAC audio tracks, through AVAssetWriter. Use it from one queue.
///
/// Nothing is lost to a busy encoder: frames and sound wait and are written
/// later with their own times.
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
    private var audio: [Track] = []
    private let fps: Int
    private var start: CMTime?
    private var pictures: PictureQueue<CVPixelBuffer>
    /// The last frame written. Holding it costs the capture nothing: the
    /// live preview keeps the same one.
    private var shown: CVPixelBuffer?
    private var refused = 0
    /// Buffers the encoders took, to see whether they still do.
    private var handed = 0
    private var finishing = false
    private var closed = false

    /// Frames lost because the encoder couldn't keep up (or refused them, or
    /// because they came out of order).
    public var framesDropped: Int { pictures.dropped + refused }
    /// Audio buffers lost the same way, or in a format that can't be read.
    public private(set) var soundsDropped = 0
    /// Why writing failed, as soon as it has. The file is still good up to
    /// its last fragment.
    public private(set) var error: Error?

    /// `maxWaiting`: how many frames may wait for a busy encoder. Each one is
    /// a buffer the capture can't reuse, and ScreenCapture has six: with
    /// three waiting and one kept as the last written, two are left to fill.
    /// That rides out a stall of 50 ms at 60 fps.
    public init(url: URL, width: Int, height: Int, fps: Int, codec: VideoCodec, megabits: Double,
                audioTracks: [AudioTrack] = [], maxWaiting: Int = 3) throws {
        self.url = url
        self.fps = max(fps, 1)
        pictures = PictureQueue(limit: maxWaiting)
        try? FileManager.default.removeItem(at: url)
        writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        // A crash or power loss leaves a file that plays up to its last
        // fragment.
        writer.movieFragmentInterval = CMTime(value: 2, timescale: 1)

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
            settings[AVVideoCompressionPropertiesKey] = [
                AVVideoAverageBitRateKey: Int(megabits * 1_000_000),
                AVVideoExpectedSourceFrameRateKey: fps,
                AVVideoMaxKeyFrameIntervalKey: fps,
                AVVideoAllowFrameReorderingKey: false,
            ] as [String: Any]
        case .prores:
            settings[AVVideoCodecKey] = AVVideoCodecType.proRes422
        }
        video = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        video.expectsMediaDataInRealTime = true
        video.mediaTimeScale = Self.timescale
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: nil)
        guard writer.canAdd(video) else { throw EngineError("Can't write \(codec.label) at \(width)x\(height)") }
        writer.add(video)

        for t in audioTracks {
            var layout = AudioChannelLayout()
            layout.mChannelLayoutTag = t.channels == 1 ? kAudioChannelLayoutTag_Mono : kAudioChannelLayoutTag_Stereo
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48000,
                AVNumberOfChannelsKey: t.channels,
                AVEncoderBitRateKey: t.channels == 1 ? 128_000 : 192_000,
                AVChannelLayoutKey: Data(bytes: &layout, count: MemoryLayout<AudioChannelLayout>.size),
            ])
            input.expectsMediaDataInRealTime = true
            let title = AVMutableMetadataItem()
            title.identifier = .commonIdentifierTitle
            title.value = t.name as NSString
            input.metadata = [title]
            // Leaving one out would give the next track its number.
            guard writer.canAdd(input) else { throw EngineError("Can't record the \(t.name.lowercased())") }
            writer.add(input)
            audio.append(Track(input: input, channels: t.channels))
        }
        guard writer.startWriting() else {
            throw writer.error ?? EngineError("Can't write \(url.lastPathComponent)")
        }
    }

    /// The file's time zero. Media before it is dropped.
    public func start(at time: CMTime) {
        guard start == nil, writer.status == .writing else { return }
        writer.startSession(atSourceTime: time)
        start = time
    }

    /// Appends a frame shown from `time` (frames may come at any rate). It
    /// waits its turn if the encoder is busy: call `pump` now and then, since
    /// the next frame may be a long time coming.
    public func append(_ pb: CVPixelBuffer, at time: CMTime) {
        guard let start, time >= start, !finishing, error == nil else { return }
        pictures.add(pb, at: Self.ticks(time))
        pump()
        pictures.trim()
    }

    /// Appends sound that starts at the buffer's own time.
    public func appendAudio(_ sb: CMSampleBuffer, track: Int) {
        guard audio.indices.contains(track) else { return }
        guard let pcm = PCMSamples(sb, channels: audio[track].channels) else { soundsDropped += 1; return }
        appendAudio(pcm, at: sb.presentationTimeStamp.seconds, track: track)
    }

    /// Appends sound that starts at `seconds` on the file's timeline. Gaps
    /// before it become silence and overlaps are trimmed, so all sound stays
    /// at its time. It waits its turn if the encoder is busy.
    func appendAudio(_ pcm: PCMSamples, at seconds: Double, track: Int) {
        guard let start, audio.indices.contains(track), !finishing, error == nil else { return }
        let t = audio[track]
        guard pcm.channels == t.channels, t.waitingSeconds < Self.maxAudioBacklog else { soundsDropped += 1; return }
        // The first buffer sets the track's rate; it can't change after.
        var line = t.line ?? AudioContinuity(rate: pcm.rate)
        let sound = pcm.converted(to: line.rate)
        let before = line.written
        if let p = line.place(at: seconds - start.seconds, count: sound.frames) {
            if p.silence > 0 { t.waiting.append(.silence(at: before, frames: p.silence)) }
            let kept = sound.slice(p.skip..<sound.frames).stretched(to: p.frames)
            t.waiting.append(.sound(kept, at: before + Int64(p.silence)))
        }
        t.line = line
        pump()
    }

    /// Hands waiting media to the encoders as far as they take it.
    public func pump() {
        guard let start, !closed else { return }
        checkWriter()
        while error == nil, video.isReadyForMoreMediaData, let next = pictures.next() {
            if adaptor.append(next.picture, withPresentationTime: CMTime(value: next.time, timescale: Self.timescale)) {
                shown = next.picture
                handed += 1
            } else {
                refused += 1
                checkWriter()
            }
        }
        for t in audio {
            while error == nil, !t.waiting.isEmpty, t.input.isReadyForMoreMediaData {
                if let sb = t.next(from: start), t.input.append(sb) {
                    handed += 1
                } else {
                    soundsDropped += 1
                    checkWriter()
                }
            }
        }
    }

    /// Keeps every track going up to `now`, the recording's time. A still
    /// screen sends no frames and a missing microphone no sound, but the
    /// writer interleaves its tracks, and a crash-safe fragment can't hold
    /// time that a track has no media for. So a picture that stood still for a
    /// second is written again (which costs next to nothing), and a track
    /// with no sound for some seconds gets silence. Both stay well behind
    /// `now`: media captured earlier may still arrive.
    func keepUp(to now: CMTime) {
        guard let start, !finishing, error == nil else { return }
        let at = Self.ticks(now), second = Int64(Self.timescale)
        if pictures.waiting.isEmpty, let shown, let newest = pictures.newest, at - newest > second {
            pictures.add(shown, at: at - second / 2)
        }
        let seconds = (now - start).seconds
        for t in audio {
            // Give the device time to set the track's rate.
            guard t.line != nil || seconds > 10 else { continue }
            if seconds - (t.line?.seconds ?? 0) > 3 { fill(t, to: seconds - 2) }
        }
        pump()
    }

    private func fill(_ t: Track, to seconds: Double) {
        var line = t.line ?? AudioContinuity(rate: AudioDrift.rate)
        let before = line.written
        let n = line.fill(to: seconds)
        if n > 0 { t.waiting.append(.silence(at: before, frames: n)) }
        t.line = line
    }

    /// Notes that writing failed (a full disk, say). What was written before
    /// stays in the file, up to its last fragment.
    private func checkWriter() {
        guard error == nil, writer.status == .failed else { return }
        error = writer.error ?? EngineError("Couldn't write \(url.lastPathComponent)")
        pictures.clear()
        shown = nil
        for t in audio { t.waiting.removeAll() }
    }

    /// Ends every track at `end` and completes the file.
    public func finish(at end: CMTime) async throws {
        guard let start, !finishing else {
            if self.start == nil, writer.status == .writing { writer.cancelWriting() }
            throw error ?? EngineError("Nothing was recorded")
        }
        let frame = CMTime(value: 1, timescale: CMTimeScale(fps))
        let end = max(end, start + frame)
        checkWriter()
        if error == nil {
            pictures.cut(from: Self.ticks(end))
            // The last picture stays up to the end, however long ago it came.
            // Ending the session there trims the track but isn't documented
            // to extend it, so write the picture again for the last frame.
            let last = Self.ticks(end - frame)
            if let still = pictures.waiting.last?.picture ?? shown, let newest = pictures.newest, last > newest {
                pictures.add(still, at: last)
            }
            // An audio track with nothing in it would be left out of the
            // file, and the others would take its number.
            for t in audio { fill(t, to: (end - start).seconds) }
        }
        finishing = true
        await drain()
        closed = true
        shown = nil
        guard error == nil, writer.status == .writing else {
            throw error ?? writer.error ?? EngineError("Couldn't finish \(url.lastPathComponent)")
        }
        writer.endSession(atSourceTime: end)
        await writer.finishWriting()
        guard writer.status == .completed else {
            let failure: Error = writer.error ?? EngineError("Couldn't finish \(url.lastPathComponent)")
            error = failure
            throw failure
        }
        guard hasPicture else { throw EngineError("No picture was recorded") }
    }

    /// Whether any frame was written.
    var hasPicture: Bool { pictures.newest != nil }

    var hasWaiting: Bool { !pictures.waiting.isEmpty || audio.contains { !$0.waiting.isEmpty } }

    /// Writes what is still waiting, giving up after ten seconds without
    /// progress. A track is closed as soon as it is done, so that the writer
    /// doesn't hold the others back for it.
    private func drain() async {
        var videoOpen = true, open = audio
        var before = handed, stalled = 0
        while error == nil, writer.status == .writing {
            pump()
            guard error == nil, writer.status == .writing else { break }
            if videoOpen, pictures.waiting.isEmpty { video.markAsFinished(); videoOpen = false }
            open.removeAll { (t: Track) -> Bool in
                guard t.waiting.isEmpty else { return false }
                t.input.markAsFinished()
                return true
            }
            if !videoOpen, open.isEmpty { return }
            stalled = handed == before ? stalled + 1 : 0
            before = handed
            if stalled > 1000 { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        checkWriter()
        // The encoder is stuck: complete the file with what it took.
        if error == nil, writer.status == .writing {
            pictures.clear()
            if videoOpen { video.markAsFinished() }
            for t in open {
                soundsDropped += t.waiting.count
                t.waiting.removeAll()
                t.input.markAsFinished()
            }
        }
    }

    private static let timescale = PictureQueue<CVPixelBuffer>.timescale

    private static func ticks(_ t: CMTime) -> Int64 {
        t.convertScale(timescale, method: .roundHalfAwayFromZero).value
    }

    /// Seconds of sound that may wait for a stalled encoder (about 400 KB a
    /// second). Past that, buffers are dropped before they are placed, so
    /// they turn into silence and later sound keeps its time.
    private static let maxAudioBacklog = 60.0

    /// One audio track and the sound waiting for it.
    private final class Track {
        enum Piece {
            case silence(at: Int64, frames: Int)
            case sound(PCMSamples, at: Int64)
        }

        let input: AVAssetWriterInput
        let channels: Int
        var line: AudioContinuity?
        var waiting: [Piece] = []

        init(input: AVAssetWriterInput, channels: Int) { self.input = input; self.channels = channels }

        /// How much recorded sound is waiting (silence takes no memory).
        var waitingSeconds: Double {
            waiting.reduce(0.0) { (sum: Double, piece: Piece) -> Double in
                if case .sound(let pcm, _) = piece { return sum + pcm.seconds }
                return sum
            }
        }

        /// The next buffer to write; silence comes a second at a time, so a
        /// long gap needs little memory.
        func next(from start: CMTime) -> CMSampleBuffer? {
            guard !waiting.isEmpty, let rate = line?.rate else { waiting.removeAll(); return nil }
            switch waiting[0] {
            case .sound(let pcm, let at):
                waiting.removeFirst()
                return pcm.buffer(at: at, from: start)
            case .silence(let at, let frames):
                let n = min(frames, max(Int(rate), 1))
                if n == frames { waiting.removeFirst() } else { waiting[0] = .silence(at: at + Int64(n), frames: frames - n) }
                let silence = PCMSamples(rate: rate, channels: channels, samples: [Float](repeating: 0, count: n * channels))
                return silence.buffer(at: at, from: start)
            }
        }
    }
}
