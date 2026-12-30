import Foundation

/// Turns the microphone down between phrases, so breaths, room tone and
/// distant keyboard noise don't sit under the voice. Not a hard mute: the
/// floor is `range` dB down, opened fast and closed slowly after a `hold`,
/// so word endings aren't clipped.
public struct NoiseGate: Sendable {
    public var thresholdDB: Float
    public var rangeDB: Float
    private let attack: Float
    private let release: Float
    private let holdSamples: Int
    private let envCoeff: Float

    private var envelope: Float = 0
    private var gain: Float = 1
    private var held = 0

    public init(sampleRate: Double, thresholdDB: Float = -48, rangeDB: Float = -24,
                attack: Double = 0.003, hold: Double = 0.15, release: Double = 0.18) {
        self.thresholdDB = thresholdDB
        self.rangeDB = rangeDB
        let sr = Float(sampleRate)
        self.attack = 1 - exp(-1 / (Float(attack) * sr))
        self.release = 1 - exp(-1 / (Float(release) * sr))
        holdSamples = Int(hold * sampleRate)
        envCoeff = 1 - exp(-1 / (0.005 * sr))
    }

    public mutating func process(_ samples: UnsafeMutableBufferPointer<Float>) {
        let open = pow(10, thresholdDB / 20)
        let floor = pow(10, rangeDB / 20)
        for i in samples.indices {
            let x = samples[i]
            envelope += (abs(x) - envelope) * envCoeff
            let target: Float
            if envelope >= open {
                held = holdSamples
                target = 1
            } else if held > 0 {
                held -= 1
                target = 1
            } else {
                target = floor
            }
            gain += (target - gain) * (target > gain ? attack : release)
            samples[i] = x * gain
        }
    }

    public mutating func process(_ samples: inout [Float]) {
        samples.withUnsafeMutableBufferPointer { process($0) }
    }
}
