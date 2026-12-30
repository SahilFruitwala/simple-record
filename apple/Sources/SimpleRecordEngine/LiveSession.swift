@preconcurrency import AVFoundation
import CoreMedia
import Foundation
import QuartzCore
import SimpleRecordKit

/// The newest frame from a capture source, shared between its queue and the
/// render queue.
final class LatestFrame: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer: CVPixelBuffer?

    var value: CVPixelBuffer? {
        get { lock.lock(); defer { lock.unlock() }; return buffer }
        set { lock.lock(); buffer = newValue; lock.unlock() }
    }

    var size: (Int, Int)? {
        value.map { (CVPixelBufferGetWidth($0), CVPixelBufferGetHeight($0)) }
    }
}

/// The inputs of one preview frame, compared by identity.
private struct PreviewKey: Equatable {
    var screen: CVPixelBuffer?
    var camera: CVPixelBuffer?
    var pose: CursorOverlay.Pose
    var drawable: CGSize

    static func == (a: Self, b: Self) -> Bool {
        a.screen === b.screen && a.camera === b.camera && a.drawable == b.drawable
            && a.pose.at == b.pose.at && a.pose.image == b.pose.image
            && a.pose.presence == b.pose.presence && a.pose.down == b.pose.down
    }
}

/// What the live session reports to the app.
public struct LiveStatus: Sendable, Equatable {
    public var recording = false
    public var paused = false
    /// Seconds recorded, without pauses.
    public var elapsed: Double = 0
    public var previewWidth = 0
    public var previewHeight = 0
    /// Meters, 0-1 on a dB scale.
    public var systemLevel: Float = 0
    public var micLevel: Float = 0

    public init() {}
}

/// Before and during a recording: runs the screen and camera, shows the
/// scene live (gliding between layouts, with the pointer drawn as it will be
/// in the edit) and records the raw tracks.
public final class LiveSession: @unchecked Sendable {
    public let metal: MetalContext
    private let compositor: Compositor
    public let screen = ScreenCapture()
    public let camera = CameraCapture()
    @MainActor public let cursor: CursorRecorder

    private let screenFrame = LatestFrame()
    private let levels = AudioLevels()
    private let cameraFrame = LatestFrame()
    private let micFilter = LiveMicFilter()

    // Render queue state.
    private let renderQueue = DispatchQueue(label: "live.render", qos: .userInteractive)
    private let animator = SceneAnimator()
    private let videoPlayers = VideoLayerPlayers()
    private let feeds = FeedSources()
    private var look = Look()
    /// The announcement on screen, timed on the host clock (render queue).
    private var liveAnnouncement: ShownAnnouncement?
    /// Announcements shown during the current recording (main thread).
    private var announceLog: [ShownAnnouncement] = []
    /// Layout switches made during the current recording (main thread).
    private var sceneLog: [SceneChange] = []
    private var recordedLook: Look?
    private var hasCamera = false
    private var size = (w: 1920.0, h: 1080.0) {
        didSet { sizeLock.withLock { sizeCopy = size } }
    }
    /// `size` for other threads, so the status poll never waits on the render queue.
    private let sizeLock = NSLock()
    private var sizeCopy = (w: 1920.0, h: 1080.0)
    private var previewInFlight = false
    /// What the last preview frame showed; an identical, settled frame is skipped.
    private var lastPreview: PreviewKey?
    /// Video or feed layers change every frame, so the preview never idles with them.
    private var hasMovingLayers = false
    private var cursor2D = SpringPoint(.center)
    private var focus2D = SpringPoint(.center, params: ProjectMotion.focusSpring)
    private var lastPoseTime: Double?

    /// Set on the main thread, read by the capture queues.
    private let recorders = RecorderSlot()
    private var recorder: RawRecorder? { recorders.current }
    private var cursorLog: [CursorSample] = []
    private var cursorTimer: Timer?

