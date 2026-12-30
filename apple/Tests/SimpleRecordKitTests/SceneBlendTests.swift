import XCTest
@testable import SimpleRecordKit

private let landscape = Env(w: 1920, h: 1080, screenAspect: 16.0 / 10)

final class FrameBlendTests: XCTestCase {
    func testMoveBlendsMatchingLayersAndFadesTheRest() {
        let a = SceneTemplate.screenCam.resolve(landscape)
        let b = SceneTemplate.sideBySide.resolve(landscape)
        XCTAssertEqual(Frame.blend(a, b, 0).layers, a.layers)
        XCTAssertEqual(Frame.blend(a, b, 1).layers.map(\.rect), b.layers.map(\.rect))
        var mid = Frame.blend(a, b, 0.5)
        XCTAssertEqual(mid.layers.count, 2)
        XCTAssertLessThan(mid.layers[0].rect.w, 1920)
        XCTAssertGreaterThan(mid.layers[0].rect.w, b.layers[0].rect.w)
        // Screen to camera: the screen fades out under the camera coming in.
        mid = Frame.blend(SceneTemplate.screen.resolve(landscape), SceneTemplate.cam.resolve(landscape), 0.5)
        XCTAssertEqual(mid.layers.map(\.content), [.screen, .camera])
        XCTAssertEqual(mid.layers.map(\.opacity), [0.5, 0.5])
    }

    func testStylesMixAndShapesChangeHalfway() {
        func frame(_ s: Style) -> Frame {
            Frame(background: .default, layers: [Placed(key: "camera", content: .camera, rect: Rect(x: 0, y: 0, w: 9, h: 9), style: s)])
        }
        let a = frame(Style(shape: .circle, border: 0, borderColor: .black, shadow: 0))
        let b = frame(Style(shape: .rounded, roundness: 0.4, border: 10, borderColor: .white, shadow: 1))
        let early = Frame.blend(a, b, 0.25).layers[0].style, late = Frame.blend(a, b, 0.75).layers[0].style
        XCTAssertEqual(early.shape, .circle)
        XCTAssertEqual(late.shape, .rounded)
        XCTAssertEqual(early.border, 2.5, accuracy: 1e-9)
        XCTAssertEqual(late.roundness, 0.3, accuracy: 1e-9)
        XCTAssertEqual(early.borderColor, RGB(64, 64, 64))
    }

    func testBackgroundPictureChangesHalfway() {
        func frame(_ path: String, _ blur: Double) -> Frame {
            Frame(background: Background(top: .black, bottom: .white, imagePath: path, blur: blur), layers: [])
        }
        let a = frame("a.png", 0), b = frame("b.png", 0.08)
        XCTAssertEqual(Frame.blend(a, b, 0.4).background, a.background)
        XCTAssertEqual(Frame.blend(a, b, 0.6).background, b.background)
        // The same picture: the blur eases.
        XCTAssertEqual(Frame.blend(a, frame("a.png", 0.08), 0.5).background.blur, 0.04, accuracy: 1e-9)
        // Colours mix.
        let c = Frame(background: Background(top: .white, bottom: .white), layers: [])
        let d = Frame(background: Background(top: .black, bottom: .white), layers: [])
        XCTAssertEqual(Frame.blend(c, d, 0.5).background.top, RGB(128, 128, 128))
    }
}

final class SceneLookTests: XCTestCase {
    private func project(_ changes: [SceneChange]) -> EditProject {
        let info = RecordingInfo(fps: 60, duration: 10, screenWidth: 1920, screenHeight: 1080,
                                 cameraWidth: 1280, cameraHeight: 720)
        var look = Look()
        look.scene = .screenCam
        var p = EditProject(name: "t", recording: info, look: look)
        p.sceneChanges = changes
        return p
    }

    /// A switch as the recorder logs it: with the whole look.
    private func change(_ time: Double, _ scene: SceneTemplate, _ edit: (inout Look) -> Void = { _ in }) -> SceneChange {
        var l = Look()
        l.scene = scene
        edit(&l)
        return SceneChange(time: time, scene: scene, pip: l.pip, look: l)
    }

    private func edit(_ p: inout EditProject, at s: Double, _ change: (inout Look) -> Void) {
        var l = p.look(at: s)
        change(&l)
        p.setLook(l, at: s)
        XCTAssertEqual(p.look(at: s), l, "what was set is what shows")
    }

