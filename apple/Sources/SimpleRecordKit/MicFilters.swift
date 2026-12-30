import Foundation

/// Which microphone filters run while recording, and how. Applied in this
/// order: low cut, noise gate, voice EQ, de-esser, compressor, auto level.
public struct MicFilterSettings: Codable, Hashable, Sendable {
    /// High-pass at `lowCutHz` (rumble, desk knocks).
    public var lowCut = false
    public var lowCutHz: Float = 80
    /// Silences the mic between words: opens above `gateDB` (dBFS), closes
    /// 6 dB below it after a hold.
    public var gate = false
    public var gateDB: Float = -45
    /// Voice EQ: low shelf at 150 Hz (warmth), peak at 3.5 kHz (presence),
    /// high shelf at 10 kHz (air), each in dB.
    public var eq = false
    public var eqLowDB: Float = 0
    public var eqMidDB: Float = 0
    public var eqHighDB: Float = 0
    /// Turns the 4-10 kHz band down when it is louder than `deessDB` (dBFS).
    public var deess = false
    public var deessDB: Float = -30
    /// Soft-knee compressor.
    public var compressor = false
    public var compThresholdDB: Float = -20
    public var compRatio: Float = 3
    public var compMakeupDB: Float = 6
    /// Holds speech at a steady loudness, with a limiter so it never clips.
    public var level = false

    public init() {}

    /// Low cut, gate and compressor: a sensible start for most mics.
    public static var clean: MicFilterSettings {
        var s = MicFilterSettings()
        s.lowCut = true
        s.gate = true
        s.gateDB = -50
        s.compressor = true
        s.compThresholdDB = -24
        return s
    }

    /// Whether any filter runs.
    public var any: Bool { lowCut || gate || eq || deess || compressor || level }

    /// Values kept in their useful ranges.
    public var normalized: MicFilterSettings {
        var s = self
        s.lowCutHz = s.lowCutHz.clamped(40, 300)
        s.gateDB = s.gateDB.clamped(-80, -10)
        s.eqLowDB = s.eqLowDB.clamped(-12, 12)
        s.eqMidDB = s.eqMidDB.clamped(-12, 12)
        s.eqHighDB = s.eqHighDB.clamped(-12, 12)
        s.deessDB = s.deessDB.clamped(-60, -5)
        s.compThresholdDB = s.compThresholdDB.clamped(-60, 0)
        s.compRatio = s.compRatio.clamped(1, 20)
        s.compMakeupDB = s.compMakeupDB.clamped(0, 24)
        return s
    }

    enum CodingKeys: String, CodingKey {
        case lowCut, lowCutHz, gate, gateDB, eq, eqLowDB, eqMidDB, eqHighDB, deess, deessDB
        case compressor, compThresholdDB, compRatio, compMakeupDB, level
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = MicFilterSettings()
        lowCut = c.decode(.lowCut, or: d.lowCut)
        lowCutHz = c.decode(.lowCutHz, or: d.lowCutHz)
        gate = c.decode(.gate, or: d.gate)
        gateDB = c.decode(.gateDB, or: d.gateDB)
        eq = c.decode(.eq, or: d.eq)
        eqLowDB = c.decode(.eqLowDB, or: d.eqLowDB)
        eqMidDB = c.decode(.eqMidDB, or: d.eqMidDB)
        eqHighDB = c.decode(.eqHighDB, or: d.eqHighDB)
        deess = c.decode(.deess, or: d.deess)
        deessDB = c.decode(.deessDB, or: d.deessDB)
        compressor = c.decode(.compressor, or: d.compressor)
        compThresholdDB = c.decode(.compThresholdDB, or: d.compThresholdDB)
        compRatio = c.decode(.compRatio, or: d.compRatio)
        compMakeupDB = c.decode(.compMakeupDB, or: d.compMakeupDB)
        level = c.decode(.level, or: d.level)
    }
}

private func dbToLin(_ db: Float) -> Float { pow(10, db / 20) }
private func linToDB(_ v: Float) -> Float { 20 * log10(max(v, 1e-9)) }
/// One-pole smoothing coefficient for a time constant at a sample rate.
private func coef(_ secs: Float, _ rate: Float) -> Float { exp(-1 / max(secs * rate, 1)) }

/// The microphone cleaned up as it's recorded (see `MicFilterSettings`).
/// Stereo channels are linked (one gain for both); mono passes `nil` for
/// the right channel. Runs per sample, cheap enough for live; settings can
/// change between buffers without clicks.
public struct MicFilters: Sendable {
    public var settings: MicFilterSettings {
        didSet {
            settings = settings.normalized
            if !settings.lowCut { highPass = nil }
            if !settings.eq { eqBands = nil }
            if !settings.deess { deEsser = nil }
        }
    }
    /// Silences the output (after the filters, so they stay settled).
    public var muted = false
    public let sampleRate: Double

