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

/// Everything the user sets, saved between launches.
public struct RecorderSettings: Codable, Hashable, Sendable {
    public var scene: SceneTemplate = .screenCam
    public var canvas: Canvas = .source
    /// The user picked the canvas (don't switch it with the scene).
    public var canvasChosen = false
    public var pip = PipSpec()
    public var background: Background = .default

    public var fps = 60
    /// Longest side of the output in pixels.
    public var longSide = 2560
    public var codec: VideoCodec = .hevc
    public var container: Container = .mov
    /// Video bitrate in megabits per second (H.264 and HEVC).
    public var megabits = 24.0

    public var systemAudio = true
    public var microphone = true
    public var microphoneID: String?
    public var camera = true
    public var cameraID: String?
    /// The display to record (CGDirectDisplayID), or nil for the main one.
    public var displayID: UInt32?

    /// Show the cursor in the recording.
    public var showCursor = true
    /// Log the cursor and keep the screen on its own, for zooms in the editor.
    public var smartZoom = true
    public var zoomLevel = SmartZoom.defaultLevel
    /// Shutter angle for motion blur in degrees (0 turns it off, 180 is film).
    public var shutterAngle = 180.0

    public var outputFolder: String?

    public init() {}

    /// Sanitised: values in range, the canvas suggested by the scene.
    public var normalized: RecorderSettings {
        var s = self
        s.fps = [24, 25, 30, 50, 60, 120].min { abs($0 - s.fps) < abs($1 - s.fps) } ?? 60
        s.longSide = s.longSide.clamped(640, 7680)
        s.megabits = s.megabits.clamped(2, 400)
        s.shutterAngle = s.shutterAngle.clamped(0, 360)
        s.zoomLevel = s.zoomLevel.clamped(SmartZoom.levels.lowerBound, SmartZoom.levels.upperBound)
        s.pip.size = s.pip.size.clamped(0.08, 0.6)
        s.pip.roundness = s.pip.roundness.clamped(0, 1)
        s.background.inset = s.background.inset.clamped(0, 0.25)
        return s
    }

    /// The shutter as a share of a frame (0-1; more than one frame isn't
    /// physical but looks dreamy).
    public var shutterFraction: Double { shutterAngle / 360 }
}
