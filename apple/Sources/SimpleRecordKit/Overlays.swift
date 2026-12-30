import Foundation

/// A layer of your own drawn over the scene: a picture (logo, watermark),
/// a line of text (title, name, handle) or a block of colour. Placed in
/// fractions of the frame so it stays put whatever the frame size.
public struct OverlayLayer: Codable, Hashable, Identifiable, Sendable {
    public enum Kind: Codable, Hashable, Sendable {
        case image(path: String)
        case video(path: String)
        /// Another camera, live and recorded.
        case camera(id: String, name: String)
        /// Another display, live and recorded.
        case display(id: UInt32, name: String)
        /// A web page (chat, alerts, a dashboard), live and recorded.
        case web(url: String)
        case text(String, color: RGB)
        case color(RGB)
    }

    /// The live source this layer shows, if it's a camera or display.
    public var feedKey: String? {
        switch kind {
        case .camera(let id, _): "camera:\(id)"
        case .display(let id, _): "display:\(id)"
        case .web(let url): "web:\(url)"
        default: nil
        }
    }

    public var id = UUID()
    public var kind: Kind
    /// Top left and size, 0-1 of the frame.
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double
    public var opacity = 1.0
    /// 0-1 of the shorter side, like the camera bubble.
    public var roundness = 0.0
    public var shadow = 0.0
    public var hidden = false

    public init(kind: Kind, x: Double, y: Double, width: Double, height: Double) {
        self.kind = kind; self.x = x; self.y = y; self.width = width; self.height = height
    }

    enum CodingKeys: String, CodingKey { case id, kind, x, y, width, height, opacity, roundness, shadow, hidden }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.decode(.id, or: UUID())
        kind = try c.decode(Kind.self, forKey: .kind)
        x = try c.decode(Double.self, forKey: .x)
        y = try c.decode(Double.self, forKey: .y)
        width = try c.decode(Double.self, forKey: .width)
        height = try c.decode(Double.self, forKey: .height)
        opacity = c.decode(.opacity, or: 1)
        roundness = c.decode(.roundness, or: 0)
        shadow = c.decode(.shadow, or: 0)
        hidden = c.decode(.hidden, or: false)
    }

    public var label: String {
        switch kind {
        case .image(let path), .video(let path): URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
        case .camera(_, let name), .display(_, let name): name
        case .web(let url): URL(string: url)?.host ?? url
        case .text(let s, _): s.isEmpty ? "Text" : s
        case .color: "Colour"
        }
    }

    public var symbol: String {
        switch kind {
        case .image: "photo"
        case .video: "film"
        case .camera: "video"
        case .display: "display"
        case .web: "globe"
        case .text: "textformat"
        case .color: "square.fill"
        }
    }

    /// New layers start somewhere sensible.
    public static func newText() -> OverlayLayer {
        OverlayLayer(kind: .text("Your title", color: RGB(255, 255, 255)), x: 0.05, y: 0.82, width: 0.5, height: 0.1)
    }

    public static func newImage(_ path: String) -> OverlayLayer {
        OverlayLayer(kind: .image(path: path), x: 0.82, y: 0.05, width: 0.13, height: 0.13)
    }

    public static func newVideo(_ path: String) -> OverlayLayer {
        OverlayLayer(kind: .video(path: path), x: 0.7, y: 0.06, width: 0.25, height: 0.25)
    }

    public static func newCamera(id: String, name: String) -> OverlayLayer {
        var l = OverlayLayer(kind: .camera(id: id, name: name), x: 0.04, y: 0.06, width: 0.22, height: 0.22)
        l.roundness = 0.3
        l.shadow = 0.6
        return l
    }

    public static func newDisplay(id: UInt32, name: String) -> OverlayLayer {
        var l = OverlayLayer(kind: .display(id: id, name: name), x: 0.6, y: 0.55, width: 0.36, height: 0.36)
        l.roundness = 0.06
        l.shadow = 0.6
        return l
    }

    public static func newWeb(_ url: String) -> OverlayLayer {
        OverlayLayer(kind: .web(url: url), x: 0.62, y: 0.06, width: 0.34, height: 0.34)
    }

    /// The live sources this look's overlays show, by key.
    public static func feedKeys(_ overlays: [OverlayLayer]) -> [String] {
        var seen = Set<String>()
        return overlays.compactMap { l in
            guard !l.hidden, let k = l.feedKey, seen.insert(k).inserted else { return nil }
            return k
        }
    }

    /// Movie files this look's overlays play.
    public static func videoPaths(_ overlays: [OverlayLayer]) -> [String] {
        var seen = Set<String>()
        return overlays.compactMap { l in
            guard !l.hidden, case .video(let p) = l.kind, seen.insert(p).inserted else { return nil }
            return p
        }
    }

    public static func newColor() -> OverlayLayer {
        var l = OverlayLayer(kind: .color(RGB(20, 20, 24)), x: 0, y: 0.88, width: 1, height: 0.12)
        l.opacity = 0.8
        return l
    }

    var content: Content {
        switch kind {
        case .image(let path): .image(path: path)
        case .video(let path): .video(path: path)
        case .camera, .display, .web: .feed(feedKey ?? "")
        case .text(let s, let c): .text(s, color: c)
        case .color(let c): .color(c)
        }
    }

    /// Placed in a `w`x`h` frame.
    public func placed(w: Double, h: Double) -> Placed {
        let r = Rect(x: x * w, y: y * h, w: max(1, width * w), h: max(1, height * h))
        var style = Style()
        style.shape = roundness > 0 ? .rounded : .rect
        style.roundness = roundness
        style.shadow = shadow
        return Placed(key: "overlay-\(id.uuidString)", content: content, rect: r,
                      fit: { if case .color = kind { return .cover }; return .contain }(), style: style,
                      opacity: opacity)
    }

    /// Inside the frame and visible.
    public var normalized: OverlayLayer {
        var l = self
        l.width = l.width.clamped(0.02, 1)
        l.height = l.height.clamped(0.02, 1)
        l.x = l.x.clamped(-l.width + 0.02, 0.98)
        l.y = l.y.clamped(-l.height + 0.02, 0.98)
        l.opacity = l.opacity.clamped(0, 1)
        l.roundness = l.roundness.clamped(0, 1)
        l.shadow = l.shadow.clamped(0, 1)
        return l
    }
}

extension EditProject {
    /// Movie files the video layers of any of its scenes play.
    public var videoLayerPaths: [String] {
        OverlayLayer.videoPaths(look.overlays + sceneChanges.flatMap { $0.look?.overlays ?? [] })
    }
}

extension Frame {
    /// `overlays` drawn on top, in order.
    public func adding(_ overlays: [OverlayLayer], w: Double, h: Double) -> Frame {
        var f = self
        f.layers += overlays.filter { !$0.hidden }.map { $0.placed(w: w, h: h) }
        return f
    }
}
