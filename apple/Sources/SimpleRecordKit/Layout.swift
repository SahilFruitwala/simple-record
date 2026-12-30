import Foundation

// Scene layouts: where the screen, the camera and other layers sit in the
// output frame. Templates resolve to a `Frame`: a background and layers
// placed in output pixels, which the compositor draws. Plain geometry, so
// it's unit-tested without a GPU. Ported from zerorec's layout.rs.

/// Built-in scene templates.
public enum SceneTemplate: String, Codable, CaseIterable, Identifiable, Sendable {
    case screen
    case screenCam = "screen-cam"
    case cam
    case presenter
    case sideBySide = "side-by-side"
    case camScreen = "cam-screen"
    case split
    case reaction
    case vertical

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .screen: "Screen"
        case .screenCam: "Screen + Camera"
        case .cam: "Camera"
        case .presenter: "Presenter"
        case .sideBySide: "Side by Side"
        case .camScreen: "Camera + Screen"
        case .split: "Split"
        case .reaction: "Reaction"
        case .vertical: "Vertical"
        }
    }

    public var summary: String {
        switch self {
        case .screen: "Just the screen"
        case .screenCam: "The screen with your camera in a corner"
        case .cam: "Your camera, full frame"
        case .presenter: "The screen on a background, your camera over it"
        case .sideBySide: "The screen and your camera next to each other"
        case .camScreen: "Your camera first, then the screen"
        case .split: "Half screen, half camera"
        case .reaction: "Your camera full frame, the screen in a corner"
        case .vertical: "For Shorts and Reels: screen on top, camera below"
        }
    }

    /// SF Symbol for the gallery.
    public var symbol: String {
        switch self {
        case .screen: "display"
        case .screenCam: "pip"
        case .cam: "person.crop.rectangle"
        case .presenter: "rectangle.inset.filled.and.person.filled"
        case .sideBySide: "rectangle.split.2x1"
        case .camScreen: "rectangle.split.2x1.fill"
        case .split: "square.split.2x1"
        case .reaction: "person.crop.rectangle.badge.plus"
        case .vertical: "rectangle.portrait.split.2x1"
        }
    }

    public var usesCamera: Bool { self != .screen }
    public var usesScreen: Bool { self != .cam }
    /// The camera is a draggable overlay styled by `PipSpec`.
    public var hasPip: Bool { self == .screenCam || self == .presenter }
    /// The screen and camera have a piece of the frame each, and
    /// `PipSpec.share` says how much is the camera's.
    public var hasShare: Bool { [.sideBySide, .camScreen, .split, .vertical].contains(self) }
    /// The shares the camera can have.
    public static let cameraShares = 0.15...0.7
    /// The camera's share when none is chosen (about, side by side: that
    /// depends on the screen's shape).
    public var cameraShare: Double { self == .sideBySide || self == .camScreen ? 0.33 : 0.5 }
    /// Shows the screen (so it can wear a device frame).
    public var usesScreenLayer: Bool { self != .cam }

    public var suggestedCanvas: Canvas? { self == .vertical ? .portrait : nil }
}

/// Shape of the output frame.
public enum Canvas: String, Codable, CaseIterable, Identifiable, Sendable {
    case source
    case landscape = "16:9"
    case portrait = "9:16"
    case square = "1:1"
    case tall = "4:5"

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .source: "Screen"
        default: rawValue
        }
    }

    /// Width / height, or nil for the source's own shape.
    public var aspect: Double? {
        switch self {
        case .source: nil
        case .landscape: 16.0 / 9.0
        case .portrait: 9.0 / 16.0
        case .square: 1
        case .tall: 4.0 / 5.0
        }
    }
}

public enum Corner: String, Codable, CaseIterable, Sendable {
    case bottomRight = "bottom-right"
    case bottomLeft = "bottom-left"
    case topRight = "top-right"
    case topLeft = "top-left"

    var isLeft: Bool { self == .topLeft || self == .bottomLeft }
    var isTop: Bool { self == .topLeft || self == .topRight }
}

public enum LayerShape: String, Codable, CaseIterable, Identifiable, Sendable {
    case rounded, circle, square, pill, squircle, rect

