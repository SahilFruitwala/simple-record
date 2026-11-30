import Foundation
import SimpleRecordKit

/// One layer as the compositor draws it over a shutter interval.
public struct LayerState: Sendable {
    public var placed: Placed
    public var rectOpen: Rect
    public var rectClose: Rect
    public var opacityOpen: Double
    public var opacityClose: Double
}

/// What the compositor draws for one frame.
public struct RenderSnapshot: Sendable {
    public var background: Background
    public var layers: [LayerState]
    /// The zoom camera on the screen at shutter open and close.
    public var zoomOpen: ZoomView
    public var zoomClose: ZoomView

    public static let empty = RenderSnapshot(background: .default, layers: [], zoomOpen: .identity, zoomClose: .identity)
}

/// Turns scene changes into motion: every layer's rectangle and opacity and
/// the zoom camera are springs. A new frame retargets them (keeping their
/// velocity, so changing your mind mid-move never jerks); `advance(to:)`
/// moves them on in time; `snapshot` reports where each was at shutter open
/// and close for motion blur.
///
/// Not thread-safe: use it from one queue (the engine's render queue).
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
    private var time: Double?
    /// The layer being dragged follows the pointer with this spring.
    public var dragKey: String?

    public init() {}

    public var isSettled: Bool {
        zoom.isSettled && tracks.values.allSatisfy { $0.rect.isSettled && $0.opacity.isSettled }
    }

    /// Show `frame` from now on, gliding there unless `animate` is false.
    public func setFrame(_ frame: Frame, animate: Bool = true) {
        background = frame.background
        var seen = Set<String>()
        var newOrder: [String] = []
        for p in frame.layers {
            seen.insert(p.key)
            newOrder.append(p.key)
            let params: SpringParams = p.key == dragKey ? .snappy : (p.content.isCamera ? .snappy : .smooth)
            if var t = tracks[p.key], animate {
                t.placed = p
                t.rect.params = params
                t.rect.target = p.rect
                t.opacity.target = p.opacity
                t.leaving = false
                tracks[p.key] = t
            } else if animate, time != nil {
                // Comes in: fades and grows a little from its center.
                let start = p.rect.insetBy(min(p.rect.w, p.rect.h) * 0.04)
                var r = SpringRect(start, params: params)
                r.target = p.rect
                var o = Spring(0, params: .smooth)
                o.target = p.opacity
                tracks[p.key] = Track(placed: p, rect: r, opacity: o)
            } else {
                tracks[p.key] = Track(placed: p, rect: SpringRect(p.rect, params: params),
                                      opacity: Spring(p.opacity, params: .smooth))
            }
        }
        // Layers that went away fade out where they are, on top of the order
        // they had.
        for key in order where !seen.contains(key) {
            if animate, var t = tracks[key] {
                t.leaving = true
                t.opacity.target = 0
                tracks[key] = t
                if let i = order.firstIndex(of: key) {
                    newOrder.insert(key, at: min(i, newOrder.count))
                }
            } else {
                tracks[key] = nil
            }
        }
        order = newOrder
    }

    public func setZoom(_ v: ZoomView, animate: Bool = true) {
        if animate { zoom.target = v } else { zoom.reset(v) }
    }

    public var zoomTarget: ZoomView { zoom.target }

    /// Move every spring on to time `t` (seconds, any monotonic clock).
    /// Going backwards does nothing.
    public func advance(to t: Double) {
        guard let last = time else { time = t; return }
        let dt = t - last
        guard dt > 0 else { return }
        time = t
        // Long gaps (the app was hidden) jump to the end.
        let step = min(dt, 0.25)
        zoom.step(step)
        for key in order {
            guard var tr = tracks[key] else { continue }
            tr.rect.step(step)
            tr.opacity.step(step)
            if tr.leaving && tr.opacity.value <= 0.002 {
                tracks[key] = nil
            } else {
                tracks[key] = tr
            }
        }
        order.removeAll { tracks[$0] == nil }
    }

    /// The scene now, with each layer's state `shutter` seconds earlier for
    /// motion blur (0 turns it off).
    public func snapshot(shutter: Double) -> RenderSnapshot {
        var layers: [LayerState] = []
        layers.reserveCapacity(order.count)
        for key in order {
            guard let t = tracks[key] else { continue }
            let close = t.rect.value
            let open = shutter > 0 ? t.rect.value(ago: shutter) : close
            let oc = t.opacity.value.clamped(0, 1)
            let oo = shutter > 0 ? (t.opacity.value - t.opacity.velocity * shutter).clamped(0, 1) : oc
            layers.append(LayerState(placed: t.placed, rectOpen: open, rectClose: close, opacityOpen: oo, opacityClose: oc))
        }
        let zc = SmartZoom.clampedView(zoom.value)
        let zo = shutter > 0 ? SmartZoom.clampedView(zoom.value(ago: shutter)) : zc
        return RenderSnapshot(background: background, layers: layers, zoomOpen: zo, zoomClose: zc)
    }
}
