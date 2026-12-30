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
///
/// Samples are placed by their own times: the recorder's timer skips some
/// when the Mac is busy, so the n-th sample isn't at n / fps.
public struct CursorTrack: Sendable {
    public let log: EventLog
    public let position: SampledTrack<Point>
    /// 1 while the pointer moves, fading to 0 when it rests.
    public let presence: SampledTrack<Double>
    /// Seconds into the recording, and where, in order.
    public let clicks: [(t: Double, at: Point)]

    /// Rest this long before the pointer fades out.
    public static let idleSecs = 2.5
    /// A click ripple lasts this long.
    public static let rippleSecs = 0.55

    /// The recorded position at times that only move forward, blended
    /// between samples.
    private struct Path {
        let frames: [CursorSample]
        var i = 0

        mutating func point(at t: Double) -> Point {
            guard !frames.isEmpty else { return .center }
            guard !frames.isEmpty else { return .center }
            while i + 1 < frames.count, frames[i + 1].t <= t { i += 1 }
            let a = frames[i]
            guard i + 1 < frames.count, t > a.t else { return a.point }
            let b = frames[i + 1]
            return .lerp(a.point, b.point, (t - a.t) / (b.t - a.t))
        }
    }

    public init(log: EventLog, style: CursorStyle, rate: Double = SampledTrack<Point>.defaultRate) {
        self.log = log
        let duration = log.duration
        let start = log.frames.first?.point ?? .center

        var path = Path(frames: log.frames)
        var spring = SpringPoint(start, params: style.spring)
        let smoothing = style.smoothing > 0.01
        position = SampledTrack(duration: duration, rate: rate) { t, dt in
            let p = path.point(at: t)
            guard smoothing else { return p }
            spring.step(toward: p, dt)
            return spring.value
        }

        // Presence: last time the pointer moved, eased.
        var moves = Path(frames: log.frames)
        var lastMove = 0.0
        var prev = start
        var fade = Spring(1, params: SpringParams(response: 0.5, dampingFraction: 1))
        let hide = style.hideWhenIdle
        presence = SampledTrack(duration: duration, rate: 60) { t, dt in
            let p = moves.point(at: t)
            if hypot(p.x - prev.x, p.y - prev.y) > 0.0005 { lastMove = t }
            prev = p
            fade.target = !hide || t - lastMove < Self.idleSecs ? 1 : 0
            fade.step(dt)
            return fade.value.clamped(0, 1)
        }

        clicks = SmartZoom.clicks(log.frames).map { (t: $0.0, at: Point($0.1, $0.2)) }
    }

    /// How many of `items`, sorted by `time`, are at or before `t`.
    private static func count<T>(_ items: [T], upTo t: Double, _ time: (T) -> Double) -> Int {
        var lo = 0, hi = items.count
        while lo < hi {
            let m = (lo + hi) / 2
            if time(items[m]) <= t { lo = m + 1 } else { hi = m }
        }
        return lo
    }

    /// The newest sample at `t`.
    private func sample(at t: Double) -> CursorSample? {
        guard !log.frames.isEmpty else { return nil }
        return log.frames[max(0, Self.count(log.frames, upTo: t) { $0.t } - 1)]
    }

    /// The image showing at `t`.
    public func image(at t: Double) -> Int { sample(at: t)?.cursor ?? 0 }

    /// Clicks whose ripple shows at `t`, with their age in seconds.
    public func ripples(at t: Double) -> [(age: Double, at: Point)] {
        var out: [(age: Double, at: Point)] = []
        var i = Self.count(clicks, upTo: t) { $0.t }
        while i > 0, t - clicks[i - 1].t < Self.rippleSecs {
            i -= 1
            out.append((age: t - clicks[i].t, at: clicks[i].at))
        }
        return out.reversed()
    }

    /// The pointer is pressed at `t` (it shrinks a little).
    public func isDown(at t: Double) -> Bool { sample(at: t)?.down ?? false }
}
