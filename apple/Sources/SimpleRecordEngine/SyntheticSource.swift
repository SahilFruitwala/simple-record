@preconcurrency import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import SimpleRecordKit

/// A made-up screen, camera, system audio and microphone on the host clock,
/// for tests on a Mac with no screen, devices or permissions. Once a second
/// the picture flashes white for a frame and both sounds beep at the same
/// instant, so a recording of it shows how far picture and sound have come
/// apart. The same options always give the same media. Ported from zerorec's
/// synth.rs.
final class SyntheticSource: @unchecked Sendable {
    struct Options: Sendable {
        var fps = 30
        var screenSize = (1280, 720)
        var cameraSize: (Int, Int)?
        /// Seconds of media.
        var seconds = 3.8
        /// How many frames each flash stays white. One is the sharpest mark;
        /// a clip played at 2x needs two or it may skip the flash.
        var flashFrames = 1
        /// Seconds the microphone starts after everything else.
        var micStart = 0.0
        /// Lose every Nth audio buffer, like a glitching device (0: none).
        var dropAudioEvery = 0
        /// How fast the audio devices' clock runs against the host clock.
        var audioDriftPPM = 0.0
    }

    /// Length of each beep.
    static let beepSeconds = 0.04
    static let beepLevel: Float = 0.4
    private static let rate = 48000.0
    /// 10 ms.
    private static let audioChunk = 480

    /// RawRecorder moves system audio later by how long the speakers take to
    /// play it, because real screen frames are stamped when they are shown.
    /// Here sound and picture already belong to the same instant, so the
    /// sound is stamped this much early and the two cancel out. It's the same
    /// expression RawRecorder uses, read once so every case agrees.
    static let latency = CMTime(seconds: min(OutputLatency.seconds() ?? 0, 0.5), preferredTimescale: 48000)

    let options: Options
    /// Called on the source's own threads. Set them before `start`.
    var onScreen: ((CVPixelBuffer, CMTime) -> Void)?
    var onCamera: ((CVPixelBuffer, CMTime) -> Void)?
    var onAudio: ((CMSampleBuffer, ScreenCapture.AudioKind) -> Void)?

    private let screenPool: CVPixelBufferPool?
    private let cameraPool: CVPixelBufferPool?
    private let threads = DispatchGroup()
    private let lock = NSLock()
    private var late = 0.0
    private var failed = 0

    init(_ options: Options) {
        self.options = options
        screenPool = Self.pool(options.screenSize)
        cameraPool = options.cameraSize.flatMap { Self.pool($0) }
    }

    /// The first flash comes this many frames in, clear of the start.
    private var firstFlashFrame: Int { options.fps / 2 }
    private var firstFlash: Double { Double(firstFlashFrame) / Double(options.fps) }

    var frameCount: Int { Int((options.seconds * Double(options.fps)).rounded()) }

    /// When each flash and beep starts, in seconds from the source's start.
    var flashTimes: [Double] {
        var out: [Double] = []
        var t = firstFlash
        while t + Self.beepSeconds < options.seconds { out.append(t); t += 1 }
        return out
    }

    /// The furthest a frame or sound was handed over behind its time: large
    /// when the Mac couldn't keep up.
    var worstLateness: Double { lock.lock(); defer { lock.unlock() }; return late }
    /// Buffers that couldn't be made.
    var failures: Int { lock.lock(); defer { lock.unlock() }; return failed }

    /// Starts sending; returns the host time of the source's zero. That is a
    /// little ahead, so even the early-stamped system audio falls after now.
    func start() -> CMTime {
        let origin = RawRecorder.hostNow() + Self.latency + CMTime(value: 1, timescale: 10)
        run("synthetic.video") { self.sendFrames(from: origin) }
        run("synthetic.audio") { self.sendAudio(from: origin) }
        return origin
    }

