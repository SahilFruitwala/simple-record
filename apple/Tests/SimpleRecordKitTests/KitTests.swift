import XCTest
@testable import SimpleRecordKit

final class LayoutTests: XCTestCase {
    let shapes: [(Double, Double)] = [(1920, 1080), (1080, 1920), (1080, 1080), (1080, 1350), (2560, 1600)]

    func testEveryTemplateFitsEveryFrame() {
        for (w, h) in shapes {
            for scene in SceneTemplate.allCases {
                let f = scene.resolve(Env(w: w, h: h, screenAspect: 16.0 / 10.0))
                XCTAssertFalse(f.layers.isEmpty, "\(scene) \(w)x\(h)")
                for l in f.layers {
                    XCTAssertGreaterThanOrEqual(l.rect.x, -0.5, "\(scene) \(w)x\(h)")
                    XCTAssertGreaterThanOrEqual(l.rect.y, -0.5, "\(scene) \(w)x\(h)")
                    XCTAssertLessThanOrEqual(l.rect.maxX, w + 0.5, "\(scene) \(w)x\(h)")
                    XCTAssertLessThanOrEqual(l.rect.maxY, h + 0.5, "\(scene) \(w)x\(h)")
                    XCTAssertGreaterThan(l.rect.w, 10)
                    XCTAssertGreaterThan(l.rect.h, 10)
                }
            }
        }
    }

    func testTwoPieceLayoutsDontOverlap() {
        for (w, h) in shapes {
            for scene in [SceneTemplate.sideBySide, .camScreen, .split, .vertical] {
                let f = scene.resolve(Env(w: w, h: h, screenAspect: 16.0 / 9.0))
                let (a, b) = (f.layers[0].rect, f.layers[1].rect)
                let overlapX = min(a.maxX, b.maxX) - max(a.x, b.x)
                let overlapY = min(a.maxY, b.maxY) - max(a.y, b.y)
                XCTAssertFalse(overlapX > 0.5 && overlapY > 0.5, "\(scene) \(w)x\(h): \(a) \(b)")
            }
        }
    }

    func testCamScreenSwapsSideBySide() {
        let e = Env(w: 1920, h: 1080, screenAspect: 16.0 / 9.0)
        let a = SceneTemplate.sideBySide.resolve(e)
        let b = SceneTemplate.camScreen.resolve(e)
        XCTAssertLessThan(a.layers[0].rect.x, a.layers[1].rect.x)
        XCTAssertGreaterThan(b.layers[0].rect.x, b.layers[1].rect.x)
        XCTAssertEqual(a.layers[0].rect.w, b.layers[0].rect.w)
    }

    func testPipSnapsToCorners() {
        var p = PipSpec()
        for c in Corner.allCases {
            p.place = .corner(c)
            let r = p.rect(w: 1920, h: 1080, camAspect: 16.0 / 9.0)
            XCTAssertEqual(p.snapCorner(w: 1920, h: 1080, camAspect: 16.0 / 9.0, radius: 0.05), c)
            XCTAssertGreaterThanOrEqual(r.x, 0)
        }
        p.place = .at(x: 0.5, y: 0.5)
        XCTAssertNil(p.snapCorner(w: 1920, h: 1080, camAspect: 16.0 / 9.0, radius: 0.05))
    }

    func testEvenOutputSizes() {
        for c in Canvas.allCases {
            let (w, h) = outputSize(canvas: c, sourceW: 3024, sourceH: 1964, longSide: 1920)
            XCTAssertEqual(w % 2, 0); XCTAssertEqual(h % 2, 0)
            XCTAssertEqual(max(w, h), 1920)
        }
    }
}

final class SpringTests: XCTestCase {
    func testSettlesWithoutOvershootWhenCritical() {
        var s = Spring(0, params: .smooth)
        s.target = 1
        var maxValue = 0.0
        for _ in 0..<240 { s.step(1.0 / 120); maxValue = max(maxValue, s.value) }
        XCTAssertEqual(s.value, 1, accuracy: 1e-3)
        XCTAssertLessThanOrEqual(maxValue, 1 + 1e-9)
    }

