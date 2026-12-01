import AppKit
import CoreMedia
import Foundation
import ScreenCaptureKit
import SimpleRecordKit

/// A display, as offered in the app.
/// A window that can be recorded.
public struct WindowInfo: Identifiable, Hashable, Sendable {
    public var id: CGWindowID
    public var app: String
    public var bundleID: String
    public var title: String
    public var label: String { title.isEmpty ? app : "\(app) — \(title)" }
}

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
        /// Record this window instead of the display.
        public var windowID: CGWindowID?
        /// Record this part of the display, in points from its top left.
        public var region: CGRect?
        public var fps: Int
        public var showCursor: Bool
        public var systemAudio: Bool
        public var microphone: Bool
        public var microphoneID: String?
        /// Record only this app's windows on the display.
        public var appBundleID: String?
        /// Leave SimpleRecord's own windows in a display capture.
        public var showSelf: Bool
        /// Which apps' sound system audio records.
        public var appAudio = AppAudio()
        /// SimpleRecord windows kept out even with `showSelf` (the floating controls).
        public var hiddenWindows: [CGWindowID] = []

        public init(displayID: CGDirectDisplayID?, windowID: CGWindowID? = nil, region: CGRect? = nil, fps: Int,
                    showCursor: Bool, appBundleID: String? = nil, showSelf: Bool = false,
                    systemAudio: Bool, microphone: Bool, microphoneID: String?) {
            self.displayID = displayID; self.windowID = windowID; self.region = region; self.fps = fps; self.showCursor = showCursor
            self.appBundleID = appBundleID; self.showSelf = showSelf
            self.systemAudio = systemAudio; self.microphone = microphone; self.microphoneID = microphoneID
        }
    }

    /// Called on the capture queue with each new frame and its time on the
    /// host clock.
    public var onFrame: ((CVPixelBuffer, CMTime) -> Void)?
    public var onAudio: ((CMSampleBuffer, AudioKind) -> Void)?
    public var onStop: ((Error?) -> Void)?

    private var stream: SCStream?
    /// System audio from only some apps, when `appAudio` filters.
    private var audioStream: SCStream?
    private var config: Config?
    private let videoQueue = DispatchQueue(label: "screen.video", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "screen.audio", qos: .userInteractive)
    public private(set) var display: DisplayInfo?
    /// What's captured, in global points from the top left of the main
    /// display (where the pointer is measured).
    public private(set) var captureArea = CGRect(x: 0, y: 0, width: 1512, height: 982)

    /// Windows that can be recorded (on screen, with a title or an app,
    /// not SimpleRecord's own).
    public static func windows() async throws -> [WindowInfo] {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        let me = ProcessInfo.processInfo.processIdentifier
        return content.windows
            .filter { $0.windowLayer == 0 && $0.frame.width > 80 && $0.frame.height > 60
                && $0.owningApplication?.processID != me && $0.owningApplication != nil
                // Only apps with a Dock icon: no system helpers or agents.
                && NSRunningApplication(processIdentifier: $0.owningApplication!.processID)?.activationPolicy == .regular }
            .map { WindowInfo(id: $0.windowID, app: $0.owningApplication?.applicationName ?? "",
                              bundleID: $0.owningApplication?.bundleIdentifier ?? "", title: $0.title ?? "") }
            .sorted { $0.label.localizedCaseInsensitiveCompare($1.label) == .orderedAscending }
    }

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

    private static func display(_ content: SCShareableContent, _ config: Config) throws -> SCDisplay {
        let wanted = config.displayID ?? CGMainDisplayID()
        guard let d = content.displays.first(where: { $0.displayID == wanted }) ?? content.displays.first else {
            throw EngineError("No display to record")
        }
        return d
    }

    /// What the picture shows: a window, one app, or the display without
    /// SimpleRecord (or with it, less the hidden windows).
    private static func videoFilter(_ content: SCShareableContent, _ config: Config, display scDisplay: SCDisplay)
        -> (SCContentFilter, SCWindow?) {
        let me = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
        if let id = config.windowID, let window = content.windows.first(where: { $0.windowID == id }) {
            return (SCContentFilter(desktopIndependentWindow: window), window)
        } else if let bundle = config.appBundleID,
                  let app = content.applications.first(where: { $0.bundleIdentifier == bundle }) {
            return (SCContentFilter(display: scDisplay, including: [app], exceptingWindows: []), nil)
        } else if config.showSelf {
            let hidden = content.windows.filter { config.hiddenWindows.contains($0.windowID) }
            return (SCContentFilter(display: scDisplay, excludingWindows: hidden), nil)
        } else {
            return (SCContentFilter(display: scDisplay, excludingApplications: me, exceptingWindows: []), nil)
        }
    }

    /// Keeps these SimpleRecord windows out of the picture (they are out
    /// anyway unless "Show SimpleRecord" is on). Applies to a running capture.
    public func hideWindows(_ ids: [CGWindowID]) async {
        guard var config = self.config, config.hiddenWindows != ids else { return }
        config.hiddenWindows = ids
        self.config = config
        guard let stream = self.stream, config.showSelf, config.windowID == nil, config.appBundleID == nil,
              let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
              let d = try? Self.display(content, config) else { return }
        try? await stream.updateContentFilter(Self.videoFilter(content, config, display: d).0)
    }

    public func start(_ config: Config) async throws {
        await stop()
        var config = config
        // Windows hidden earlier stay hidden.
        if config.hiddenWindows.isEmpty, let old = self.config { config.hiddenWindows = old.hiddenWindows }
        self.config = config
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let scDisplay = try Self.display(content, config)
        var (w, h) = Self.pixelSize(scDisplay.displayID, fallback: (scDisplay.width * 2, scDisplay.height * 2))
        let (filter, window) = Self.videoFilter(content, config, display: scDisplay)
        if let window {
            let scale = Double(filter.pointPixelScale)
            w = Int((window.frame.width * scale).rounded()) & ~1
            h = Int((window.frame.height * scale).rounded()) & ~1
            captureArea = window.frame
        } else {
            captureArea = CGDisplayBounds(scDisplay.displayID)
        }
        // Sound from only some apps comes from a second, audio-only stream.
        let filteredAudio = config.systemAudio && !config.appAudio.isAll
        let c = SCStreamConfiguration()
        if config.windowID == nil, let r = config.region?.intersection(CGRect(origin: .zero, size: captureArea.size)),
           r.width >= 16, r.height >= 16 {
            // Scale from the display's pixels per point, so a region stays sharp on Retina.
            let scale = Double(w) / max(captureArea.width, 1)
            c.sourceRect = r
            w = Int((r.width * scale).rounded()) & ~1
            h = Int((r.height * scale).rounded()) & ~1
            captureArea = r.offsetBy(dx: captureArea.minX, dy: captureArea.minY)
        }
        c.width = w
        c.height = h
        c.pixelFormat = kCVPixelFormatType_32BGRA
        c.colorSpaceName = CGColorSpace.sRGB
        c.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(config.fps, 1)))
        c.queueDepth = 6
        c.showsCursor = config.showCursor
        c.capturesAudio = config.systemAudio && !filteredAudio
        c.excludesCurrentProcessAudio = true
        c.sampleRate = 48000
        c.channelCount = 2
        c.captureMicrophone = config.microphone
        if let mic = config.microphoneID { c.microphoneCaptureDeviceID = mic }

        let s = SCStream(filter: filter, configuration: c, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: videoQueue)
        if config.systemAudio && !filteredAudio { try s.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue) }
        if config.microphone { try s.addStreamOutput(self, type: .microphone, sampleHandlerQueue: audioQueue) }
        try await s.startCapture()
        stream = s
        if filteredAudio {
            audioStream = try await startAppAudio(content, config, display: scDisplay)
        }
        let name = NSScreen.screens.first { $0.displayID == scDisplay.displayID }?.localizedName ?? "Display"
        display = DisplayInfo(id: scDisplay.displayID, name: name, width: w, height: h)
    }

    /// System audio from the apps `config.appAudio` hears (apps running now).
    private func startAppAudio(_ content: SCShareableContent, _ config: Config, display: SCDisplay) async throws -> SCStream {
        let me = ProcessInfo.processInfo.processIdentifier
        let others = content.applications.filter { $0.processID != me }
        let filter: SCContentFilter
        switch config.appAudio.mode {
        case .only:
            let heard = others.filter { config.appAudio.names($0.bundleIdentifier) }
            filter = SCContentFilter(display: display, including: heard, exceptingWindows: [])
        case .except, .all:
            let muted = content.applications.filter { $0.processID == me || config.appAudio.names($0.bundleIdentifier) }
            filter = SCContentFilter(display: display, excludingApplications: muted, exceptingWindows: [])
        }
        let c = SCStreamConfiguration()
        // The picture isn't used: as small and rare as allowed.
        c.width = 2
        c.height = 2
        c.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        c.queueDepth = 3
        c.showsCursor = false
        c.capturesAudio = true
        c.excludesCurrentProcessAudio = true
        c.sampleRate = 48000
        c.channelCount = 2
        let s = SCStream(filter: filter, configuration: c, delegate: nil)
        try s.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)
        try await s.startCapture()
        return s
    }

    public func stop() async {
        if let a = audioStream {
            audioStream = nil
            try? await a.stopCapture()
        }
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
        guard stream === self.stream else { return }
        self.stream = nil
        onStop?(error)
    }
}

extension NSScreen {
    public var displayID: CGDirectDisplayID {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }
}