    func testStyleEditsReachEveryScene() {
        var p = project([change(4, .cam), change(7, .split) { $0.background = Background.presets[2].1 }])
        edit(&p, at: 5) {
            $0.background = Background.presets[3].1
            $0.pip.roundness = 0.9
            $0.cursor.size = 3
        }
        XCTAssertEqual(p.look(at: 1).background, Background.presets[3].1)
        XCTAssertEqual(p.look(at: 1).pip.roundness, 0.9)
        XCTAssertEqual(p.look(at: 8).pip.roundness, 0.9)
        XCTAssertEqual(p.look(at: 8).background, Background.presets[2].1, "a scene with its own keeps it")
        XCTAssertEqual(p.look(at: 1).cursor.size, 3)
        XCTAssertEqual(p.look(at: 8).cursor.size, 3)
    }

    func testLayoutEditsStayInTheirScene() {
        var p = project([change(4, .cam), change(7, .screenCam)])
        edit(&p, at: 8) {
            $0.scene = .split
            $0.pip.place = .corner(.topLeft)
        }
        XCTAssertEqual(p.look(at: 1).scene, .screenCam)
        XCTAssertEqual(p.look(at: 5).scene, .cam)
        XCTAssertEqual(p.look(at: 1).pip.place, PipSpec().place)
        edit(&p, at: 1) { $0.scene = .presenter }
        XCTAssertEqual(p.look(at: 1).scene, .presenter)
        XCTAssertEqual(p.look(at: 8).scene, .split)
    }

    func testSwitchesWithoutAWholeLookCanBeEdited() {
        var p = project([SceneChange(time: 4, scene: .cam, pip: PipSpec())])
        edit(&p, at: 5) { $0.arrangement = Arrangement(camera: Rect(x: 0, y: 0, w: 0.5, h: 0.5)) }
        XCTAssertNil(p.look(at: 1).arrangement)
        edit(&p, at: 1) { $0.device = .browser }
        XCTAssertEqual(p.look(at: 5).device, .browser)
    }

    func testASwitchThatWasCutOutDoesntGlide() {
        var p = project([change(4, .cam)])
        p.clips = [Clip(start: 0, end: 3), Clip(start: 4.2, end: 10)]
        let settled = p.frame(at: 9, width: 1920, height: 1080)
        XCTAssertEqual(p.frame(at: 4.2, width: 1920, height: 1080), settled)
        // Only split there, it still does.
        p.clips = [Clip(start: 0, end: 4.2), Clip(start: 4.2, end: 10)]
        XCTAssertNotEqual(p.frame(at: 4.2, width: 1920, height: 1080), settled)
    }

    /// A switch during another goes on from where the layers are.
    func testQuickSwitchesDontJump() {
        for style in [TransitionStyle.move, .fade] {
            var p = project([change(4, .sideBySide), change(4.25, .reaction)])
            p.look.transition = style
            let before = p.frame(at: 4.25 - 1e-5, width: 1920, height: 1080)
            let after = p.frame(at: 4.25 + 1e-5, width: 1920, height: 1080)
            func screens(_ f: Frame) -> [Placed] { f.layers.filter { $0.content == .screen && $0.opacity > 0.01 } }
            let (a, b) = (screens(before), screens(after))
            XCTAssertEqual(a.count, b.count, "\(style)")
            for (x, y) in zip(a, b) {
                XCTAssertEqual(x.rect.x, y.rect.x, accuracy: 1, "\(style)")
                XCTAssertEqual(x.rect.w, y.rect.w, accuracy: 1, "\(style)")
                XCTAssertEqual(x.opacity, y.opacity, accuracy: 0.01, "\(style)")
            }
        }
    }
}

final class TemplateTests: XCTestCase {
    func testTemplatesShowWhatTheySay() {
        for (w, h) in [(1920.0, 1080.0), (1728, 1080), (1080, 1920), (1080, 1080), (1080, 1350)] {
            for scene in SceneTemplate.allCases {
                let f = scene.resolve(Env(w: w, h: h, screenAspect: 1.6))
                XCTAssertEqual(f.usesScreen, scene.usesScreen, "\(scene)")
                XCTAssertEqual(f.usesCamera, scene.usesCamera, "\(scene)")
            }
        }
    }

