import XCTest
@testable import SimpleRecordKit

private func sample(_ t: Double, _ x: Double, _ y: Double = 0.5, down: Bool = false, click: Bool = false,
                    cursor: Int = 0) -> CursorSample {
    CursorSample(t: t, x: x, y: y, down: down, click: click, cursor: cursor)
}

private func eventLog(_ frames: [CursorSample]) -> EventLog {
    EventLog(fps: 60, width: 1920, height: 1080, pointsWide: 1920, frames: frames,
             cursors: [CursorImage(file: "0.png", width: 20, height: 28, hotX: 0.2, hotY: 0.1)])
}

final class PointerTimeTests: XCTestCase {
    func testARecordingWithoutPointerSamplesHasATrackToo() {
        let empty = EventLog(fps: 60, width: 1920, height: 1080, pointsWide: 1920, frames: [], cursors: [])
        let c = CursorTrack(log: empty, style: CursorStyle())
        XCTAssertEqual(c.position.value(at: 1), .center)
        XCTAssertFalse(c.isDown(at: 1))
    }

    /// The recorder skips samples while the Mac is busy: what comes after a
    /// gap stays at its own time.
    func testSkippedSamplesDontShiftTheRest() {
        let still = (0..<60).map { sample(Double($0) / 60, 0.2) }
        let later = (120..<240).map { i in
            sample(Double(i) / 60, 0.8, down: (150..<155).contains(i), click: i == 150, cursor: 1)
        }
        let log = eventLog(still + later)
        XCTAssertEqual(log.duration, 4, accuracy: 1e-9)
        var style = CursorStyle()
        style.smoothing = 0
        let c = CursorTrack(log: log, style: style)
        XCTAssertEqual(c.position.value(at: 0.9).x, 0.2, accuracy: 1e-9)
        XCTAssertEqual(c.position.value(at: 2.1).x, 0.8, accuracy: 1e-9)
        XCTAssertEqual(c.clicks.map { $0.t }, [2.5])
        XCTAssertEqual(c.ripples(at: 2.6).count, 1)
        XCTAssertTrue(c.ripples(at: 2.4).isEmpty)
        XCTAssertTrue(c.ripples(at: 3.2).isEmpty)
        XCTAssertTrue(c.isDown(at: 2.52))
        XCTAssertFalse(c.isDown(at: 1.5))
        XCTAssertEqual(c.image(at: 1.5), 0)
        XCTAssertEqual(c.image(at: 2.5), 1)
        // The zoom comes in just before the click.
        XCTAssertEqual(SmartZoom.segments(for: log)[0].start, 2.5 - SmartZoom.leadSecs, accuracy: 1e-9)
    }

    func testCountedPressesCatchClicksBetweenFrames() {
        // A tap between frames (never seen down), then a click held over two
        // frames a second later, then a press off the picture.
        var f = (0..<40).map { sample(Double($0) / 10, 0.5) }
        f[5] = sample(0.5, 0.2, click: true)
        f[15] = sample(1.5, 0.7, down: true, click: true)
        f[16] = sample(1.6, 0.7, down: true)
        f[30] = sample(3, 1.5, click: true)
        let got = SmartZoom.clicks(f)
        XCTAssertEqual(got.map { $0.0 }, [0.5, 1.5])
        XCTAssertEqual(got.map { $0.1 }, [0.2, 0.7])
    }

    func testWithoutCountsClicksAreTheButtonGoingDown() {
        let f = [sample(0, 0.5), sample(0.1, 0.5, down: true), sample(0.2, 0.5, down: true), sample(0.3, 0.5),
                 sample(0.4, 1.5, down: true), sample(0.5, 0.2, 0.2), sample(0.6, 0.2, 0.3, down: true)]
        let got = SmartZoom.clicks(f)
        XCTAssertEqual(got.map { $0.0 }, [0.1, 0.6])
        XCTAssertEqual(got.last?.2, 0.3)
    }
}

final class ZoomBehaviourTests: XCTestCase {
    func testCloseClicksShareAZoomToTheEnd() {
        let segs = SmartZoom.segments(clicks: [(1, 0.5, 0.5), (2, 0.55, 0.5), (4.5, 0.5, 0.5), (10, 0.1, 0.1)],
                                      keys: [], level: 2, duration: 11)
        XCTAssertEqual(segs.count, 2)
        XCTAssertEqual(segs[0].start, 0.4, accuracy: 1e-9)
        XCTAssertEqual(segs[0].end, 6, accuracy: 1e-9)
        XCTAssertEqual(segs[0].focus.count, 1)
        XCTAssertEqual(segs[1].end, 11, accuracy: 1e-9, "clamped to the end")
    }

