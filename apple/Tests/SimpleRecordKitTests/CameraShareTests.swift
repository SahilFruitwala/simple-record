import XCTest
@testable import SimpleRecordKit

/// The camera's size in layouts that give it a piece of the frame.
final class CameraShareTests: XCTestCase {
    private let shared: [SceneTemplate] = [.sideBySide, .camScreen, .split, .vertical]
    private let sizes = [(1920.0, 1080.0), (1920, 1248), (1080, 1920), (1080, 1080), (1080, 1350)]

    private func boxes(_ scene: SceneTemplate, _ w: Double, _ h: Double, share: Double?) throws -> (screen: Rect, camera: Rect) {
        var pip = PipSpec()
        pip.share = share
        let layers = scene.resolve(Env(w: w, h: h, screenAspect: 1.54, pip: pip)).layers
        return (try XCTUnwrap(layers.first { $0.content == .screen }).rect, try XCTUnwrap(layers.first { $0.content == .camera }).rect)
    }

    func testTheCameraGrowsWithItsShareAndStaysInTheFrame() throws {
        for scene in shared {
            for (w, h) in sizes {
                var last = 0.0
                for share in [0.15, 0.25, 0.33, 0.5, 0.6, 0.7] {
                    let (s, c) = try boxes(scene, w, h, share: share)
                    let part = scene == .split || abs(s.y - c.y) >= 1 && w < h || scene == .vertical && h > w
                        ? (w >= h ? c.w / w : c.h / h) : c.w / (c.w + s.w)
                    XCTAssertGreaterThan(part, last, "\(scene) \(w)x\(h) \(share)")
                    last = part
                    for r in [s, c] {
                        XCTAssertGreaterThan(min(r.w, r.h), 0)
                        XCTAssertGreaterThanOrEqual(min(r.x, r.y), -1)
                        XCTAssertLessThanOrEqual(r.maxX, w + 1, "\(scene) \(w)x\(h) \(share)")
                        XCTAssertLessThanOrEqual(r.maxY, h + 1, "\(scene) \(w)x\(h) \(share)")
                    }
                    let apart = s.maxX <= c.x + 1 || c.maxX <= s.x + 1 || s.maxY <= c.y + 1 || c.maxY <= s.y + 1
                    XCTAssertTrue(apart, "\(scene) \(w)x\(h) \(share) overlaps")
                }
            }
        }
    }

    func testSideBySideGivesTheCameraExactlyItsShare() throws {
        for scene in [SceneTemplate.sideBySide, .camScreen] {
            let (s, c) = try boxes(scene, 1920, 1080, share: 0.5)
            XCTAssertEqual(c.w / (c.w + s.w), 0.5, accuracy: 0.01)
            XCTAssertEqual(s.w / s.h, 1.54, accuracy: 0.01, "the screen keeps its shape")
        }
    }

    /// Projects from before there was a choice look as they did.
    func testOldSettingsKeepTheUsualSize() throws {
        let old = try JSONDecoder().decode(PipSpec.self, from: Data(#"{"size":0.3}"#.utf8))
        XCTAssertNil(old.share)
        let (_, c) = try boxes(.camScreen, 1920, 1080, share: nil)
        XCTAssertEqual(c, SceneTemplate.camScreen.resolve(Env(w: 1920, h: 1080, screenAspect: 1.54)).layers.first { $0.content == .camera }?.rect)
        var pip = PipSpec()
        pip.share = 0.45
        XCTAssertEqual(try JSONDecoder().decode(PipSpec.self, from: JSONEncoder().encode(pip)).share, 0.45)
    }

    func testShareIsKeptInRange() {
        var look = Look()
        look.pip.share = 3
        XCTAssertEqual(look.normalized.pip.share, 0.7)
        look.pip.share = nil
        XCTAssertNil(look.normalized.pip.share)
    }

    /// Like the bubble's size, it belongs to the scene showing.
    func testChangingItInOneSceneLeavesTheOthers() {
        var p = EditProject(name: "Test", recording: RecordingInfo(fps: 30, duration: 10, screenWidth: 1920, screenHeight: 1080), look: Look())
        p.sceneChanges = [SceneChange(time: 5, scene: .camScreen, pip: PipSpec())]
        var new = p.look(at: 6)
        new.pip.share = 0.5
        p.setLook(new, at: 6)
        XCTAssertEqual(p.look(at: 6).pip.share, 0.5)
        XCTAssertNil(p.look(at: 1).pip.share)
    }
}
