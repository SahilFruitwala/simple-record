import Foundation

/// A value over time, computed once at a fixed rate and blended between
/// samples. Springs are stateful, so an editor that scrubs needs their
/// motion precomputed: any time then gives the same picture, and the preview
/// matches the export frame for frame.
public struct SampledTrack<Value: Interpolatable>: Sendable where Value: Sendable {
    public static var defaultRate: Double { 240 }

    public let rate: Double
    public let values: [Value]

    public init(rate: Double, values: [Value]) {
        precondition(!values.isEmpty)
        self.rate = rate
        self.values = values
    }

    /// Samples `generate(t, dt)` from 0 to `duration`: `dt` is the time
    /// since the previous sample (0 for the first).
    public init(duration: Double, rate: Double = defaultRate, _ generate: (Double, Double) -> Value) {
        let n = max(1, Int((max(duration, 0) * rate).rounded(.up)) + 1)
        var v: [Value] = []
        v.reserveCapacity(n)
        for k in 0..<n {
            v.append(generate(Double(k) / rate, k == 0 ? 0 : 1 / rate))
        }
        self.init(rate: rate, values: v)
    }

    public static func constant(_ v: Value) -> SampledTrack { SampledTrack(rate: 1, values: [v]) }

    public var duration: Double { Double(values.count - 1) / rate }

    public func value(at t: Double) -> Value {
        let x = (t * rate).clamped(0, Double(values.count - 1))
        let i = Int(x)
        guard i + 1 < values.count else { return values[values.count - 1] }
        return Value.lerp(values[i], values[i + 1], x - Double(i))
    }
}

extension ZoomView: Interpolatable {
    public static func lerp(_ a: ZoomView, _ b: ZoomView, _ t: Double) -> ZoomView {
        ZoomView(width: a.width + (b.width - a.width) * t, cx: a.cx + (b.cx - a.cx) * t, cy: a.cy + (b.cy - a.cy) * t)
    }
}

/// The pointer over a recording: where it is (smoothed by a spring), which
/// image it shows, its clicks and whether it's idle.
public struct CursorTrack: Sendable {
    public let log: EventLog
    public let position: SampledTrack<Point>
    /// 1 while the pointer moves, fading to 0 when it rests.
    public let presence: SampledTrack<Double>
    /// Seconds into the recording, and where.
    public let clicks: [(t: Double, at: Point)]

    /// Rest this long before the pointer fades out.
    public static let idleSecs = 2.5
    /// A click ripple lasts this long.
    public static let rippleSecs = 0.55

    public init(log: EventLog, style: CursorStyle, rate: Double = SampledTrack<Point>.defaultRate) {
        self.log = log
        let frames = log.frames
        let fps = Double(max(log.fps, 1))
        let duration = Double(frames.count) / fps

        // Raw position at time t, blended between frames.
        func raw(_ t: Double) -> Point {
            guard !frames.isEmpty else { return .center }
            let x = (t * fps).clamped(0, Double(frames.count - 1))
            let i = Int(x)
            let a = frames[i].point
            guard i + 1 < frames.count else { return a }
            return .lerp(a, frames[i + 1].point, x - Double(i))
        }

        let start = frames.first?.point ?? .center
        var sx = Spring(start.x, params: style.spring), sy = Spring(start.y, params: style.spring)
        let smoothing = style.smoothing > 0.01
        position = SampledTrack(duration: duration, rate: rate) { t, dt in
            let p = raw(t)
            guard smoothing else { return p }
            sx.target = p.x; sy.target = p.y
            sx.step(dt); sy.step(dt)
            return Point(sx.value, sy.value)
        }

        // Presence: last time the pointer moved, eased.
        var lastMove = 0.0
        var prev = start
        var fade = Spring(1, params: SpringParams(response: 0.5, dampingFraction: 1))
        let hide = style.hideWhenIdle
        presence = SampledTrack(duration: duration, rate: 60) { t, dt in
            let p = raw(t)
            if hypot(p.x - prev.x, p.y - prev.y) > 0.0005 { lastMove = t }
            prev = p
            fade.target = !hide || t - lastMove < Self.idleSecs ? 1 : 0
            fade.step(dt)
            return fade.value.clamped(0, 1)
        }

        clicks = SmartZoom.clicks(frames, fps: log.fps).map { (t: $0.0, at: Point($0.1, $0.2)) }
    }

    /// The image showing at `t`.
    public func image(at t: Double) -> Int {
        guard !log.frames.isEmpty else { return 0 }
        let i = Int((t * Double(log.fps)).rounded(.down)).clamped(0, log.frames.count - 1)
        return log.frames[i].cursor
    }

    /// Clicks whose ripple shows at `t`, with their age in seconds.
    public func ripples(at t: Double) -> [(age: Double, at: Point)] {
        clicks.compactMap { c in
            let age = t - c.t
            return age >= 0 && age < Self.rippleSecs ? (age, c.at) : nil
        }
    }

    /// The pointer is pressed at `t` (it shrinks a little).
    public func isDown(at t: Double) -> Bool {
        guard !log.frames.isEmpty else { return false }
        let i = Int((t * Double(log.fps)).rounded(.down)).clamped(0, log.frames.count - 1)
        return log.frames[i].down
    }
}
