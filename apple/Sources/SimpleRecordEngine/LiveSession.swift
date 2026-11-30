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

/// What the live session reports to the app.
public struct LiveStatus: Sendable, Equatable {
    public var recording = false
    public var paused = false
    /// Seconds recorded, without pauses.
    public var elapsed: Double = 0
    public var previewWidth = 0
    public var previewHeight = 0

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
    private let cameraFrame = LatestFrame()

    // Render queue state.
    private let renderQueue = DispatchQueue(label: "live.render", qos: .userInteractive)
    private let animator = SceneAnimator()
    private var look = Look()
    private var hasCamera = false
    private var size = (w: 1920.0, h: 1080.0)
    private var previewInFlight = false
    private var cursorX = Spring(0.5), cursorY = Spring(0.5)
    private var lastPose: CursorOverlay.Pose?

    private var recorder: RawRecorder?
    private var cursorLog: [CursorSample] = []
    private var cursorTimer: Timer?

    @MainActor
    public init(metal: MetalContext = .shared) {
        self.metal = metal
        compositor = Compositor(metal: metal)
        cursor = CursorRecorder(textures: CursorTextures(metal: metal))
        screen.onFrame = { [weak self] pb, t in
            self?.screenFrame.value = pb
            self?.recorder?.screenFrame(pb, at: t)
        }
        camera.onFrame = { [weak self] pb, t in
            self?.cameraFrame.value = pb
            self?.recorder?.cameraFrame(pb, at: t)
        }
        screen.onAudio = { [weak self] sb, kind in self?.recorder?.audio(sb, kind: kind) }
    }

    // MARK: Sources

    public func startSources(_ s: RecorderSettings) async throws {
        try await screen.start(.init(displayID: s.displayID, fps: s.fps, showCursor: false, systemAudio: s.systemAudio,
                                     microphone: s.microphone, microphoneID: s.microphoneID))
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
        if s.camera && s.look.scene.usesCamera {
            try camera.start(deviceID: s.cameraID)
        } else if recorder == nil {
            camera.stop()
            cameraFrame.value = nil
        }
    }

    // MARK: Scene

    /// Shows `s`'s look from now on: the scene glides to its new layout.
    /// `dragging` puts the camera on a snappier spring to follow the pointer.
    public func show(_ s: RecorderSettings, animate: Bool = true, dragging: Bool = false) {
        let screenSize = screenFrame.size ?? screen.display.map { ($0.width, $0.height) } ?? (2560, 1600)
        let camSize = cameraFrame.size
        let hasCamera = s.camera && camSize != nil
        renderQueue.async { [self] in
            look = s.look
            self.hasCamera = hasCamera
            let (w, h) = outputSize(canvas: look.canvas, sourceW: Double(screenSize.0), sourceH: Double(screenSize.1),
                                    longSide: 1920)
            size = (Double(w), Double(h))
            let camAspect = camSize.map { Double($0.0) / Double(max($0.1, 1)) } ?? 16.0 / 9.0
            let frame = look.frame(w: size.w, h: size.h, screenAspect: Double(screenSize.0) / Double(max(screenSize.1, 1)),
                                   camAspect: camAspect, hasCamera: hasCamera || s.camera)
            animator.dragKey = dragging ? "camera" : nil
            animator.setFrame(frame, width: size.w, height: size.h, animate: animate)
        }
    }

    /// The preview's frame size (aspect).
    public var previewSize: (Double, Double) { renderQueue.sync { size } }

    // MARK: Preview

