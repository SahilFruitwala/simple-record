import XCTest
@testable import SimpleRecordKit

final class FrameGridTests: XCTestCase {
    func testJitterStaysOnTheGrid() throws {
        var g = FrameGrid(fps: 30)
        var last = try XCTUnwrap(g.step(at: 100)).time
        XCTAssertEqual(last, 100)
        for i in 1..<200 {
            // Up to 12 ms late, at random-looking times.
            let late = Double((i * 7) % 13) / 1000
            let s = try XCTUnwrap(g.step(at: 100 + Double(i) / 30 + late))
            XCTAssertTrue(s.missed.isEmpty)
            XCTAssertEqual(s.time - last, 1.0 / 30, accuracy: 1e-9)
            last = s.time
        }
    }

    func testMissedPlacesAreGivenBackAndNoneTwice() throws {
        var g = FrameGrid(fps: 30)
        _ = g.step(at: 0)
        let s = try XCTUnwrap(g.step(at: 4.0 / 30))
        XCTAssertEqual(s.missed.count, 3)
        XCTAssertEqual(s.missed[0], 1.0 / 30, accuracy: 1e-9)
        XCTAssertEqual(s.time, 4.0 / 30, accuracy: 1e-9)
        XCTAssertNil(g.step(at: 4.2 / 30), "that place has its frame")
        // A long sleep is not filled frame by frame.
        XCTAssertEqual(try XCTUnwrap(g.step(at: 60)).missed.count, 0)
    }

    func testANewGridStaysPastTheOldOne() throws {
        var a = FrameGrid(fps: 30)
        _ = a.step(at: 0)
        _ = a.step(at: 0.02) // rounds up to 1/30
        var b = FrameGrid(fps: 60, after: a.last)
        XCTAssertGreaterThan(try XCTUnwrap(b.step(at: 0.025)).time, 1.0 / 30)
    }
}

final class StreamQueueTests: XCTestCase {
    /// `secs` of 30 fps video (a keyframe a second) with audio alongside.
    private func fill(_ q: inout StreamQueue<Int>, from: Double, secs: Double, firstFrame: Int = 0) {
        for i in 0..<Int(secs * 30) {
            let n = firstFrame + i, t = from + Double(i) / 30
            if q.admits(video: true, key: n % 30 == 0, at: t) { q.append(n, video: true, at: t) }
            if q.admits(video: false, key: false, at: t) { q.append(-1, video: false, at: t) }
        }
    }

    func testNothingWaitsUntilConnectedAndStartsAtAKeyframe() {
        for dropsAudio in [true, false] {
            var q = StreamQueue<Int>(dropsAudio: dropsAudio)
            fill(&q, from: 0, secs: 5)
            XCTAssertTrue(q.items.isEmpty)
            q.connected()
            fill(&q, from: 5, secs: 2, firstFrame: 10)
            XCTAssertEqual(q.items.first?.value, 30, "the first keyframe, with no audio ahead of it")
            q.disconnected()
            XCTAssertTrue(q.items.isEmpty)
            fill(&q, from: 7, secs: 1)
            XCTAssertTrue(q.items.isEmpty)
        }
    }

    func testFallingBehindDropsToTheNextKeyframe() {
        for dropsAudio in [true, false] {
            var q = StreamQueue<Int>(dropsAudio: dropsAudio)
            q.connected()
            fill(&q, from: 0, secs: 3)
            XCTAssertEqual(q.items.filter(\.video).count, 90)
            // Nothing is sent: at 3 s and a frame, video goes.
            fill(&q, from: 3, secs: 0.2, firstFrame: 91)
            XCTAssertTrue(q.items.filter(\.video).isEmpty)
            XCTAssertEqual(q.items.contains { !$0.video }, !dropsAudio)
            // The network recovers: video goes on from a keyframe only.
            _ = q.takeAll()
            fill(&q, from: 3.5, secs: 1, firstFrame: 100)
            XCTAssertEqual(q.items.first { $0.video }?.value, 120)
        }
    }

