import Foundation

/// System audio and the microphone as one 48 kHz stereo stream. Buffers are
/// placed on a common sample timeline by their host-clock timestamps, so the
/// mix stays in step with the picture whatever order they arrive in, and
/// comes out without a hole: silence stands in for whatever is missing.
/// Ported from zerorec's mixer.rs.
public struct LiveMixer: Sendable {
    public enum Source: Int, Sendable { case system = 0, microphone = 1 }

    /// A source this far (0.5 s) behind the other is no longer waited for.
    public static let maxWait = 24000
    /// No source for this long (1 s) against the clock: silence from then on.
    public static let stall = 48000
    /// A jump longer than this (3 s) restarts the timeline.
    public static let maxFill = 144_000

    /// Timeline position (48 kHz samples of host time) of the next frame out.
    private var base: Int?
    /// Interleaved sums from `base` on.
    private var mix: [Float] = []
    /// Where each source's samples have reached.
    private var horizon: [Int?] = [nil, nil]
    /// The sources being waited for.
    private var active: [Bool]
    private var idle = false
    private var resamplers: [AudioResampler?] = [nil, nil]
    private var limiter = MixLimiter()

    /// `expecting`: sources to wait for before they have sent anything.
    /// Others count from their first buffer.
    public init(expecting: [Source] = []) {
        active = [expecting.contains(.system), expecting.contains(.microphone)]
    }

    private static func position(_ time: Double) -> Int { Int((time * AudioDrift.rate).rounded()) }

    /// Adds interleaved stereo that starts at host time `time`.
    public mutating func push(_ source: Source, at time: Double, rate: Double, _ samples: [Float]) {
        guard time.isFinite, rate > 0 else { return }
        let i = source.rawValue
        var time = time, samples = samples
        if abs(rate - AudioDrift.rate) < 0.5 {
            resamplers[i] = nil
        } else {
            var r = resamplers[i] ?? AudioResampler(rate: rate, start: time)
            let out = r.push(samples, at: time, rate: rate)
            resamplers[i] = r
            time = out.time
            samples = out.samples
        }
        guard samples.count >= 2 else { return }
        var start = Self.position(time)
        if let h = horizon[i] {
            let gap = start - h
            if abs(gap) < AudioDrift.realign {
                let frames = samples.count / 2
                let step = AudioDrift.step(gap: Double(gap), count: frames)
                if step != 0 { samples = AudioDrift.stretch(samples, channels: 2, to: frames + step) }
                start = h
            } else if gap < 0 {
                // Arrived after its place was filled: never summed with itself.
                guard -gap < samples.count / 2 else { return }
                samples.removeFirst(-gap * 2)
                start = h
            }
        }
        var from = base ?? start
        if start - (from + mix.count / 2) > Self.maxFill {
            mix = []
            from = start
        }
        base = from
        let end = start + samples.count / 2
        horizon[i] = end
        active[i] = true
        idle = false
        let need = (end - from) * 2
        if mix.count < need { mix += [Float](repeating: 0, count: need - mix.count) }
        // What falls before `base` has already gone out.
        let skip = max(0, from - start) * 2
        guard skip < samples.count else { return }
        let offset = (start - from) * 2
        for n in skip..<samples.count { mix[offset + n] += samples[n] }
    }

    /// The mixed frames ready to go out, and the host time of the first:
    /// everything all sources being waited for have reached. `now` (host
    /// time) lets the mix run on as silence when no source delivers, since
    /// streaming services reject a stream without sound. `flush` returns all.
    public mutating func pull(now: Double? = nil, flush: Bool = false) -> (time: Double, samples: [Float])? {
        guard let from = base ?? now.map({ Self.position($0) }) else { return nil }
        base = from
        let have = from + mix.count / 2
        var until = have
        if !flush {
            let newest = horizon.compactMap { $0 }.max() ?? from
            for i in 0..<2 where active[i] && newest - (horizon[i] ?? from) > Self.maxWait { active[i] = false }
            if let now, Self.position(now) - max(newest, from) > Self.stall {
                idle = true
                active = [false, false]
            }
            for i in 0..<2 where active[i] { until = min(until, horizon[i] ?? from) }
            if idle, let now { until = max(until, Self.position(now)) }
        }
        let n = until - from
        guard n > 0 else { return nil }
        var out = Array(mix.prefix(n * 2))
        mix.removeFirst(out.count)
        out += [Float](repeating: 0, count: n * 2 - out.count)
        for i in 0..<n { (out[i * 2], out[i * 2 + 1]) = limiter.process(out[i * 2], out[i * 2 + 1]) }
        base = until
        return (Double(from) / AudioDrift.rate, out)
    }
}

/// Keeps the summed sources under the ceiling with smooth gain changes (fast
/// attack, slow release) and a soft knee for the rare peak the envelope
/// misses, instead of clipping them flat.
struct MixLimiter: Sendable {
    /// -1 dBFS: AAC overshoots its input's peaks slightly.
    static let ceiling: Float = 0.891
    private static let attack: Float = 0.35 // per sample, about 0.06 ms
    private static let release = Float(1 / (0.15 * AudioDrift.rate))
    private var gain: Float = 1

    mutating func process(_ l: Float, _ r: Float) -> (Float, Float) {
        let peak = max(abs(l), abs(r))
        let want = peak > Self.ceiling ? Self.ceiling / peak : 1
        gain = want < gain ? gain + (want - gain) * Self.attack : min(gain + Self.release, want)
        return (Self.soften(l * gain), Self.soften(r * gain))
    }

    /// Identity below the knee, then a smooth curve that never passes 1.
    private static func soften(_ s: Float) -> Float {
        let knee: Float = 0.9
        let a = abs(s)
        guard a > knee else { return s }
        let v = knee + (1 - knee) * Float(tanh(Double((a - knee) / (1 - knee))))
        return s < 0 ? -v : v
    }
}
