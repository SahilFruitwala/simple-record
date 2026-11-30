@preconcurrency import AVFoundation
import CoreMedia
import Foundation
import Metal
import QuartzCore
import SimpleRecordKit

/// What the engine reports to the app (on the main queue).
public struct EngineStatus: Sendable {
    public var recording = false
    public var paused = false
    /// Seconds recorded, without pauses.
    public var elapsed: Double = 0
    public var droppedFrames = 0
    public var outputWidth = 0
    public var outputHeight = 0
}

/// What a finished recording left behind.
public struct RecordingResult: Identifiable, Sendable {
    public var id: URL { url }
    public var url: URL
    /// The smart-zoom data (screen and camera alone, cursor log), if kept.
    public var project: URL?
    public var duration: Double
}

/// The recorder: runs the sources, composes every frame on the GPU, shows it
/// in the preview and writes it to disk.
///
/// All rendering happens on one serial queue, so the scene's springs are
/// stepped from one place: the preview (at the display's rate) and the
/// recording (at its frame rate) see the same motion.
public final class RecordingEngine: @unchecked Sendable {
    public let metal: MetalContext
    let compositor: Compositor
    let animator = SceneAnimator()
    public let screen = ScreenCapture()
    public let camera = CameraCapture()
    let input = InputTracker()

    let queue = DispatchQueue(label: "render", qos: .userInteractive)
    private let writeQueue = DispatchQueue(label: "write", qos: .userInitiated)

    private let lock = NSLock()
    private var latestScreen: CVPixelBuffer?
    private var latestCamera: CVPixelBuffer?

    // Render queue state.
    private var settings = RecorderSettings()
    private var outW = 1920, outH = 1080
    private var pool: CVPixelBufferPool?
    private var session: Session?
    private var previewInFlight = false

    /// Called on the main queue.
    public var onStatus: ((EngineStatus) -> Void)?
    public var onError: ((String) -> Void)?

    final class Session {
        let main: MovieWriter
        let screenOnly: MovieWriter?
        let cameraOnly: MovieWriter?
        let project: URL?
        var log: EventLog
        let fps: Int
        let displayID: CGDirectDisplayID
        var timer: DispatchSourceTimer?
        var paused = false
        var pauseStarted: CMTime?
        var pausedTotal = CMTime.zero
        var first: CMTime?
        var last: CMTime = .zero
        var frameIndex = 0
        var lastStatus = 0.0
        let settings: RecorderSettings

        init(main: MovieWriter, screenOnly: MovieWriter?, cameraOnly: MovieWriter?, project: URL?, log: EventLog,
             fps: Int, displayID: CGDirectDisplayID, settings: RecorderSettings) {
            self.main = main; self.screenOnly = screenOnly; self.cameraOnly = cameraOnly; self.project = project
            self.log = log; self.fps = fps; self.displayID = displayID; self.settings = settings
        }

        var elapsed: Double {
            guard let first else { return 0 }
            return max(0, (last - first).seconds)
        }
    }

    public init(metal: MetalContext = .shared) {
        self.metal = metal
        compositor = Compositor(metal: metal)
        screen.onFrame = { [weak self] pb, _ in
            guard let self else { return }
            lock.lock(); latestScreen = pb; lock.unlock()
        }
        camera.onFrame = { [weak self] pb, _ in
            guard let self else { return }
            lock.lock(); latestCamera = pb; lock.unlock()
        }
        screen.onAudio = { [weak self] sb, kind in self?.audio(sb, kind) }
        screen.onStop = { [weak self] error in
            guard let error else { return }
            DispatchQueue.main.async { self?.onError?("Screen capture stopped: \(error.localizedDescription)") }
        }
    }

    // MARK: Sources and scene

