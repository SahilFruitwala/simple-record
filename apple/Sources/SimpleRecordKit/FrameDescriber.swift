import Foundation

/// One layer as the compositor draws it over a shutter interval: where it
/// is when the shutter opens and when it closes. The compositor integrates
/// between the two for motion blur.
public struct LayerState: Hashable, Sendable {
    public var placed: Placed
    public var rectOpen: Rect
    public var rectClose: Rect
    public var opacityOpen: Double
    public var opacityClose: Double

    public init(_ placed: Placed, open: Rect, close: Rect, opacityOpen: Double = 1, opacityClose: Double = 1) {
        self.placed = placed; self.rectOpen = open; self.rectClose = close
        self.opacityOpen = opacityOpen; self.opacityClose = opacityClose
    }

    /// A layer that doesn't move.
    public static func still(_ p: Placed) -> LayerState {
        LayerState(p, open: p.rect, close: p.rect, opacityOpen: p.opacity, opacityClose: p.opacity)
    }
}

/// Everything the compositor needs for one frame, in output pixels of a
/// `width`x`height` frame. The single interface between the timeline (live
/// or edited) and the GPU.
public struct RenderSnapshot: Hashable, Sendable {
    public var width: Double
    public var height: Double
    public var background: Background
    public var layers: [LayerState]
    /// The zoom camera on the screen at shutter open and close.
    public var zoomOpen: ZoomView
    public var zoomClose: ZoomView
    /// Where a screen cropped to cover its box looks (it follows the pointer).
    public var focusOpen: Point = .center
    public var focusClose: Point = .center

    public init(width: Double, height: Double, background: Background, layers: [LayerState],
                zoomOpen: ZoomView = .identity, zoomClose: ZoomView = .identity) {
        self.width = width; self.height = height; self.background = background; self.layers = layers
        self.zoomOpen = zoomOpen; self.zoomClose = zoomClose
    }

    /// The part of the source a screen or camera layer shows at shutter
    /// open and close, given the source's aspect and where it's drawn.
    public func visibleSource(_ layer: LayerState, open: Rect, close: Rect, sourceAspect: Double) -> (Rect, Rect) {
        (layer.placed.visibleSource(open, sourceAspect: sourceAspect, zoom: zoomOpen, focus: focusOpen),
         layer.placed.visibleSource(close, sourceAspect: sourceAspect, zoom: zoomClose, focus: focusClose))
    }
}

/// The pointer and its click ripples as layers over the screen layer.
public enum CursorOverlay {
    /// The pointer's state at one instant.
    public struct Pose: Sendable {
        /// 0-1 of the captured screen.
        public var at: Point
        public var image: Int
        public var presence: Double
        public var down: Bool

        public init(at: Point, image: Int, presence: Double = 1, down: Bool = false) {
            self.at = at; self.image = image; self.presence = presence; self.down = down
        }
    }

    /// The screen layer as drawn: its rectangle in output pixels and the
    /// part of the screen (0-1) it shows.
    public struct ScreenView: Sendable {
        public var rect: Rect
        public var visible: Rect
        public init(rect: Rect, visible: Rect) { self.rect = rect; self.visible = visible }

        /// Where a point of the screen (0-1) lands in output pixels.
        func map(_ p: Point) -> Point {
            Point(rect.x + (p.x - visible.x) / visible.w * rect.w, rect.y + (p.y - visible.y) / visible.h * rect.h)
        }

        /// Output pixels per point of the screen.
        func scale(pointsWide: Double) -> Double {
            rect.w / max(visible.w, 1e-6) / max(pointsWide, 1)
        }

        func shows(_ p: Point) -> Bool {
            let m = 0.002
            return p.x >= visible.x - m && p.x <= visible.maxX + m && p.y >= visible.y - m && p.y <= visible.maxY + m
        }
    }

    /// The screen layer of `snap` as drawn at shutter open and close.
    public static func screenViews(_ snap: RenderSnapshot, sourceAspect: Double) -> (ScreenView, ScreenView, Int)? {
        guard let i = snap.layers.firstIndex(where: { $0.placed.content == .screen }) else { return nil }
        let l = snap.layers[i]
        let ro = l.placed.drawnRect(l.rectOpen, sourceAspect: sourceAspect)
        let rc = l.placed.drawnRect(l.rectClose, sourceAspect: sourceAspect)
        let (vo, vc) = snap.visibleSource(l, open: ro, close: rc, sourceAspect: sourceAspect)
        return (ScreenView(rect: ro, visible: vo), ScreenView(rect: rc, visible: vc), i)
    }

    /// Adds the pointer over the screen layer of `snap` (under the camera).
    public static func add(to snap: inout RenderSnapshot, sourceAspect: Double, open: Pose, close: Pose,
                           images: [CursorImage], pointsWide: Double, style: CursorStyle,
                           ripples: [(age: Double, at: Point)]) {
        guard let views = screenViews(snap, sourceAspect: sourceAspect) else { return }
        let i = views.2
        let overlay = layers(screenOpen: views.0, screenClose: views.1, open: open, close: close, images: images,
                             pointsWide: pointsWide, style: style, ripples: ripples)
        snap.layers.insert(contentsOf: overlay, at: i + 1)
    }

