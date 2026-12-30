@preconcurrency import AVFoundation
import CoreMedia
import Foundation
import SimpleRecordKit

public struct DeviceInfo: Identifiable, Hashable, Sendable {
    public var id: String
    public var name: String
}

/// The webcam through AVCaptureSession, as BGRA IOSurface frames.
public final class CameraCapture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let session = AVCaptureSession()
    private let output = AVCaptureVideoDataOutput()
    private let queue = DispatchQueue(label: "camera", qos: .userInteractive)
    /// Starting and stopping a capture session blocks for a while: never on
    /// the main thread, where the preview draws.
    private let sessionQueue = DispatchQueue(label: "camera.session", qos: .userInitiated)
    public var onFrame: ((CVPixelBuffer, CMTime) -> Void)?
    /// The camera failed while running (another app took it, it was
    /// unplugged), with what macOS says. Called on any queue.
    public var onFailure: ((String) -> Void)?

    /// Read and changed on the main thread and both queues.
    private struct State {
        var running = false
        var hasFrame = false
        var deviceID: String?
        /// What `start` was last asked for (nil: the default camera), so
        /// asking again for the same camera doesn't restart it.
        var requestedID: String?
        var resolution: CameraResolution = .auto
    }
    private let lock = NSLock()
    private var state = State()
    private var observer: NSObjectProtocol?

    public override init() {
        super.init()
        observer = NotificationCenter.default.addObserver(
            forName: Notification.Name("AVCaptureSessionRuntimeErrorNotification"), object: session, queue: nil) { [weak self] note in
            let error = note.userInfo?["AVCaptureSessionErrorKey"] as? NSError
            self?.fail(error?.localizedDescription ?? "The camera stopped working")
        }
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    // MARK: Devices

    public static func cameras() -> [DeviceInfo] {
        let d = AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera],
                                                 mediaType: .video, position: .unspecified)
        return d.devices.map { DeviceInfo(id: $0.uniqueID, name: $0.localizedName) }
    }

    public static func microphones() -> [DeviceInfo] {
        let d = AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified)
        return d.devices.map { DeviceInfo(id: $0.uniqueID, name: $0.localizedName) }
    }

    /// Whether there's a microphone and macOS lets the app use it (or
    /// hasn't asked yet).
    public static var microphoneAllowed: Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .denied, .restricted: false
        default: AVCaptureDevice.default(for: .audio) != nil
        }
    }

    /// The connected microphone that `id` and `name` mean, or nil.
    public static func microphone(id: String, name: String?) -> String? {
        matchMicrophone(id: id, name: name, among: microphones())
    }

    /// The same ID, else the same USB microphone on another port, else the
    /// same name.
    static func matchMicrophone(id: String, name: String?, among all: [DeviceInfo]) -> String? {
        if all.contains(where: { $0.id == id }) { return id }
        // USB microphones end in ":" and the port.
        func stem(_ s: String) -> String? {
            guard let colon = s.lastIndex(of: ":") else { return nil }
            let port = s[s.index(after: colon)...]
            return !port.isEmpty && port.allSatisfy(\.isNumber) ? String(s[..<colon]) : nil
        }
        if let wanted = stem(id), let same = all.first(where: { stem($0.id) == wanted }) { return same.id }
        return name.flatMap { n in all.first { $0.name == n }?.id }
    }

    // MARK: Capture

    public var isRunning: Bool { lock.withLock { state.running } }
    /// Whether the running camera has sent a picture yet.
    public var hasFrame: Bool { lock.withLock { state.running && state.hasFrame } }
    public var deviceID: String? { lock.withLock { state.deviceID } }

    public func start(deviceID: String?, resolution: CameraResolution = .auto) throws {
        let same: Bool = lock.withLock {
            state.running && (deviceID == state.requestedID || deviceID == state.deviceID) && resolution == state.resolution
        }
        if same { return }
        stop()
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .denied, .restricted:
            throw EngineError("SimpleRecord isn't allowed to use the camera. Turn it on in System Settings > Privacy & Security > Camera.")
        default: break
        }
        // The camera macOS prefers (picked in Control Center) is the default.
        let device = deviceID.flatMap { AVCaptureDevice(uniqueID: $0) } ?? AVCaptureDevice.systemPreferredCamera
            ?? AVCaptureDevice.default(for: .video)
        guard let device else { throw EngineError("No camera") }
        let input = try AVCaptureDeviceInput(device: device)
        lock.withLock {
            state.running = true
            state.hasFrame = false
            state.deviceID = device.uniqueID
            state.requestedID = deviceID
            state.resolution = resolution
        }
        let session = session, output = output
        sessionQueue.async { [weak self] in
            session.beginConfiguration()
            session.inputs.forEach { session.removeInput($0) }
            session.outputs.forEach { session.removeOutput($0) }
            // The session keeps the last camera's size, which the new one may not have.
            session.sessionPreset = .high
            guard session.canAddInput(input) else {
                session.commitConfiguration()
                self?.fail("Can't use \(device.localizedName)")
                return
            }
            session.addInput(input)
            // Known only with the camera added; a size it doesn't have falls
            // back to the next smaller one.
            if let preset = Self.presets(resolution).first(where: { session.canSetSessionPreset($0) }) {
                session.sessionPreset = preset
            }
            output.videoSettings = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferMetalCompatibilityKey as String: true,
            ]
            output.alwaysDiscardsLateVideoFrames = true
            if let self { output.setSampleBufferDelegate(self, queue: self.queue) }
            if session.canAddOutput(output) { session.addOutput(output) }
            session.commitConfiguration()
            session.startRunning()
            if !session.isRunning { self?.fail("\(device.localizedName) didn't start") }
        }
    }

    /// The sizes to try for `resolution`, largest first.
    static func presets(_ resolution: CameraResolution) -> [AVCaptureSession.Preset] {
        switch resolution {
        case .auto: [.high]
        case .p4k: [.hd4K3840x2160, .hd1920x1080, .hd1280x720]
        case .p1080: [.hd1920x1080, .hd1280x720]
        case .p720: [.hd1280x720]
        }
    }

    public func stop() {
        let was: Bool = lock.withLock {
            let r = state.running
            state.running = false
            state.hasFrame = false
            state.deviceID = nil
            return r
        }
        guard was else { return }
        let session = session
        sessionQueue.async { if session.isRunning { session.stopRunning() } }
    }

    private func fail(_ why: String) {
        guard isRunning else { return }
        stop()
        onFailure?(why)
    }

    public func captureOutput(_ output: AVCaptureOutput, didOutput sb: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pb = sb.imageBuffer else { return }
        // A frame on its way as the camera stops would stay on screen.
        guard isRunning else { return }
        onFrame?(pb, sb.presentationTimeStamp)
        // Only now: a recording waiting for the camera reads the frame next.
        lock.withLock { state.hasFrame = true }
    }
}