    /// Starts (or restarts) capture for `s`.
    public func startSources(_ s: RecorderSettings) async throws {
        let cfg = ScreenCapture.Config(displayID: s.displayID, fps: s.fps, showCursor: s.showCursor,
                                       systemAudio: s.systemAudio, microphone: s.microphone, microphoneID: s.microphoneID)
        try await screen.start(cfg)
        updateCamera(s)
        apply(s, animate: false)
    }

    public func stopSources() async {
        await screen.stop()
        camera.stop()
        lock.lock(); latestScreen = nil; latestCamera = nil; lock.unlock()
    }

    private func updateCamera(_ s: RecorderSettings) {
        if s.camera && s.scene.usesCamera {
            do { try camera.start(deviceID: s.cameraID) } catch {
                let message = error.localizedDescription
                DispatchQueue.main.async { self.onError?(message) }
            }
        } else if session == nil {
            camera.stop()
            lock.lock(); latestCamera = nil; lock.unlock()
        }
    }

    /// Shows `s` from now on: the scene glides to its new layout.
    public func apply(_ s: RecorderSettings, animate: Bool = true, dragging: Bool = false) {
        let s = s.normalized
        let cameraChanged = s.camera != settings.camera || s.cameraID != settings.cameraID || s.scene != settings.scene
        if cameraChanged { updateCamera(s) }
        queue.async { [self] in
            settings = s
            if session == nil { resize() }
            animator.dragKey = dragging ? "camera" : nil
            animator.setFrame(resolvedFrame(), animate: animate)
        }
    }

    /// Output size from the display and canvas. Fixed while recording.
    private func resize() {
        let (sw, sh) = screenSize()
        let (w, h) = SimpleRecordKit.outputSize(canvas: settings.canvas, sourceW: sw, sourceH: sh,
                                longSide: min(settings.longSide, Int(max(sw, sh))))
        if w != outW || h != outH || pool == nil {
            outW = w; outH = h
            pool = metal.makePool(width: w, height: h)
        }
    }

    private func screenSize() -> (Double, Double) {
        lock.lock(); let pb = latestScreen; lock.unlock()
        if let pb { return (Double(CVPixelBufferGetWidth(pb)), Double(CVPixelBufferGetHeight(pb))) }
        if let d = screen.display { return (Double(d.width), Double(d.height)) }
        return (2560, 1600)
    }

    private func cameraAspect() -> Double {
        lock.lock(); let pb = latestCamera; lock.unlock()
        guard let pb else { return 16.0 / 9.0 }
        return Double(CVPixelBufferGetWidth(pb)) / Double(max(CVPixelBufferGetHeight(pb), 1))
    }

    private func resolvedFrame() -> Frame {
        let (sw, sh) = screenSize()
        var s = settings
        if !s.camera { s.scene = .screen }
        let env = Env(w: Double(outW), h: Double(outH), screenAspect: sw / max(sh, 1), camAspect: cameraAspect(),
                      pip: s.pip, background: s.background)
        return s.scene.resolve(env)
    }

    public var outputSize: (Int, Int) { queue.sync { (outW, outH) } }

    // MARK: Rendering

    private func sources() -> (SourceTexture?, SourceTexture?, [CVMetalTexture]) {
        lock.lock()
        let s = latestScreen, c = latestCamera
        lock.unlock()
        var keep: [CVMetalTexture] = []
        var st: SourceTexture?, ct: SourceTexture?
        if let s, let r = metal.texture(s) { st = SourceTexture(r.0); keep.append(r.1) }
        if let c, let r = metal.texture(c) { ct = SourceTexture(r.0); keep.append(r.1) }
        return (st, ct, keep)
    }

