import Foundation

/// Chrome drawn around the screen, made from shapes (no artwork): a macOS
/// window, a browser window, or a laptop.
public enum DeviceFrame: String, Codable, CaseIterable, Identifiable, Sendable {
    case none
    case window
    case browser
    case laptop

    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .none: "None"
        case .window: "Window"
        case .browser: "Browser"
        case .laptop: "Laptop"
        }
    }
    public var symbol: String {
        switch self {
        case .none: "rectangle"
        case .window: "macwindow"
        case .browser: "safari"
        case .laptop: "laptopcomputer"
        }
    }
}

extension Frame {
    /// The screen layer fitted inside `device` chrome, which takes the
    /// screen's place. Dark chrome for dark mode looks.
    public func wrapping(screenIn device: DeviceFrame, w: Double, h: Double) -> Frame {
        guard device != .none, let i = layers.firstIndex(where: { $0.content == .screen }) else { return self }
        var f = self
        let s = layers[i]
        let box = s.drawnRect(s.rect, sourceAspect: s.rect.aspect)
        let u = min(w, h) / 1080
        var chrome: [Placed] = []
        var screen = s
        func color(_ key: String, _ r: Rect, _ c: RGB, _ style: Style = Style(), _ o: Double = 1) -> Placed {
            Placed(key: "device-\(key)", content: .color(c), rect: r, fit: .cover, style: style, opacity: o)
        }
        switch device {
        case .none: return self
        case .window, .browser:
            let bar = ((device == .browser ? 46 : 32) * u).rounded()
            let radius = 12 * u
            let outer = box
            let body = Style(shape: .rounded, roundness: (radius / max(min(outer.w, outer.h) / 2, 1)).clamped(0, 1),
                             border: 1, borderColor: RGB(70, 72, 80), shadow: s.style.shadow > 0 ? s.style.shadow : 0.6)
            chrome.append(color("body", outer, RGB(36, 37, 42), body))
            let d = 12 * u, gap = 8 * u, y = outer.y + (min(bar, 32 * u) - d) / 2
            for (k, c) in [RGB(255, 95, 87), RGB(254, 188, 46), RGB(40, 200, 64)].enumerated() {
                chrome.append(color("light-\(k)", Rect(x: outer.x + 14 * u + Double(k) * (d + gap), y: y, w: d, h: d), c,
                                    Style(shape: .circle)))
            }
            if device == .browser {
                let pillH = 26 * u
                let pillW = min(outer.w * 0.5, 560 * u)
                chrome.append(color("address", Rect(x: outer.x + (outer.w - pillW) / 2, y: outer.y + (bar - pillH) / 2,
                                                   w: pillW, h: pillH), RGB(56, 58, 66), Style(shape: .pill)))
            }
            screen.rect = Rect(x: outer.x, y: outer.y + bar, w: outer.w, h: max(1, outer.h - bar))
            screen.fit = .cover
            // Round like the window so its bottom corners match.
            screen.style = Style(shape: .rounded, roundness: (radius / max(min(screen.rect.w, screen.rect.h) / 2, 1)).clamped(0, 1))
        case .laptop:
            let bezel = 14 * u
            let baseH = 18 * u
            let lid = Rect(x: box.x + box.w * 0.04, y: box.y, w: box.w * 0.92, h: box.h - baseH)
            let lidStyle = Style(shape: .rounded, roundness: (18 * u / max(min(lid.w, lid.h) / 2, 1)).clamped(0, 1),
                                 border: 2, borderColor: RGB(90, 92, 98), shadow: 0.6)
            chrome.append(color("lid", lid, RGB(16, 16, 18), lidStyle))
            let base = Rect(x: box.x, y: lid.y + lid.h - 2 * u, w: box.w, h: baseH)
            chrome.append(color("base", base, RGB(168, 170, 176), Style(shape: .rounded, roundness: 0.5, shadow: 0.5)))
            chrome.append(color("notch", Rect(x: base.x + base.w * 0.43, y: base.y, w: base.w * 0.14, h: baseH * 0.35),
                                RGB(120, 122, 128), Style(shape: .rounded, roundness: 0.6)))
            screen.rect = Rect(x: lid.x + bezel, y: lid.y + bezel, w: lid.w - 2 * bezel, h: lid.h - 2 * bezel)
            screen.fit = .cover
            screen.style = Style(shape: .rounded, roundness: (4 * u / max(min(screen.rect.w, screen.rect.h) / 2, 1)).clamped(0, 1))
        }
        // Body behind the screen, buttons and address bar over it.
        let front = chrome.filter { $0.key.hasPrefix("device-light") || $0.key.hasPrefix("device-address") }
        let back = chrome.filter { c in !front.contains { $0.key == c.key } }
        f.layers.replaceSubrange(i...i, with: back + [screen] + front)
        return f
    }
}
