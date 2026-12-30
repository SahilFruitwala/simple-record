import XCTest
@testable import SimpleRecordKit

final class AudioDriftTests: XCTestCase {
    func testSmallErrorsAreLeftAlone() {
        XCTAssertEqual(AudioDrift.step(gap: 96, count: 1024), 0)
        XCTAssertEqual(AudioDrift.step(gap: -96, count: 1024), 0)
    }

    func testLargerErrorsAreEasedInBothDirections() {
        XCTAssertEqual(AudioDrift.step(gap: 300, count: 1024), 4)
        XCTAssertEqual(AudioDrift.step(gap: -300, count: 1024), -4)
        XCTAssertEqual(AudioDrift.step(gap: 97, count: 1024), 1)
        XCTAssertEqual(AudioDrift.step(gap: 300, count: 100), 1)
    }

    func testStretchKeepsChannelsApartAndTheLength() {
        let stereo: [Float] = (0..<256).flatMap { [Float($0), -Float($0)] }
        for frames in [255, 256, 257] {
            let out = AudioDrift.stretch(stereo, channels: 2, to: frames)
            XCTAssertEqual(out.count, frames * 2)
            XCTAssertEqual(out[0], 0)
            for i in 0..<frames { XCTAssertEqual(out[i * 2], -out[i * 2 + 1], accuracy: 0.001) }
        }
        XCTAssertEqual(AudioDrift.stretch([], channels: 2, to: 10), [])
    }
}