    func testTypingHoldsButNeverStarts() {
        let keys = (2...6).map(Double.init)
        let segs = SmartZoom.segments(clicks: [(1, 0.3, 0.3)], keys: keys, level: 2, duration: 20)
        XCTAssertEqual(segs.count, 1)
        XCTAssertEqual(segs[0].end, 7.5, accuracy: 1e-9)
        XCTAssertEqual(segs[0].focus.count, 1, "typing doesn't move the view")
        XCTAssertTrue(SmartZoom.segments(clicks: [], keys: keys, level: 2, duration: 20).isEmpty)
        XCTAssertEqual(SmartZoom.segments(clicks: [(1, 0.3, 0.3)], keys: [10], level: 2, duration: 20)[0].end, 2.5,
                       accuracy: 1e-9)
        XCTAssertEqual(SmartZoom.segments(clicks: [(1, 0.3, 0.3), (7, 0.3, 0.3)], keys: [3, 5], level: 2,
                                          duration: 20).count, 1)
    }

    func testBusyZoomsStillZoomOut() {
        let clicks = (0..<30).map { (Double($0) + 1, 0.5, 0.5) }
        var segs = SmartZoom.segments(clicks: clicks, keys: [], level: 2, duration: 40)
        XCTAssertGreaterThan(segs.count, 1)
        for (a, b) in zip(segs, segs.dropFirst()) {
            XCTAssertLessThanOrEqual(a.duration, SmartZoom.maxSecs + 1e-9)
            XCTAssertGreaterThanOrEqual(b.start, a.end + SmartZoom.restSecs - 1e-9)
        }
        // Typing alone can't keep one in forever either.
        let keys = (0..<200).map { 1 + Double($0) * 0.1 }
        segs = SmartZoom.segments(clicks: [(0.5, 0.5, 0.5)], keys: keys, level: 2, duration: 40)
        XCTAssertLessThanOrEqual(segs[0].duration, SmartZoom.maxSecs + 1e-9)
    }

    /// The clicked spot glides one way while zooming in, and one way out.
    func testZoomingDoesntWobble() {
        let segs = [ZoomSegment(start: 1, end: 4, level: 2.5, focus: [Focus(t: 0, x: 0.2, y: 0.85)])]
        let path = SmartZoom.cameraPath(segs, frames: 300, fps: 60)
        func check(_ range: Range<Int>, _ message: String) {
            let views = path[range].map(\.rect)
            let x: [Double] = views.map { (0.2 - $0.x) / $0.w }
            let y: [Double] = views.map { (0.85 - $0.y) / $0.h }
            for v in [x, y, views.map(\.w)] {
                let steps = zip(v, v.dropFirst()).map { $1 - $0 }
                XCTAssertTrue(steps.allSatisfy { $0 >= -1e-3 } || steps.allSatisfy { $0 <= 1e-3 }, message)
            }
        }
        check(59..<239, "in")
        check(239..<300, "out")
    }

    func testCameraEasesInAndOutInsideThePicture() {
        let segs = SmartZoom.segments(clicks: [(1, 0, 0)], keys: [], level: 2, duration: 5)
        let p = SmartZoom.cameraPath(segs, frames: 150, fps: 30)
        XCTAssertEqual(p[0], .identity)
        XCTAssertGreaterThan(p[60].magnification, 1.9)
        XCTAssertEqual(p[60].cx, 0.25, accuracy: 0.02)
        XCTAssertEqual(p[60].cy, 0.25, accuracy: 0.02)
        XCTAssertLessThan(p[149].magnification, 1.05, "back out by the end")
        XCTAssertTrue(zip(p, p.dropFirst()).allSatisfy { abs($1.magnification - $0.magnification) < 0.2 }, "no jumps")
    }

    func testOverlappingZoomsTakeTheFirst() {
        let segs = [ZoomSegment(start: 0, end: 3, level: 2, focus: [Focus(t: 0, x: 0.3, y: 0.5)]),
                    ZoomSegment(start: 1, end: 6, level: 3, focus: [Focus(t: 0, x: 0.7, y: 0.5)])]
        let track = SmartZoom.track(segs, duration: 10)
        XCTAssertEqual(track.value(at: 2.9).cx, 0.3, accuracy: 0.01)
        XCTAssertEqual(track.value(at: 5.9).cx, 0.7, accuracy: 0.01)
        XCTAssertEqual(track.value(at: 9.9).magnification, 1, accuracy: 0.01)
    }
}