    private var highPass: (filter: Biquad, built: Float)?
    private var gateEnv: Float = 0
    private var gateGain: Float = 0
    private var gateOpen = false
    private var gateHeld = 0
    private var eqBands: (bands: [Biquad], built: [Float])?
    private var deEsser: (band: Biquad, env: Float, gain: Float)?
    private var compEnvDB: Float = -120
    private var leveler = Leveler()

    public init(sampleRate: Double, settings: MicFilterSettings = .clean) {
        self.sampleRate = sampleRate
        self.settings = settings.normalized
    }

    /// How late the output is, in seconds (the limiter's look-ahead).
    public var latency: Double {
        settings.level ? Double(Leveler.delaySamples(sampleRate)) / sampleRate : 0
    }

    /// Whether `process` changes anything.
    public var active: Bool { settings.any || muted }

    public mutating func process(_ s: inout [Float]) {
        s.withUnsafeMutableBufferPointer { process($0, nil) }
    }

    /// Filters `left` (and `right`, the same length) in place.
    public mutating func process(_ left: UnsafeMutableBufferPointer<Float>, _ right: UnsafeMutableBufferPointer<Float>?) {
        let n = right.map { min($0.count, left.count) } ?? left.count
        guard n > 0, let l = left.baseAddress else { return }
        let r = right?.baseAddress
        let rate = Float(sampleRate)
        let s = settings

        if s.lowCut {
            let hz = s.lowCutHz
            if highPass == nil || highPass!.built != hz {
                let f = Biquad.highPass(frequency: Double(hz), sampleRate: sampleRate)
                if highPass == nil { highPass = (f, hz) } else { highPass!.filter.retune(f); highPass!.built = hz }
            }
            for i in 0..<n {
                l[i] = highPass!.filter.run(0, l[i])
                if let r { r[i] = highPass!.filter.run(1, r[i]) }
            }
        }

        if s.gate {
            let openAt = dbToLin(s.gateDB), closeAt = dbToLin(s.gateDB - 6)
            let (envA, envR) = (coef(0.001, rate), coef(0.05, rate))
            let (gainOpen, gainClose) = (coef(0.002, rate), coef(0.08, rate))
            let hold = Int(0.2 * rate)
            for i in 0..<n {
                let x = max(abs(l[i]), r.map { abs($0[i]) } ?? 0)
                let k = x > gateEnv ? envA : envR
                gateEnv = x + k * (gateEnv - x)
                if gateEnv >= openAt {
                    gateOpen = true
                    gateHeld = 0
                } else if gateEnv < closeAt && gateOpen {
                    gateHeld += 1
                    if gateHeld > hold { gateOpen = false }
                }
                let target: Float = gateOpen ? 1 : 0
                let kg = target > gateGain ? gainOpen : gainClose
                gateGain = target + kg * (gateGain - target)
                l[i] *= gateGain
                r?[i] *= gateGain
            }
        }

        if s.eq {
            let want = [s.eqLowDB, s.eqMidDB, s.eqHighDB]
            let sr = sampleRate
            let make = { (d: [Float]) -> [Biquad] in
                [Biquad.shelf(high: false, frequency: 150, gainDB: d[0], sampleRate: sr),
                 Biquad.peak(frequency: 3500, q: 0.9, gainDB: d[1], sampleRate: sr),
                 Biquad.shelf(high: true, frequency: min(10_000, 0.4 * sr), gainDB: d[2], sampleRate: sr)]
            }
            if eqBands == nil {
                eqBands = (make(want), want)
            } else if eqBands!.built != want {
                let to = make(want)
                for b in 0..<3 { eqBands!.bands[b].retune(to[b]) }
                eqBands!.built = want
            }
            for i in 0..<n {
                for b in 0..<3 {
                    l[i] = eqBands!.bands[b].run(0, l[i])
                    if let r { r[i] = eqBands!.bands[b].run(1, r[i]) }
                }
            }
        }

        if s.deess {
            if deEsser == nil {
                deEsser = (Biquad.bandPass(frequency: min(6500, 0.4 * sampleRate), q: 0.8, sampleRate: sampleRate), 0, 1)
            }
            let threshold = dbToLin(s.deessDB)
            let (envA, envR) = (coef(0.0005, rate), coef(0.04, rate))
            let (gainA, gainR) = (coef(0.001, rate), coef(0.06, rate))
            for i in 0..<n {
                let sl = deEsser!.band.run(0, l[i])
                let sr: Float = r != nil ? deEsser!.band.run(1, r![i]) : 0
                let x = max(abs(sl), abs(sr))
                let k = x > deEsser!.env ? envA : envR
                deEsser!.env = x + k * (deEsser!.env - x)
                // Down to the threshold, at most 12 dB.
                let target: Float = deEsser!.env > threshold ? max(threshold / deEsser!.env, 0.25) : 1
                let kg = target < deEsser!.gain ? gainA : gainR
                deEsser!.gain = target + kg * (deEsser!.gain - target)
                let cut = 1 - deEsser!.gain
                l[i] -= sl * cut
                r?[i] -= sr * cut
            }
        }

        if s.compressor {
            let (t, ratio, knee) = (s.compThresholdDB, max(s.compRatio, 1), Float(6))
            let makeup = dbToLin(s.compMakeupDB)
            let (att, rel) = (coef(0.005, rate), coef(0.12, rate))
            for i in 0..<n {
                let x = linToDB(max(abs(l[i]), r.map { abs($0[i]) } ?? 0))
                let k = x > compEnvDB ? att : rel
                compEnvDB = x + k * (compEnvDB - x)
                let over = compEnvDB - t
                let reduce: Float
                if over <= -knee / 2 {
                    reduce = 0
                } else if over >= knee / 2 {
                    reduce = over * (1 - 1 / ratio)
                } else {
                    reduce = (1 - 1 / ratio) * (over + knee / 2) * (over + knee / 2) / (2 * knee)
                }
                let g = dbToLin(-reduce) * makeup
                l[i] *= g
                r?[i] *= g
            }
        }

        if s.level {
            leveler.process(rate: sampleRate, l, r, count: n)
        }

        if muted {
            for i in 0..<n { l[i] = 0; r?[i] = 0 }
        }
    }
}

