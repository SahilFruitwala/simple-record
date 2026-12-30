import Foundation

/// Keeps one audio track on the recording's clock. AVAssetWriter lays audio
/// buffers end to end whatever their timestamps say, so a lost buffer or a
/// late start would move all later sound earlier. For each buffer this says
/// how much silence goes before it, how much of it was already covered, and
/// how far to stretch it to ease out clock drift (a jump would click).
///
/// Counts samples at the source's own rate; `AudioDrift`'s limits, which are
/// for 48 kHz, are scaled to it. Times are on the recording's own time, with
/// pauses already cut out, so a pause never looks like a gap.
public struct AudioContinuity: Equatable, Sendable {
    public let rate: Double
    /// Samples laid so far: where the next one goes.
    public private(set) var written: Int64 = 0

    public init(rate: Double) { self.rate = rate }

    /// What to write for one buffer: `silence` samples, then the buffer from
    /// sample `skip` on, stretched or squeezed to `frames` samples.
    public struct Placement: Equatable, Sendable {
        public var silence: Int
        public var skip: Int
        public var frames: Int
    }

    /// Where the track has reached, in seconds.
    public var seconds: Double { Double(written) / rate }

    /// Places a buffer of `count` samples that starts at `start` seconds, or
    /// nil if all of it was already covered.
    public mutating func place(at start: Double, count: Int) -> Placement? {
        guard count > 0 else { return nil }
        let gap = start * rate - Double(written)
        let scale = rate / AudioDrift.rate
        let p: Placement
        if abs(gap) < Double(AudioDrift.realign) * scale {
            let step = AudioDrift.step(gap: gap, tolerance: Double(AudioDrift.snap) * scale, count: count)
            p = Placement(silence: 0, skip: 0, frames: max(count + step, 1))
        } else if gap > 0 {
            p = Placement(silence: Int(gap.rounded()), skip: 0, frames: count)
        } else {
            let covered = -gap.rounded()
            guard covered < Double(count) else { return nil }
            p = Placement(silence: 0, skip: Int(covered), frames: count - Int(covered))
        }
        written += Int64(p.silence + p.frames)
        return p
    }

    /// Samples of silence that bring the track up to `t` seconds (0 if it is
    /// there already).
    public mutating func fill(to t: Double) -> Int {
        let n = max(0, Int((t * rate).rounded()) - Int(written))
        written += Int64(n)
        return n
    }
}