    func testSideBySideKeepsTheScreenShapeAndOrder() throws {
        let f = SceneTemplate.sideBySide.resolve(landscape)
        let s = try XCTUnwrap(f.screenLayer).rect
        let c = f.layers[1].rect
        XCTAssertEqual(s.aspect, 1.6, accuracy: 0.01)
        XCTAssertLessThan(s.x, c.x)
        XCTAssertEqual(s.h, c.h)
        let g = SceneTemplate.camScreen.resolve(landscape)
        let s2 = try XCTUnwrap(g.screenLayer).rect
        let c2 = g.layers[1].rect
        XCTAssertEqual(c2.x, s.x, "same outer edge")
        XCTAssertEqual(s2.maxX, c.maxX)
    }

    func testScreenAndCameraIsTheBubble() {
        let f = SceneTemplate.screenCam.resolve(landscape)
        XCTAssertEqual(f.layers[0].rect, Rect(x: 0, y: 0, w: 1920, h: 1080))
        XCTAssertEqual(f.layers[1].rect, PipSpec().rect(w: 1920, h: 1080, camAspect: 16.0 / 9))
    }

    func testVerticalFillsTheFrame() {
        let f = SceneTemplate.vertical.resolve(Env(w: 1080, h: 1920, screenAspect: 1.6))
        let (s, c) = (f.layers[0].rect, f.layers[1].rect)
        XCTAssertEqual(s, Rect(x: 0, y: 0, w: 1080, h: s.h))
        XCTAssertEqual(c.y, s.maxY)
        XCTAssertEqual(c.maxY, 1920)
    }

    func testContain() {
        XCTAssertEqual(contain(2, Rect(x: 0, y: 0, w: 100, h: 100)), Rect(x: 0, y: 25, w: 100, h: 50))
        // The same shape up to rounding fills its box: no hairline bars.
        let p = Placed(key: "screen", content: .screen, rect: Rect(x: 10, y: 10, w: 1670, h: 1080))
        XCTAssertEqual(p.drawnRect(p.rect, sourceAspect: 4112.0 / 2658), p.rect)
        XCTAssertEqual(p.drawnRect(Rect(x: 0, y: 0, w: 800, h: 800), sourceAspect: 16.0 / 9), Rect(x: 0, y: 175, w: 800, h: 450))
    }
}

final class BubbleTests: XCTestCase {
    private func spec(_ shape: LayerShape, _ place: Place, size: Double = 0.22) -> PipSpec {
        var p = PipSpec()
        p.shape = shape
        p.place = place
        p.size = size
        return p
    }

    private func rect(_ p: PipSpec) -> Rect { p.rect(w: 1920, h: 1080, camAspect: 16.0 / 9) }

    func testCornersAndFreePositions() {
        XCTAssertEqual(rect(spec(.rounded, .corner(.bottomRight))), Rect(x: 1460, y: 805, w: 422, h: 237))
        XCTAssertEqual(rect(spec(.circle, .corner(.topLeft))), Rect(x: 38, y: 38, w: 422, h: 422))
        XCTAssertEqual(rect(spec(.rounded, .at(x: 0.5, y: 0.5))), Rect(x: 749, y: 422, w: 422, h: 237))
        XCTAssertEqual(rect(spec(.square, .at(x: 1.2, y: -0.3))), Rect(x: 1498, y: 0, w: 422, h: 422), "kept inside")
        let big = rect(spec(.rounded, .corner(.bottomRight), size: 0.4))
        XCTAssertEqual(big.maxX, 1920 - 38)
        XCTAssertEqual(big.maxY, 1080 - 38)
    }

    func testSnappingNearACorner() {
        func snap(_ p: PipSpec) -> Corner? { p.snapCorner(w: 1920, h: 1080, camAspect: 16.0 / 9, radius: 0.06) }
        XCTAssertEqual(snap(spec(.rounded, .at(x: 0.85, y: 0.82))), .bottomRight)
        XCTAssertNil(snap(spec(.rounded, .at(x: 0.5, y: 0.5))))
        XCTAssertEqual(snap(spec(.circle, .at(x: 0.1, y: 0.18))), .topLeft)
    }
}

final class AnnounceLayoutTests: XCTestCase {
    private func announcement(_ style: AnnounceStyle = .lowerThird, _ kind: AnnounceKind = .text, title: String = "",
                              subtitle: String = "", image: String = "", secs: Double? = 5) -> Announcement {
        var a = Announcement()
        a.style = style
        a.kind = kind
        a.title = title
        a.subtitle = subtitle
        a.image = image
        a.secs = secs
        return a
    }

