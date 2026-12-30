import XCTest
@testable import SimpleRecordKit

final class PictureQueueTests: XCTestCase {
    func testFramesWaitWithTheirOwnTimes() {
        var q = PictureQueue<Int>(limit: 3)
        for i in 0..<3 { q.add(i, at: Int64(i) * 1000); q.trim() }
        XCTAssertEqual(q.dropped, 0)
        for i in 0..<3 {
            let e = q.next()
            XCTAssertEqual(e?.picture, i)
            XCTAssertEqual(e?.time, Int64(i) * 1000)
        }
        XCTAssertNil(q.next())
    }

    /// Over the limit, the first frame of the recording and the newest stay.
    func testTrimKeepsTheFirstAndTheNewest() {
        var q = PictureQueue<Int>(limit: 3)
        for i in 0..<10 { q.add(i, at: Int64(i) * 1000); q.trim() }
        XCTAssertEqual(q.waiting.map(\.picture), [0, 8, 9])
        XCTAssertEqual(q.dropped, 7)
        _ = q.next()
        for i in 10..<13 { q.add(i, at: Int64(i) * 1000); q.trim() }
        XCTAssertEqual(q.waiting.map(\.picture), [10, 11, 12], "once started, the oldest goes")
    }

    func testFramesOfOneMomentKeepTheirOrder() {
        var q = PictureQueue<Int>(limit: 5)
        q.add(1, at: 600)
        q.add(2, at: 600)
        q.add(3, at: 590)
        XCTAssertEqual(q.waiting.map(\.time), [600, 601, 602])
        XCTAssertEqual(q.dropped, 0)
        q.add(4, at: 5000)
        q.add(5, at: 1000)
        XCTAssertEqual(q.waiting.map(\.picture), [1, 2, 3, 4])
        XCTAssertEqual(q.dropped, 1, "really out of order")
        q.cut(from: 602)
        XCTAssertEqual(q.waiting.map(\.picture), [1, 2])
    }
}
