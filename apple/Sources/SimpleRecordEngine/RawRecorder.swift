@preconcurrency import AVFoundation
import CoreMedia
import Foundation
import SimpleRecordKit

/// Writes a recording's raw tracks into a project package: the screen at
/// native resolution with system audio and the mic, and the camera, each
/// frame as it arrives (nothing is composed while recording, so recording
/// costs little more than encoding). Every track shares one clock: time 0
/// is the start and pauses are cut out.
final class RawRecorder: @unchecked Sendable {
    let files: ProjectFiles
    let fps: Int
    private let screen: MovieWriter
    private let camera: MovieWriter?
    /// Extra cameras and displays, by feed key.
    private let feeds: [String: MovieWriter]
    /// Feed key to file name in the package.
    let feedFiles: [String: String]
    private let queue = DispatchQueue(label: "record.write", qos: .userInitiated)
    let systemAudioTrack: Int?
    /// System audio is heard this long after it's captured: shift it later.
    private let outputLatency = CMTime(seconds: min(OutputLatency.seconds() ?? 0, 0.5), preferredTimescale: 48000)
    let micTrack: Int?

    private let lock = NSLock()
    private let start: CMTime
    private var pausedTotal = CMTime.zero
    private var pauseStarted: CMTime?

    static func hostNow() -> CMTime { CMClockGetTime(CMClockGetHostTimeClock()) }

    init(files: ProjectFiles, fps: Int, screenSize: (Int, Int), cameraSize: (Int, Int)?, systemAudio: Bool,
         microphone: Bool, firstScreen: CVPixelBuffer?, firstCamera: CVPixelBuffer?,
         feedSizes: [String: (Int, Int)] = [:], quality: RecordingQuality = .high) throws {
        self.files = files
        self.fps = fps
        try files.create()
        var tracks: [MovieWriter.AudioTrack] = []
        systemAudioTrack = systemAudio ? 0 : nil
        if systemAudio { tracks.append(.init(name: "System Audio", channels: 2)) }
        micTrack = microphone ? tracks.count : nil
        if microphone { tracks.append(.init(name: "Microphone", channels: 1)) }

        let (sw, sh) = screenSize
        // Plenty for text to stay crisp when zoomed in later.
        screen = try MovieWriter(url: files.screen, width: sw, height: sh, fps: fps, codec: .hevc,
                                 megabits: quality.screenMegabits(width: sw, height: sh, fps: fps), audioTracks: tracks)
        if let cs = cameraSize {
            camera = try MovieWriter(url: files.camera, width: cs.0, height: cs.1, fps: fps, codec: .hevc,
                                     megabits: 16 * quality.factor)
        } else {
            camera = nil
        }
        var writers: [String: MovieWriter] = [:], names: [String: String] = [:]
        for (i, (key, size)) in feedSizes.sorted(by: { $0.key < $1.key }).enumerated() {
            let name = "feed-\(i + 1).mov"
            let (w, h) = (size.0 & ~1, size.1 & ~1)
            guard w > 16, h > 16 else { continue }
            let mbps = (Double(w * h) / 1_000_000 * 6).clamped(8, 40)
            writers[key] = try MovieWriter(url: files.folder.appendingPathComponent(name), width: w, height: h,
                                           fps: fps, codec: .hevc, megabits: mbps)
            names[key] = name
        }
        feeds = writers
        feedFiles = names
        start = Self.hostNow()
        screen.start(at: .zero)
        camera?.start(at: .zero)
        for w in feeds.values { w.start(at: .zero) }
        // The screen only sends frames when it changes: start with the
        // picture it shows now.
        if let firstScreen { screenFrame(firstScreen, at: start) }
        if let firstCamera { cameraFrame(firstCamera, at: start) }
    }

    /// `host` on the recording's clock, or nil while paused.
    private func recordingTime(_ host: CMTime) -> CMTime? {
        lock.lock(); defer { lock.unlock() }
        guard pauseStarted == nil else { return nil }
        let t = host - start - pausedTotal
        return t >= .zero ? t : nil
    }

    var elapsed: Double {
        lock.lock(); defer { lock.unlock() }
        let now = pauseStarted ?? Self.hostNow()
        return max(0, (now - start - pausedTotal).seconds)
    }

    var isPaused: Bool {
        lock.lock(); defer { lock.unlock() }
        return pauseStarted != nil
    }

    func setPaused(_ paused: Bool) {
        lock.lock(); defer { lock.unlock() }
        if paused, pauseStarted == nil {
            pauseStarted = Self.hostNow()
        } else if !paused, let p = pauseStarted {
            pausedTotal = pausedTotal + (Self.hostNow() - p)
            pauseStarted = nil
        }
    }

    func screenFrame(_ pb: CVPixelBuffer, at host: CMTime) {
        guard let t = recordingTime(host) else { return }
        let frame = Unchecked(pb)
        queue.async { self.screen.append(frame.value, at: t) }
    }

    func cameraFrame(_ pb: CVPixelBuffer, at host: CMTime) {
        guard let camera, let t = recordingTime(host) else { return }
        let frame = Unchecked(pb)
        queue.async { camera.append(frame.value, at: t) }
    }

    func feedFrame(_ key: String, _ pb: CVPixelBuffer, at host: CMTime) {
        guard let w = feeds[key], let t = recordingTime(host) else { return }
        let frame = Unchecked(pb)
        queue.async { w.append(frame.value, at: t) }
    }

    /// `delay`: how late `sb` already is (the mic filters' look-ahead), so
    /// it is put back in step with the picture.
    func audio(_ sb: CMSampleBuffer, kind: ScreenCapture.AudioKind, delay: Double = 0) {
        guard let track = kind == .system ? systemAudioTrack : micTrack,
              recordingTime(sb.presentationTimeStamp) != nil else { return }
        lock.lock(); var offset = start + pausedTotal; lock.unlock()
        if kind == .system { offset = offset - outputLatency }
        if delay > 0 { offset = offset + CMTime(seconds: delay, preferredTimescale: 48000) }
        guard let shifted = sb.shifted(by: offset) else { return }
        queue.async { self.screen.appendAudio(shifted, track: track) }
    }

    /// Finishes the files; returns the recording's length.
    func finish() async throws -> Double {
        let end = CMTime(seconds: elapsed, preferredTimescale: 600)
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in queue.async { c.resume() } }
        try await screen.finish(at: end)
        try? await camera?.finish(at: end)
        for w in feeds.values { try? await w.finish(at: end) }
        return end.seconds
    }
}
