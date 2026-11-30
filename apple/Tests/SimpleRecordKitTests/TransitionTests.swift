import XCTest
@testable import SimpleRecordKit

final class TransitionTests: XCTestCase {
    private func project(_ style: TransitionStyle, seconds: Double = 0.5, scene: SceneTemplate = .cam) -> EditProject {
        let info = RecordingInfo(fps: 60, duration: 10, screenWidth: 1920, screenHeight: 1080,
                                 cameraWidth: 1280, cameraHeight: 720)
        var look = Look()
        look.scene = .screenCam
        look.transition = style
        look.transitionSeconds = seconds
        var p = EditProject(name: "t", recording: info, look: look)
        var pip = look.pip
        if scene == look.scene { pip.size += 0.1 } // a camera bubble change, not a new layout
        p.sceneChanges = [SceneChange(time: 4, scene: scene, pip: pip)]
        return p
    }

    private func settled(_ p: EditProject) -> Frame {
        p.look(at: 9).frame(w: 1920, h: 1080, screenAspect: 16.0 / 9, camAspect: 16.0 / 9, hasCamera: true)
    }

    func testCutSwitchesAtOnce() {
        let p = project(.cut)
        XCTAssertEqual(p.frame(at: 4.01, width: 1920, height: 1080), settled(p))
    }

    func testCutStillGlidesTheCameraBubble() {
        let p = project(.cut, scene: .screenCam)
        XCTAssertNotEqual(p.frame(at: 4.1, width: 1920, height: 1080), settled(p))
    }

    func testFadeDissolvesWithoutMoving() {
        let p = project(.fade)
        let mid = p.frame(at: 4.25, width: 1920, height: 1080)
        let to = settled(p)
        // The new layout is in place, half visible, over the old one fading out.
        for l in to.layers {
            let m = mid.layers.first { $0.key == l.key }
            XCTAssertEqual(m?.rect, l.rect)
            XCTAssertLessThan(m?.opacity ?? 1, l.opacity)
        }
        XCTAssertTrue(mid.layers.contains { $0.key.hasSuffix("~from") })
        XCTAssertEqual(p.frame(at: 4.5, width: 1920, height: 1080), to)
    }

    func testDurationIsUsed() {
        let p = project(.move, seconds: 1.5)
        XCTAssertNotEqual(p.frame(at: 5, width: 1920, height: 1080), settled(p))
        XCTAssertEqual(p.frame(at: 5.5, width: 1920, height: 1080), settled(p))
    }

    func testOldLooksDecodeAsMove() throws {
        let data = try JSONEncoder().encode(Look())
        var json = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        json["transition"] = nil
        json["transitionSeconds"] = nil
        let look = try JSONDecoder().decode(Look.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(look.transition, .move)
        XCTAssertEqual(look.transitionSeconds, 0.5)
    }

    func testHotkeyConflictsAcrossAllActions() {
        var k = Hotkeys()
        XCTAssertFalse(k.hasConflict)
        k.nextScene = k.record
        XCTAssertTrue(k.hasConflict)
        k.nextScene = Hotkey(keyCode: 45, command: true, option: true)
        XCTAssertFalse(k.hasConflict)
    }

    func testOldSettingsKeepDefaults() throws {
        let s = try JSONDecoder().decode(RecorderSettings.self, from: Data("{\"fps\": 30}".utf8))
        XCTAssertEqual(s.cameraResolution, .auto)
        XCTAssertNil(s.appBundleID)
        XCTAssertFalse(s.showSelf)
        XCTAssertNil(s.hotkeys.saveReplay)
        XCTAssertNotNil(s.hotkeys.record)
    }
}