    public static let picker: [LayerShape] = [.circle, .rounded, .square, .pill, .squircle]
    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .rounded: "Rounded"
        case .circle: "Circle"
        case .square: "Square"
        case .pill: "Pill"
        case .squircle: "Squircle"
        case .rect: "Rectangle"
        }
    }

    public var symbol: String {
        switch self {
        case .rounded: "rectangle"
        case .circle: "circle"
        case .square: "square"
        case .pill: "capsule"
        case .squircle: "app"
        case .rect: "rectangle"
        }
    }

    /// Crops the camera to a centered square.
    public var isSquare: Bool { self == .circle || self == .square || self == .squircle }
    public var usesRoundness: Bool { self == .rounded || self == .square || self == .squircle }

    /// Index used by the shader.
    public var shaderIndex: Int32 {
        switch self {
        case .rect: 0
        case .rounded, .square: 1
        case .circle: 2
        case .pill: 3
        case .squircle: 4
        }
    }
}

/// Superellipse exponent: 2 (a circle) at roundness 1, 4 at 0.5, 10 at 0.
public func squircleExponent(_ roundness: Double) -> Double {
    let r = 1 - roundness.clamped(0, 1)
    return 2 + 8 * r * r
}

/// Where the camera overlay sits: snapped to a corner or centered at a point
/// given as fractions of the frame.
public enum Place: Codable, Hashable, Sendable {
    case corner(Corner)
    case at(x: Double, y: Double)
    /// Centred on the top or bottom edge, flush against it (landscape frames).
    case edge(Edge)
}

public enum Edge: String, Codable, CaseIterable, Sendable {
    case top, bottom
}

/// A layer's outline.
public struct Style: Codable, Hashable, Sendable {
    public var shape: LayerShape = .rect
    public var roundness: Double = 0
    /// Border width in pixels at 1080p (scaled with the output height).
    public var border: Double = 0
    public var borderColor: RGB = .white
    /// Drop shadow strength, 0 (none) to 1.
    public var shadow: Double = 0

    public init(shape: LayerShape = .rect, roundness: Double = 0, border: Double = 0,
                borderColor: RGB = .white, shadow: Double = 0) {
        self.shape = shape; self.roundness = roundness; self.border = border
        self.borderColor = borderColor; self.shadow = shadow
    }

    /// Rounded corners of `radius` pixels on a `w`x`h` box, with a shadow.
    public static func rounded(_ radius: Double, _ w: Double, _ h: Double, shadow: Double = 0.6) -> Style {
        let half = max(min(w, h) / 2, 1)
        return Style(shape: .rounded, roundness: (radius / half).clamped(0, 1), shadow: shadow)
    }

    /// Corner radius in pixels on a `w`x`h` box.
    public func radius(_ w: Double, _ h: Double) -> Double {
        let half = min(w, h) / 2
        switch shape {
        case .rect: return 0
        case .pill, .circle: return half
        default: return roundness.clamped(0, 1) * half
        }
    }
}

/// The camera's picture filters: a chroma key (green or blue screen) and
/// color correction, applied on the GPU.
public struct CameraEffects: Codable, Hashable, Sendable {
    public var chromaKey = false
    public var keyColor = RGB(0, 255, 0)
    /// How far from the key color still counts as background (0-1).
    public var similarity = 0.4
    /// Width of the soft edge (0-1).
    public var smoothness = 0.08
    /// How much of the key color's tint is taken out of what's kept (0-1).
    public var spill = 0.1
    /// -1 to 1.
    public var brightness = 0.0
    /// 0 to 2 (1 leaves it).
    public var contrast = 1.0
    /// 0 to 2 (1 leaves it).
    public var saturation = 1.0
    /// Cut you out of your room (Vision person segmentation), no green
    /// screen needed.
    public var removeBackground = false

    public init() {}

