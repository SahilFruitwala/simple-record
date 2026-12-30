import XCTest
@testable import SimpleRecordKit

final class LiveMixerTests: XCTestCase {
    private let rate = AudioDrift.rate

    private func level(_ v: Float, _ frames: Int) -> [Float] { [Float](repeating: v, count: frames * 2) }
    private func left(_ s: [Float]) -> [Float] { stride(from: 0, to: s.count, by: 2).map { s[$0] } }
    private func sine(_ hz: Double, _ t: Double) -> Float { Float(sin(2 * .pi * hz * t) * 0.5) }

    /// Everything the mixer has, as the left channel and its start time.
    private func drain(_ m: inout LiveMixer) -> (time: Double?, samples: [Float]) {
        guard let (t, s) = m.pull(flush: true) else { return (nil, []) }
        return (t, left(s))
    }

    func testSumsSourcesByTimestamp() throws {
        var m = LiveMixer(expecting: [.system, .microphone])
        m.push(.system, at: 10, rate: rate, level(0.25, 480))
        XCTAssertNil(m.pull(), "the microphone may still arrive")
        // It starts 5 ms later.
        m.push(.microphone, at: 10.005, rate: rate, level(0.5, 480))
        let (t, s) = try XCTUnwrap(m.pull())
        XCTAssertEqual(t, 10, accuracy: 1e-9)
        let out = left(s)
        XCTAssertEqual(out.count, 480, "only as far as the slower source")
        XCTAssertEqual(out[239], 0.25)
        XCTAssertEqual(out[240], 0.75, "summed where they overlap")
        let rest = drain(&m)
        XCTAssertEqual(try XCTUnwrap(rest.time), 10.01, accuracy: 1e-9)
        XCTAssertEqual(rest.samples, [Float](repeating: 0.5, count: 240))
    }

    func testLateStartingSourceLandsAtItsOwnTime() {
        var m = LiveMixer(expecting: [.system, .microphone])
        m.push(.system, at: 0, rate: rate, level(0.25, 24000))
        m.push(.microphone, at: 0.3, rate: rate, level(0.5, 4800))
        let out = drain(&m).samples
        XCTAssertEqual(out[14399], 0.25)
        XCTAssertEqual(out[14400], 0.75)
        XCTAssertEqual(out[19200], 0.25)
    }

    func testGapIsSilenceAndTheRestStaysInPlace() {
        var m = LiveMixer()
        m.push(.system, at: 0, rate: rate, level(0.25, 4800))
        m.push(.system, at: 0.15, rate: rate, level(0.25, 4800)) // 50 ms dropped
        let out = drain(&m).samples
        XCTAssertEqual(out.count, 12000)
        XCTAssertEqual(out[4800], 0)
        XCTAssertEqual(out[7199], 0)
        XCTAssertEqual(out[7200], 0.25)
    }

    /// Stamped 1 ms early, so the gap looks like 9 ms: still a lost buffer.
    func testOneLostBufferIsAGapDespiteJitter() {
        var m = LiveMixer()
        m.push(.system, at: 0, rate: rate, level(0.25, 480))
        m.push(.system, at: 0.019, rate: rate, level(0.25, 480))
        let out = drain(&m).samples
        XCTAssertEqual(out.count, 1392)
        XCTAssertEqual(out[480], 0)
        XCTAssertEqual(out[911], 0)
        XCTAssertEqual(out[912], 0.25)
    }

    func testOverlapIsNeverSummedWithItself() {
        var m = LiveMixer()
        m.push(.system, at: 0, rate: rate, level(0.25, 4800))
        m.push(.system, at: 0.05, rate: rate, level(0.25, 4800))
        m.push(.system, at: 0.02, rate: rate, level(0.25, 480)) // wholly in the past
        let out = drain(&m).samples
        XCTAssertEqual(out, [Float](repeating: 0.25, count: 7200))
    }

    func testSmallJitterIsContinuous() {
        var m = LiveMixer()
        m.push(.system, at: 0, rate: rate, level(0.1, 480))
        m.push(.system, at: 0.011, rate: rate, level(0.1, 480)) // 1 ms late
        XCTAssertEqual(drain(&m).samples, [Float](repeating: 0.1, count: 960))
    }

    func testStalledSourceIsNotWaitedForForever() throws {
        var m = LiveMixer()
        m.push(.system, at: 0, rate: rate, level(0.1, 480))
        m.push(.microphone, at: 0, rate: rate, level(0.1, 480))
        _ = m.pull()
        m.push(.system, at: 0.01, rate: rate, level(0.1, 480))
        XCTAssertNil(m.pull(), "the microphone is only a little behind")
        for i in 2..<60 { m.push(.system, at: Double(i) * 0.01, rate: rate, level(0.1, 480)) }
        let (t, s) = try XCTUnwrap(m.pull())
        XCTAssertEqual(t, 0.01, accuracy: 1e-9)
        XCTAssertEqual(s.count / 2, 59 * 480)
        // Back again: it is mixed in at its time.
        m.push(.microphone, at: 0.6, rate: rate, level(0.2, 480))
        m.push(.system, at: 0.6, rate: rate, level(0.1, 480))
        XCTAssertEqual(try XCTUnwrap(drain(&m).samples.first), 0.3, accuracy: 1e-6)
    }

