import Foundation

/// How far an audio source may stray from the host clock, and how it is
/// brought back. Audio clocks drift from the host clock by parts per million:
/// jumping to catch up would click every minute or so, so small errors are
/// eased away and only real gaps are moved to at once. Shared by the recorded
/// tracks and the live mix. Ported from zerorec's mixer.rs.
public enum AudioDrift {
    public static let rate = 48000.0
    /// Timestamp jitter up to this many samples (2 ms) counts as continuous.
    public static let snap = 96
    /// A source this far (7.5 ms, in samples) from where its samples have
    /// reached has a real gap or overlap; nearer, it is eased with `step`.
    /// Devices deliver 10 ms at a time or more, and `snap` lets a source sit
    /// 2 ms off, so losing one buffer can look like a gap of just 8 ms.
    public static let realign = 360

    /// Samples to add (positive) or drop (negative) from a buffer of `count`
    /// samples that starts `gap` samples after where its source has reached:
    /// at most one per 256 (a 0.4% rate change), which is inaudible.
    public static func step(gap: Double, tolerance: Double = Double(snap), count: Int) -> Int {
        let over = abs(gap) - tolerance
        guard over > 0 else { return 0 }
        let n = min(Int(over.rounded(.up)), max(count / 256, 1))
        return gap < 0 ? -n : n
    }

    /// `samples` (interleaved, `channels` each frame) linearly interpolated
    /// to `frames` frames: a tiny rate change.
    public static func stretch(_ samples: [Float], channels: Int, to frames: Int) -> [Float] {
        let have = samples.count / max(channels, 1)
        guard channels > 0, have > 0, frames > 0 else { return [] }
        guard frames != have else { return samples }
        let k = Double(have) / Double(frames)
        var out = [Float](repeating: 0, count: frames * channels)
        for i in 0..<frames {
            let p = Double(i) * k
            let j = min(Int(p), have - 1), next = min(j + 1, have - 1)
            let t = Float(p - Double(j))
            for c in 0..<channels {
                let a = samples[j * channels + c], b = samples[next * channels + c]
                out[i * channels + c] = a + (b - a) * t
            }
        }
        return out
    }
}