/// Slow automatic gain on speech, then a look-ahead limiter: its gain is
/// the sliding minimum of what each sample in the delay line allows,
/// smoothed by a moving average over the same span, so it has arrived by
/// the time a peak leaves the delay line. Nothing is clipped.
struct Leveler: Sendable {
    /// About -16 LUFS as a short-term RMS: what most platforms aim for.
    static let target: Float = -15.5
    /// Below this it is not speech: the gain holds, so room noise isn't raised.
    static let speech: Float = -50
    static let range: (Float, Float) = (-12, 24)
    static let risePerSecond: Float = 4
    static let fallPerSecond: Float = 12
    /// -1.5 dBFS: headroom for the AAC encoder.
    static let ceiling: Float = 0.841
    static let lookahead = 0.005

    static func delaySamples(_ rate: Double) -> Int { max(Int((lookahead * rate).rounded()), 1) }

    private var power: Float = 0
    private(set) var gainDB: Float = 0
    private var delayL: [Float] = [], delayR: [Float] = []
    private var pos = 0
    /// Monotonic queue for the sliding minimum: (sample index, gain).
    private var wantAt: [UInt64] = [], wantGain: [Float] = []
    private var at: UInt64 = 0
    private var release: Float = 1
    private var avg: [Float] = []
    private var avgSum: Double = 0

    mutating func process(rate sampleRate: Double, _ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>?,
                          count: Int) {
        let n = Self.delaySamples(sampleRate)
        let rate = Float(sampleRate)
        if delayL.count != n {
            delayL = [Float](repeating: 0, count: n)
            delayR = [Float](repeating: 0, count: n)
            avg = [Float](repeating: 1, count: n)
            avgSum = Double(n)
            pos = 0
            wantAt.removeAll(keepingCapacity: true)
            wantGain.removeAll(keepingCapacity: true)
        }
        let k = coef(0.4, rate)
        let rise = Self.risePerSecond / rate, fall = Self.fallPerSecond / rate
        let rel = 1 - coef(0.08, rate)
        for i in 0..<count {
            let inL = l[i], inR = r?[i] ?? inL
            let mono = (inL + inR) * 0.5
            power = mono * mono + k * (power - mono * mono)
            let level = 10 * log10(max(power, 1e-12))
            if level > Self.speech {
                let want = (Self.target - level).clamped(Self.range.0, Self.range.1)
                gainDB += (want - gainDB).clamped(-fall, rise)
            }
            let g = dbToLin(gainDB)
            let xl = inL * g, xr = inR * g
            let peak = max(abs(xl), abs(xr))
            let want = peak > Self.ceiling ? Self.ceiling / peak : 1
            while let last = wantGain.last, last >= want {
                wantGain.removeLast(); wantAt.removeLast()
            }
            wantAt.append(at); wantGain.append(want)
            // Drop candidates that left the window (few at a time: amortised).
            var drop = 0
            while drop < wantAt.count, wantAt[drop] + UInt64(n) < at { drop += 1 }
            if drop > 0 { wantAt.removeFirst(drop); wantGain.removeFirst(drop) }
            at += 1
            let lowest = wantGain.first ?? 1
            release = min(release + (1 - release) * rel, lowest)
            avgSum += Double(release) - Double(avg[pos])
            avg[pos] = release
            let limit = Float(avgSum / Double(n))
            let yl = delayL[pos], yr = delayR[pos]
            delayL[pos] = xl
            delayR[pos] = xr
            pos = (pos + 1) % n
            l[i] = yl * limit
            r?[i] = yr * limit
        }
    }
}

