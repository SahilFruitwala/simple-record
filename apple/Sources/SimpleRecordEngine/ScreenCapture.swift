import AppKit
@preconcurrency import AVFoundation
import CoreMedia
import Foundation
import ScreenCaptureKit
import SimpleRecordKit

/// A window that can be recorded.
public struct WindowInfo: Identifiable, Hashable, Sendable {
    public var id: CGWindowID
    public var app: String
    public var bundleID: String
    public var title: String
    public var label: String { title.isEmpty ? app : "\(app) — \(title)" }
}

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
    /// The capture ended by itself (the display went away, the user stopped
    /// it from the menu bar, macOS stopped it). Called on a queue of
    /// ScreenCaptureKit's.
    public var onStop: ((Error?) -> Void)?
    /// The sound of the chosen apps ended by itself; the picture goes on.
    public var onAppAudioStop: ((Error?) -> Void)?

    /// Read and changed on the main thread, the capture queues and
    /// ScreenCaptureKit's own.
    private struct State {
        var stream: SCStream?
        /// System audio from only some apps, when `appAudio` filters.
        var audioStream: SCStream?
        var config: Config?
        var display: DisplayInfo?
        var area = CGRect(x: 0, y: 0, width: 1512, height: 982)
        /// Counts starts and stops, so a start that was overtaken gives up.
        var turn = 0
    }
    private let lock = NSLock()
    private var state = State()
    private let videoQueue = DispatchQueue(label: "screen.video", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "screen.audio", qos: .userInteractive)
    public var display: DisplayInfo? { lock.withLock { state.display } }
    /// Whether a capture is running (or starting).
    public var isRunning: Bool { lock.withLock { state.stream != nil } }
    /// What's captured, in global points from the top left of the main
    /// display (where the pointer is measured).
    public var captureArea: CGRect { lock.withLock { state.area } }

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
        throws -> (SCContentFilter, SCWindow?) {
        let me = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
        // A window or app that isn't there is an error: recording the whole
        // display instead could show what the user meant to leave out.
        if let id = config.windowID {
            guard let window = content.windows.first(where: { $0.windowID == id }) else {
                throw EngineError("The chosen window is closed. Choose another one, or the whole display.")
            }
            return (SCContentFilter(desktopIndependentWindow: window), window)
        } else if let bundle = config.appBundleID {
            guard let app = content.applications.first(where: { $0.bundleIdentifier == bundle }) else {
                throw EngineError("The chosen app isn't open. Open it, or choose the whole display.")
            }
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
        let now: (Config, SCStream?)? = lock.withLock {
            guard var config = state.config, config.hiddenWindows != ids else { return nil }
            config.hiddenWindows = ids
            state.config = config
            return (config, state.stream)
        }
        guard let now, let running = now.1 else { return }
        let config = now.0
        guard config.showSelf, config.windowID == nil, config.appBundleID == nil,
              let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
              let d = try? Self.display(content, config),
              let filter = try? Self.videoFilter(content, config, display: d).0 else { return }
        try? await running.updateContentFilter(filter)
    }

    /// While a window is recorded: keeps `captureArea` on it as it moves (the
    /// pointer is measured from there). False once the window is closed.
    public func followWindow() -> Bool {
        guard let id = lock.withLock({ state.config?.windowID }) else { return true }
        guard let info = (CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]])?.first else { return false }
        if let bounds = info[kCGWindowBounds as String] as? [String: Any],
           let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary), frame.width > 1, frame.height > 1 {
            lock.withLock { state.area = frame }
        }
        return true
    }

    /// What to tell the user when a capture ended by itself.
    public static func stopReason(_ error: Error?) -> String {
        guard let e = error as NSError? else { return "macOS stopped capturing the screen" }
        guard e.domain == SCStreamErrorDomain else { return e.localizedDescription }
        // SCStreamError codes.
        switch e.code {
        case -3801: return "Screen Recording permission was turned off"
        case -3817: return "Screen capture was stopped from the menu bar"
        default: return "macOS stopped capturing the screen (\(e.localizedDescription))"
        }
    }

    /// Starts capturing `wanted`, in place of what was captured before.
    /// Throws `CancellationError` when another start or a stop overtook it.
    public func start(_ wanted: Config) async throws {
        await stop()
        let (config, turn): (Config, Int) = lock.withLock {
            var c = wanted
            // Windows hidden earlier stay hidden.
            if c.hiddenWindows.isEmpty, let old = state.config { c.hiddenWindows = old.hiddenWindows }
            state.config = c
            state.turn += 1
            return (c, state.turn)
        }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        let scDisplay = try Self.display(content, config)
        let (filter, window) = try Self.videoFilter(content, config, display: scDisplay)
        // Sound from only some apps comes from a second, audio-only stream.
        let filteredAudio = config.systemAudio && !config.appAudio.isAll
        let (c, area) = Self.configuration(config, display: scDisplay, filter: filter, window: window)
        c.capturesAudio = config.systemAudio && !filteredAudio
        c.excludesCurrentProcessAudio = true
        c.sampleRate = 48000
        c.channelCount = 2
        let microphone = config.microphone && CameraCapture.microphoneAllowed
        c.captureMicrophone = microphone
        // An ID that's gone means the default microphone, not silence.
        if microphone, let id = config.microphoneID.flatMap({ CameraCapture.microphone(id: $0, name: nil) }) {
            c.microphoneCaptureDeviceID = id
        }

        let s = SCStream(filter: filter, configuration: c, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: videoQueue)
        if config.systemAudio && !filteredAudio { try s.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue) }
        if microphone { try s.addStreamOutput(self, type: .microphone, sampleHandlerQueue: audioQueue) }
        let name = NSScreen.screens.first { $0.displayID == scDisplay.displayID }?.localizedName ?? "Display"
        let shown = DisplayInfo(id: scDisplay.displayID, name: name, width: c.width, height: c.height)
        // Known before it starts, so a stop during the start is noticed.
        let mine: Bool = lock.withLock {
            guard state.turn == turn else { return false }
            state.stream = s
            state.area = area
            state.display = shown
            return true
        }
        guard mine else { throw CancellationError() }
        do {
            try await s.startCapture()
        } catch {
            forget(s)
            throw error
        }
        guard lock.withLock({ state.stream === s }) else {
            // Stopped while starting: that stop came too early to work.
            try? await s.stopCapture()
            throw CancellationError()
        }
        guard filteredAudio, let audio = try Self.appAudioStream(content, config, display: scDisplay, output: self, queue: audioQueue) else { return }
        do {
            try await audio.startCapture()
        } catch {
            // Without the sound that was asked for, it isn't what was asked for.
            forget(s)
            try? await s.stopCapture()
            throw error
        }
        let kept: Bool = lock.withLock {
            guard state.stream === s else { return false }
            state.audioStream = audio
            return true
        }
        if !kept {
            try? await audio.stopCapture()
            throw CancellationError()
        }
    }

    /// Drops `s` if it's still the current stream.
    private func forget(_ s: SCStream) {
        lock.withLock { if state.stream === s { state.stream = nil } }
    }

    /// The picture's size and quality, and what it covers in global points.
    private static func configuration(_ config: Config, display scDisplay: SCDisplay, filter: SCContentFilter,
                                      window: SCWindow?) -> (SCStreamConfiguration, CGRect) {
        var (w, h) = pixelSize(scDisplay.displayID, fallback: (scDisplay.width * 2, scDisplay.height * 2))
        var area: CGRect
        if let window {
            let scale = Double(filter.pointPixelScale)
            w = max(2, Int((window.frame.width * scale).rounded()) & ~1)
            h = max(2, Int((window.frame.height * scale).rounded()) & ~1)
            area = window.frame
        } else {
            area = CGDisplayBounds(scDisplay.displayID)
        }
        let c = SCStreamConfiguration()
        // A region is a place on one display: on another it means nothing.
        let sameDisplay = config.displayID == nil || config.displayID == scDisplay.displayID
        if config.windowID == nil, sameDisplay, let r = config.region?.intersection(CGRect(origin: .zero, size: area.size)),
           r.width >= 16, r.height >= 16 {
            // Scale from the display's pixels per point, so a region stays sharp on Retina.
            let scale = Double(w) / max(area.width, 1)
            c.sourceRect = r
            w = Int((r.width * scale).rounded()) & ~1
            h = Int((r.height * scale).rounded()) & ~1
            area = r.offsetBy(dx: area.minX, dy: area.minY)
        }
        c.width = w
        c.height = h
        // A window that is resized is fitted into the picture, not cropped.
        c.scalesToFit = true
        c.preservesAspectRatio = true
        c.captureResolution = .best
        c.pixelFormat = kCVPixelFormatType_32BGRA
        c.colorSpaceName = CGColorSpace.sRGB
        // Slightly under the frame period: at exactly it, a little jitter
        // makes ScreenCaptureKit skip frames.
        c.minimumFrameInterval = CMTime(value: 9, timescale: CMTimeScale(max(config.fps, 1) * 10))
        c.queueDepth = 8
        c.showsCursor = config.showCursor
        return (c, area)
    }

    /// A stream of the sound of the apps `config.appAudio` hears (apps
    /// running now), or nil when none of them is open.
    private static func appAudioStream(_ content: SCShareableContent, _ config: Config, display: SCDisplay,
                                       output: ScreenCapture, queue: DispatchQueue) throws -> SCStream? {
        let me = ProcessInfo.processInfo.processIdentifier
        let filter: SCContentFilter
        switch config.appAudio.mode {
        case .only:
            let heard = content.applications.filter { $0.processID != me && config.appAudio.names($0.bundleIdentifier) }
            guard !heard.isEmpty else { return nil }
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
        let s = SCStream(filter: filter, configuration: c, delegate: output)
        // It sends pictures too; without a taker for them it logs an error for each.
        try s.addStreamOutput(output, type: .screen, sampleHandlerQueue: queue)
        try s.addStreamOutput(output, type: .audio, sampleHandlerQueue: queue)
        return s
    }

    public func stop() async {
        let (picture, sound): (SCStream?, SCStream?) = lock.withLock {
            let old = (state.stream, state.audioStream)
            state.stream = nil
            state.audioStream = nil
            state.turn += 1
            return old
        }
        if let sound { try? await sound.stopCapture() }
        if let picture { try? await picture.stopCapture() }
    }

    public func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard sb.isValid else { return }
        // Late buffers of a stream that was replaced don't count.
        let (picture, sound) = lock.withLock { (stream === state.stream, stream === state.audioStream) }
        switch type {
        case .screen:
            guard picture,
                  let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
                  let raw = attachments.first?[.status] as? Int,
                  SCFrameStatus(rawValue: raw) == .complete,
                  let pb = sb.imageBuffer else { return }
            onFrame?(pb, sb.presentationTimeStamp)
        case .audio:
            if picture || sound { onAudio?(sb, .system) }
        case .microphone:
            if picture { onAudio?(sb, .microphone) }
        @unknown default:
            break
        }
    }

    public func stream(_ stream: SCStream, didStopWithError error: Error) {
        let (picture, sound): (Bool, SCStream?) = lock.withLock {
            if stream === state.stream {
                let audio = state.audioStream
                state.stream = nil
                state.audioStream = nil
                return (true, audio)
            }
            if stream === state.audioStream {
                state.audioStream = nil
                return (false, stream)
            }
            return (false, nil)
        }
        if picture {
            if let sound { Task { try? await sound.stopCapture() } }
            onStop?(error)
        } else if sound != nil {
            onAppAudioStop?(error)
        }
    }
}

extension NSScreen {
    public var displayID: CGDirectDisplayID {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }
}
