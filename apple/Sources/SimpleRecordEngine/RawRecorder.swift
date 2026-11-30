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
    private let queue = DispatchQueue(label: "record.write", qos: .userInitiated)
    private let systemAudioTrack: Int?
    private let micTrack: Int?

    private let lock = NSLock()
    private let start: CMTime
    private var pausedTotal = CMTime.zero
    private var pauseStarted: CMTime?

    static func hostNow() -> CMTime { CMClockGetTime(CMClockGetHostTimeClock()) }

    init(files: ProjectFiles, fps: Int, screenSize: (Int, Int), cameraSize: (Int, Int)?, systemAudio: Bool,
         microphone: Bool, firstScreen: CVPixelBuffer?, firstCamera: CVPixelBuffer?) throws {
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
        let mbps = Double(sw * sh) / 1_000_000 * Double(fps) / 60 * 8
        screen = try MovieWriter(url: files.screen, width: sw, height: sh, fps: fps, codec: .hevc,
                                 megabits: mbps.clamped(20, 120), audioTracks: tracks)
        if let cs = cameraSize {
            camera = try MovieWriter(url: files.camera, width: cs.0, height: cs.1, fps: fps, codec: .hevc, megabits: 16)
        } else {
            camera = nil
        }
        start = Self.hostNow()
        screen.start(at: .zero)
        camera?.start(at: .zero)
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

    func audio(_ sb: CMSampleBuffer, kind: ScreenCapture.AudioKind) {
        guard let track = kind == .system ? systemAudioTrack : micTrack,
              recordingTime(sb.presentationTimeStamp) != nil else { return }
        lock.lock(); let offset = start + pausedTotal; lock.unlock()
        guard let shifted = sb.shifted(by: offset) else { return }
        queue.async { self.screen.appendAudio(shifted, track: track) }
    }

    /// Finishes the files; returns the recording's length.
    func finish() async throws -> Double {
        let end = CMTime(seconds: elapsed, preferredTimescale: 600)
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in queue.async { c.resume() } }
        try await screen.finish(at: end)
        try? await camera?.finish(at: end)
        return end.seconds
    }
}
