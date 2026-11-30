import AppKit
import CoreMedia
import Foundation
import ScreenCaptureKit

/// A display, as offered in the app.
public struct DisplayInfo: Identifiable, Hashable, Sendable {
    public var id: CGDirectDisplayID
    public var name: String
    /// Size in pixels.
    public var width: Int
    public var height: Int
}

/// Captures a display at its native resolution (IOSurface-backed BGRA frames,
/// never copied), with system audio and the microphone, through
/// ScreenCaptureKit. SimpleRecord's own windows and sound are left out.
public final class ScreenCapture: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    public enum AudioKind { case system, microphone }

    public struct Config: Sendable {
        public var displayID: CGDirectDisplayID?
        public var fps: Int
        public var showCursor: Bool
        public var systemAudio: Bool
        public var microphone: Bool
        public var microphoneID: String?

        public init(displayID: CGDirectDisplayID?, fps: Int, showCursor: Bool, systemAudio: Bool,
                    microphone: Bool, microphoneID: String?) {
            self.displayID = displayID; self.fps = fps; self.showCursor = showCursor
            self.systemAudio = systemAudio; self.microphone = microphone; self.microphoneID = microphoneID
        }
    }

    /// Called on the capture queue with each new frame and its time on the
    /// host clock.
    public var onFrame: ((CVPixelBuffer, CMTime) -> Void)?
    public var onAudio: ((CMSampleBuffer, AudioKind) -> Void)?
    public var onStop: ((Error?) -> Void)?

    private var stream: SCStream?
    private let videoQueue = DispatchQueue(label: "screen.video", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "screen.audio", qos: .userInteractive)
    public private(set) var display: DisplayInfo?

    public static func displays() async throws -> [DisplayInfo] {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        return content.displays.map { d in
            let (w, h) = pixelSize(d.displayID, fallback: (d.width, d.height))
            let name = NSScreen.screens.first { $0.displayID == d.displayID }?.localizedName ?? "Display \(d.displayID)"
            return DisplayInfo(id: d.displayID, name: name, width: w, height: h)
        }
    }

    static func pixelSize(_ id: CGDirectDisplayID, fallback: (Int, Int)) -> (Int, Int) {
        if let mode = CGDisplayCopyDisplayMode(id) {
            return (mode.pixelWidth, mode.pixelHeight)
        }
        return fallback
    }

    public func start(_ config: Config) async throws {
        await stop()
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let wanted = config.displayID ?? CGMainDisplayID()
        guard let scDisplay = content.displays.first(where: { $0.displayID == wanted }) ?? content.displays.first else {
            throw EngineError("No display to record")
        }
        let me = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
        let filter = SCContentFilter(display: scDisplay, excludingApplications: me, exceptingWindows: [])

        let (w, h) = Self.pixelSize(scDisplay.displayID, fallback: (scDisplay.width * 2, scDisplay.height * 2))
        let c = SCStreamConfiguration()
        c.width = w
        c.height = h
        c.pixelFormat = kCVPixelFormatType_32BGRA
        c.colorSpaceName = CGColorSpace.sRGB
        c.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(config.fps, 1)))
        c.queueDepth = 6
        c.showsCursor = config.showCursor
        c.capturesAudio = config.systemAudio
        c.excludesCurrentProcessAudio = true
        c.sampleRate = 48000
        c.channelCount = 2
        c.captureMicrophone = config.microphone
        if let mic = config.microphoneID { c.microphoneCaptureDeviceID = mic }

        let s = SCStream(filter: filter, configuration: c, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: videoQueue)
        if config.systemAudio { try s.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue) }
        if config.microphone { try s.addStreamOutput(self, type: .microphone, sampleHandlerQueue: audioQueue) }
        try await s.startCapture()
        stream = s
        let name = NSScreen.screens.first { $0.displayID == scDisplay.displayID }?.localizedName ?? "Display"
        display = DisplayInfo(id: scDisplay.displayID, name: name, width: w, height: h)
    }

    public func stop() async {
        guard let s = stream else { return }
        stream = nil
        try? await s.stopCapture()
    }

    public func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard sb.isValid else { return }
        switch type {
        case .screen:
            guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
                  let raw = attachments.first?[.status] as? Int,
                  SCFrameStatus(rawValue: raw) == .complete,
                  let pb = sb.imageBuffer else { return }
            onFrame?(pb, sb.presentationTimeStamp)
        case .audio:
            onAudio?(sb, .system)
        case .microphone:
            onAudio?(sb, .microphone)
        @unknown default:
            break
        }
    }

    public func stream(_ stream: SCStream, didStopWithError error: Error) {
        self.stream = nil
        onStop?(error)
    }
}

extension NSScreen {
    public var displayID: CGDirectDisplayID {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }
}