    @MainActor
    public init(metal: MetalContext = .shared) {
        self.metal = metal
        compositor = Compositor(metal: metal)
        cursor = CursorRecorder(textures: CursorTextures(metal: metal))
        screen.onFrame = { [weak self] pb, t in
            self?.screenFrame.value = pb
            self?.recorders.receiving.forEach { $0.screenFrame(pb, at: t) }
        }
        camera.onFrame = { [weak self] pb, t in
            self?.cameraFrame.value = pb
            self?.recorders.receiving.forEach { $0.cameraFrame(pb, at: t) }
        }
        feeds.onFrame = { [weak self] key, pb, t in
            self?.recorders.receiving.forEach { $0.feedFrame(key, pb, at: t) }
        }
        screen.onAudio = { [weak self] raw, kind in
            guard let self else { return }
            // The mic is filtered (or muted) once, before the meters, the
            // file and live outputs, so every output hears the same voice.
            let sb = kind == .microphone ? self.micFilter.process(raw) : raw
            self.levels.update(sb, kind: kind)
            let delay = kind == .microphone ? self.micFilter.latency : 0
            self.recorders.receiving.forEach { $0.audio(sb, kind: kind, delay: delay) }
            if self.liveRunning { self.liveAudioIn(sb, kind: kind, delay: delay) }
        }
    }

    // MARK: Sources

    public func startSources(_ s: RecorderSettings) async throws {
        var config = ScreenCapture.Config(displayID: s.displayID, windowID: s.windowID,
                                          region: s.region.map { CGRect(x: $0.x, y: $0.y, width: $0.width, height: $0.height) },
                                          fps: s.fps, showCursor: false,
                                          appBundleID: s.windowID == nil ? s.appBundleID : nil, showSelf: s.showSelf,
                                          systemAudio: s.systemAudio,
                                          microphone: s.microphone, microphoneID: s.microphoneID)
        config.appAudio = s.appAudio
        try await screen.start(config)
        try updateCamera(s)
        show(s, animate: false)
    }

    public func stopSources() async {
        await screen.stop()
        camera.stop()
        screenFrame.value = nil
        cameraFrame.value = nil
    }

    public func updateCamera(_ s: RecorderSettings) throws {
        if s.camera && s.look.usesCamera {
            try camera.start(deviceID: s.cameraID, resolution: s.cameraResolution)
        } else if recorder == nil {
            camera.stop()
            cameraFrame.value = nil
        }
    }

    /// The mic filters and mute, applied from the next buffer (any time,
    /// recording or not).
    public func setMicFilters(_ settings: MicFilterSettings, muted: Bool) {
        micFilter.set(settings, muted: muted)
    }

    // MARK: Scene

    /// Shows `s`'s look from now on: the scene glides to its new layout.
    /// `dragging` puts the camera on a snappier spring to follow the pointer.
    public func show(_ s: RecorderSettings, animate: Bool = true, dragging: Bool = false) {
        let screenSize = screenFrame.size ?? screen.display.map { ($0.width, $0.height) } ?? (2560, 1600)
        let camSize = cameraFrame.size
        let hasCamera = s.camera && camSize != nil
        if let r = recorder, let base = recordedLook {
            var last = base
            if let c = sceneLog.last {
                if let full = c.look {
                    last = base.taking(sceneOf: full)
                } else {
                    last.scene = c.scene; last.pip = c.pip; last.arrangement = nil
                }
            }
            if last.sceneDiffers(s.look) {
                let t = r.elapsed
                // A drag or slider sends many updates: fold those within the glide into one switch.
                if let prev = sceneLog.last, t - prev.time < sceneTransition { sceneLog.removeLast() }
                sceneLog.append(SceneChange(time: t, scene: s.look.scene, pip: s.look.pip, look: s.look))
            }
        }
        let videoPaths = OverlayLayer.videoPaths(s.look.overlays)
        let feedKeys = OverlayLayer.feedKeys(s.look.overlays)
        videoPlayers.play(videoPaths)
        feeds.run(feedKeys, mainCameraID: camera.deviceID)
        renderQueue.async { [self] in
            // Cut and fade are for a new layout; dragging the camera or styling it still glides.
            let style: TransitionStyle = s.look.layoutDiffers(look) ? s.look.transition : .move
            look = s.look
            hasMovingLayers = !videoPaths.isEmpty || !feedKeys.isEmpty
            lastPreview = nil
            self.hasCamera = hasCamera
            let (w, h) = outputSize(canvas: look.canvas, sourceW: Double(screenSize.0), sourceH: Double(screenSize.1),
                                    longSide: 1920)
            size = (Double(w), Double(h))
            let camAspect = camSize.map { Double($0.0) / Double(max($0.1, 1)) } ?? 16.0 / 9.0
            let frame = look.frame(w: size.w, h: size.h, screenAspect: Double(screenSize.0) / Double(max(screenSize.1, 1)),
                                   camAspect: camAspect, hasCamera: hasCamera || s.camera)
            animator.dragKey = dragging ? "camera" : nil
            animator.setFrame(frame, width: size.w, height: size.h, animate: animate,
                              style: style, seconds: look.transitionSeconds)
        }
    }