    func testUnderdampedOvershoots() {
        var s = Spring(0, params: SpringParams(response: 0.4, dampingFraction: 0.5))
        s.target = 1
        var maxValue = 0.0
        for _ in 0..<240 { s.step(1.0 / 120); maxValue = max(maxValue, s.value) }
        XCTAssertGreaterThan(maxValue, 1.05)
        XCTAssertEqual(s.value, 1, accuracy: 1e-2)
    }

    func testIndependentOfFrameRate() {
        for params in [SpringParams.smooth, .snappy, SpringParams(response: 0.3, dampingFraction: 1.6)] {
            var a = Spring(0, params: params), b = Spring(0, params: params)
            a.target = 10; b.target = 10
            for _ in 0..<30 { a.step(1.0 / 30) }
            for _ in 0..<120 { b.step(1.0 / 120) }
            XCTAssertEqual(a.value, b.value, accuracy: 1e-7)
            XCTAssertEqual(a.velocity, b.velocity, accuracy: 1e-6)
        }
    }

    func testRetargetKeepsVelocity() {
        var s = Spring(0)
        s.target = 1
        s.step(0.1)
        let v = s.velocity
        s.target = 2
        XCTAssertEqual(s.velocity, v)
    }
}

final class SmartZoomTests: XCTestCase {
    func testClicksCloseTogetherShareAZoom() {
        let segs = SmartZoom.segments(clicks: [(2, 0.5, 0.5), (3, 0.52, 0.5), (10, 0.2, 0.2)], keys: [],
                                      level: 2, duration: 20)
        XCTAssertEqual(segs.count, 2)
        XCTAssertEqual(segs[0].start, 1.4, accuracy: 1e-9)
        XCTAssertEqual(segs[0].end, 4.5, accuracy: 1e-9)
        XCTAssertEqual(segs[0].focus.count, 1, "a click inside the view doesn't move it")
    }

    func testFarClickMovesTheView() {
        let segs = SmartZoom.segments(clicks: [(2, 0.3, 0.3), (3, 0.9, 0.9)], keys: [], level: 2, duration: 20)
        XCTAssertEqual(segs.count, 1)
        XCTAssertEqual(segs[0].focus.count, 2)
    }

    func testZoomIsCappedThenRests() {
        let clicks = stride(from: 1.0, through: 15, by: 1).map { ($0, 0.5, 0.5) }
        let segs = SmartZoom.segments(clicks: clicks, keys: [], level: 2, duration: 30)
        XCTAssertLessThanOrEqual(segs[0].duration, SmartZoom.maxSecs + 1e-9)
        if segs.count > 1 {
            XCTAssertGreaterThanOrEqual(segs[1].start, segs[0].end + SmartZoom.restSecs - SmartZoom.leadSecs - 1e-9)
        }
    }

    func testTypingKeepsAZoomIn() {
        let segs = SmartZoom.segments(clicks: [(2, 0.5, 0.5)], keys: [3, 4, 5], level: 2, duration: 20)
        XCTAssertEqual(segs[0].end, 6.5, accuracy: 1e-9)
    }

    func testCameraPathStaysInsideThePicture() {
        let segs = [ZoomSegment(start: 0.5, end: 3, level: 3, focus: [Focus(t: 0, x: 0.99, y: 0.01)])]
        let path = SmartZoom.cameraPath(segs, frames: 240, fps: 60)
        for v in path {
            let r = v.rect
            XCTAssertGreaterThanOrEqual(r.x, -1e-9); XCTAssertGreaterThanOrEqual(r.y, -1e-9)
            XCTAssertLessThanOrEqual(r.maxX, 1 + 1e-9); XCTAssertLessThanOrEqual(r.maxY, 1 + 1e-9)
        }
        XCTAssertGreaterThan(path[170].magnification, 2.8)
    }
}
