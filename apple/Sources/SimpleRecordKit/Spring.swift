import Foundation

/// Spring parameters, as in SwiftUI's `spring(response:dampingFraction:)`.
public struct SpringParams: Hashable, Codable, Sendable {
    /// Period of the undamped oscillation, in seconds.
    public var response: Double
    /// 1 is critically damped (no overshoot), below 1 bounces.
    public var dampingFraction: Double

    public init(response: Double, dampingFraction: Double) {
        self.response = max(response, 1e-3)
        self.dampingFraction = max(dampingFraction, 0)
    }

    /// Smooth and quick, no overshoot: layers moving between scenes.
    public static let smooth = SpringParams(response: 0.55, dampingFraction: 1)
    /// A little life: the camera bubble settling into a corner.
    public static let snappy = SpringParams(response: 0.42, dampingFraction: 0.82)
    /// The zoom camera: zoom and pan share it so the view's edges move
    /// together (settles in about 0.8 s, the Rust engine's omega 5.5).
    public static let zoom = SpringParams(response: 2 * .pi / 5.5, dampingFraction: 1)

    public var omega: Double { 2 * .pi / response }
}

/// A damped harmonic oscillator, solved in closed form so a step of any
/// length is exact: the motion doesn't depend on the frame rate, and the
/// preview at 120 Hz moves exactly like a 30 fps export.
public struct Spring: Hashable, Sendable {
    public var params: SpringParams
    public private(set) var value: Double
    public private(set) var velocity: Double
    public var target: Double

    public init(_ value: Double, params: SpringParams = .smooth) {
        self.params = params
        self.value = value
        self.velocity = 0
        self.target = value
    }

    /// Jump to `v` with no motion.
    public mutating func reset(_ v: Double) {
        value = v; target = v; velocity = 0
    }

    public var isSettled: Bool {
        abs(value - target) < 1e-4 && abs(velocity) < 1e-3
    }

    public mutating func step(_ dt: Double) {
        guard dt > 0 else { return }
        if isSettled {
            value = target; velocity = 0
            return
        }
        let (x, v) = Spring.solve(x0: value - target, v0: velocity, t: dt, params: params)
        value = target + x
        velocity = v
    }

    /// Displacement and velocity `t` seconds after starting at
    /// displacement `x0` with velocity `v0`.
    public static func solve(x0: Double, v0: Double, t: Double, params: SpringParams) -> (Double, Double) {
        let w0 = params.omega
        let z = params.dampingFraction
        if abs(z - 1) < 1e-6 {
            let c = v0 + w0 * x0
            let e = exp(-w0 * t)
            return (e * (x0 + c * t), e * (v0 - w0 * t * c))
        } else if z < 1 {
            let a = z * w0
            let wd = w0 * (1 - z * z).squareRoot()
            let e = exp(-a * t)
            let (c, s) = (cos(wd * t), sin(wd * t))
            let b = (v0 + a * x0) / wd
            let x = e * (x0 * c + b * s)
            let v = e * (v0 * c - (a * v0 + w0 * w0 * x0) / wd * s)
            return (x, v)
        } else {
            let root = (z * z - 1).squareRoot()
            let r1 = -w0 * (z - root)
            let r2 = -w0 * (z + root)
            let c2 = (v0 - r1 * x0) / (r2 - r1)
            let c1 = x0 - c2
            let (e1, e2) = (exp(r1 * t), exp(r2 * t))
            return (c1 * e1 + c2 * e2, c1 * r1 * e1 + c2 * r2 * e2)
        }
    }
}

/// A rectangle whose edges spring toward a target.
public struct SpringRect: Hashable, Sendable {
    var x: Spring, y: Spring, w: Spring, h: Spring

    public init(_ r: Rect, params: SpringParams = .smooth) {
        x = Spring(r.x, params: params); y = Spring(r.y, params: params)
        w = Spring(r.w, params: params); h = Spring(r.h, params: params)
    }

    public var value: Rect { Rect(x: x.value, y: y.value, w: w.value, h: h.value) }
    public var target: Rect {
        get { Rect(x: x.target, y: y.target, w: w.target, h: h.target) }
        set { x.target = newValue.x; y.target = newValue.y; w.target = newValue.w; h.target = newValue.h }
    }

