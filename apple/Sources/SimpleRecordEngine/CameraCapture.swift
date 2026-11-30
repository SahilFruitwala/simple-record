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
    private var running = false
    public var onFrame: ((CVPixelBuffer, CMTime) -> Void)?
    public private(set) var deviceID: String?
    /// What `start` was last asked for (nil: the default camera), so asking
    /// again for the same camera doesn't restart it.
    private var requestedID: String?

    public static func cameras() -> [DeviceInfo] {
        let d = AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera],
                                                 mediaType: .video, position: .unspecified)
        return d.devices.map { DeviceInfo(id: $0.uniqueID, name: $0.localizedName) }
    }

    public static func microphones() -> [DeviceInfo] {
        let d = AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified)
        return d.devices.map { DeviceInfo(id: $0.uniqueID, name: $0.localizedName) }
    }

    public var isRunning: Bool { running }
    private var resolution: CameraResolution = .auto

    public func start(deviceID: String?, resolution: CameraResolution = .auto) throws {
        if running, deviceID == requestedID || deviceID == self.deviceID, resolution == self.resolution { return }
        stop()
        requestedID = deviceID
        self.resolution = resolution
        let device = deviceID.flatMap { AVCaptureDevice(uniqueID: $0) } ?? AVCaptureDevice.default(for: .video)
        guard let device else { throw EngineError("No camera") }
        let input = try AVCaptureDeviceInput(device: device)
        running = true
        self.deviceID = device.uniqueID
        let session = session, output = output
        sessionQueue.async { [self] in
        session.beginConfiguration()
        session.inputs.forEach { session.removeInput($0) }
        session.outputs.forEach { session.removeOutput($0) }
        let preset: AVCaptureSession.Preset = switch resolution {
        case .auto: .high
        case .p720: .hd1280x720
        case .p1080: .hd1920x1080
        case .p4k: .hd4K3840x2160
        }
        // A size the camera can't do falls back to its best.
        session.sessionPreset = device.supportsSessionPreset(preset) ? preset : .high
        guard session.canAddInput(input) else {
            session.commitConfiguration()
            return
        }
        session.addInput(input)
        output.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: queue)
        if session.canAddOutput(output) { session.addOutput(output) }
        session.commitConfiguration()
        session.startRunning()
        }
    }

    public func stop() {
        guard running else { return }
        running = false
        deviceID = nil
        let session = session
        sessionQueue.async { if session.isRunning { session.stopRunning() } }
    }

    public func captureOutput(_ output: AVCaptureOutput, didOutput sb: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pb = sb.imageBuffer else { return }
        onFrame?(pb, sb.presentationTimeStamp)
    }
}
