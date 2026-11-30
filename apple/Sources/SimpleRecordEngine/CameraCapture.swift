@preconcurrency import AVFoundation
import CoreMedia
import Foundation

public struct DeviceInfo: Identifiable, Hashable, Sendable {
    public var id: String
    public var name: String
}

/// The webcam through AVCaptureSession, as BGRA IOSurface frames.
public final class CameraCapture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let session = AVCaptureSession()
    private let output = AVCaptureVideoDataOutput()
    private let queue = DispatchQueue(label: "camera", qos: .userInteractive)
    public var onFrame: ((CVPixelBuffer, CMTime) -> Void)?
    public private(set) var deviceID: String?

    public static func cameras() -> [DeviceInfo] {
        let d = AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera],
                                                 mediaType: .video, position: .unspecified)
        return d.devices.map { DeviceInfo(id: $0.uniqueID, name: $0.localizedName) }
    }

    public static func microphones() -> [DeviceInfo] {
        let d = AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified)
        return d.devices.map { DeviceInfo(id: $0.uniqueID, name: $0.localizedName) }
    }

    public var isRunning: Bool { session.isRunning }

    public func start(deviceID: String?) throws {
        if session.isRunning, deviceID == self.deviceID { return }
        stop()
        let device = deviceID.flatMap { AVCaptureDevice(uniqueID: $0) } ?? AVCaptureDevice.default(for: .video)
        guard let device else { throw EngineError("No camera") }
        let input = try AVCaptureDeviceInput(device: device)
        session.beginConfiguration()
        session.inputs.forEach { session.removeInput($0) }
        session.outputs.forEach { session.removeOutput($0) }
        session.sessionPreset = .high
        guard session.canAddInput(input) else {
            session.commitConfiguration()
            throw EngineError("Can't use \(device.localizedName)")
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
        self.deviceID = device.uniqueID
    }

    public func stop() {
        if session.isRunning { session.stopRunning() }
        deviceID = nil
    }

    public func captureOutput(_ output: AVCaptureOutput, didOutput sb: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pb = sb.imageBuffer else { return }
        onFrame?(pb, sb.presentationTimeStamp)
    }
}