    public var params: SpringParams {
        get { x.params }
        set { x.params = newValue; y.params = newValue; w.params = newValue; h.params = newValue }
    }

    public var isSettled: Bool { x.isSettled && y.isSettled && w.isSettled && h.isSettled }

    /// Where it was `dt` seconds ago, from its velocity: the start of the
    /// shutter for motion blur.
    public func value(ago dt: Double) -> Rect {
        Rect(x: x.value - x.velocity * dt, y: y.value - y.velocity * dt,
             w: w.value - w.velocity * dt, h: h.value - h.velocity * dt)
    }

    public mutating func reset(_ r: Rect) {
        x.reset(r.x); y.reset(r.y); w.reset(r.w); h.reset(r.h)
    }

    public mutating func step(_ dt: Double) {
        x.step(dt); y.step(dt); w.step(dt); h.step(dt)
    }
}

/// The zoom camera: which part of the picture is shown, as a width (1 /
/// magnification) and a center, all 0-1. One spring for all three keeps the
/// visible rectangle moving as one, so it zooms about a fixed point.
public struct ZoomView: Hashable, Codable, Sendable {
    public var width: Double
    public var cx: Double
    public var cy: Double

    public init(width: Double = 1, cx: Double = 0.5, cy: Double = 0.5) {
        self.width = width; self.cx = cx; self.cy = cy
    }

    public static let identity = ZoomView()

    public var magnification: Double { 1 / max(width, 1e-3) }

    /// The shown part of the picture, 0-1 from the top left.
    public var rect: Rect {
        let w = width.clamped(1e-3, 1)
        let half = w / 2
        let x = cx.clamped(half, 1 - half), y = cy.clamped(half, 1 - half)
        return Rect(x: x - half, y: y - half, w: w, h: w)
    }

    /// A view of `level`x centered as near (x, y) as the picture allows.
    public static func at(level: Double, x: Double, y: Double) -> ZoomView {
        let lv = max(level, 1)
        let half = 0.5 / lv
        return ZoomView(width: 1 / lv, cx: x.clamped(half, 1 - half), cy: y.clamped(half, 1 - half))
    }
}

public struct SpringZoom: Hashable, Sendable {
    var w: Spring, x: Spring, y: Spring

    public init(_ v: ZoomView = .identity, params: SpringParams = .zoom) {
        w = Spring(v.width, params: params); x = Spring(v.cx, params: params); y = Spring(v.cy, params: params)
    }

    public var value: ZoomView { ZoomView(width: w.value, cx: x.value, cy: y.value) }
    public var target: ZoomView {
        get { ZoomView(width: w.target, cx: x.target, cy: y.target) }
        set { w.target = newValue.width; x.target = newValue.cx; y.target = newValue.cy }
    }

    public func value(ago dt: Double) -> ZoomView {
        ZoomView(width: w.value - w.velocity * dt, cx: x.value - x.velocity * dt, cy: y.value - y.velocity * dt)
    }

    public var isSettled: Bool { w.isSettled && x.isSettled && y.isSettled }

    public mutating func reset(_ v: ZoomView) {
        w.reset(v.width); x.reset(v.cx); y.reset(v.cy)
    }

    public mutating func step(_ dt: Double) {
        w.step(dt); x.step(dt); y.step(dt)
    }
}

/// A point whose coordinates spring together (the pointer, a pan).
public struct SpringPoint: Hashable, Sendable {
    var x: Spring, y: Spring

    public init(_ p: Point, params: SpringParams = .smooth) {
        x = Spring(p.x, params: params); y = Spring(p.y, params: params)
    }

    public var value: Point { Point(x.value, y.value) }

    public var isSettled: Bool { x.isSettled && y.isSettled }

    public var params: SpringParams {
        get { x.params }
        set { x.params = newValue; y.params = newValue }
    }

    public mutating func reset(_ p: Point) { x.reset(p.x); y.reset(p.y) }

    public mutating func step(toward p: Point, _ dt: Double) {
        x.target = p.x; y.target = p.y
        x.step(dt); y.step(dt)
    }
}

/// A 0-1 value that springs (opacity of a layer coming or going).
public typealias SpringValue = Spring
