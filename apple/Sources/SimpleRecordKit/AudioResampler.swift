import Foundation

/// Streaming sinc resampler to 48 kHz stereo for one source (a 44.1 kHz USB
/// mic, a 16 or 24 kHz Bluetooth headset). Kaiser-windowed and low-passed
/// below the lower Nyquist rate, with its history and fractional position
/// carried across buffers, so buffer edges are seamless. Ported from
/// zerorec's mixer.rs, with the filter in a table.
public struct AudioResampler: Sendable {
    /// Taps on each side of an output sample (at the lower rate).
    private static let halfTaps = 24.0
    /// Table steps per input sample.
    private static let steps = 512.0

    private var from: Double
    private var kernel: [Double] = []
    private var half = 0.0
    private var reach = 0
    /// Interleaved input not fully used yet, from input frame `first`.
    private var history: [Float] = []
    private var first = 0
    /// Input position of the next output frame.
    private var position = 0.0
    /// Host time (seconds) of input frame 0.
    private var origin: Double
    /// Input frame the next buffer is expected to start at.
    private var nextIn = 0

    public init(rate: Double, start: Double) {
        from = rate
        origin = start
        build()
    }

    private static func bessel(_ x: Double) -> Double {
        var sum = 1.0, term = 1.0
        for k in 1..<32 {
            let f = x / (2 * Double(k))
            term *= f * f
            sum += term
        }
        return sum
    }

    private mutating func build() {
        // Cutoff in cycles per input sample: below both Nyquist rates.
        let cut = 0.5 * min(AudioDrift.rate / from, 1) * 0.94
        let beta = 8.0, norm = Self.bessel(beta)
        half = Self.halfTaps / (2 * cut)
        reach = Int(half.rounded(.up))
        let count = Int(half * Self.steps) + 2
        var table = [Double](repeating: 0, count: count)
        for i in 0..<count {
            let x = Double(i) / Self.steps
            guard x < half else { continue }
            let a = Double.pi * 2 * cut * x
            let sinc = a < 1e-12 ? 1 : sin(a) / a
            let u = x / half
            table[i] = 2 * cut * sinc * Self.bessel(beta * max(0, 1 - u * u).squareRoot()) / norm
        }
        kernel = table
    }

    private mutating func restart(at time: Double) {
        history = []
        first = 0
        position = 0
        origin = time
        nextIn = 0
    }

    /// Resamples interleaved stereo that starts at host time `time`; returns
    /// the frames and the host time of the first one. A buffer that doesn't
    /// continue the stream (a gap, an overlap, another rate) restarts it.
    public mutating func push(_ samples: [Float], at time: Double, rate: Double) -> (time: Double, samples: [Float]) {
        if rate != from {
            from = rate
            build()
            restart(at: time)
        }
        // Clock drift moves the times given out, for the mixer to ease, but
        // not the filter: restarting it would click.
        let drift = time - (origin + Double(nextIn) / from)
        if abs(drift) >= Double(AudioDrift.realign) / AudioDrift.rate {
            restart(at: time)
        } else {
            origin += drift
        }
        nextIn += samples.count / 2
        history += samples

        let out = origin + position / from
        let step = from / AudioDrift.rate
        let end = first + history.count / 2
        var result: [Float] = []
        result.reserveCapacity(Int(Double(samples.count) / step) + 4)
        while true {
            let c = Int(position.rounded(.down))
            guard c + reach < end else { break }
            var l = 0.0, r = 0.0, sum = 0.0
            for j in (c - reach + 1)...(c + reach) {
                let x = abs(Double(j) - position)
                guard x < half else { continue }
                let p = x * Self.steps
                let i = Int(p)
                let k = kernel[i] + (kernel[i + 1] - kernel[i]) * (p - Double(i))
                sum += k
                // Before the stream's start is silence.
                if j >= first {
                    let n = (j - first) * 2
                    l += k * Double(history[n])
                    r += k * Double(history[n + 1])
                }
            }
            // Unity gain at DC whatever the fractional phase.
            let g = sum > 0 ? 1 / sum : 0
            result.append(Float(l * g))
            result.append(Float(r * g))
            position += step
        }
        let keep = max(Int(position.rounded(.down)) - reach, first)
        let drop = min(keep - first, history.count / 2)
        history.removeFirst(drop * 2)
        first += drop
        return (out, result)
    }
}
