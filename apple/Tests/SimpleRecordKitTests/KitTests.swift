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

final class EditProjectTests: XCTestCase {
    func project(_ duration: Double = 10) -> EditProject {
        EditProject(name: "t", recording: RecordingInfo(fps: 60, duration: duration, screenWidth: 3024, screenHeight: 1964),
                    look: Look())
    }

    func testSplitSpeedAndTimeMapping() {
        var p = project()
        p.split(at: 4)
        XCTAssertEqual(p.clips.count, 2)
        p.setSpeed(2, for: p.clips[1].id)
        XCTAssertEqual(p.duration, 4 + 3, accuracy: 1e-9)
        XCTAssertEqual(p.sourceTime(at: 2), 2, accuracy: 1e-9)
        XCTAssertEqual(p.sourceTime(at: 5), 6, accuracy: 1e-9)
        XCTAssertEqual(p.outputTime(at: 6)!, 5, accuracy: 1e-9)
        p.removeClip(p.clips[0].id)
        XCTAssertEqual(p.duration, 3, accuracy: 1e-9)
        XCTAssertNil(p.outputTime(at: 1))
        p.removeClip(p.clips[0].id)
        XCTAssertEqual(p.clips.count, 1, "the last clip stays")
    }

    func testTrimStaysOffNeighbours() {
        var p = project()
        p.split(at: 5)
        let (a, b) = (p.clips[0].id, p.clips[1].id)
        p.trim(a, end: 7)
        XCTAssertEqual(p.clips[0].end, 5, accuracy: 1e-9, "can't run into the next clip")
        p.trim(a, end: 4)
        p.trim(b, start: 2)
        XCTAssertEqual(p.clips[1].start, 4, accuracy: 1e-9, "can't run into the previous clip")
        p.trim(b, end: 99)
        XCTAssertEqual(p.clips[1].end, 10, accuracy: 1e-9)
        p.trim(a, start: 3.99)
        XCTAssertEqual(p.clips[0].start, 4 - EditProject.minClip, accuracy: 1e-9)
    }

    func testRoundTripsThroughJSON() throws {
        var p = project()
        p.zooms = [ZoomSegment(start: 1, end: 3, level: 2, focus: [Focus(t: 0, x: 0.3, y: 0.4)], followsCursor: true)]
        let q = try JSONDecoder().decode(EditProject.self, from: JSONEncoder().encode(p))
        XCTAssertEqual(q.zooms[0].followsCursor, true)
        XCTAssertEqual(q.clips, p.clips)
        XCTAssertEqual(q.look, p.look)
    }
}

final class TrackTests: XCTestCase {
    func testSampledTrackBlends() {
        let t = SampledTrack<Double>(duration: 1, rate: 10) { t, _ in t * 2 }
        XCTAssertEqual(t.value(at: 0.55), 1.1, accuracy: 1e-9)
        XCTAssertEqual(t.value(at: 5), 2, accuracy: 1e-9)
        XCTAssertEqual(t.value(at: -1), 0, accuracy: 1e-9)
    }

    func log() -> EventLog {
        var frames: [CursorSample] = []
        for i in 0..<120 {
            let t = Double(i) / 60
            frames.append(CursorSample(t: t, x: i < 60 ? 0.2 : 0.8, y: 0.5, click: i == 70))
        }
        return EventLog(fps: 60, width: 3024, height: 1964, pointsWide: 1512, frames: frames,
                        cursors: [CursorImage(file: "0.png", width: 20, height: 28, hotX: 0.2, hotY: 0.1)])
    }

    func testCursorIsSmoothedAndRipples() {
        var style = CursorStyle()
        style.smoothing = 0.8
        let c = CursorTrack(log: log(), style: style)
        let mid = c.position.value(at: 1.05).x
        XCTAssertGreaterThan(mid, 0.2)
        XCTAssertLessThan(mid, 0.8, "a jump is eased, not instant")
        XCTAssertEqual(c.ripples(at: 70.0 / 60 + 0.1).count, 1)
        XCTAssertTrue(c.ripples(at: 0.5).isEmpty)
    }