    enum CodingKeys: String, CodingKey {
        case chromaKey, keyColor, similarity, smoothness, spill, brightness, contrast, saturation, removeBackground
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = CameraEffects()
        chromaKey = c.decode(.chromaKey, or: d.chromaKey)
        keyColor = c.decode(.keyColor, or: d.keyColor)
        similarity = c.decode(.similarity, or: d.similarity)
        smoothness = c.decode(.smoothness, or: d.smoothness)
        spill = c.decode(.spill, or: d.spill)
        brightness = c.decode(.brightness, or: d.brightness)
        contrast = c.decode(.contrast, or: d.contrast)
        saturation = c.decode(.saturation, or: d.saturation)
        removeBackground = c.decode(.removeBackground, or: d.removeBackground)
    }

    public static let green = RGB(0, 255, 0)
    public static let blue = RGB(0, 0, 255)

    public var correctsColor: Bool { brightness != 0 || contrast != 1 || saturation != 1 }
    public var isIdentity: Bool { !chromaKey && !correctsColor && !removeBackground }

    public var normalized: CameraEffects {
        var e = self
        e.similarity = e.similarity.clamped(0, 1)
        e.smoothness = e.smoothness.clamped(0, 1)
        e.spill = e.spill.clamped(0, 1)
        e.brightness = e.brightness.clamped(-1, 1)
        e.contrast = e.contrast.clamped(0, 2)
        e.saturation = e.saturation.clamped(0, 2)
        return e
    }
}

extension KeyedDecodingContainer {
    /// The value for `key`, or `fallback` when it's missing or unreadable:
    /// files saved by older versions still open.
    public func decode<T: Decodable>(_ key: Key, or fallback: @autoclosure () -> T) -> T {
        (try? decodeIfPresent(T.self, forKey: key)) ?? fallback()
    }

    /// The readable elements of the list at `key`: one bad entry doesn't
    /// lose the rest.
    public func decodeEach<T: Decodable>(_ key: Key) -> [T] {
        guard var list = try? nestedUnkeyedContainer(forKey: key) else { return [] }
        var out: [T] = []
        while !list.isAtEnd {
            if let v = try? list.decode(T.self) {
                out.append(v)
            } else if (try? list.decode(Skipped.self)) == nil {
                break
            }
        }
        return out
    }
}

/// Decodes from anything, to step over an entry that can't be read.
private struct Skipped: Decodable {
    init(from decoder: Decoder) throws {}
}

/// The camera overlay of the picture-in-picture scenes.
public struct PipSpec: Codable, Hashable, Sendable {
    /// Width as a fraction of the output width.
    public var size: Double = 0.22
    /// The camera's part (0-1) of a layout that gives the screen and camera
    /// a piece each, instead of the layout's own. Shared by those layouts.
    public var share: Double?
    public var place: Place = .corner(.bottomRight)
    public var shape: LayerShape = .rounded
    public var roundness: Double = 0.35
    public var border: Double = 0
    public var borderColor: RGB = .white
    public var shadow: Double = 0.6
    public var mirror: Bool = true
    public var effects = CameraEffects()

    public init() {}

    enum CodingKeys: String, CodingKey {
        case size, share, place, shape, roundness, border, borderColor, shadow, mirror, effects
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = PipSpec()
        size = c.decode(.size, or: d.size)
        share = c.decode(.share, or: nil)
        place = c.decode(.place, or: d.place)
        shape = c.decode(.shape, or: d.shape)
        roundness = c.decode(.roundness, or: d.roundness)
        border = c.decode(.border, or: d.border)
        borderColor = c.decode(.borderColor, or: d.borderColor)
        shadow = c.decode(.shadow, or: d.shadow)
        mirror = c.decode(.mirror, or: d.mirror)
        effects = c.decode(.effects, or: d.effects)
    }

    public var style: Style {
        Style(shape: shape, roundness: roundness, border: border, borderColor: borderColor, shadow: shadow)
    }

    /// Gap between a corner-snapped overlay and the frame edges.
    public static func margin(_ w: Double) -> Double { (w * 0.02).rounded() }

    public func overlaySize(w: Double, h: Double, camAspect: Double) -> (Double, Double) {
        let aspect = shape.isSquare ? 1 : max(camAspect, 0.1)
        let ow = (w * size).rounded().clamped(16, w)
        let oh = (ow / aspect).rounded().clamped(16, h)
        return (ow, oh)
    }

