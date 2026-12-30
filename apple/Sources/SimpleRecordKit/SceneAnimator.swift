import Foundation

/// The live scene, before and during a recording: turns layout changes into
/// motion. Every layer's rectangle and opacity and the zoom camera are
/// springs; a new frame retargets them (keeping their velocity, so changing
/// your mind mid-move never jerks) and `snapshot` reports where each was at
/// shutter open and close for motion blur.
///
/// The editor doesn't need this: its motion is precomputed (`ProjectMotion`)
/// so it can scrub. Not thread-safe: use it from one queue.
public final class SceneAnimator {
    struct Track {
        var placed: Placed
        var rect: SpringRect
        var opacity: Spring
        var leaving = false
    }

    private var tracks: [String: Track] = [:]
    /// Back to front.
    private var order: [String] = []
    private var zoom = SpringZoom()
    private var background: Background = .default
    private var size = (w: 1920.0, h: 1080.0)
    private var time: Double?
    /// The layer being dragged follows the pointer on a snappier spring.
    public var dragKey: String?
    private var fadeCount = 0

    public init() {}

    public var isSettled: Bool {
        zoom.isSettled && tracks.values.allSatisfy { $0.rect.isSettled && $0.opacity.isSettled }
    }

    /// Show `frame` (in a `w`x`h` frame) from now on, gliding there unless
    /// `animate` is false.
    public func setFrame(_ frame: Frame, width w: Double, height h: Double, animate: Bool = true,
                         style: TransitionStyle = .move, seconds: Double = 0.5) {
        let animate = animate && time != nil && style != .cut
        // Springs settle in about their response; scale to the chosen length.
        let scale = (seconds / 0.5).clamped(0.2, 4)
        func timed(_ p: SpringParams) -> SpringParams {
            SpringParams(response: p.response * scale, dampingFraction: p.dampingFraction)
        }
        let fade = animate && style == .fade
        if fade {
            // Every layer on screen dissolves out where it is; the new layout dissolves in.
            fadeCount += 1
            var renamed: [String] = []
            for key in order {
                guard var t = tracks[key] else { continue }
                tracks[key] = nil
                let k = t.leaving ? key : "\(key)~fade\(fadeCount)"
                t.leaving = true
                t.opacity.params = timed(.smooth)
                t.opacity.target = 0
                tracks[k] = t
                renamed.append(k)
            }
            order = renamed
        }
        // A new frame shape: carry every layer over in proportion, so the
        // layout still glides into place instead of jumping.
        if animate, w != size.w || h != size.h, size.w > 0, size.h > 0 {
            let sx = w / size.w, sy = h / size.h
            for key in order {
                guard var t = tracks[key] else { continue }
                let r = t.rect.value
                let target = t.rect.target
                t.rect.reset(Rect(x: r.x * sx, y: r.y * sy, w: r.w * sx, h: r.h * sy))
                t.rect.target = Rect(x: target.x * sx, y: target.y * sy, w: target.w * sx, h: target.h * sy)
                tracks[key] = t
            }
        }
        size = (w, h)
        background = frame.background
        var seen = Set<String>()
        var newOrder: [String] = []
        for p in frame.layers {
            seen.insert(p.key)
            newOrder.append(p.key)
            let params: SpringParams = p.key == dragKey ? .snappy : timed(p.content.isCamera ? .snappy : .smooth)
            if var t = tracks[p.key], animate {
                t.placed = p
                t.rect.params = params
                t.rect.target = p.rect
                t.opacity.target = p.opacity
                t.leaving = false
                tracks[p.key] = t
            } else if animate {
                // Comes in: fades and grows a little from its center (a fade only fades).
                var r = SpringRect(fade ? p.rect : p.rect.insetBy(min(p.rect.w, p.rect.h) * 0.04), params: params)
                r.target = p.rect
                var o = Spring(0, params: timed(.smooth))
                o.target = p.opacity
                tracks[p.key] = Track(placed: p, rect: r, opacity: o)
            } else {
                tracks[p.key] = Track(placed: p, rect: SpringRect(p.rect, params: params),
                                      opacity: Spring(p.opacity, params: .smooth))
            }
        }
        // Layers that went away fade out where they are.
        for (i, key) in order.enumerated() where !seen.contains(key) {
            if animate, var t = tracks[key] {
                t.leaving = true
                t.opacity.params = timed(.smooth)
                t.opacity.target = 0
                tracks[key] = t
                newOrder.insert(key, at: min(i, newOrder.count))
            } else {
                tracks[key] = nil
            }
        }
        order = newOrder
    }

    public func setZoom(_ v: ZoomView, animate: Bool = true) {
        if animate { zoom.target = v } else { zoom.reset(v) }
    }

    /// Move every spring on to time `t` (seconds, any monotonic clock).
    /// Going backwards does nothing; long gaps (the app was hidden) jump.
    public func advance(to t: Double) {
        guard let last = time else { time = t; return }
        let dt = t - last
        guard dt > 0 else { return }
        time = t
        let step = min(dt, 0.25)
        zoom.step(step)
        for key in order {
            guard var tr = tracks[key] else { continue }
            tr.rect.step(step)
            tr.opacity.step(step)
            tracks[key] = tr.leaving && tr.opacity.value <= 0.002 ? nil : tr
        }
        order.removeAll { tracks[$0] == nil }
    }

    /// The scene now, with each layer as it was `shutter` seconds earlier
    /// for motion blur (0 turns it off).
    public func snapshot(shutter: Double) -> RenderSnapshot {
        let layers: [LayerState] = order.compactMap { key in
            guard let t = tracks[key] else { return nil }
            let close = t.rect.value
            let oc = t.opacity.value.clamped(0, 1)
            guard shutter > 0 else { return LayerState(t.placed, open: close, close: close, opacityOpen: oc, opacityClose: oc) }
            let oo = (t.opacity.value - t.opacity.velocity * shutter).clamped(0, 1)
            return LayerState(t.placed, open: t.rect.value(ago: shutter), close: close, opacityOpen: oo, opacityClose: oc)
        }
        let zc = SmartZoom.clampedView(zoom.value)
        let zo = shutter > 0 ? SmartZoom.clampedView(zoom.value(ago: shutter)) : zc
        return RenderSnapshot(width: size.w, height: size.h, background: background, layers: layers,
                              zoomOpen: zo, zoomClose: zc)
    }
}