    private func texts(_ l: [Placed]) -> [String] {
        l.compactMap { if case .text(let s, _) = $0.content { return s } else { return nil } }
    }

    func testHidingWhileSlidingInSlidesOutFromThere() throws {
        let half = announceAnimation / 2
        XCTAssertEqual(try XCTUnwrap(Announcement.progress(start: 0, hideAt: half, secs: nil, t: half)), 0.5, accuracy: 1e-9)
    }

    func testClockRoundsUp() {
        XCTAssertEqual([5, 4.2, 0, 61, -3].map(Announcement.clock), ["0:05", "0:05", "0:00", "1:01", "0:00"])
    }

    func testNothingToDrawWhenBlank() {
        for a in [announcement(title: "  "), announcement(.lowerThird, .image), announcement(.lowerThird, .countdown, secs: nil)] {
            XCTAssertTrue(a.layers(w: 1920, h: 1080, p: 1, remaining: nil).isEmpty, "\(a.kind)")
        }
    }

    func testEveryKindAndStyleFitsTheFrame() {
        for style in AnnounceStyle.allCases {
            let all = [
                announcement(style, title: "New video is out now", subtitle: "youtube.com/@simple-record"),
                announcement(style, title: "A very long title that goes on and on across the frame and then some more"),
                announcement(style, .image, title: "Sponsored by Acme", image: "/tmp/logo.png"),
                announcement(style, .image, image: "/tmp/logo.png"),
                announcement(style, .countdown, title: "Starting in", secs: 300),
            ]
            for a in all {
                for (w, h) in [(1920.0, 1080.0), (1280, 720), (1080, 1920)] {
                    let layers = a.layers(w: w, h: h, p: 1, remaining: 299)
                    XCTAssertFalse(layers.isEmpty)
                    for r in layers.map(\.rect) {
                        XCTAssertTrue(r.x >= -0.5 && r.y >= -0.5 && r.maxX <= w + 0.5 && r.maxY <= h + 0.5,
                                      "\(a.kind) \(style) \(w)x\(h): \(r)")
                    }
                }
            }
        }
    }

    func testBarSlidesInFromTheLeft() {
        let bar = announcement(title: "Out now", subtitle: "x").layers(w: 1920, h: 1080, p: 0.5, remaining: nil)
        XCTAssertLessThan(bar.map(\.rect.x).min()!, 0)
        XCTAssertTrue(bar.allSatisfy { $0.opacity < 1 })
    }

    func testFullScreenDimsTheFrameAndCentersItsText() {
        let l = announcement(.centerStage, title: "Out now").layers(w: 1920, h: 1080, p: 1, remaining: nil)
        XCTAssertEqual(l[0].rect, Rect(x: 0, y: 0, w: 1920, h: 1080))
        XCTAssertGreaterThan(l[0].opacity, 0.5)
        XCTAssertLessThan(l[0].opacity, 1)
        for p in l where p.key.hasPrefix("announce-text") { XCTAssertEqual(p.rect.midX, 960, accuracy: 1) }
    }

    func testCountdownShowsTheTimeLeft() {
        for style in AnnounceStyle.allCases {
            let a = announcement(style, .countdown, title: "Starting in", secs: 300)
            XCTAssertEqual(texts(a.layers(w: 1920, h: 1080, p: 1, remaining: 125.5)), ["Starting in", "2:06"])
            XCTAssertEqual(texts(a.layers(w: 1920, h: 1080, p: 1, remaining: 3)), ["Starting in", "0:03"])
        }
    }

    func testPicturesOnlyShowInPictureAnnouncements() {
        for style in AnnounceStyle.allCases {
            var a = announcement(style, .image, title: "Acme", image: "/tmp/logo.png")
            func hasPicture() -> Bool {
                a.layers(w: 1920, h: 1080, p: 1, remaining: nil).contains { $0.content == .image(path: "/tmp/logo.png") }
            }
            XCTAssertTrue(hasPicture())
            a.kind = .text
            XCTAssertFalse(hasPicture())
        }
    }

    func testASubtitleMakesTheBarTaller() {
        func height(_ s: String) -> Double {
            announcement(title: "Out now", subtitle: s).layers(w: 1920, h: 1080, p: 1, remaining: nil)[0].rect.h
        }
        XCTAssertGreaterThan(height("more"), height(""))
    }
}