    /// The overlay's rectangle, always inside the frame.
    public func rect(w: Double, h: Double, camAspect: Double) -> Rect {
        let (ow, oh) = overlaySize(w: w, h: h, camAspect: camAspect)
        var x: Double, y: Double
        switch place {
        case .corner(let c):
            let m = Self.margin(w)
            x = c.isLeft ? m : w - m - ow
            y = c.isTop ? m : h - m - oh
        case .at(let cx, let cy):
            x = (cx * w - ow / 2).rounded()
            y = (cy * h - oh / 2).rounded()
        case .edge(let e):
            x = ((w - ow) / 2).rounded()
            y = e == .top ? 0 : h - oh
        }
        return Rect(x: x.clamped(0, max(0, w - ow)), y: y.clamped(0, max(0, h - oh)), w: ow, h: oh)
    }

    /// The corner whose snapped position is within `radius` (a fraction of
    /// the width) of the overlay's center, if any.
    public func snapCorner(w: Double, h: Double, camAspect: Double, radius: Double) -> Corner? {
        let r = rect(w: w, h: h, camAspect: camAspect)
        var best: (Corner, Double)?
        for k in Corner.allCases {
            var p = self
            p.place = .corner(k)
            let q = p.rect(w: w, h: h, camAspect: camAspect)
            let d = hypot(q.midX - r.midX, q.midY - r.midY)
            if d <= radius * w, d < (best?.1 ?? .infinity) { best = (k, d) }
        }
        return best?.0
    }

    /// The edge whose pinned position is within `radius` (a fraction of the
    /// width) of the overlay's center, on landscape frames only.
    public func snapEdge(w: Double, h: Double, camAspect: Double, radius: Double) -> Edge? {
        guard w > h else { return nil }
        let r = rect(w: w, h: h, camAspect: camAspect)
        var best: (Edge, Double)?
        for e in Edge.allCases {
            var p = self
            p.place = .edge(e)
            let q = p.rect(w: w, h: h, camAspect: camAspect)
            let d = hypot(q.midX - r.midX, q.midY - r.midY)
            if d <= radius * w, d < (best?.1 ?? .infinity) { best = (e, d) }
        }
        return best?.0
    }
}

/// Gradient (or image) behind whatever doesn't cover the frame.
public struct Background: Codable, Hashable, Sendable {
    public var top: RGB
    public var bottom: RGB
    /// Corner radius of the inset screen, a share of the frame's short side.
    public var corner: Double = 0.016
    /// Shadow strength under the inset screen, 0-1.
    public var shadow: Double = 0.6
    /// Inset of the screen (a share of the shorter side) in Screen and
    /// Screen + Camera; 0 puts it edge to edge.
    public var inset: Double = 0
    public var imagePath: String?
    /// Blur of the image, a share of the shorter side (0-0.1).
    public var blur: Double = 0

    public init(top: RGB, bottom: RGB, inset: Double = 0, imagePath: String? = nil, blur: Double = 0) {
        self.top = top; self.bottom = bottom; self.inset = inset; self.imagePath = imagePath; self.blur = blur
    }

    enum CodingKeys: String, CodingKey { case top, bottom, corner, shadow, inset, imagePath, blur }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        top = try c.decode(RGB.self, forKey: .top)
        bottom = try c.decode(RGB.self, forKey: .bottom)
        let d = Background(top: top, bottom: bottom)
        corner = c.decode(.corner, or: d.corner)
        shadow = c.decode(.shadow, or: d.shadow)
        inset = c.decode(.inset, or: d.inset)
        imagePath = c.decode(.imagePath, or: nil)
        blur = c.decode(.blur, or: d.blur)
    }

    public static let defaultInset = 0.05

    public static let presets: [(String, Background)] = [
        ("Midnight", Background(top: RGB(hex: 0x1d1f2b), bottom: RGB(hex: 0x3b2f5e))),
        ("Graphite", Background(top: RGB(hex: 0x2c2c30), bottom: RGB(hex: 0x161618))),
        ("Ocean", Background(top: RGB(hex: 0x0f2027), bottom: RGB(hex: 0x2c5364))),
        ("Forest", Background(top: RGB(hex: 0x134e5e), bottom: RGB(hex: 0x71b280))),
        ("Sunset", Background(top: RGB(hex: 0xee9ca7), bottom: RGB(hex: 0xffdde1))),
        ("Peach", Background(top: RGB(hex: 0xff7e5f), bottom: RGB(hex: 0xfeb47b))),
        ("Paper", Background(top: RGB(hex: 0xf4f4f6), bottom: RGB(hex: 0xdcdde3))),
        ("Black", Background(top: .black, bottom: .black)),
    ]

    public static let `default` = presets[0].1

    public func sameLook(_ o: Background) -> Bool {
        top == o.top && bottom == o.bottom && imagePath == o.imagePath && blur == o.blur
    }
}