    /// Returns once everything has been sent.
    func finished() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            threads.notify(queue: .global()) { c.resume() }
        }
    }

    private func run(_ name: String, _ body: @escaping @Sendable () -> Void) {
        threads.enter()
        let group = threads
        let t = Thread {
            body()
            group.leave()
        }
        t.name = name
        t.qualityOfService = .userInteractive
        t.start()
    }

    /// Sleeps until `seconds` on the host clock and notes how late it woke.
    private func wait(until seconds: Double) {
        let ahead = seconds - RawRecorder.hostNow().seconds
        if ahead > 0 { Thread.sleep(forTimeInterval: ahead) }
        let behind = RawRecorder.hostNow().seconds - seconds
        lock.lock(); late = max(late, behind); lock.unlock()
    }

    private func noteFailure() { lock.lock(); failed += 1; lock.unlock() }

    private static func time(_ seconds: Double) -> CMTime {
        CMTime(seconds: seconds, preferredTimescale: 1_000_000_000)
    }

    // MARK: Picture

    private func sendFrames(from origin: CMTime) {
        for n in 0..<frameCount {
            let at = origin + Self.time(Double(n) / Double(options.fps))
            wait(until: at.seconds)
            autoreleasepool {
                if let pb = screenPicture(n) { onScreen?(pb, at) } else { noteFailure() }
                if cameraPool != nil {
                    if let pb = cameraPicture(n) { onCamera?(pb, at) } else { noteFailure() }
                }
            }
        }
    }

    private func isFlash(_ n: Int) -> Bool {
        let k = n - firstFlashFrame
        return k >= 0 && k % options.fps < options.flashFrames
    }

    /// Frame `n` of the screen: dark stripes that scroll, and a white box
    /// moving over them.
    func screenPicture(_ n: Int) -> CVPixelBuffer? {
        screenPool.flatMap { Self.draw($0, frame: n, flash: isFlash(n), darkest: 0, range: 128) }
    }

    /// Frame `n` of the camera: the same in a mid gray, which is how a check
    /// tells the camera from the screen under it.
    func cameraPicture(_ n: Int) -> CVPixelBuffer? {
        cameraPool.flatMap { Self.draw($0, frame: n, flash: isFlash(n), darkest: 100, range: 32) }
    }

    /// Every row is a copy of one precomputed line, so a frame costs about
    /// as much as a memcpy even on a slow virtual machine.
    private static func draw(_ pool: CVPixelBufferPool, frame n: Int, flash: Bool, darkest: Int,
                             range: Int) -> CVPixelBuffer? {
        var made: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &made)
        guard let pb = made, CVPixelBufferLockBaseAddress(pb, []) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        let stride = CVPixelBufferGetBytesPerRow(pb)
        if flash {
            memset(base, 0xff, stride * h)
            return pb
        }
        var line = [UInt32](repeating: 0, count: w)
        for x in 0..<w {
            let v = UInt32(darkest + (x + n * 4) % range)
            line[x] = 0xff00_0000 | v << 16 | v << 8 | v
        }
        let box = h / 6
        let boxX = (n * 12) % max(w - box, 1), boxY = h / 3
        line.withUnsafeBytes { src in
            guard let from = src.baseAddress else { return }
            for y in 0..<h {
                memcpy(base + y * stride, from, w * 4)
                if y >= boxY && y < boxY + box { memset(base + y * stride + boxX * 4, 0xff, box * 4) }
            }
        }
        return pb
    }

    /// BGRA buffers like ScreenCaptureKit's. Made here rather than by
    /// `MetalContext`, so recording can be tested without a GPU.
    private static func pool(_ size: (Int, Int)) -> CVPixelBufferPool? {
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: size.0,
            kCVPixelBufferHeightKey: size.1,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        var pool: CVPixelBufferPool?
        CVPixelBufferPoolCreate(nil, [kCVPixelBufferPoolMinimumBufferCountKey: 4] as CFDictionary,
                                attrs as CFDictionary, &pool)
        return pool
    }

    // MARK: Sound

    private func sendAudio(from origin: CMTime) {
        guard let stereo = AVAudioFormat(standardFormatWithSampleRate: Self.rate, channels: 2),
              let mono = AVAudioFormat(standardFormatWithSampleRate: Self.rate, channels: 1) else {
            noteFailure()
            return
        }
        // Samples per second of the host clock: a drifting device still says
        // 48 kHz but delivers a little more or less.
        let real = Self.rate * (1 + options.audioDriftPPM / 1_000_000)
        var k = 0
        while Double((k + 1) * Self.audioChunk) / real <= options.seconds {
            let first = k * Self.audioChunk
            let t = Double(first) / real
            let at = origin + Self.time(t)
            // Handed over once it has "played", like a real device's.
            wait(until: origin.seconds + Double(first + Self.audioChunk) / real)
            k += 1
            if options.dropAudioEvery > 0, k % options.dropAudioEvery == 0 { continue }
            autoreleasepool {
                if let sb = beeps(stereo, first: first, rate: real, at: at - Self.latency) {
                    onAudio?(sb, .system)
                } else {
                    noteFailure()
                }
                if t >= options.micStart {
                    if let sb = beeps(mono, first: first, rate: real, at: at) {
                        onAudio?(sb, .microphone)
                    } else {
                        noteFailure()
                    }
                }
            }
        }
    }

    /// A 1 kHz beep from the start of each flash, else silence.
    private func beeps(_ format: AVAudioFormat, first: Int, rate: Double, at time: CMTime) -> CMSampleBuffer? {
        guard let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(Self.audioChunk)),
              let channels = pcm.floatChannelData else { return nil }
        pcm.frameLength = AVAudioFrameCount(Self.audioChunk)
        for i in 0..<Self.audioChunk {
            let since = Double(first + i) / rate - firstFlash
            var v: Float = 0
            if since >= 0 {
                let t = since.truncatingRemainder(dividingBy: 1)
                if t < Self.beepSeconds { v = Self.beepLevel * Float(sin(2 * Double.pi * 1000 * t)) }
            }
            for c in 0..<Int(format.channelCount) { channels[c][i] = v }
        }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48000), presentationTimeStamp: time,
                                        decodeTimeStamp: .invalid)
        var made: CMSampleBuffer?
        CMSampleBufferCreate(allocator: nil, dataBuffer: nil, dataReady: false, makeDataReadyCallback: nil, refcon: nil,
                             formatDescription: format.formatDescription, sampleCount: Self.audioChunk,
                             sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 0,
                             sampleSizeArray: nil, sampleBufferOut: &made)
        guard let sb = made,
              CMSampleBufferSetDataBufferFromAudioBufferList(sb, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
                                                             flags: 0, bufferList: pcm.audioBufferList) == noErr,
              CMSampleBufferSetDataReady(sb) == noErr else { return nil }
        return sb
    }
}
