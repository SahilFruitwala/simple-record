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

    public init(width: Double, height: Double, background: Background, layers: [LayerState],
                zoomOpen: ZoomView = .identity, zoomClose: ZoomView = .identity) {
        self.width = width; self.height = height; self.background = background; self.layers = layers
        self.zoomOpen = zoomOpen; self.zoomClose = zoomClose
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

    /// Where a point of the screen (0-1) lands in output pixels, given the
    /// screen layer's rectangle and the zoom.
    static func map(_ p: Point, screen r: Rect, zoom z: ZoomView) -> Point {
        let v = z.rect
        return Point(r.x + (p.x - v.x) / v.w * r.w, r.y + (p.y - v.y) / v.h * r.h)
    }

    /// Output pixels per point of the screen at this zoom.
    static func scale(screen r: Rect, zoom z: ZoomView, pointsWide: Double) -> Double {
        r.w / max(pointsWide, 1) * z.magnification
    }

    /// The pointer between shutter open and close, and ripples for clicks.
    public static func layers(screenOpen: Rect, screenClose: Rect, zoomOpen: ZoomView, zoomClose: ZoomView,
                              open: Pose, close: Pose, images: [CursorImage], pointsWide: Double,
                              style: CursorStyle, ripples: [(age: Double, at: Point)]) -> [LayerState] {
        guard style.visible else { return [] }
        var out: [LayerState] = []
        let so = scale(screen: screenOpen, zoom: zoomOpen, pointsWide: pointsWide)
        let sc = scale(screen: screenClose, zoom: zoomClose, pointsWide: pointsWide)

        if style.clickRipple {
            for r in ripples {
                let k = r.age / CursorTrack.rippleSecs
                let ease = 1 - pow(1 - k, 3)
                let radius = (8 + 22 * ease) * style.size * sc
                let c = map(r.at, screen: screenClose, zoom: zoomClose)
                let rect = Rect(x: c.x - radius, y: c.y - radius, w: 2 * radius, h: 2 * radius)
                let p = Placed(key: "ripple", content: .ripple, rect: rect, fit: .cover,
                               style: Style(shape: .circle, border: 2.5 * style.size, borderColor: .white),
                               opacity: 0.85 * (1 - k))
                out.append(.still(p))
            }
        }

        guard close.image < images.count || open.image < images.count else { return out }
        let img = images[min(close.image, images.count - 1)]
        func rect(_ pose: Pose, screen: Rect, zoom: ZoomView, scale s: Double) -> Rect {
            let press = pose.down ? 0.9 : 1
            let w = img.width * style.size * s * press, h = img.height * style.size * s * press
            let p = map(pose.at, screen: screen, zoom: zoom)
            return Rect(x: p.x - img.hotX * w, y: p.y - img.hotY * h, w: w, h: h)
        }
        // Hidden when it's off the visible part of the screen.
        func inside(_ pose: Pose, _ zoom: ZoomView) -> Double {
            let v = zoom.rect
            let m = 0.002
            return pose.at.x >= v.x - m && pose.at.x <= v.maxX + m && pose.at.y >= v.y - m && pose.at.y <= v.maxY + m ? 1 : 0
        }
        let ro = rect(open, screen: screenOpen, zoom: zoomOpen, scale: so)
        let rc = rect(close, screen: screenClose, zoom: zoomClose, scale: sc)
        let p = Placed(key: "cursor", content: .cursor(close.image), rect: rc, fit: .contain)
        out.append(LayerState(p, open: ro, close: rc, opacityOpen: open.presence * inside(open, zoomOpen),
                              opacityClose: close.presence * inside(close, zoomClose)))
        return out
    }
}

/// The motion of an edited recording, computed once per edit: the zoom
/// camera and the pointer.
public struct ProjectMotion: Sendable {
    public let zoom: SampledTrack<ZoomView>
    public let cursor: CursorTrack?

    public init(project: EditProject, log: EventLog?) {
        let cursor = log.map { CursorTrack(log: $0, style: project.look.cursor) }
        self.cursor = cursor
        zoom = SmartZoom.track(project.zooms, duration: project.recording.duration, cursor: cursor?.position)
    }
}

/// Describes an edited recording at any time: a pure function of the
/// project, its precomputed motion and the time, so the editor can scrub
/// and the export matches the preview exactly.
public enum FrameDescriber {
    /// The frame showing recording time `s`; `shutter` is the motion blur
    /// interval in seconds of the recording.
    public static func describe(_ project: EditProject, motion: ProjectMotion, at s: Double, shutter: Double,
                                width: Double, height: Double) -> RenderSnapshot {
        let look = project.look
        let rec = project.recording
        let frame = look.frame(w: width, h: height, screenAspect: rec.screenAspect, camAspect: rec.cameraAspect,
                               hasCamera: rec.hasCamera)
        let s0 = max(0, s - shutter)
        let zc = motion.zoom.value(at: s), zo = motion.zoom.value(at: s0)
        var layers = frame.layers.map(LayerState.still)

        if let cursor = motion.cursor, let screen = frame.screenLayer {
            let r = screen.drawnRect(screen.rect, sourceAspect: rec.screenAspect)
            func pose(_ t: Double) -> CursorOverlay.Pose {
                .init(at: cursor.position.value(at: t), image: cursor.image(at: t),
                      presence: cursor.presence.value(at: t), down: cursor.isDown(at: t))
            }
            let overlay = CursorOverlay.layers(screenOpen: r, screenClose: r, zoomOpen: zo, zoomClose: zc,
                                               open: pose(s0), close: pose(s), images: cursor.log.cursors,
                                               pointsWide: cursor.log.pointsWide, style: look.cursor,
                                               ripples: cursor.ripples(at: s))
            // Over the screen, under the camera.
            let at = (layers.firstIndex { $0.placed.content == .screen } ?? layers.count - 1) + 1
            layers.insert(contentsOf: overlay, at: min(at, layers.count))
        }
        return RenderSnapshot(width: width, height: height, background: frame.background, layers: layers,
                              zoomOpen: zo, zoomClose: zc)
    }
}
