import Foundation

/// A rectangle in output pixels, measured from the top-left corner.
public struct Rect: Codable, Hashable, Sendable {
    public var x: Double
    public var y: Double
    public var w: Double
    public var h: Double

    public init(x: Double, y: Double, w: Double, h: Double) {
        self.x = x; self.y = y; self.w = w; self.h = h
    }

    public static let zero = Rect(x: 0, y: 0, w: 0, h: 0)

    public var minX: Double { x }
    public var minY: Double { y }
    public var maxX: Double { x + w }
    public var maxY: Double { y + h }
    public var midX: Double { x + w / 2 }
    public var midY: Double { y + h / 2 }
    public var aspect: Double { w / max(h, 1e-9) }

    public func contains(_ px: Double, _ py: Double) -> Bool {
        px >= x && px < x + w && py >= y && py < y + h
    }

    /// The same rectangle with every edge rounded to whole pixels.
    public var rounded: Rect {
        Rect(x: x.rounded(), y: y.rounded(), w: w.rounded(), h: h.rounded())
    }

    public func scaled(_ sx: Double, _ sy: Double) -> Rect {
        Rect(x: x * sx, y: y * sy, w: w * sx, h: h * sy)
    }

    public func insetBy(_ d: Double) -> Rect {
        Rect(x: x + d, y: y + d, w: max(0, w - 2 * d), h: max(0, h - 2 * d))
    }

    public static func lerp(_ a: Rect, _ b: Rect, _ t: Double) -> Rect {
        Rect(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t,
             w: a.w + (b.w - a.w) * t, h: a.h + (b.h - a.h) * t)
    }
}

/// An 8-bit sRGB color.
public struct RGB: Codable, Hashable, Sendable {
    public var r: UInt8
    public var g: UInt8
    public var b: UInt8

    public init(_ r: UInt8, _ g: UInt8, _ b: UInt8) {
        self.r = r; self.g = g; self.b = b
    }

    public init(hex: UInt32) {
        self.init(UInt8((hex >> 16) & 0xff), UInt8((hex >> 8) & 0xff), UInt8(hex & 0xff))
    }

    public static let white = RGB(255, 255, 255)
    public static let black = RGB(0, 0, 0)

    /// Components 0-1.
    public var unit: (Double, Double, Double) {
        (Double(r) / 255, Double(g) / 255, Double(b) / 255)
    }

    public static func lerp(_ a: RGB, _ b: RGB, _ t: Double) -> RGB {
        func m(_ x: UInt8, _ y: UInt8) -> UInt8 {
            UInt8((Double(x) + (Double(y) - Double(x)) * t).rounded().clamped(0, 255))
        }
        return RGB(m(a.r, b.r), m(a.g, b.g), m(a.b, b.b))
    }
}

extension Comparable {
    @inlinable
    public func clamped(_ lo: Self, _ hi: Self) -> Self {
        min(max(self, lo), hi)
    }
}

/// The largest box of `aspect` (width / height) inside `b`, centered and
/// rounded to whole pixels.
public func contain(_ aspect: Double, _ b: Rect) -> Rect {
    let a = max(aspect, 0.01)
    let (cw, ch) = b.w / b.h > a ? (b.h * a, b.h) : (b.w, b.w / a)
    return Rect(x: (b.x + (b.w - cw) / 2).rounded(), y: (b.y + (b.h - ch) / 2).rounded(),
                w: cw.rounded(), h: ch.rounded())
}

/// The part of a `sw`x`sh` source, in 0-1 coordinates, shown in a box of
/// `aspect` when the source covers it (cropped to fill, centered).
/// `center` (0-1 of the source) is where the crop looks; it's kept inside.
public func coverCrop(sourceAspect sa: Double, boxAspect ba: Double, center: Point = .center) -> Rect {
    if sa > ba {
        let w = ba / sa
        return Rect(x: (center.x - w / 2).clamped(0, 1 - w), y: 0, w: w, h: 1)
    } else {
        let h = sa / ba
        return Rect(x: 0, y: (center.y - h / 2).clamped(0, 1 - h), w: 1, h: h)
    }
}

/// `inner` (0-1 of `outer`) in `outer`'s coordinates.
public func subRect(_ outer: Rect, _ inner: Rect) -> Rect {
    Rect(x: outer.x + inner.x * outer.w, y: outer.y + inner.y * outer.h, w: inner.w * outer.w, h: inner.h * outer.h)
}

/// Aspect ratios this close (relative) count as the same: output sizes are
/// rounded to even pixels.
public func sameAspect(_ a: Double, _ b: Double) -> Bool {
    abs((a - b) / b) <= 0.01
}

/// Ease in and out.
public func smoothstep(_ t: Double) -> Double {
    let t = t.clamped(0, 1)
    return t * t * (3 - 2 * t)
}

/// An even output size (encoders need even dimensions) of `aspect` whose
/// longer side is at most `longSide`.
public func evenSize(aspect: Double, longSide: Int) -> (Int, Int) {
    let l = Double(longSide)
    var (w, h) = aspect >= 1 ? (l, l / aspect) : (l * aspect, l)
    w = (w / 2).rounded() * 2
    h = (h / 2).rounded() * 2
    return (max(2, Int(w)), max(2, Int(h)))
}

/// A point, usually 0-1 of a picture from its top left.
public struct Point: Codable, Hashable, Sendable {
    public var x: Double
    public var y: Double
    public init(_ x: Double, _ y: Double) { self.x = x; self.y = y }
    public static let center = Point(0.5, 0.5)
}

/// Values a sampled track can blend between.
public protocol Interpolatable {
    static func lerp(_ a: Self, _ b: Self, _ t: Double) -> Self
}

extension Double: Interpolatable {
    public static func lerp(_ a: Double, _ b: Double, _ t: Double) -> Double { a + (b - a) * t }
}

extension Point: Interpolatable {
    public static func lerp(_ a: Point, _ b: Point, _ t: Double) -> Point {
        Point(a.x + (b.x - a.x) * t, a.y + (b.y - a.y) * t)
    }
}

extension Rect: Interpolatable {}
