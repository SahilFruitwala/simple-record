import Foundation

// Smart zoom: a recording logs where the cursor is, when it clicks and when
// keys are pressed. Zooms are found from the clicks; the editor shows them on
// a timeline and the exporter renders the screen zoomed in around them.
// Ported from zerorec's zoom.rs, with the same timings.

/// The cursor at one output frame.
public struct CursorSample: Codable, Hashable, Sendable {
    /// Seconds into the recording.
    public var t: Double
    /// Position in the captured picture, 0-1 from the top left (outside that
    /// range when the cursor is off the picture).
    public var x: Double
    public var y: Double
    /// The left button is down.
    public var down: Bool
    /// The left button was pressed since the last frame, however briefly.
    public var click: Bool
    /// A key was pressed since the last frame.
    public var key: Bool
    /// Which recorded cursor image was showing (index into `EventLog.cursors`).
    public var cursor: Int

    public init(t: Double, x: Double, y: Double, down: Bool = false, click: Bool = false, key: Bool = false,
                cursor: Int = 0) {
        self.t = t; self.x = x; self.y = y; self.down = down; self.click = click; self.key = key
        self.cursor = cursor
    }

    public var point: Point { Point(x, y) }

    var inside: Bool { (0...1).contains(x) && (0...1).contains(y) }
}

/// A pointer image the recording saw.
public struct CursorImage: Codable, Hashable, Sendable {
    /// PNG file in the project's `cursors` folder.
    public var file: String
    /// Size in points.
    public var width: Double
    public var height: Double
    /// The hot spot, 0-1 of the image from its top left.
    public var hotX: Double
    public var hotY: Double

    public init(file: String, width: Double, height: Double, hotX: Double, hotY: Double) {
        self.file = file; self.width = width; self.height = height; self.hotX = hotX; self.hotY = hotY
    }
}

/// The pointer during a recording: one sample per frame, saved as
/// `events.json`.
public struct EventLog: Codable, Sendable {
    public var version = 2
    public var fps: Int
    /// Size of the captured screen in pixels, and in points (pointer images
    /// are measured in points).
    public var width: Int
    public var height: Int
    public var pointsWide: Double
    public var frames: [CursorSample]
    public var cursors: [CursorImage]

    public init(fps: Int, width: Int, height: Int, pointsWide: Double, frames: [CursorSample] = [],
                cursors: [CursorImage] = []) {
        self.fps = fps; self.width = width; self.height = height; self.pointsWide = pointsWide
        self.frames = frames; self.cursors = cursors
    }

    /// Samples carry their own time: a busy Mac skips some, so counting them
    /// would run ahead of the video.
    public var duration: Double { frames.last.map { $0.t + 1 / Double(max(fps, 1)) } ?? 0 }
}

/// Where a zoom looks from `t` on (seconds into the recording, or 0 for its
/// start), 0-1 of the picture.
public struct Focus: Codable, Hashable, Sendable {
    public var t: Double
    public var x: Double
    public var y: Double

    public init(t: Double, x: Double, y: Double) {
        self.t = t; self.x = x; self.y = y
    }
}

/// One zoom: in from `start` to `end`, looking at each focus in turn.
public struct ZoomSegment: Codable, Hashable, Identifiable, Sendable {
    public var id = UUID()
    public var start: Double
    public var end: Double
    public var level: Double
    public var focus: [Focus]
    /// Follow the pointer instead of the fixed focus points.
    public var followsCursor: Bool

    public init(start: Double, end: Double, level: Double, focus: [Focus], followsCursor: Bool = false) {
        self.start = start; self.end = end; self.level = level; self.focus = focus
        self.followsCursor = followsCursor
    }

    enum CodingKeys: String, CodingKey { case start, end, level, focus, followsCursor }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        start = try c.decode(Double.self, forKey: .start)
        end = try c.decode(Double.self, forKey: .end)
        level = c.decode(.level, or: SmartZoom.defaultLevel)
        focus = c.decodeEach(.focus)
        followsCursor = c.decode(.followsCursor, or: false)
    }

    public var duration: Double { end - start }

    /// The point of the picture this zoom looks at, given where the pointer is.
    func lookingAt(_ t: Double, cursor: Point?) -> Point {
        if followsCursor, let c = cursor { return c }
        return (focus.last { $0.t <= t } ?? focus.first).map { Point($0.x, $0.y) } ?? .center
    }

    /// The view this zoom aims for at `t`, given where the pointer is.
    /// `crop` is the part of the picture a layout shows before zooming in.
    public func view(at t: Double, cursor: Point? = nil, crop: Rect? = nil) -> ZoomView {
        var p = lookingAt(t, cursor: cursor)
        if let crop { p = Point((p.x - crop.x) / max(crop.w, 1e-6), (p.y - crop.y) / max(crop.h, 1e-6)) }
        return .at(level: level, x: p.x, y: p.y)
    }

    public func contains(_ t: Double) -> Bool { t >= start && t < end }
}

public enum SmartZoom {
    public static let levels: ClosedRange<Double> = 1.25...3
    public static let defaultLevel = 2.0
    /// Zoom in this long before a click.
    public static let leadSecs = 0.6
    /// Stay in this long after the last click.
    public static let holdSecs = 1.5
    /// Clicks closer than this share a zoom.
    public static let gapSecs = 3.0
    /// A zoom lasts at most this long, then it zooms out.
    public static let maxSecs = 8.0
    /// After a zoom reaches `maxSecs`, stay out at least this long.
    public static let restSecs = 2.0
    /// A click this close to the edge of the zoomed view (a share of it)
    /// moves the view.
    static let margin = 0.1