final class ProjectMotionTests: XCTestCase {
    private func project(_ scene: SceneTemplate = .screenCam, canvas: Canvas = .source) -> EditProject {
        let info = RecordingInfo(fps: 60, duration: 6, screenWidth: 1920, screenHeight: 1080,
                                 cameraWidth: 1280, cameraHeight: 720)
        var look = Look()
        look.scene = scene
        look.canvas = canvas
        look.cursor.hideWhenIdle = false
        return EditProject(name: "t", recording: info, look: look)
    }

    private func log(x: Double = 0.3) -> EventLog {
        eventLog((0..<360).map { sample(Double($0) / 60, x, click: $0 == 60) })
    }

    private func isCursor(_ l: LayerState) -> Bool {
        if case .cursor = l.placed.content { return true }
        return false
    }

    /// The vertical layout crops the screen; a zoom still looks at the click.
    func testZoomInACroppedScreenLooksAtTheClick() throws {
        var p = project(.vertical, canvas: .portrait)
        p.zooms = [ZoomSegment(start: 1, end: 5, level: 3, focus: [Focus(t: 0, x: 0.3, y: 0.5)])]
        let motion = ProjectMotion(project: p, log: log())
        let snap = FrameDescriber.describe(p, motion: motion, at: 4.5, shutter: 0, width: 1080, height: 1920)
        let screen = try XCTUnwrap(snap.layers.first { $0.placed.content == .screen })
        XCTAssertTrue(screen.placed.covers)
        let shown = snap.visibleSource(screen, open: screen.rectOpen, close: screen.rectClose,
                                       sourceAspect: p.recording.screenAspect).1
        XCTAssertEqual(shown.midX, 0.3, accuracy: 0.01)
        XCTAssertEqual(shown.midY, 0.5, accuracy: 0.01)
        XCTAssertTrue(snap.layers.contains { isCursor($0) && $0.opacityClose > 0.9 }, "the pointer is in view")
    }

    func testMotionIsReusedOnlyWhileItsRight() {
        var p = project()
        p.zooms = [ZoomSegment(start: 1, end: 5, level: 2, focus: [Focus(t: 0, x: 0.3, y: 0.5)])]
        let first = ProjectMotion(project: p, log: log())
        p.zooms[0].level = 3
        let zoomed = ProjectMotion(project: p, log: log(), previous: first)
        XCTAssertEqual(zoomed.zoom.value(at: 4.5).magnification, 3, accuracy: 0.01)
        p.look.scene = .vertical
        p.look.canvas = .portrait
        let cropped = ProjectMotion(project: p, log: log(), previous: zoomed)
        XCTAssertEqual(cropped.zoom.values, ProjectMotion(project: p, log: log()).zoom.values)
        XCTAssertNotEqual(cropped.zoom.values, zoomed.zoom.values)
        p.look.cursor.smoothing = 0
        let raw = ProjectMotion(project: p, log: log(), previous: cropped)
        XCTAssertEqual(raw.cursor?.position.values, ProjectMotion(project: p, log: log()).cursor?.position.values)
    }

    func testPointerFadesWithTheScreen() {
        var p = project(.screenCam)
        p.sceneChanges = [SceneChange(time: 3, scene: .cam, pip: p.look.pip)]
        let motion = ProjectMotion(project: p, log: log())
        func cursors(_ t: Double) -> [LayerState] {
            FrameDescriber.describe(p, motion: motion, at: t, shutter: 0, width: 1920, height: 1080).layers.filter(isCursor)
        }
        XCTAssertEqual(cursors(2.9).map(\.opacityClose), [1])
        XCTAssertLessThan(cursors(3.4)[0].opacityClose, 0.2, "leaves with the screen it's on")
        XCTAssertTrue(cursors(4).isEmpty)
        // A dissolve between two layouts with the screen has it on both.
        p.look.transition = .fade
        p.sceneChanges = [SceneChange(time: 3, scene: .sideBySide, pip: p.look.pip)]
        let both = cursors(3.25)
        XCTAssertEqual(both.count, 2)
        XCTAssertEqual(both.map(\.opacityClose).reduce(0, +), 1, accuracy: 1e-6)
    }

    func testRipplesOutsideTheViewArentDrawn() {
        var p = project(.screen)
        p.zooms = [ZoomSegment(start: 0, end: 6, level: 3, focus: [Focus(t: 0, x: 0.9, y: 0.5)])]
        // Zoomed in on the right while the click is on the left.
        var frames = log().frames
        frames[60].click = false
        frames[240].click = true
        let motion = ProjectMotion(project: p, log: eventLog(frames))
        func ripples() -> Int {
            FrameDescriber.describe(p, motion: motion, at: 4.1, shutter: 0, width: 1920, height: 1080)
                .layers.filter { $0.placed.content == .ripple }.count
        }
        XCTAssertEqual(ripples(), 0)
    }
}