    /// The preview's frame size (aspect).
    public var previewSize: (Double, Double) { sizeLock.withLock { sizeCopy } }

    // MARK: Preview

    /// Draws the live scene into `layer`, once per display refresh (call
    /// from the main thread). Skips a frame while the GPU is busy.
    @MainActor
    public func renderPreview(into layer: CAMetalLayer) {
        let area = screen.captureArea
        let pose = cursor.peek(area: area)
        let images = cursor.images
        let pointsWide = area.width
        let textures = cursor.textures
        let target = Unchecked(layer)
        renderQueue.async { [self] in
            guard !previewInFlight else { return }
            // Nothing new to show (no new screen or camera frame, pointer still,
            // scene settled): keep the last frame instead of redrawing it at 120 Hz.
            let key = PreviewKey(screen: screenFrame.value, camera: cameraFrame.value, pose: pose,
                                 drawable: target.value.drawableSize)
            let idle = animator.isSettled && cursor2D.isSettled && focus2D.isSettled
                && liveAnnouncement == nil && !hasMovingLayers
            if idle, let last = lastPreview, last == key { return }
            guard let drawable = target.value.nextDrawable() else { return }
            lastPreview = key
            let (snap, frame) = composeNow(pose: pose, images: images, pointsWide: pointsWide, textures: textures)
            guard let cb = metal.queue.makeCommandBuffer() else { return }
            compositor.encode(snap, textures: frame, into: drawable.texture, commandBuffer: cb)
            previewInFlight = true
            cb.addCompletedHandler { [weak self] _ in
                withExtendedLifetime(frame) {}
                self?.renderQueue.async { self?.previewInFlight = false }
            }
            cb.present(drawable)
            cb.commit()
        }
    }

    /// The live scene as of now and its textures (render queue): what the
    /// preview shows and live outputs send.
    private func composeNow(pose: CursorOverlay.Pose, images: [CursorImage], pointsWide: Double,
                            textures: CursorTextures) -> (RenderSnapshot, FrameTextures) {
        let now = CACurrentMediaTime()
        animator.advance(to: now)
        let shutter = look.shutterFraction / 60
        var snap = animator.snapshot(shutter: shutter)
        addCursor(to: &snap, pose: pose, images: images, pointsWide: pointsWide, now: now)
        if let a = liveAnnouncement {
            snap.layers += a.layers(at: now, w: size.w, h: size.h).map(LayerState.still)
            if Announcement.progress(start: a.start, hideAt: a.hideAt, secs: a.announcement.secs, t: now) == nil {
                liveAnnouncement = nil
            }
        }
        var cam = cameraFrame.value
        if let c = cam, look.pip.effects.removeBackground { cam = FrameFilters.shared.cutOut(c) ?? c }
        let frame = FrameTextures(metal: metal, screen: screenFrame.value, camera: cam, cursors: textures,
                                  background: BackgroundImages.shared.texture(for: look.background, aspect: size.w / size.h),
                                  videos: layerFrames(camera: cam))
        return (snap, frame)
    }

    // MARK: Live outputs

    /// The replay buffer: the last N seconds of what you see, ready to save.
    public let replay = ReplayBuffer(seconds: 30)
    // Main thread.
    private var livePointerTimer: Timer?
    private var livePacer: DispatchSourceTimer?
    private var liveActivity: NSObjectProtocol?
    private var liveFPS = 30
    // Render queue.
    private var liveEncoder: LiveEncoder?
    private var livePool: CVPixelBufferPool?
    private var liveBusy = false
    private var liveOn = false
    private var liveGrid: FrameGrid?
    private var livePointer: LivePointer?
    /// After the encoder failed to start: not before this (host seconds).
    private var liveRetryAt = 0.0
    private var latencyReadAt = 0.0
    /// Shared by the main thread and the render, audio and encoder queues.
    private let outputLock = NSLock()
    private var streams: [LiveStreamOutput] = []
    private var liveAudio: LiveAudio?
    private var liveRunningNow = false
    private var replayEnabledNow = false
    /// System audio is heard this long after it's captured.
    private var systemAudioLatency = 0.0