    /// Left-button presses on the picture: (seconds, x, y).
    ///
    /// Logs with counted presses (`click`) use them, so a tap shorter than a
    /// frame counts too; without any, the button going down is a press.
    public static func clicks(_ frames: [CursorSample]) -> [(Double, Double, Double)] {
        let counted = frames.contains { $0.click }
        var out: [(Double, Double, Double)] = []
        var was = false
        for s in frames {
            if counted ? s.click : s.down && !was, s.inside { out.append((s.t, s.x, s.y)) }
            was = s.down
        }
        return out
    }

    /// Seconds of the frames where a key was pressed.
    public static func typing(_ frames: [CursorSample]) -> [Double] {
        frames.filter(\.key).map(\.t)
    }

    /// The zooms for `clicks` in a recording `duration` seconds long. Typing
    /// keeps a zoom in but doesn't start one.
    public static func segments(clicks: [(Double, Double, Double)], keys: [Double], level: Double,
                                duration: Double) -> [ZoomSegment] {
        var out: [ZoomSegment] = []
        var lastClick = -Double.infinity
        var restUntil: Double?
        var keyIndex = 0

        func stretch(_ end: Double) {
            guard !out.isEmpty else { return }
            let cap = out[out.count - 1].start + maxSecs
            if end > cap {
                out[out.count - 1].end = min(cap, duration)
                restUntil = out[out.count - 1].end + restSecs
            } else {
                out[out.count - 1].end = min(end, duration)
            }
        }
        func typed(_ k: Double) {
            if restUntil == nil, k - lastClick <= gapSecs, !out.isEmpty {
                lastClick = k
                stretch(k + holdSecs)
            }
        }

        for (t, x, y) in clicks {
            while keyIndex < keys.count, keys[keyIndex] < t {
                typed(keys[keyIndex])
                keyIndex += 1
            }
            if let r = restUntil {
                if t - leadSecs < r { continue }
                restUntil = nil
                lastClick = -.infinity
            }
            let joins = t - lastClick <= gapSecs && !out.isEmpty
            lastClick = t
            if joins {
                stretch(t + holdSecs)
                if restUntil != nil { continue }
                // Move only when the click is near or past the view's edge.
                let f = out[out.count - 1].focus.last!
                let v = ZoomView.at(level: level, x: f.x, y: f.y)
                let reach = 0.5 / level * (1 - 2 * margin)
                if abs(x - v.cx) > reach || abs(y - v.cy) > reach {
                    out[out.count - 1].focus.append(Focus(t: t, x: x, y: y))
                }
            } else {
                out.append(ZoomSegment(start: max(t - leadSecs, 0), end: min(t + holdSecs, duration),
                                       level: level, focus: [Focus(t: 0, x: x, y: y)]))
            }
        }
        while keyIndex < keys.count {
            typed(keys[keyIndex])
            keyIndex += 1
        }
        return out
    }

    public static func segments(for log: EventLog, level: Double = defaultLevel) -> [ZoomSegment] {
        segments(clicks: clicks(log.frames), keys: typing(log.frames),
                 level: level.clamped(levels.lowerBound, levels.upperBound), duration: log.duration)
    }

    /// The view the zooms aim for at `t` (identity outside them).
    public static func target(_ segs: [ZoomSegment], at t: Double, cursor: Point? = nil) -> ZoomView {
        segs.first { $0.contains(t) }?.view(at: t, cursor: cursor) ?? .identity
    }

    /// The zoom camera over a recording `duration` seconds long, eased by
    /// the zoom spring and sampled `rate` times a second. `crop` gives the
    /// part of the picture the layout shows at a time, where it crops it.
    public static func track(_ segs: [ZoomSegment], duration: Double, cursor: SampledTrack<Point>? = nil,
                             rate: Double = SampledTrack<ZoomView>.defaultRate,
                             crop: ((Double) -> Rect?)? = nil) -> SampledTrack<ZoomView> {
        var spring = SpringZoom()
        // The zoom in force changes only at a start or an end: look for it
        // there, not at each of an hour's 864,000 samples.
        var active: ZoomSegment?
        var next = -Double.infinity
        return SampledTrack(duration: duration, rate: rate) { t, dt in
            if t >= next {
                active = segs.first { $0.contains(t) }
                next = .infinity
                for s in segs {
                    if s.start > t { next = min(next, s.start) }
                    if s.end > t { next = min(next, s.end) }
                }
            }
            spring.target = active.map { $0.view(at: t, cursor: cursor?.value(at: t), crop: crop?(t)) } ?? .identity
            spring.step(dt)
            return clampedView(spring.value)
        }
    }

    /// The view at each output frame.
    public static func cameraPath(_ segs: [ZoomSegment], frames: Int, fps: Int) -> [ZoomView] {
        let track = track(segs, duration: Double(frames) / Double(fps), rate: Double(fps))
        return (0..<frames).map { track.value(at: Double($0 + 1) / Double(fps)) }
    }

    /// Kept inside the picture (only rounding can put it outside).
    public static func clampedView(_ v: ZoomView) -> ZoomView {
        let w = v.width.clamped(1e-3, 1)
        return .at(level: 1 / w, x: v.cx, y: v.cy)
    }
}