    /// Draws the scene into the preview layer, at the display's rate. Skips a
    /// frame when the GPU is still busy with the last one.
    public func renderPreview(into layer: CAMetalLayer) {
        queue.async { [self] in
            guard !previewInFlight, let drawable = layer.nextDrawable() else { return }
            if session == nil { resize() }
            let now = CACurrentMediaTime()
            animator.advance(to: now)
            let snap = animator.snapshot(shutter: settings.shutterFraction / Double(settings.fps))
            let (st, ct, keep) = sources()
            guard let cb = metal.queue.makeCommandBuffer() else { return }
            cb.label = "Preview"
            let scale = Double(drawable.texture.width) / Double(outW)
            compositor.encode(snap, screen: st, camera: ct, into: drawable.texture, commandBuffer: cb, scale: scale)
            previewInFlight = true
            cb.addCompletedHandler { [weak self] _ in
                _ = keep
                self?.queue.async { self?.previewInFlight = false }
            }
            cb.present(drawable)
            cb.commit()
        }
    }

    /// Whether the scene is still moving (the preview can idle when not).
    public var isAnimating: Bool { queue.sync { !animator.isSettled } }

    // MARK: Recording

    /// Starts writing to `url`. With smart zoom, the screen and camera are
    /// also kept on their own next to it, with the cursor log.
    public func startRecording(to url: URL) throws {
        try queue.sync {
            guard session == nil else { return }
            resize()
            let s = settings
            var screenOnly: MovieWriter?, cameraOnly: MovieWriter?, project: URL?
            var tracks: [MovieWriter.AudioTrack] = []
            if s.systemAudio { tracks.append(.init(name: "System Audio", channels: 2)) }
            if s.microphone { tracks.append(.init(name: "Microphone", channels: 1)) }
            let main = try MovieWriter(url: url, width: outW, height: outH, fps: s.fps, codec: s.codec,
                                       megabits: s.megabits, container: s.container, audioTracks: tracks)
            if s.smartZoom {
                let dir = Project.directory(for: url)
                try? FileManager.default.removeItem(at: dir)
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                project = dir
                let (sw, sh) = screenSize()
                let (ew, eh) = evenSize(aspect: sw / max(sh, 1), longSide: min(Int(max(sw, sh)), 5120))
                screenOnly = try MovieWriter(url: dir.appendingPathComponent(Project.screenFile), width: ew, height: eh,
                                             fps: s.fps, codec: .hevc, megabits: max(s.megabits * 1.5, 30))
                if latestCameraPresent() {
                    let a = cameraAspect()
                    let (cw, ch) = evenSize(aspect: a, longSide: 1920)
                    cameraOnly = try MovieWriter(url: dir.appendingPathComponent(Project.cameraFile), width: cw, height: ch,
                                                 fps: s.fps, codec: .hevc, megabits: 12)
                }
            }
            let displayID = screen.display?.id ?? CGMainDisplayID()
            let sess = Session(main: main, screenOnly: screenOnly, cameraOnly: cameraOnly, project: project,
                               log: EventLog(fps: s.fps, width: outW, height: outH), fps: s.fps,
                               displayID: displayID, settings: s)
            session = sess
            if s.smartZoom { input.start() }

            let timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
            let interval = 1.0 / Double(s.fps)
            timer.schedule(deadline: .now(), repeating: interval, leeway: .milliseconds(1))
            timer.setEventHandler { [weak self] in self?.tick() }
            sess.timer = timer
            timer.resume()
            publish()
        }
    }