/// What a layer shows.
public enum Content: Codable, Hashable, Sendable {
    case screen
    case camera
    case color(RGB)
    case image(path: String)
    /// A movie file, looping (an overlay layer).
    case video(path: String)
    /// A live source other than the main screen and camera, by key
    /// (`camera:<device id>`, `display:<display id>`): live from the device,
    /// in the edit from the file it was recorded to.
    case feed(String)
    case text(String, color: RGB)
    /// The pointer, drawn from the recorded cursor images (by index).
    case cursor(Int)
    /// A ring around a click.
    case ripple

    public var isCamera: Bool { self == .camera }
}

/// How a source fills its box.
public enum Fit: String, Codable, Sendable {
    case cover, contain
}

/// A layer placed in output pixels.
public struct Placed: Hashable, Sendable {
    /// Stable identity across scene changes, so a layer glides from its old
    /// place to its new one.
    public var key: String
    public var content: Content
    public var rect: Rect
    public var fit: Fit
    public var style: Style
    public var mirror: Bool
    public var opacity: Double
    /// Picture filters (cameras).
    public var effects: CameraEffects?

    public init(key: String, content: Content, rect: Rect, fit: Fit = .contain, style: Style = Style(),
                mirror: Bool = false, opacity: Double = 1, effects: CameraEffects? = nil) {
        self.key = key; self.content = content; self.rect = rect; self.fit = fit
        self.style = style; self.mirror = mirror; self.opacity = opacity; self.effects = effects
    }
}

extension Placed {
    /// The source covers its box (cropped) rather than fitting inside it.
    public var covers: Bool { fit == .cover || style.shape.isSquare }

    /// Where a source of `sourceAspect` is drawn when the layer is at `r`:
    /// the box itself, or the part of it the source fits in.
    public func drawnRect(_ r: Rect, sourceAspect: Double) -> Rect {
        covers || sameAspect(sourceAspect, r.aspect) ? r : contain(sourceAspect, r)
    }

    /// The part of the source (0-1) shown when the layer is at `r`: cropped
    /// to cover the box around `focus`, then the screen's zoom inside that.
    /// The compositor samples it and the pointer overlay maps through it, so
    /// they always agree.
    public func visibleSource(_ r: Rect, sourceAspect: Double, zoom: ZoomView = .identity,
                              focus: Point = .center) -> Rect {
        // Only the screen follows the pointer; a camera stays centred on you.
        let center = content == .screen ? focus : .center
        let crop = covers ? coverCrop(sourceAspect: sourceAspect, boxAspect: r.aspect, center: center)
                          : Rect(x: 0, y: 0, w: 1, h: 1)
        return content == .screen ? subRect(crop, zoom.rect) : crop
    }
}

/// A resolved scene: what the compositor draws.
public struct Frame: Hashable, Sendable {
    public var background: Background
    public var layers: [Placed]

    public var usesScreen: Bool { layers.contains { $0.content == .screen } }
    public var usesCamera: Bool { layers.contains { $0.content == .camera } }

    /// The layer showing the screen, if any.
    public var screenLayer: Placed? { layers.first { $0.content == .screen } }
}

/// What a scene is resolved against.
public struct Env: Hashable, Sendable {
    public var w: Double
    public var h: Double
    public var screenAspect: Double
    public var camAspect: Double
    public var pip: PipSpec
    public var background: Background

