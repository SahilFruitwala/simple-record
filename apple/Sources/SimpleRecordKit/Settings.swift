import Foundation

public enum VideoCodec: String, Codable, CaseIterable, Identifiable, Sendable {
    case hevc, h264, prores

    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .hevc: "HEVC"
        case .h264: "H.264"
        case .prores: "ProRes 422"
        }
    }
}

public enum Container: String, Codable, CaseIterable, Identifiable, Sendable {
    case mov, mp4
    public var id: String { rawValue }
}

/// How the pointer is drawn: it's recorded as positions and images and
/// drawn again, smoothed, at any size.
public struct CursorStyle: Codable, Hashable, Sendable {
    public var visible = true
    /// Size relative to the real pointer (0.5-3).
    public var size = 1.5
    /// 0 follows the recording exactly, 1 glides (spring response 0.02-0.3 s).
    public var smoothing = 0.6
    /// A ring spreads from each click.
    public var clickRipple = true
    /// Fade the pointer out when it hasn't moved for a while.
    public var hideWhenIdle = true

    public init() {}

    public var spring: SpringParams {
        SpringParams(response: 0.02 + 0.28 * smoothing.clamped(0, 1), dampingFraction: 1)
    }
}

/// How a recording looks: the scene, its frame and style, the pointer and
/// the motion. The recorder starts each project with the user's look, and
/// the project keeps its own.
public struct Look: Codable, Hashable, Sendable {
    public var scene: SceneTemplate = .screenCam
    public var canvas: Canvas = .source
    /// The user picked the canvas (don't switch it with the scene).
    public var canvasChosen = false
    public var pip = PipSpec()
    public var background: Background = .default
    public var cursor = CursorStyle()
    /// Magnification of new zooms.
    public var zoomLevel = SmartZoom.defaultLevel
    /// Shutter angle for motion blur in degrees (0 turns it off, 180 is film).
    public var shutterAngle = 180.0

    public init() {}

    /// Values in range.
    public var normalized: Look {
        var l = self
        l.shutterAngle = l.shutterAngle.clamped(0, 360)
        l.zoomLevel = l.zoomLevel.clamped(SmartZoom.levels.lowerBound, SmartZoom.levels.upperBound)
        l.pip.size = l.pip.size.clamped(0.08, 0.6)
        l.pip.roundness = l.pip.roundness.clamped(0, 1)
        l.pip.shadow = l.pip.shadow.clamped(0, 1)
        l.background.inset = l.background.inset.clamped(0, 0.25)
        l.background.corner = l.background.corner.clamped(0, 0.1)
        l.background.shadow = l.background.shadow.clamped(0, 1)
        l.background.blur = l.background.blur.clamped(0, 0.1)
        l.cursor.size = l.cursor.size.clamped(0.5, 3)
        l.cursor.smoothing = l.cursor.smoothing.clamped(0, 1)
        return l
    }

    /// The shutter as a share of a frame.
    public var shutterFraction: Double { shutterAngle / 360 }

    /// Picks a scene, switching the canvas to the one it suggests unless the
    /// user chose one.
    public mutating func choose(_ s: SceneTemplate) {
        scene = s
        if !canvasChosen { canvas = s.suggestedCanvas ?? .source }
    }

    public mutating func choose(_ c: Canvas) {
        canvas = c
        canvasChosen = c != (scene.suggestedCanvas ?? .source)
    }

    /// The scene resolved for a `w`x`h` frame.
    public func frame(w: Double, h: Double, screenAspect: Double, camAspect: Double, hasCamera: Bool) -> Frame {
        let env = Env(w: w, h: h, screenAspect: screenAspect, camAspect: camAspect, pip: pip, background: background)
        return (hasCamera ? scene : .screen).resolve(env)
    }
}

/// What and how to capture, saved between launches.
public struct RecorderSettings: Codable, Hashable, Sendable {
    /// The look new recordings start with.
    public var look = Look()

    public var fps = 60
    /// Longest side of exports in pixels.
    public var longSide = 2560
    public var codec: VideoCodec = .hevc
    public var container: Container = .mov

    public var systemAudio = true
    public var microphone = true
    public var microphoneID: String?
    public var camera = true
    public var cameraID: String?
    /// The display to record (CGDirectDisplayID), or nil for the main one.
    public var displayID: UInt32?

    public var outputFolder: String?

    public init() {}

    public var normalized: RecorderSettings {
        var s = self
        s.fps = [24, 25, 30, 50, 60, 120].min { abs($0 - self.fps) < abs($1 - self.fps) } ?? 60
        s.longSide = s.longSide.clamped(640, 7680)
        s.look = s.look.normalized
        return s
    }
}