    func testSilenceWithoutAnySource() throws {
        var m = LiveMixer()
        XCTAssertNil(m.pull(now: 5))
        XCTAssertNil(m.pull(now: 5.5), "a source may be starting")
        let (t, s) = try XCTUnwrap(m.pull(now: 6.5))
        XCTAssertEqual(t, 5, accuracy: 1e-9)
        XCTAssertEqual(s, [Float](repeating: 0, count: 72000 * 2))
        // From then on it keeps up with the clock.
        let next = try XCTUnwrap(m.pull(now: 6.6))
        XCTAssertEqual(next.time, 6.5, accuracy: 1e-9)
        XCTAssertEqual(next.samples.count / 2, 4800)
        // A source that starts now is heard, and the timeline has no hole.
        m.push(.system, at: 6.61, rate: rate, level(0.25, 4800))
        let out = try XCTUnwrap(m.pull(now: 6.75))
        XCTAssertEqual(out.time, 6.6, accuracy: 1e-9)
        XCTAssertEqual(left(out.samples)[479], 0)
        XCTAssertEqual(left(out.samples)[480], 0.25)
    }

    func testLoudSumsAreHeldNotClipped() {
        var m = LiveMixer(expecting: [.system, .microphone])
        let loud = (0..<4800).flatMap { _ in [Float(0.4), Float(-0.6)] }
        m.push(.system, at: 0, rate: rate, loud)
        m.push(.microphone, at: 0, rate: rate, loud)
        let s = m.pull(flush: true)?.samples ?? []
        XCTAssertEqual(s.count, 9600)
        XCTAssertLessThan(s.map(abs).max() ?? 1, 1)
        // Both channels turned down by the same gain.
        XCTAssertEqual(s[9599], -MixLimiter.ceiling, accuracy: 0.01)
        XCTAssertEqual(s[9598] / s[9599], -0.4 / 0.6, accuracy: 0.01)
        // Under the ceiling nothing changes.
        var quiet = LiveMixer()
        quiet.push(.system, at: 0, rate: rate, level(0.6, 100))
        XCTAssertEqual(drain(&quiet).samples, [Float](repeating: 0.6, count: 100))
    }

    func testResamplesOtherRatesSeamlessly() throws {
        for (from, chunk) in [(44100.0, 441), (16000, 160), (24000, 512), (96000, 1024)] {
            var m = LiveMixer()
            let n = Int(from) / 2
            var i = 0
            while i < n {
                let end = min(i + chunk + (i / chunk) % 7, n) // uneven buffers
                m.push(.microphone, at: Double(i) / from, rate: from,
                       (i..<end).flatMap { k -> [Float] in let v = sine(1000, Double(k) / from); return [v, v] })
                i = end
            }
            let out = drain(&m)
            let t0 = try XCTUnwrap(out.time)
            // The last few ms wait in the filter for input that never came.
            XCTAssertEqual(Double(out.samples.count), 24000, accuracy: 100, "\(from)")
            var worst: Float = 0
            for k in 2400..<(out.samples.count - 2400) {
                worst = max(worst, abs(out.samples[k] - sine(1000, t0 + Double(k) / rate)))
            }
            XCTAssertLessThan(worst, 0.002, "\(from)")
        }
    }

    func testResamplerRemovesWhatWouldFold() {
        // 30 kHz at 96 kHz would come back as 18 kHz.
        var r = AudioResampler(rate: 96000, start: 0)
        let input = (0..<48000).flatMap { k -> [Float] in let v = sine(30000, Double(k) / 96000); return [v, v] }
        let out = left(r.push(input, at: 0, rate: 96000).samples)
        XCTAssertGreaterThan(out.count, 20000)
        XCTAssertLessThan(out[2400..<(out.count - 2400)].map(abs).max() ?? 1, 0.005)
    }

    /// A clock running slow: the tone stays clean and ends on the host clock.
    private func drifted(from: Double, ppm: Double, seconds: Int) -> (samples: [Float], behind: Double) {
        var m = LiveMixer()
        var out: [Float] = []
        let n = 1024, stretch = 1 + ppm * 1e-6
        var i = 0
        while i < seconds * Int(from) {
            m.push(.microphone, at: Double(i) / from * stretch, rate: from,
                   (i..<(i + n)).flatMap { k -> [Float] in let v = sine(440, Double(k) / from); return [v, v] })
            i += n
            if let (_, s) = m.pull() { out += left(s) }
        }
        return (out, Double(i) / from * stretch * rate - Double(out.count))
    }

    func testDriftIsEasedWithoutClicks() {
        let slope = Float(2 * .pi * 440 / rate * 0.5)
        // 20 ms of drift each, well past where a gap would be jumped.
        for (from, ppm, seconds) in [(48000.0, 1000.0, 20), (44100, 2000, 10)] {
            let (out, behind) = drifted(from: from, ppm: ppm, seconds: seconds)
            var worst: Float = 0
            // From 100 on: the resampler fades in from the silence before.
            for k in 100..<out.count { worst = max(worst, abs(out[k] - out[k - 1])) }
            XCTAssertLessThan(worst, slope * 1.15, "\(from)")
            XCTAssertLessThan(abs(behind), 200, "\(from): off the host clock")
        }
    }
}
