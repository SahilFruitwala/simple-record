import Foundation

/// The microphone cleaned up as it's recorded: a low cut (rumble, desk
/// knocks), a noise gate (room tone between phrases) and a compressor
/// (an even level), in that order. Runs per sample, cheap enough for live.
public struct MicFilters: Sendable {
    private var highPass: Biquad
    private var gate: NoiseGate
    private var compressor: Compressor

    public init(sampleRate: Double) {
        highPass = .highPass(frequency: 85, sampleRate: sampleRate)
        gate = NoiseGate(sampleRate: sampleRate, thresholdDB: -50, rangeDB: -18)
        compressor = Compressor(sampleRate: sampleRate)
    }

    public mutating func process(_ s: UnsafeMutableBufferPointer<Float>) {
        for i in s.indices { s[i] = highPass.process(s[i]) }
        gate.process(s)
        for i in s.indices { s[i] = compressor.process(s[i]) }
    }

    public mutating func process(_ s: inout [Float]) {
        s.withUnsafeMutableBufferPointer { process($0) }
    }
}

/// A second-order filter (RBJ cookbook).
public struct Biquad: Sendable {
    var b0, b1, b2, a1, a2: Float
    var x1: Float = 0, x2: Float = 0, y1: Float = 0, y2: Float = 0

    public static func highPass(frequency: Double, sampleRate: Double, q: Double = 0.707) -> Biquad {
        let w = 2 * Double.pi * frequency / sampleRate
        let alpha = sin(w) / (2 * q), c = cos(w)
        let a0 = 1 + alpha
        return Biquad(b0: Float((1 + c) / 2 / a0), b1: Float(-(1 + c) / a0), b2: Float((1 + c) / 2 / a0),
                      a1: Float(-2 * c / a0), a2: Float((1 - alpha) / a0))
    }

    public mutating func process(_ x: Float) -> Float {
        let y = b0 * x + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
        x2 = x1; x1 = x; y2 = y1; y1 = y
        return y
    }
}

/// A gentle feed-forward compressor with make-up gain and a soft ceiling.
public struct Compressor: Sendable {
    let threshold: Float, ratio: Float, makeup: Float
    let attack: Float, release: Float
    var env: Float = 0

    public init(sampleRate: Double, thresholdDB: Float = -24, ratio: Float = 3, makeupDB: Float = 6,
                attack: Double = 0.005, release: Double = 0.12) {
        threshold = thresholdDB; self.ratio = ratio; makeup = pow(10, makeupDB / 20)
        self.attack = 1 - exp(-1 / Float(attack * sampleRate))
        self.release = 1 - exp(-1 / Float(release * sampleRate))
    }

    public mutating func process(_ x: Float) -> Float {
        let a = abs(x)
        env += (a - env) * (a > env ? attack : release)
        let db = 20 * log10(max(env, 1e-6))
        let over = db - threshold
        let gainDB: Float = over > 0 ? -over * (1 - 1 / ratio) : 0
        let y = x * pow(10, gainDB / 20) * makeup
        return tanh(y) // never clips harshly
    }
}
