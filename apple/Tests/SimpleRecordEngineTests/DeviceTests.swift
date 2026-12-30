import AVFoundation
import ScreenCaptureKit
import XCTest
@testable import SimpleRecordEngine
import SimpleRecordKit

/// Finding devices again and choosing what they can do.
final class DeviceTests: XCTestCase {
    private let mics = [
        DeviceInfo(id: "BuiltInMicrophoneDevice", name: "MacBook Pro Microphone"),
        DeviceInfo(id: "AppleUSBAudioEngine:DJI:DJIPocket3:123456789ABCDEF:2", name: "OsmoPocket3"),
    ]

    func testMicrophoneIsFoundAgain() {
        func find(_ id: String, _ name: String? = nil) -> String? {
            CameraCapture.matchMicrophone(id: id, name: name, among: mics)
        }
        XCTAssertEqual(find("BuiltInMicrophoneDevice"), "BuiltInMicrophoneDevice")
        XCTAssertEqual(find("AppleUSBAudioEngine:DJI:DJIPocket3:123456789ABCDEF:4"), mics[1].id, "the same one on another port")
        XCTAssertEqual(find("gone", "OsmoPocket3"), mics[1].id, "by name")
        XCTAssertNil(find("gone", "Another"))
        XCTAssertNil(find("AppleUSBAudioEngine:DJI:DJIPocket3:OTHER:2"), "another unit of the same model")
    }

    /// A camera without 4K falls to 1080p, not to whatever "high" gives.
    func testCameraSizesFallToTheNextSmaller() {
        XCTAssertEqual(CameraCapture.presets(.p4k), [.hd4K3840x2160, .hd1920x1080, .hd1280x720])
        XCTAssertEqual(CameraCapture.presets(.p1080), [.hd1920x1080, .hd1280x720])
        XCTAssertEqual(CameraCapture.presets(.p720), [.hd1280x720])
    }

    func testStopReasons() {
        func reason(_ code: Int) -> String {
            ScreenCapture.stopReason(NSError(domain: SCStreamErrorDomain, code: code))
        }
        XCTAssertEqual(reason(-3801), "Screen Recording permission was turned off")
        XCTAssertEqual(reason(-3817), "Screen capture was stopped from the menu bar")
        XCTAssertFalse(ScreenCapture.stopReason(nil).isEmpty)
    }
}