    /// The pointer between shutter open and close, and ripples for clicks.
    public static func layers(screenOpen: ScreenView, screenClose: ScreenView, open: Pose, close: Pose, images: [CursorImage],
                              pointsWide: Double, style: CursorStyle,
                              ripples: [(age: Double, at: Point)]) -> [LayerState] {
        guard style.visible else { return [] }
        var out: [LayerState] = []
        let so = screenOpen.scale(pointsWide: pointsWide)
        let sc = screenClose.scale(pointsWide: pointsWide)

        if style.clickRipple {
            for r in ripples {
                let k = r.age / CursorTrack.rippleSecs
                let ease = 1 - pow(1 - k, 3)
                let radius = (8 + 22 * ease) * style.size * sc
                let c = screenClose.map(r.at)
                let rect = Rect(x: c.x - radius, y: c.y - radius, w: 2 * radius, h: 2 * radius)
                let p = Placed(key: "ripple", content: .ripple, rect: rect, fit: .cover,
                               style: Style(shape: .circle, border: 2.5 * style.size, borderColor: .white),
                               opacity: 0.85 * (1 - k))
                out.append(.still(p))
            }
        }

        guard close.image < images.count || open.image < images.count else { return out }
        let img = images[min(close.image, images.count - 1)]
        func rect(_ pose: Pose, _ view: ScreenView, scale s: Double) -> Rect {
            let press = pose.down ? 0.9 : 1
            let w = img.width * style.size * s * press, h = img.height * style.size * s * press
            let p = view.map(pose.at)
            return Rect(x: p.x - img.hotX * w, y: p.y - img.hotY * h, w: w, h: h)
        }
        let ro = rect(open, screenOpen, scale: so)
        let rc = rect(close, screenClose, scale: sc)
        let p = Placed(key: "cursor", content: .cursor(close.image), rect: rc, fit: .contain)
        // Hidden when it's off the visible part of the screen.
        out.append(LayerState(p, open: ro, close: rc,
                              opacityOpen: screenOpen.shows(open.at) ? open.presence : 0,
                              opacityClose: screenClose.shows(close.at) ? close.presence : 0))
        return out
    }
}

/// The motion of an edited recording, computed once per edit: the zoom
/// camera and the pointer.
public struct ProjectMotion: Sendable {
    public let zoom: SampledTrack<ZoomView>
    public let cursor: CursorTrack?
    /// Where a cropped screen looks: the pointer, followed slowly so the
    /// picture pans calmly.
    public let focus: SampledTrack<Point>

    public static let focusSpring = SpringParams(response: 0.9, dampingFraction: 1)

    public init(project: EditProject, log: EventLog?) {
        let cursor = log.map { CursorTrack(log: $0, style: project.look.cursor) }
        self.cursor = cursor
        zoom = SmartZoom.track(project.zooms, duration: project.recording.duration, cursor: cursor?.position)
        if let position = cursor?.position {
            var spring = SpringPoint(position.value(at: 0), params: Self.focusSpring)
            focus = SampledTrack(duration: project.recording.duration, rate: 60) { t, dt in
                spring.step(toward: position.value(at: t), dt)
                return spring.value
            }
        } else {
            focus = .constant(.center)
        }
    }
}

/// Describes an edited recording at any time: a pure function of the
/// project, its precomputed motion and the time, so the editor can scrub
/// and the export matches the preview exactly.
public enum FrameDescriber {
    /// The frame showing recording time `s`; `shutter` is the motion blur
    /// interval in seconds of the recording.
    public static func describe(_ project: EditProject, motion: ProjectMotion, at s: Double, shutter: Double,
                                width: Double, height: Double,
                                blendFrom: (project: EditProject, progress: Double)? = nil) -> RenderSnapshot {
        let look = project.look
        let rec = project.recording
        var base = project.frame(at: s, width: width, height: height)
        if let b = blendFrom {
            base = Frame.blend(b.project.frame(at: s, width: width, height: height), base, easeInOut(b.progress))
        }
        var frame = base
            .adding(caption: project.caption(at: s), style: project.captionStyle, w: width, h: height)
        for a in project.announcements { frame.layers += a.layers(at: s, w: width, h: height) }
        let s0 = max(0, s - shutter)
        let zc = motion.zoom.value(at: s), zo = motion.zoom.value(at: s0)
        var snap = RenderSnapshot(width: width, height: height, background: frame.background,
                                  layers: frame.layers.map(LayerState.still), zoomOpen: zo, zoomClose: zc)
        snap.focusOpen = motion.focus.value(at: s0)
        snap.focusClose = motion.focus.value(at: s)

        if let cursor = motion.cursor {
            func pose(_ t: Double) -> CursorOverlay.Pose {
                .init(at: cursor.position.value(at: t), image: cursor.image(at: t),
                      presence: cursor.presence.value(at: t), down: cursor.isDown(at: t))
            }
            CursorOverlay.add(to: &snap, sourceAspect: rec.screenAspect, open: pose(s0), close: pose(s),
                              images: cursor.log.cursors, pointsWide: cursor.log.pointsWide, style: look.cursor,
                              ripples: cursor.ripples(at: s))
        }
        return snap
    }
}