    /// The pointer as the main thread last saw it, for the live frames.
    private struct LivePointer {
        var pose: CursorOverlay.Pose
        var images: [CursorImage]
        var pointsWide: Double
        var textures: CursorTextures
    }

    public var liveRunning: Bool { outputLock.withLock { liveRunningNow } }

    /// Keep the replay buffer filled while live outputs run.
    public var replayEnabled: Bool {
        get { outputLock.withLock { replayEnabledNow } }
        set {
            outputLock.withLock { replayEnabledNow = newValue }
            replay.clear()
        }
    }

    /// An output for `url` (rtmp://, rtmps:// or srt://).
    static func output(url: String, key: String) throws -> LiveStreamOutput {
        if url.lowercased().hasPrefix("srt://") {
            switch SRTURL.parse(url, key: key) {
            case .success(let u): return SRTOutput(url: u)
            case .failure(.noPort): throw EngineError("An SRT address needs a port (srt://host:port)")
            case .failure(.badValue(let what)): throw EngineError("Check the SRT \(what)")
            case .failure: throw EngineError("Not an srt:// address")
            }
        } else if let r = RTMPOutput(url: url, key: key) {
            return r
        }
        throw EngineError("Use an rtmp://, rtmps:// or srt:// address")
    }

    /// Starts streaming to every destination from one encode; `onState`
    /// reports how each goes, by its index (on any thread).
    @MainActor
    public func startStream(to destinations: [(url: String, key: String)], audioBitrate: Int = 160_000,
                            onState: @escaping @Sendable (Int, RTMPOutput.State) -> Void) throws {
        guard !destinations.isEmpty else { throw EngineError("No stream destination") }
        let outs = try destinations.map { try Self.output(url: $0.url, key: $0.key) }
        try prepareLiveAudio(bitrate: audioBitrate)
        for (i, o) in outs.enumerated() { o.onState = { onState(i, $0) } }
        let before = outputLock.withLock { () -> [LiveStreamOutput] in
            let s = streams
            streams = outs
            return s
        }
        for o in before { o.stop() }
        for o in outs { o.start() }
        startLive()
    }

    /// Starts streaming to `url` with `key`.
    @MainActor
    public func startStream(url: String, key: String, onState: @escaping @Sendable (RTMPOutput.State) -> Void) throws {
        try startStream(to: [(url, key)]) { _, s in onState(s) }
    }

    @MainActor
    public func stopStream() {
        let outs = outputLock.withLock { () -> [LiveStreamOutput] in
            let s = streams
            streams = []
            return s
        }
        for o in outs { o.stop() }
        if !replayEnabled { stopLive() }
    }

    public var streaming: Bool { outputLock.withLock { !streams.isEmpty } }

    /// The live encode's bitrate now (lower than set while auto bitrate backs off).
    public var liveBitrateNow: Int { outputLock.withLock { liveBitrateCopy } }
    private var liveBitrateCopy = 0

    private func liveVideo(_ sb: CMSampleBuffer) {
        let (outs, keep) = outputLock.withLock { (streams, replayEnabledNow) }
        if keep { replay.video(sb) }
        for o in outs { o.video(sb) }
    }

    private func liveSound(_ p: LiveAudio.Packet) {
        let (outs, keep) = outputLock.withLock { (streams, replayEnabledNow) }
        if keep { replay.audio(p) }
        for o in outs { o.audio(p) }
    }

    /// Captured audio for the live mix, moved to when it was heard, as the
    /// recorder does. `delay`: how late `sb` already is (the mic filters).
    private func liveAudioIn(_ sb: CMSampleBuffer, kind: ScreenCapture.AudioKind, delay: Double) {
        let (audio, latency) = outputLock.withLock { (liveAudio, systemAudioLatency) }
        audio?.add(sb, kind: kind, shift: kind == .system ? latency : -delay)
    }

    /// The live mix, made when first needed; `bitrate` (nil: as it is)
    /// changes its encode.
    private func prepareLiveAudio(bitrate: Int?) throws {
        if let audio = outputLock.withLock({ liveAudio }) {
            if let bitrate { audio.setBitrate(bitrate) }
            return
        }
        let audio = try LiveAudio(bitrate: bitrate ?? 160_000)
        audio.onPacket = { [weak self] p in self?.liveSound(p) }
        outputLock.withLock { liveAudio = audio }
    }