    func testDescribedFrameHasCursorOverScreen() {
        var p = EditProject(name: "t", recording: RecordingInfo(fps: 60, duration: 2, screenWidth: 3024, screenHeight: 1964),
                            look: Look())
        p.look.scene = .screen
        p.zooms = [ZoomSegment(start: 0, end: 2, level: 2, focus: [Focus(t: 0, x: 0.2, y: 0.5)])]
        let motion = ProjectMotion(project: p, log: log())
        let snap = FrameDescriber.describe(p, motion: motion, at: 0.9, shutter: 1.0 / 120, width: 1920, height: 1247)
        XCTAssertEqual(snap.layers.first?.placed.content, .screen)
        XCTAssertTrue(snap.layers.contains { if case .cursor = $0.placed.content { return true }; return false })
        XCTAssertGreaterThan(snap.zoomClose.magnification, 1.5)
        // Pointer at x 0.2 sits near the middle of a 2x view centered on 0.25.
        let cursor = snap.layers.first { if case .cursor = $0.placed.content { return true }; return false }!
        XCTAssertGreaterThan(cursor.rectClose.x, 0)
        XCTAssertLessThan(cursor.rectClose.x, 1920)
    }
}

final class VerticalTests: XCTestCase {
    func testVerticalScreenCoversAndFollowsFocus() {
        let f = SceneTemplate.vertical.resolve(Env(w: 1080, h: 1920, screenAspect: 16.0 / 10.0))
        let screen = f.screenLayer!
        XCTAssertEqual(screen.rect.w, 1080)
        XCTAssertTrue(screen.covers)
        let left = screen.visibleSource(screen.rect, sourceAspect: 1.6, focus: Point(0, 0.5))
        let right = screen.visibleSource(screen.rect, sourceAspect: 1.6, focus: Point(1, 0.5))
        XCTAssertEqual(left.x, 0, accuracy: 1e-9)
        XCTAssertEqual(right.maxX, 1, accuracy: 1e-9)
        XCTAssertEqual(left.w, screen.rect.aspect / 1.6, accuracy: 1e-9, "same shape as the box")
        // Zoom applies inside the crop.
        let zoomed = screen.visibleSource(screen.rect, sourceAspect: 1.6, zoom: .at(level: 2, x: 0.5, y: 0.5),
                                          focus: Point(0, 0.5))
        XCTAssertEqual(zoomed.w, left.w / 2, accuracy: 1e-9)
    }
}

final class CompatibilityTests: XCTestCase {
    func testOlderFilesStillDecode() throws {
        // A project saved before sound settings and camera effects existed.
        var p = EditProject(name: "old", recording: RecordingInfo(fps: 30, duration: 4, screenWidth: 1920, screenHeight: 1080),
                            look: Look())
        p.audio.micVolume = 0.5
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(p)) as! [String: Any]
        json["audio"] = nil
        var look = json["look"] as! [String: Any]
        var pip = look["pip"] as! [String: Any]
        pip["effects"] = nil
        look["pip"] = pip
        look["cursor"] = nil
        json["look"] = look
        let q = try JSONDecoder().decode(EditProject.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(q.audio, AudioEdit(), "missing sound settings take the defaults")
        XCTAssertEqual(q.look.pip.effects, CameraEffects())
        XCTAssertEqual(q.look.cursor, CursorStyle())
        XCTAssertEqual(q.clips.count, 1)

        let settings = try JSONDecoder().decode(RecorderSettings.self, from: Data(#"{"fps": 30}"#.utf8))
        XCTAssertEqual(settings.fps, 30)
        XCTAssertEqual(settings.hotkeys, Hotkeys())
    }

    func testCameraEffectsReachTheLayer() {
        var pip = PipSpec()
        XCTAssertNil(SceneTemplate.screenCam.resolve(Env(w: 1920, h: 1080, screenAspect: 1.6, pip: pip)).layers[1].effects)
        pip.effects.chromaKey = true
        let cam = SceneTemplate.screenCam.resolve(Env(w: 1920, h: 1080, screenAspect: 1.6, pip: pip)).layers[1]
        XCTAssertEqual(cam.effects?.chromaKey, true)
    }

    func testHotkeyLabels() {
        XCTAssertEqual(Hotkeys().record?.label, "⇧⌘R")
        XCTAssertFalse(Hotkey(keyCode: 15, shift: true).isUsable, "a bare letter would steal typing")
        XCTAssertTrue(Hotkey(keyCode: 122).isUsable, "F1 alone is fine")
    }
}
