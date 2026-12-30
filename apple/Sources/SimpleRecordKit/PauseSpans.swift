import Foundation

/// The pauses of a recording, in seconds since it started (paused time
/// included). Media is placed by when it was captured, not by when it
/// arrives, so what was captured before a pause but delivered during or
/// after it still lands where it belongs. Ported from `Pauses` in zerorec's
/// writer.rs, without its frame grid.
public struct PauseSpans: Equatable, Sendable {
    struct Span: Equatable, Sendable {
        var start: Double
        /// Nil while still paused.
        var end: Double?
    }

    private(set) var spans: [Span] = []

    public init() {}

    public var isPaused: Bool { spans.last.map { $0.end == nil } ?? false }

    /// When the last pause ended.
    public var lastResume: Double? { spans.last?.end }

    /// Pauses from `t` on. False if already paused.
    @discardableResult
    public mutating func pause(at t: Double) -> Bool {
        guard !isPaused else { return false }
        spans.append(Span(start: max(t, spans.last?.end ?? 0), end: nil))
        return true
    }

    /// Resumes at `t`. False if not paused.
    @discardableResult
    public mutating func resume(at t: Double) -> Bool {
        guard isPaused, let last = spans.last else { return false }
        if t <= last.start {
            spans.removeLast() // resumed before the pause took effect
        } else {
            spans[spans.count - 1].end = t
        }
        return true
    }

    /// Whether what was captured at `t` falls inside a pause.
    public func isPaused(at t: Double) -> Bool {
        spans.contains { t >= $0.start && t < ($0.end ?? .infinity) }
    }

    /// The recording's own time at `t`: pauses are cut out, and it stands
    /// still during one.
    public func recorded(at t: Double) -> Double {
        var cut = 0.0
        for s in spans {
            if t <= s.start { break }
            guard let end = s.end, t >= end else { return s.start - cut }
            cut += end - s.start
        }
        return max(0, t - cut)
    }

    /// Part of a capture that is kept: captured from `from` to `to`, and
    /// starting at `at` on the recording's own time.
    public struct Part: Equatable, Sendable {
        public var from: Double
        public var to: Double
        public var at: Double
    }

    /// The parts of a capture from `a` to `b` outside every pause (and not
    /// before the start), in order.
    public func parts(from a: Double, to b: Double) -> [Part] {
        var out: [Part] = []
        var open = 0.0, cut = 0.0
        func keep(until close: Double) {
            let from = max(open, a), to = min(close, b)
            if to > from { out.append(Part(from: from, to: to, at: from - cut)) }
        }
        for s in spans {
            keep(until: s.start)
            guard let end = s.end else { return out }
            cut += end - s.start
            open = end
        }
        keep(until: .infinity)
        return out
    }
}