    /// Follows the output device: switching to Bluetooth headphones changes
    /// how late system audio is heard. Off the render queue, as the audio
    /// system can take its time to answer.
    private func readOutputLatency() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self, let seconds = OutputLatency.seconds() else { return }
            self.outputLock.withLock { self.systemAudioLatency = min(seconds, 0.5) }
        }
    }

    // Render queue: the encode's settings; a change restarts it.
    private var liveBitrate = 6_000_000
    private var liveLongSide = 1920
    private var liveKeyframe = 2.0
    /// Lower the bitrate while the network can't keep up, and raise it again.
    private var liveAuto = false
    private var liveTicks = 0
    private var calmChecks = 0

    /// Changes the live encode (restarts it at the next frame if running).
    @MainActor
    public func setLiveEncode(bitrate: Int, longSide: Int, keyframeSeconds: Double, autoBitrate: Bool = false, fps: Int = 30) {
        renderQueue.async { [self] in
            liveBitrate = bitrate; liveLongSide = longSide; liveKeyframe = keyframeSeconds; liveAuto = autoBitrate
        }
        let fps = fps.clamped(10, 60)
        guard fps != liveFPS else { return }
        liveFPS = fps
        if livePacer != nil { pace() }
    }

    /// Every two seconds: a backlog over a second lowers the bitrate by a
    /// quarter (to a quarter of the set one at least); ten calm seconds
    /// raise it a tenth, up to the set one (render queue).
    private func adaptBitrate(_ encoder: LiveEncoder, fps: Int) {
        liveTicks += 1
        guard liveTicks % max(fps * 2, 1) == 0 else { return }
        var b = encoder.current
        if liveAuto {
            let backlog = outputLock.withLock { streams }.map { $0.backlog }.max() ?? 0
            if backlog > 1 {
                b = max(b * 3 / 4, liveBitrate / 4)
                calmChecks = 0
            } else if backlog < 0.25 {
                calmChecks += 1
                if calmChecks >= 5 { b = min(b * 11 / 10, liveBitrate); calmChecks = 0 }
            }
        } else {
            b = liveBitrate
        }
        encoder.setBitrate(b)
        outputLock.withLock { liveBitrateCopy = encoder.current }
    }

    /// Starts composing the output and encoding it for the replay buffer
    /// (and streams).
    @MainActor
    public func startLive() {
        guard livePacer == nil else { return }
        do {
            try prepareLiveAudio(bitrate: nil)
        } catch {
            Log.app.error("Live audio: \(error.localizedDescription, privacy: .public)")
        }
        readOutputLatency()
        outputLock.withLock { liveRunningNow = true }
        // Without this a stream slows down once the app is in the background.
        liveActivity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical],
                                                             reason: "Live output")
        renderQueue.async { [self] in
            liveOn = true
            liveRetryAt = 0
        }
        pace()
    }

    /// Runs the live frames at `liveFPS`. The render queue keeps the pace,
    /// so a busy main thread holds up the pointer at most, never the stream.
    @MainActor
    private func pace() {
        livePointerTimer?.invalidate()
        livePacer?.cancel()
        let fps = liveFPS
        readLivePointer()
        let t = Timer(timeInterval: 1.0 / Double(fps), repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.readLivePointer() }
        }
        RunLoop.main.add(t, forMode: .common)
        livePointerTimer = t
        let p = DispatchSource.makeTimerSource(flags: .strict, queue: renderQueue)
        p.schedule(deadline: .now(), repeating: 1.0 / Double(fps), leeway: .milliseconds(1))
        p.setEventHandler { @Sendable [weak self] in self?.liveTick(fps: fps) }
        p.resume()
        livePacer = p
    }

    @MainActor
    private func readLivePointer() {
        let area = screen.captureArea
        let now = LivePointer(pose: cursor.peek(area: area), images: cursor.images, pointsWide: area.width,
                              textures: cursor.textures)
        renderQueue.async { [self] in livePointer = now }
    }

    @MainActor
    public func stopLive() {
        livePointerTimer?.invalidate()
        livePointerTimer = nil
        livePacer?.cancel()
        livePacer = nil
        if let a = liveActivity { ProcessInfo.processInfo.endActivity(a) }
        liveActivity = nil
        outputLock.withLock {
            liveRunningNow = false
            liveAudio = nil
        }
        renderQueue.async { [self] in
            liveOn = false
            liveEncoder?.stop()
            liveEncoder = nil
            livePool = nil
            liveGrid = nil
            livePointer = nil
            replay.clear()
        }
    }

    /// Composes and encodes one live frame (render queue).
    private func liveTick(fps: Int) {
        guard liveOn else { return }
        let now = CMClockGetTime(CMClockGetHostTimeClock()).seconds
        if now - latencyReadAt >= 1 {
            latencyReadAt = now
            readOutputLatency()
        }
        let (outs, audio) = outputLock.withLock { (streams, liveAudio) }
        audio?.advance(to: now)
        // The GPU is still at the last frame: this one's place is filled later.
        guard !liveBusy, let pointer = livePointer else { return }
        // The frame's shape at the chosen size (never larger than composed).
        let scale = min(1, Double(liveLongSide) / max(size.w, size.h))
        let w = Int((size.w * scale).rounded()) & ~1, h = Int((size.h * scale).rounded()) & ~1
        // A new frame shape or settings, or a failed encoder: start the encode again.
        if liveEncoder.map({ $0.width != w || $0.height != h || $0.fps != fps || $0.bitrate != liveBitrate
                || $0.keyframe != liveKeyframe || $0.failed }) ?? true {
            guard now >= liveRetryAt else { return }
            liveRetryAt = now + 1
            liveEncoder?.stop()
            liveEncoder = nil
            replay.clear()
            do {
                liveEncoder = try LiveEncoder(width: w, height: h, fps: fps, bitrate: liveBitrate, keyframeSeconds: liveKeyframe,
                                              onSample: { [weak self] sb in self?.liveVideo(sb) })
            } catch {
                Log.app.error("Live encoder: \(error.localizedDescription, privacy: .public)")
            }
            livePool = metal.makePool(width: w, height: h)
        }
        guard let encoder = liveEncoder, let pool = livePool else { return }
        // Every output is asked, as asking clears its request.
        if outs.filter({ $0.takeKeyframeRequest() }).count > 0 { encoder.forceKeyframe() }
        adaptBitrate(encoder, fps: fps)
        var made: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &made)
        guard let out = made else { return }
        if liveGrid?.fps != fps { liveGrid = FrameGrid(fps: fps, after: liveGrid?.last) }
        guard let place = liveGrid?.step(at: now) else { return }
        let (snap, frame) = composeNow(pose: pointer.pose, images: pointer.images, pointsWide: pointer.pointsWide,
                                       textures: pointer.textures)
        liveBusy = true
        let job = Unchecked(out)
        compositor.render(snap, textures: frame, into: out) { [weak self] in
            encoder.encode(job.value, at: place.time, missed: place.missed)
            self?.renderQueue.async { self?.liveBusy = false }
        }
    }

    /// The live pointer, smoothed like the edit's, and a cropped screen
    /// following it.
    private func addCursor(to snap: inout RenderSnapshot, pose: CursorOverlay.Pose, images: [CursorImage],
                           pointsWide: Double, now: Double) {
        guard let src = screenFrame.size else { return }
        let dt = lastPoseTime.map { min(now - $0, 0.1) } ?? 0
        if lastPoseTime == nil {
            cursor2D.reset(pose.at)
            focus2D.reset(pose.at)
        }
        lastPoseTime = now
        cursor2D.params = look.cursor.spring
        var open = pose, close = pose
        open.at = cursor2D.value
        snap.focusOpen = focus2D.value
        cursor2D.step(toward: pose.at, dt)
        focus2D.step(toward: pose.at, dt)
        close.at = cursor2D.value
        snap.focusClose = focus2D.value
        CursorOverlay.add(to: &snap, sourceAspect: Double(src.0) / Double(max(src.1, 1)), open: open, close: close,
                          images: images, pointsWide: pointsWide, style: look.cursor, ripples: [])
    }

    /// Frames for video and feed layers; a feed of the main camera shows
    /// the main camera's frames.
    private func layerFrames(camera cam: CVPixelBuffer?) -> [String: CVPixelBuffer] {
        var v = videoPlayers.frames().merging(feeds.frames()) { a, _ in a }
        if let id = camera.deviceID, let cam { v["camera:\(id)"] = cam }
        return v
    }

    // MARK: Announcements

    /// Slides `a` in now (replacing any that's up), and notes it in the
    /// recording if one is running.
    @MainActor
    public func announce(_ a: Announcement) {
        guard !a.isBlank else { return }
        let now = CACurrentMediaTime()
        if let r = recorder {
            let t = r.elapsed
            if let i = announceLog.indices.last, announceLog[i].hideAt == nil { announceLog[i].hideAt = t }
            announceLog.append(ShownAnnouncement(announcement: a, start: t))
        }
        renderQueue.async { [self] in liveAnnouncement = ShownAnnouncement(announcement: a, start: now) }
    }

    /// Slides the announcement out.
    @MainActor
    public func hideAnnouncement() {
        let now = CACurrentMediaTime()
        if let r = recorder, let i = announceLog.indices.last, announceLog[i].hideAt == nil {
            announceLog[i].hideAt = r.elapsed
        }
        renderQueue.async { [self] in
            if liveAnnouncement?.hideAt == nil { liveAnnouncement?.hideAt = now }
        }
    }

    /// Whether an announcement is showing (or sliding out).
    public var announcementShowing: Bool { renderQueue.sync { liveAnnouncement != nil } }

    // MARK: Recording

    public var status: LiveStatus {
        var s = LiveStatus()
        if let r = recorder {
            s.recording = true
            s.paused = r.isPaused
            s.elapsed = r.elapsed
        }
        let (w, h) = previewSize
        s.previewWidth = Int(w); s.previewHeight = Int(h)
        (s.systemLevel, s.micLevel) = levels.current
        return s
    }

    /// What went wrong with the running recording (the disk is full, the
    /// camera stopped), or with the last one. Nil when all is well.
    public var recordingProblem: String? { recorders.problem }

    /// The screen can't be written any further: stop the recording, which
    /// saves what there is.
    public var recordingFailed: Bool { recorder?.error != nil }

    /// Saves the running recording's project and pointer log as it goes.
    private var journal: RecordingJournal?
    /// How much of `cursorLog`, and how many pointer images, are saved.
    private var savedSamples = 0
    private var savedImages = 0

    /// Starts recording a new project in `folder`.
    @MainActor
    public func startRecording(_ s: RecorderSettings, in folder: URL, name: String) throws -> ProjectFiles {
        guard recorder == nil else { throw EngineError("Already recording") }
        let files = ProjectFiles.new(in: folder, name: name)
        let firstScreen = screenFrame.value, firstCamera = s.camera ? cameraFrame.value : nil
        let screenSize = screenFrame.size ?? screen.display.map { ($0.width, $0.height) } ?? (2560, 1600)
        let camSize = s.camera ? cameraFrame.size.map { evenSize(aspect: Double($0.0) / Double($0.1), longSide: min(max($0.0, $0.1), 1920)) } : nil
        let r: RawRecorder
        do {
            journal = try RecordingJournal(files)
            r = try RawRecorder(files: files, fps: s.fps, screenSize: (screenSize.0 & ~1, screenSize.1 & ~1),
                                cameraSize: camSize, systemAudio: s.systemAudio, microphone: s.microphone,
                                firstScreen: firstScreen, firstCamera: firstCamera,
                                feedSizes: feeds.frameSizes(), quality: s.quality)
        } catch {
            journal = nil
            try? FileManager.default.removeItem(at: files.folder)
            throw error
        }
        recorders.start(r)
        // The screen may have changed, and stood still since, while the
        // encoders were starting.
        if let now = screenFrame.value, now !== firstScreen { r.screenFrame(now, at: r.start) }
        Log.record.info("Recording \(files.folder.lastPathComponent, privacy: .public): screen \(screenSize.0)x\(screenSize.1), camera \(camSize != nil), \(s.fps) fps")
        cursorLog = []
        savedSamples = 0
        savedImages = 0
        sceneLog = []
        announceLog = []
        recordedLook = s.look
        cursor.start()
        let area = screen.captureArea
        saveProgress(r, area: area)
        let fps = s.fps
        let timer = Timer(timeInterval: 1.0 / Double(fps), repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let r = self.recorder, !r.isPaused else { return }
                // Read each time: a recorded window can move.
                let area = self.screen.captureArea
                self.logCursor(at: r.elapsed, fps: fps, area: area)
                if self.cursorLog.count - self.savedSamples >= fps * 2 { self.saveProgress(r, area: area) }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        cursorTimer = timer
        return files
    }

    /// Logs the pointer in the frame `t` falls in. Zooms take a sample's time
    /// from its place in the log, so frames the timer missed are filled in.
    @MainActor
    private func logCursor(at t: Double, fps: Int, area: CGRect) {
        let frame = Int(t * Double(fps))
        guard frame >= cursorLog.count else { return }
        let sample = cursor.sample(t: t, area: area)
        var missed = cursorLog.last ?? sample
        missed.click = false
        missed.key = false
        while cursorLog.count < frame {
            missed.t = Double(cursorLog.count) / Double(fps)
            cursorLog.append(missed)
        }
        cursorLog.append(sample)
    }

    /// Saves what recovery needs beside the movies: the new part of the
    /// pointer log, new pointer images, and the project as it stands.
    @MainActor
    private func saveProgress(_ r: RawRecorder, area: CGRect) {
        guard let journal, let look = recordedLook else { return }
        let images = cursor.images
        if images.count > savedImages {
            try? cursor.saveImages(to: r.files.cursors)
            savedImages = images.count
        }
        let part = EventLog(fps: r.fps, width: r.screenSize.0, height: r.screenSize.1, pointsWide: area.width,
                            frames: Array(cursorLog[savedSamples...]), cursors: images)
        savedSamples = cursorLog.count
        journal.save(part, makeProject(r, duration: r.elapsed, look: look, scenes: sceneLog, announcements: announceLog))
    }

    private func makeProject(_ r: RawRecorder, duration: Double, look: Look, scenes: [SceneChange],
                             announcements: [ShownAnnouncement]) -> EditProject {
        let cam = r.savedCamera, feeds = r.savedFeeds
        var info = RecordingInfo(fps: r.fps, duration: duration, screenWidth: r.screenSize.0, screenHeight: r.screenSize.1,
                                 cameraWidth: cam?.0, cameraHeight: cam?.1,
                                 systemAudioTrack: r.systemAudioTrack, micTrack: r.micTrack)
        info.feeds = feeds.isEmpty ? nil : feeds
        var p = EditProject(name: r.files.folder.deletingPathExtension().lastPathComponent, recording: info, look: look)
        p.sceneChanges = scenes
        p.announcements = announcements
        return p
    }

    public func setPaused(_ paused: Bool) {
        recorder?.setPaused(paused)
    }

    /// Stops, finishes the files and writes the project, with zooms found
    /// from the clicks. If writing the screen failed on the way, the part
    /// that was saved is still made into a project (see `recordingProblem`).
    @MainActor
    public func stopRecording(_ s: RecorderSettings) async throws -> ProjectFiles {
        guard let r = recorders.stop() else { throw EngineError("Not recording") }
        cursorTimer?.invalidate()
        cursorTimer = nil
        cursor.stop()
        // Take this recording's state before waiting: another can start
        // meanwhile.
        let journal = self.journal
        self.journal = nil
        let look = recordedLook ?? s.look, scenes = sceneLog, shown = announceLog
        recordedLook = nil
        sceneLog = []
        announceLog = []
        let log = EventLog(fps: r.fps, width: r.screenSize.0, height: r.screenSize.1,
                           pointsWide: screen.captureArea.width, frames: cursorLog, cursors: cursor.images)
        cursorLog = []
        do { try cursor.saveImages(to: r.files.cursors) } catch {
            Log.record.error("Couldn't save the pointer images: \(error.localizedDescription, privacy: .public)")
        }

        var duration = 0.0
        var failure: Error?
        do { duration = try await r.finish() } catch { failure = error; duration = r.elapsed }
        recorders.done(r)
        Log.record.info("Stopped after \(duration, format: .fixed(precision: 1)) s")

        let project = makeProject(r, duration: duration, look: look, scenes: scenes, announcements: shown)
        if let failure {
            Log.record.error("Finishing failed: \(failure.localizedDescription, privacy: .public)")
            await journal?.leave(log, project)
            do { _ = try await RecordingRecovery.recover(r.files) } catch { throw failure }
            return r.files
        }
        if let journal { try await journal.complete(log, project) }
        return r.files
    }
}