    public init(w: Double, h: Double, screenAspect: Double, camAspect: Double = 16.0 / 9.0,
                pip: PipSpec = PipSpec(), background: Background = .default) {
        self.w = w; self.h = h; self.screenAspect = screenAspect; self.camAspect = camAspect
        self.pip = pip; self.background = background
    }
}

extension SceneTemplate {
    public func resolve(_ env: Env) -> Frame {
        let (w, h) = (env.w, env.h)
        let mn = min(w, h)
        let m = (mn * 0.035).rounded()
        let radius = (mn * env.background.corner.clamped(0, 0.1)).rounded()
        let shadow = env.background.shadow.clamped(0, 1)
        func rounded(_ r: Rect) -> Style { .rounded(radius, r.w, r.h, shadow: shadow) }
        let pip = env.pip
        let share = (pip.share ?? cameraShare).clamped(Self.cameraShares.lowerBound, Self.cameraShares.upperBound)
        let sa = max(env.screenAspect, 0.01)
        let full = Rect(x: 0, y: 0, w: w, h: h)

        func screen(_ r: Rect, _ s: Style) -> Placed {
            Placed(key: "screen", content: .screen, rect: r, fit: .contain, style: s)
        }
        func cam(_ r: Rect, _ fit: Fit, _ s: Style) -> Placed {
            Placed(key: "camera", content: .camera, rect: r, fit: fit, style: s, mirror: pip.mirror,
                   effects: pip.effects.isIdentity ? nil : pip.effects.normalized)
        }
        func camStyle(_ r: Rect) -> Style {
            if pip.effects.removeBackground { return Style() }
            var s = rounded(r)
            s.border = pip.border
            s.borderColor = pip.borderColor
            return s
        }
        func overlay() -> Placed {
            // Cut out of the background, you stand free: no frame, border or shadow box.
            let style = pip.effects.removeBackground ? Style() : pip.style
            return cam(pip.rect(w: w, h: h, camAspect: env.camAspect), .cover, style)
        }
        func mainScreen() -> Placed {
            let i = (mn * env.background.inset.clamped(0, 0.25)).rounded()
            if i < 1 { return screen(full, Style()) }
            let r = contain(sa, Rect(x: i, y: i, w: w - 2 * i, h: h - 2 * i))
            return screen(r, rounded(r))
        }

        let layers: [Placed]
        switch self {
        case .screen:
            layers = [mainScreen()]
        case .cam:
            layers = [cam(full, .cover, Style())]
        case .screenCam:
            layers = [mainScreen(), overlay()]
        case .presenter:
            let inset = (m * 1.5).rounded()
            let r = contain(sa, Rect(x: inset, y: inset, w: w - 2 * inset, h: h - 2 * inset))
            layers = [screen(r, rounded(r)), overlay()]
        case .vertical where h > w:
            // Shorts: the screen edge to edge on top, cropped to follow the
            // pointer, the camera below.
            let top = (h * (1 - share)).rounded()
            layers = [Placed(key: "screen", content: .screen, rect: Rect(x: 0, y: 0, w: w, h: top), fit: .cover),
                      cam(Rect(x: 0, y: top, w: w, h: h - top), .cover, Style())]
        case .sideBySide, .camScreen, .vertical:
            var (s, c) = sideBySideBoxes(w: w, h: h, m: m, sa: sa, vertical: self == .vertical,
                                         share: pip.share == nil ? nil : share)
            if self == .camScreen { (s, c) = swapPlaces(s, c) }
            layers = [screen(s, rounded(s)), cam(c, .cover, camStyle(c))]
        case .split:
            let half: (Rect, Rect)
            if w >= h {
                let hw = (w * (1 - share)).rounded()
                half = (Rect(x: 0, y: 0, w: hw, h: h), Rect(x: hw, y: 0, w: w - hw, h: h))
            } else {
                let hh = (h * (1 - share)).rounded()
                half = (Rect(x: 0, y: 0, w: w, h: hh), Rect(x: 0, y: hh, w: w, h: h - hh))
            }
            layers = [screen(contain(sa, half.0), Style()), cam(half.1, .cover, Style())]
        case .reaction:
            let bw = (w * (w >= h ? 0.42 : 0.8)).rounded()
            var r = contain(sa, Rect(x: w - m - bw, y: m, w: bw, h: h * 0.5))
            r = Rect(x: w - m - r.w, y: m, w: r.w, h: r.h)
            var style = rounded(r)
            style.border = pip.border
            style.borderColor = pip.borderColor
            layers = [cam(full, .cover, Style()), screen(r, style)]
        }
        return Frame(background: env.background, layers: layers)
    }
}