    func testAStalledQueueStaysBounded() {
        for dropsAudio in [true, false] {
            var q = StreamQueue<Int>(maxAudio: 500, dropsAudio: dropsAudio)
            q.connected()
            fill(&q, from: 0, secs: 120)
            XCTAssertLessThan(q.items.count, 650)
        }
    }
}

final class ReconnectTests: XCTestCase {
    func testAnAddressThatNeverWorksGivesUp() {
        var p = ReconnectPolicy()
        XCTAssertEqual((0..<5).map { _ in p.wait(afterLive: 0) }, [1, 2, 4, 8, 16])
        XCTAssertNil(p.wait(afterLive: 0))
    }

    func testAWrongKeyTheServerHangsUpOnGivesUp() {
        var p = ReconnectPolicy()
        for _ in 0..<5 { XCTAssertNotNil(p.wait(afterLive: 1)) }
        XCTAssertNil(p.wait(afterLive: 1))
    }

    func testAStreamThatWasLiveKeepsTrying() {
        var p = ReconnectPolicy()
        XCTAssertEqual(p.wait(afterLive: 60), 1)
        for _ in 0..<50 { XCTAssertLessThanOrEqual(p.wait(afterLive: 0) ?? .infinity, 30) }
        XCTAssertEqual(p.wait(afterLive: 60), 1, "starts over after it was live again")
    }
}

final class LiveProtocolTests: XCTestCase {
    func testSecretsAreHidden() {
        XCTAssertEqual(redacting(["live_abcd"], in: "BadName: live_abcd is taken"), "BadName: •••• is taken")
        XCTAssertEqual(redacting(["abcd", "abcdef"], in: "x abcdef"), "x ••••")
        XCTAssertEqual(redacting(["", "ab"], in: "about"), "about")
    }

    func testSRTQueryValuesKeepStrayPercents() throws {
        let u = try SRTURL.parse("srt://h:1?streamid=%23!%3A%3Ar%3Dlive%2Fx%2Cm%3Dpublish&passphrase=100%sure+thing", key: "k").get()
        XCTAssertEqual(u.streamID, "#!::r=live/x,m=publish")
        XCTAssertEqual(u.passphrase, "100%sure thing")
    }

    func testBrokenChunksDontCrashTheReader() {
        var r = RTMPChunkReader()
        // 200 bytes announced and 128 sent, then a new header for the same
        // stream announcing only 10.
        let whole = RTMPChunk.message(csid: 6, type: 9, streamID: 1, ts: 0, payload: [UInt8](repeating: 1, count: 200), chunkSize: 128)
        _ = r.feed(Array(whole.prefix(12 + 128)))
        let next = [UInt8](repeating: 2, count: 10)
        let msgs = r.feed(RTMPChunk.message(csid: 6, type: 9, streamID: 1, ts: 0, payload: next, chunkSize: 128))
        XCTAssertEqual(msgs, [RTMPMessage(type: 9, streamID: 1, payload: next)])
    }

    func testReplayRingKeepsALeadInOfAudio() throws {
        var ring = ReplayRing<Int, Int>(seconds: 4, audioLead: 0.2)
        for i in 0..<600 {
            let t = Double(i) / 30
            ring.add(video: i, RingTiming(pts: t, key: i % 30 == 0, size: 100))
            ring.add(audio: i, RingTiming(pts: t, size: 10))
        }
        let video = try XCTUnwrap(ring.video.first?.0.pts), audio = try XCTUnwrap(ring.audio.first?.0.pts)
        XCTAssertLessThan(audio, video - 0.1)
        XCTAssertGreaterThanOrEqual(audio, video - 0.2 - 1e-9)
        // Video stops coming: audio alone doesn't pile up.
        for i in 600..<3000 { ring.add(audio: i, RingTiming(pts: Double(i) / 30, size: 10)) }
        XCTAssertLessThan(ring.audio.count, 400)
        XCTAssertEqual(ring.bytes, ring.video.count * 100 + ring.audio.count * 10)
    }
}