    /// Draws the live scene into `layer`, once per display refresh (call
    /// from the main thread). Skips a frame while the GPU is busy.
    @MainActor
    public func renderPreview(into layer: CAMetalLayer) {
        let displayID = screen.display?.id ?? CGMainDisplayID()
        let pose = cursor.peek(displayID: displayID)
        let images = cursor.images
        let pointsWide = CGDisplayBounds(displayID).width
        let textures = cursor.textures
        renderQueue.async { [self] in
            guard !previewInFlight, let drawable = layer.nextDrawable() else { return }
            let now = CACurrentMediaTime()
            animator.advance(to: now)
            let shutter = look.shutterFraction / 60
            var snap = animator.snapshot(shutter: shutter)
            addCursor(to: &snap, pose: pose, images: images, pointsWide: pointsWide, now: now)
            let frame = FrameTextures(metal: metal, screen: screenFrame.value, camera: cameraFrame.value, cursors: textures)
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

    /// The live pointer, smoothed like the edit's.
    private func addCursor(to snap: inout RenderSnapshot, pose: CursorOverlay.Pose, images: [CursorImage],
                           pointsWide: Double, now: Double) {
        guard look.cursor.visible, let i = snap.layers.firstIndex(where: { $0.placed.content == .screen }),
              let src = screenFrame.size else { return }
        let dt = lastPose == nil ? 0 : 1.0 / 120
        if lastPose == nil { cursorX.reset(pose.at.x); cursorY.reset(pose.at.y) }
        cursorX.params = look.cursor.spring; cursorY.params = look.cursor.spring
        let open = Point(cursorX.value, cursorY.value)
        cursorX.target = pose.at.x; cursorY.target = pose.at.y
        cursorX.step(dt); cursorY.step(dt)
        var o = pose, c = pose
        o.at = open
        c.at = Point(cursorX.value, cursorY.value)
        lastPose = pose
        let layer = snap.layers[i]
        let aspect = Double(src.0) / Double(max(src.1, 1))
        let overlay = CursorOverlay.layers(
            screenOpen: layer.placed.drawnRect(layer.rectOpen, sourceAspect: aspect),
            screenClose: layer.placed.drawnRect(layer.rectClose, sourceAspect: aspect),
            zoomOpen: snap.zoomOpen, zoomClose: snap.zoomClose, open: o, close: c, images: images,
            pointsWide: pointsWide, style: look.cursor, ripples: [])
        snap.layers.insert(contentsOf: overlay, at: i + 1)
    }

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
        return s
    }

    /// Starts recording a new project in `folder`.
    @MainActor
    public func startRecording(_ s: RecorderSettings, in folder: URL, name: String) throws -> ProjectFiles {
        guard recorder == nil else { throw EngineError("Already recording") }
        let files = ProjectFiles.new(in: folder, name: name)
        let screenSize = screenFrame.size ?? screen.display.map { ($0.width, $0.height) } ?? (2560, 1600)
        let camSize = s.camera ? cameraFrame.size.map { evenSize(aspect: Double($0.0) / Double($0.1), longSide: min(max($0.0, $0.1), 1920)) } : nil
        let r = try RawRecorder(files: files, fps: s.fps, screenSize: (screenSize.0 & ~1, screenSize.1 & ~1),
                                cameraSize: camSize, systemAudio: s.systemAudio, microphone: s.microphone,
                                firstScreen: screenFrame.value, firstCamera: s.camera ? cameraFrame.value : nil)
        recorder = r
        cursorLog = []
        cursor.start()
        let displayID = screen.display?.id ?? CGMainDisplayID()
        let timer = Timer(timeInterval: 1.0 / Double(s.fps), repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let r = self.recorder, !r.isPaused else { return }
                self.cursorLog.append(self.cursor.sample(t: r.elapsed, displayID: displayID))
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        cursorTimer = timer
        return files
    }

    public func setPaused(_ paused: Bool) {
        recorder?.setPaused(paused)
    }

    /// Stops, finishes the files and writes the project, with zooms found
    /// from the clicks.
    @MainActor
    public func stopRecording(_ s: RecorderSettings) async throws -> ProjectFiles {
        guard let r = recorder else { throw EngineError("Not recording") }
        cursorTimer?.invalidate()
        cursorTimer = nil
        cursor.stop()
        recorder = nil
        let duration = try await r.finish()

        let displayID = screen.display?.id ?? CGMainDisplayID()
        let screenSize = screenFrame.size ?? (1920, 1080)
        let log = EventLog(fps: r.fps, width: screenSize.0, height: screenSize.1,
                           pointsWide: CGDisplayBounds(displayID).width, frames: cursorLog, cursors: cursor.images)
        try cursor.saveImages(to: r.files.cursors)
        try r.files.save(log)

        let cam = FileManager.default.fileExists(atPath: r.files.camera.path) ? cameraFrame.size : nil
        let info = RecordingInfo(fps: r.fps, duration: duration, screenWidth: screenSize.0 & ~1,
                                 screenHeight: screenSize.1 & ~1, cameraWidth: cam?.0, cameraHeight: cam?.1)
        var project = EditProject(name: r.files.folder.deletingPathExtension().lastPathComponent, recording: info,
                                  look: s.look)
        project.autoZoom(log)
        try r.files.save(project)
        return r.files
    }
}
