import AppKit
import CoreGraphics
import Observation
import SimpleRecordEngine
import SimpleRecordKit
import SwiftUI

/// The app's state. The engine does the work; this keeps what the views
/// show and sends every change on to it.
@MainActor
@Observable
final class AppModel {
    let engine = RecordingEngine()

    var settings: RecorderSettings {
        didSet {
            guard settings != oldValue else { return }
            save()
            let sourcesChanged = settings.displayID != oldValue.displayID || settings.fps != oldValue.fps
                || settings.showCursor != oldValue.showCursor || settings.systemAudio != oldValue.systemAudio
                || settings.microphone != oldValue.microphone || settings.microphoneID != oldValue.microphoneID
            if sourcesChanged && !status.recording {
                Task { await restartSources() }
            } else {
                engine.apply(settings, dragging: draggingCamera)
            }
        }
    }

    var status = EngineStatus()
    var displays: [DisplayInfo] = []
    var cameras: [DeviceInfo] = []
    var microphones: [DeviceInfo] = []
    var error: String?
    var screenAccess = CGPreflightScreenCaptureAccess()
    var lastRecording: RecordingResult?
    var editing: RecordingResult?
    var draggingCamera = false
    var sourcesRunning = false

    init() {
        if let data = UserDefaults.standard.data(forKey: "settings"),
           let s = try? JSONDecoder().decode(RecorderSettings.self, from: data) {
            settings = s.normalized
        } else {
            settings = RecorderSettings()
        }
        engine.onStatus = { [weak self] s in self?.status = s }
        engine.onError = { [weak self] e in self?.error = e }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(settings) {
            UserDefaults.standard.set(data, forKey: "settings")
        }
    }

    var outputAspect: Double {
        guard status.outputWidth > 0, status.outputHeight > 0 else {
            if let a = settings.canvas.aspect { return a }
            if let d = displays.first(where: { $0.id == settings.displayID }) ?? displays.first {
                return Double(d.width) / Double(d.height)
            }
            return 16.0 / 10.0
        }
        return Double(status.outputWidth) / Double(status.outputHeight)
    }

    // MARK: Sources

    func launch() async {
        cameras = CameraCapture.cameras()
        microphones = CameraCapture.microphones()
        screenAccess = CGPreflightScreenCaptureAccess()
        guard screenAccess else { return }
        await restartSources()
    }

    func restartSources() async {
        do {
            displays = try await ScreenCapture.displays()
            try await engine.startSources(settings)
            sourcesRunning = true
            error = nil
            let (w, h) = engine.outputSize
            status.outputWidth = w
            status.outputHeight = h
        } catch {
            sourcesRunning = false
            self.error = error.localizedDescription
        }
    }

    func requestScreenAccess() {
        if !CGRequestScreenCaptureAccess() {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
        }
        screenAccess = CGPreflightScreenCaptureAccess()
        if screenAccess { Task { await restartSources() } }
    }

    // MARK: Scene

    func choose(_ scene: SceneTemplate) {
        var s = settings
        s.scene = scene
        if !s.canvasChosen { s.canvas = scene.suggestedCanvas ?? .source }
        if scene.usesCamera { s.camera = true }
        settings = s
    }

    func choose(_ canvas: Canvas) {
        var s = settings
        s.canvas = canvas
        s.canvasChosen = canvas != (s.scene.suggestedCanvas ?? .source)
        settings = s
    }

    /// The camera bubble follows a drag (fractions of the frame).
    func dragCamera(to point: CGPoint) {
        draggingCamera = true
        settings.pip.place = .at(x: Double(point.x).clamped(0, 1), y: Double(point.y).clamped(0, 1))
    }

    /// Released near a corner, it springs there.
    func endCameraDrag() {
        let w = Double(max(status.outputWidth, 1)), h = Double(max(status.outputHeight, 1))
        draggingCamera = false
        if let c = settings.pip.snapCorner(w: w, h: h, camAspect: 16.0 / 9.0, radius: 0.12) {
            settings.pip.place = .corner(c)
        } else {
            engine.apply(settings)
        }
    }

    // MARK: Recording

    var outputFolder: URL {
        if let p = settings.outputFolder { return URL(fileURLWithPath: p) }
        return FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SimpleRecord", isDirectory: true)
    }

    func toggleRecording() {
        if status.recording { stop() } else { start() }
    }

    func start() {
        guard sourcesRunning else {
            error = screenAccess ? "The screen isn't being captured yet" : "SimpleRecord needs Screen Recording permission"
            return
        }
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let folder = outputFolder
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("Recording \(f.string(from: Date())).\(settings.container.rawValue)")
        do {
            try engine.startRecording(to: url)
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    func togglePause() {
        engine.setPaused(!status.paused)
    }

    func stop() {
        Task {
            do {
                let result = try await engine.stopRecording()
                lastRecording = result
                if result.project != nil { editing = result }
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    func revealLastRecording() {
        if let url = lastRecording?.url { NSWorkspace.shared.activateFileViewerSelecting([url]) }
    }
}