/// The two boxes of a two-piece layout: side by side on a landscape frame,
/// stacked on a portrait one, centered as a group.
/// `share` is the camera's part of the two, or nil for the usual sizes.
func sideBySideBoxes(w: Double, h: Double, m: Double, sa: Double, vertical: Bool, share: Double? = nil) -> (Rect, Rect) {
    if let share, w >= h {
        // As high as fits; the camera is as high as the screen.
        let hs = min((w - 3 * m) * (1 - share) / sa, h - 2 * m).rounded(.down)
        let ws = (hs * sa).rounded()
        let wc = min(ws * share / (1 - share), w - 3 * m - ws).rounded()
        let x0 = ((w - ws - wc - m) / 2).rounded()
        let y = ((h - hs) / 2).rounded()
        return (Rect(x: x0, y: y, w: ws, h: hs), Rect(x: x0 + ws + m, y: y, w: wc, h: hs))
    }
    if let share {
        let hc = ((h - 3 * m) * share).rounded()
        let hs = min((w - 2 * m) / sa, h - 3 * m - hc).rounded(.down)
        let ws = (hs * sa).rounded()
        let y0 = ((h - hs - hc - m) / 2).rounded()
        return (Rect(x: ((w - ws) / 2).rounded(), y: y0, w: ws, h: hs), Rect(x: m, y: y0 + hs + m, w: w - 2 * m, h: hc))
    }
    if w >= h {
        let camAspect = 0.75
        let hs = min((w - 3 * m) / (sa + camAspect), h - 2 * m).rounded(.down)
        let ws = (hs * sa).rounded()
        let wc = (w - 3 * m - ws).rounded().clamped(hs * 0.5, hs * 1.2).rounded()
        let x0 = ((w - ws - wc - m) / 2).rounded()
        let y = ((h - hs) / 2).rounded()
        return (Rect(x: x0, y: y, w: ws, h: hs), Rect(x: x0 + ws + m, y: y, w: wc, h: hs))
    } else if vertical {
        let hs = min((w / sa).rounded(), h * 0.55)
        let s = contain(sa, Rect(x: 0, y: 0, w: w, h: hs))
        return (s, Rect(x: 0, y: s.maxY, w: w, h: h - s.maxY))
    } else {
        let ws = w - 2 * m
        let hs = min((ws / sa).rounded(), (h - 3 * m) * 0.6)
        let s = contain(sa, Rect(x: m, y: m, w: ws, h: hs))
        let top = s.maxY + m
        return (s, Rect(x: m, y: top, w: ws, h: h - top - m))
    }
}

/// The same two boxes in each other's place, keeping the group's edges.
func swapPlaces(_ a: Rect, _ b: Rect) -> (Rect, Rect) {
    if abs(a.y - b.y) < 1 {
        let gap = b.x - a.maxX
        return (Rect(x: a.x + b.w + gap, y: a.y, w: a.w, h: a.h), Rect(x: a.x, y: b.y, w: b.w, h: b.h))
    } else {
        let gap = b.y - a.maxY
        return (Rect(x: a.x, y: a.y + b.h + gap, w: a.w, h: a.h), Rect(x: b.x, y: a.y, w: b.w, h: b.h))
    }
}

/// The output size for a canvas, from the source's size and the longest
/// side the user chose (even, for the encoder).
public func outputSize(canvas: Canvas, sourceW: Double, sourceH: Double, longSide: Int) -> (Int, Int) {
    let aspect = canvas.aspect ?? (sourceW / max(sourceH, 1))
    return evenSize(aspect: aspect, longSide: longSide)
}
