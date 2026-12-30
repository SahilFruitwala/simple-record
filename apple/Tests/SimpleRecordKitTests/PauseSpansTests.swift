import XCTest
@testable import SimpleRecordKit

final class PauseSpansTests: XCTestCase {
    func testWithoutPausesTimeIsUnchanged() {
        let p = PauseSpans()
        XCTAssertEqual(p.recorded(at: 5), 5)
        XCTAssertEqual(p.recorded(at: -1), 0)
        XCTAssertEqual(p.parts(from: 1, to: 2), [.init(from: 1, to: 2, at: 1)])
        XCTAssertEqual(p.parts(from: -1, to: 2), [.init(from: 0, to: 2, at: 0)], "nothing before the start")
    }

    /// What was captured before a pause keeps its time however late it is
    /// asked about: the later pauses don't move it.
    func testTimeGoesByCapture() {
        var p = PauseSpans()
        p.pause(at: 10)
        XCTAssertEqual(p.recorded(at: 9.9), 9.9, accuracy: 1e-9)
        XCTAssertEqual(p.recorded(at: 12), 10, "stands still while paused")
        p.resume(at: 15)
        XCTAssertEqual(p.recorded(at: 9.9), 9.9, accuracy: 1e-9)
        XCTAssertEqual(p.recorded(at: 15), 10, accuracy: 1e-9)
        XCTAssertEqual(p.recorded(at: 16), 11, accuracy: 1e-9)
        p.pause(at: 20)
        p.resume(at: 21)
        XCTAssertEqual(p.recorded(at: 16), 11, accuracy: 1e-9)
        XCTAssertEqual(p.recorded(at: 22), 16, accuracy: 1e-9)
        XCTAssertTrue(p.isPaused(at: 12))
        XCTAssertTrue(p.isPaused(at: 10))
        XCTAssertFalse(p.isPaused(at: 15))
    }

    func testPartsSplitAtEveryBoundary() {
        var p = PauseSpans()
        p.pause(at: 10); p.resume(at: 11)
        p.pause(at: 12); p.resume(at: 14)
        XCTAssertEqual(p.parts(from: 9, to: 15), [
            .init(from: 9, to: 10, at: 9), .init(from: 11, to: 12, at: 10), .init(from: 14, to: 15, at: 11),
        ])
        XCTAssertEqual(p.parts(from: 10.2, to: 10.8), [])
        p.pause(at: 20)
        XCTAssertEqual(p.parts(from: 19.5, to: 20.5), [.init(from: 19.5, to: 20, at: 16.5)])
        XCTAssertEqual(p.parts(from: 21, to: 22), [])
    }

    func testInstantResumeCancelsThePause() {
        var p = PauseSpans()
        XCTAssertTrue(p.pause(at: 50))
        XCTAssertFalse(p.pause(at: 51), "already paused")
        XCTAssertTrue(p.resume(at: 50))
        XCTAssertFalse(p.isPaused)
        XCTAssertFalse(p.resume(at: 70), "not paused")
        XCTAssertEqual(p.recorded(at: 60), 60)
    }

    func testAPauseNeverStartsBeforeTheLastEnded() {
        var p = PauseSpans()
        p.pause(at: 5); p.resume(at: 8)
        p.pause(at: 7); p.resume(at: 9)
        XCTAssertEqual(p.recorded(at: 10), 6, accuracy: 1e-9)
    }
}