/// A second-order filter (RBJ cookbook), transposed direct form II, with
/// state for two channels.
public struct Biquad: Sendable {
    var b0, b1, b2, a1, a2: Float
    var z0: (Float, Float) = (0, 0)
    var z1: (Float, Float) = (0, 0)

    init(b0: Float, b1: Float, b2: Float, a1: Float, a2: Float) {
        self.b0 = b0; self.b1 = b1; self.b2 = b2; self.a1 = a1; self.a2 = a2
    }

    /// From unnormalised coefficients `b0 b1 b2 a0 a1 a2`.
    init(_ c: [Double]) {
        let a0 = c[3]
        self.init(b0: Float(c[0] / a0), b1: Float(c[1] / a0), b2: Float(c[2] / a0),
                  a1: Float(c[4] / a0), a2: Float(c[5] / a0))
    }

    public static func highPass(frequency: Double, sampleRate: Double, q: Double = 0.707) -> Biquad {
        let w = 2 * Double.pi * frequency / sampleRate
        let alpha = sin(w) / (2 * q), c = cos(w)
        return Biquad([(1 + c) / 2, -(1 + c), (1 + c) / 2, 1 + alpha, -2 * c, 1 - alpha])
    }

    /// Shelf with slope 1: `high` boosts or cuts above `frequency`, else below.
    public static func shelf(high: Bool, frequency: Double, gainDB: Float, sampleRate: Double) -> Biquad {
        let a = pow(10, Double(gainDB) / 40)
        let w = 2 * Double.pi * frequency / sampleRate
        let (sn, cs) = (sin(w), cos(w))
        let alpha = sn / 2 * 2.0.squareRoot()
        let k = 2 * a.squareRoot() * alpha
        let s: Double = high ? 1 : -1
        return Biquad([a * ((a + 1) + s * (a - 1) * cs + k),
                       -s * 2 * a * ((a - 1) + s * (a + 1) * cs),
                       a * ((a + 1) + s * (a - 1) * cs - k),
                       (a + 1) - s * (a - 1) * cs + k,
                       s * 2 * ((a - 1) - s * (a + 1) * cs),
                       (a + 1) - s * (a - 1) * cs - k])
    }

    public static func peak(frequency: Double, q: Double, gainDB: Float, sampleRate: Double) -> Biquad {
        let a = pow(10, Double(gainDB) / 40)
        let w = 2 * Double.pi * frequency / sampleRate
        let alpha = sin(w) / (2 * q), c = cos(w)
        return Biquad([1 + alpha * a, -2 * c, 1 - alpha * a, 1 + alpha / a, -2 * c, 1 - alpha / a])
    }

    /// Band-pass, 0 dB at the centre.
    public static func bandPass(frequency: Double, q: Double, sampleRate: Double) -> Biquad {
        let w = 2 * Double.pi * frequency / sampleRate
        let alpha = sin(w) / (2 * q), c = cos(w)
        return Biquad([alpha, 0, -alpha, 1 + alpha, -2 * c, 1 - alpha])
    }

    /// New coefficients, same state: no click when a slider moves.
    mutating func retune(_ to: Biquad) {
        b0 = to.b0; b1 = to.b1; b2 = to.b2; a1 = to.a1; a2 = to.a2
    }

    public mutating func run(_ ch: Int, _ x: Float) -> Float {
        var s = ch == 0 ? z0 : z1
        let y = b0 * x + s.0
        s.0 = b1 * x - a1 * y + s.1
        s.1 = b2 * x - a2 * y
        if ch == 0 { z0 = s } else { z1 = s }
        return y
    }

    public mutating func process(_ x: Float) -> Float { run(0, x) }
}