    private func latestCameraPresent() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return latestCamera != nil
    }

    private func hostNow() -> CMTime {
        CMClockGetTime(CMClockGetHostTimeClock())
    }

    /// One output frame (on the render queue).
    private func tick() {
        guard let sess = session, !sess.paused, let pool else { return }
        let now = hostNow()
        let pts = now - sess.pausedTotal
        if sess.first == nil { sess.first = pts }
        sess.last = pts

        animator.advance(to: now.seconds)
        let snap = animator.snapshot(shutter: sess.settings.shutterFraction / Double(sess.fps))
        lock.lock()
        let rawScreen = latestScreen, rawCamera = latestCamera
        lock.unlock()
        let (st, ct, keep) = sources()

        var out: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out)
        guard let out, let wrapped = metal.texture(out), let cb = metal.queue.makeCommandBuffer() else { return }
        let (target, targetCV) = wrapped
        cb.label = "Record"
        compositor.encode(snap, screen: st, camera: ct, into: target, commandBuffer: cb)

        if sess.project != nil, let first = sess.first {
            let t = (pts - first).seconds
            sess.log.frames.append(input.sample(t: t, displayID: sess.displayID))
        }
        sess.frameIndex += 1
        let writeQueue = self.writeQueue
        cb.addCompletedHandler { _ in
            _ = keep; _ = targetCV
            writeQueue.async {
                sess.main.append(out, at: pts)
                if let rawScreen { sess.screenOnly?.append(rawScreen, at: pts) }
                if let rawCamera { sess.cameraOnly?.append(rawCamera, at: pts) }
            }
        }
        cb.commit()

        let t = sess.elapsed
        if t - sess.lastStatus >= 0.1 {
            sess.lastStatus = t
            publish()
        }
    }

    private func audio(_ sb: CMSampleBuffer, _ kind: ScreenCapture.AudioKind) {
        queue.async { [self] in
            guard let sess = session, !sess.paused else { return }
            let s = sess.settings
            var track = 0
            if kind == .microphone { track = s.systemAudio ? 1 : 0 } else if !s.systemAudio { return }
            guard let shifted = sb.shifted(by: sess.pausedTotal) else { return }
            writeQueue.async { sess.main.appendAudio(shifted, track: track) }
        }
    }

    public func setPaused(_ paused: Bool) {
        queue.async { [self] in
            guard let sess = session, sess.paused != paused else { return }
            sess.paused = paused
            if paused {
                sess.pauseStarted = hostNow()
            } else if let p = sess.pauseStarted {
                // Close the gap, less one frame so the next frame follows the
                // last one.
                sess.pausedTotal = sess.pausedTotal + (hostNow() - p) - CMTime(value: 1, timescale: CMTimeScale(sess.fps))
                sess.pauseStarted = nil
            }
            publish()
        }
    }

    /// Stops and finishes the files.
    public func stopRecording() async throws -> RecordingResult {
        let sess: Session? = queue.sync {
            let s = session
            s?.timer?.cancel()
            session = nil
            return s
        }
        input.stop()
        guard let sess else { throw EngineError("Not recording") }
        // Let frames still on the GPU reach the writers: a command buffer
        // committed after them completes after them, and its handler queues
        // behind their appends.
        let writeQueue = self.writeQueue
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            if let cb = metal.queue.makeCommandBuffer() {
                cb.addCompletedHandler { _ in writeQueue.async { c.resume() } }
                cb.commit()
            } else {
                writeQueue.async { c.resume() }
            }
        }
        let end = sess.last + CMTime(value: 1, timescale: CMTimeScale(sess.fps))
        try await sess.main.finish(at: end)
        try? await sess.screenOnly?.finish(at: end)
        try? await sess.cameraOnly?.finish(at: end)
        if let dir = sess.project {
            let p = Project(settings: sess.settings, width: sess.log.width, height: sess.log.height,
                            hasCamera: sess.cameraOnly != nil)
            try? p.save(in: dir)
            try? JSONEncoder().encode(sess.log).write(to: dir.appendingPathComponent(Project.eventsFile))
        }
        queue.async { self.publish() }
        return RecordingResult(url: sess.main.url, project: sess.project, duration: sess.elapsed)
    }

    private func publish() {
        let st: EngineStatus = {
            var s = EngineStatus()
            s.outputWidth = outW; s.outputHeight = outH
            if let sess = session {
                s.recording = true
                s.paused = sess.paused
                s.elapsed = sess.elapsed
                s.droppedFrames = sess.main.framesDropped
            }
            return s
        }()
        DispatchQueue.main.async { self.onStatus?(st) }
    }
}
