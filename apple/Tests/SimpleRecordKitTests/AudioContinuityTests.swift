import XCTest
@testable import SimpleRecordKit

final class AudioContinuityTests: XCTestCase {
    func testJitterIsIgnored() {
        var a = AudioContinuity(rate: 48000)
        XCTAssertEqual(a.place(at: 0, count: 480), .init(silence: 0, skip: 0, frames: 480))
        XCTAssertEqual(a.place(at: 0.0115, count: 480), .init(silence: 0, skip: 0, frames: 480))
        XCTAssertEqual(a.written, 960)
    }

    func testGapsAreFilledAndOverlapsTrimmed() {
        var a = AudioContinuity(rate: 48000)
        XCTAssertEqual(a.place(at: 0.5, count: 480), .init(silence: 24000, skip: 0, frames: 480), "a late start")
        XCTAssertEqual(a.place(at: 0.53, count: 480), .init(silence: 960, skip: 0, frames: 480), "a lost buffer")
        XCTAssertEqual(a.place(at: 0.52, count: 1920), .init(silence: 0, skip: 960, frames: 960), "an overlap")
        XCTAssertNil(a.place(at: 0.1, count: 480), "all covered already")
        XCTAssertNil(a.place(at: 1, count: 0))
        XCTAssertEqual(a.seconds, 0.56, accuracy: 1e-9)
    }

    /// The track may sit up to 2 ms off the clock, so a lost 10 ms buffer can
    /// look like a gap of 8 ms. It is still a gap: easing it would leave
    /// the sound early for seconds.
    func testALostBufferIsAGapWhateverTheJitter() {
        for off in [-0.0021, -0.002, -0.00001, 0, 0.00001, 0.002] {
            var a = AudioContinuity(rate: 48000)
            _ = a.place(at: 0, count: 480)
            let at = 0.02 + off
            let p = a.place(at: at, count: 480)
            XCTAssertEqual(p?.frames, 480, "off by \(off)")
            XCTAssertEqual(a.seconds, at + 0.01, accuracy: 0.0001, "off by \(off)")
        }
    }

    /// The limits are times, so they scale with the source's rate.
    func testLimitsFollowTheRate() {
        var a = AudioContinuity(rate: 16000)
        _ = a.place(at: 0, count: 1600)
        XCTAssertEqual(a.place(at: 0.112, count: 160), .init(silence: 192, skip: 0, frames: 160), "12 ms is a gap")
        var b = AudioContinuity(rate: 16000)
        _ = b.place(at: 0, count: 1600)
        XCTAssertEqual(b.place(at: 0.105, count: 1600), .init(silence: 0, skip: 0, frames: 1606), "5 ms is eased")
    }

    /// A clock 0.1% off for ten minutes: every buffer is eased, none jumps,
    /// and the track stays with the clock.
    func testDriftIsEasedWithoutJumps() {
        for ppm in [1000.0, -1000] {
            var a = AudioContinuity(rate: 48000)
            var worst = 0.0
            for i in 0..<(600 * 48000 / 1024) {
                let start = Double(i * 1024) / 48000 * (1 + ppm * 1e-6)
                let before = a.seconds
                guard let p = a.place(at: start, count: 1024) else { return XCTFail("dropped a buffer") }
                XCTAssertEqual(p.silence, 0)
                XCTAssertEqual(p.skip, 0)
                worst = max(worst, abs(before - start))
            }
            XCTAssertLessThan(worst, 0.004)
        }
    }

    func testFillNeverGoesBack() {
        var a = AudioContinuity(rate: 44100)
        XCTAssertEqual(a.fill(to: 2), 88200)
        XCTAssertEqual(a.fill(to: 1), 0)
        XCTAssertEqual(a.seconds, 2)
    }
}
