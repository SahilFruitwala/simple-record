import Foundation

// Announcements: a lower-third bar or a full-screen card shown over the
// scene for a while, sliding in and out. Ported from zerorec's announce.rs.

/// How long it takes to slide in (and out), in seconds.
public let announceAnimation = 0.45

public enum AnnounceStyle: String, Codable, CaseIterable, Identifiable, Sendable {
    /// A bar across the lower left, sliding in from the left.
    case lowerThird = "lower-third"
    /// The whole frame dimmed, the content centered on it, fading in.
    case centerStage = "center-stage"

    public var id: String { rawValue }
    public var label: String { self == .lowerThird ? "Lower third" : "Full screen" }
}

public enum AnnounceKind: String, Codable, CaseIterable, Identifiable, Sendable {
    /// A title and an optional second line.
    case text
    /// A picture (a logo, a sticker), with the text beside or under it.
    case image
    /// The time left (of `secs`) in big digits, with the title as its label.
    case countdown

    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .text: "Text"
        case .image: "Image"
        case .countdown: "Countdown"
        }
    }
}

public struct Announcement: Codable, Hashable, Sendable {
    public var style: AnnounceStyle = .lowerThird
    public var kind: AnnounceKind = .text
    public var title = ""
    /// A smaller second line (may be empty); not used by a countdown.
    public var subtitle = ""
    /// The picture's file, for `.image`.
    public var image = ""
    /// The bar's stripe and the full screen's underline.
    public var accent = RGB(255, 59, 92)
    /// Seconds to stay up, counted from when it starts sliding in; nil:
    /// until hidden. A countdown counts these down.
    public var secs: Double? = 5

    public init() {}

    enum CodingKeys: String, CodingKey { case style, kind, title, subtitle, image, accent, secs }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Announcement()
        style = c.decode(.style, or: d.style)
        kind = c.decode(.kind, or: d.kind)
        title = c.decode(.title, or: d.title)
        subtitle = c.decode(.subtitle, or: d.subtitle)
        image = c.decode(.image, or: d.image)
        accent = c.decode(.accent, or: d.accent)
        // No key is how "until hidden" is saved, not a missing setting.
        secs = try? c.decodeIfPresent(Double.self, forKey: .secs)
    }

    var hasImage: Bool { kind == .image && !image.trimmingCharacters(in: .whitespaces).isEmpty }

    /// Whether there is anything to show.
    public var isBlank: Bool {
        switch kind {
        case .text: title.trimmingCharacters(in: .whitespaces).isEmpty
        case .image: !hasImage && title.trimmingCharacters(in: .whitespaces).isEmpty
        case .countdown: secs == nil
        }
    }

    /// How far in (0-1) an announcement is at time `t`, given when it
    /// `start`ed and when it was told to `hideAt` (same clock); nil once it
    /// has slid out. It also ends by itself after `secs`.
    public static func progress(start: Double, hideAt: Double?, secs: Double?, t: Double) -> Double? {
        let end: Double? = switch (hideAt, secs) {
        case let (h?, s?): min(h, start + s)
        case let (h?, nil): h
        case let (nil, s?): start + s
        case (nil, nil): nil
        }
        let entering = ((t - start) / announceAnimation).clamped(0, 1)
        let leaving = end.map { 1 - ((t - $0) / announceAnimation).clamped(0, 1) } ?? 1
        if let e = end, t >= e + announceAnimation { return nil }
        return min(entering, leaving)
    }

    /// Seconds left as a clock: `0:05`, `12:00`.
    public static func clock(_ remaining: Double) -> String {
        let s = Int(max(0, remaining).rounded(.up))
        return "\(s / 60):" + String(format: "%02d", s % 60)
    }

    private struct Line { var s: String; var font: Double; var color: RGB }
    private static let white = RGB(255, 255, 255)
    private static let gray = RGB(185, 188, 200)

    private func lines(remaining: Double?, big: Bool) -> [Line] {
        let (titleF, subF, labelF, digitsF) = big ? (110.0, 44.0, 48.0, 260.0) : (52.0, 30.0, 30.0, 84.0)
        var v: [Line] = []
        func add(_ s: String, _ f: Double, _ c: RGB) {
            let t = s.trimmingCharacters(in: .whitespaces)
            if !t.isEmpty { v.append(Line(s: t, font: f, color: c)) }
        }
        if kind == .countdown {
            add(title, labelF, Self.gray)
            if let r = remaining { add(Self.clock(r), digitsF, Self.white) }
        } else {
            add(title, titleF, Self.white)
            add(subtitle, subF, Self.gray)
        }
        return v
    }

    /// A rough width of `s` in the bold face at `font` pixels. Text sits in
    /// the middle of its box, so a box about as wide as its text reads as
    /// left-aligned.
    private static func textWidth(_ s: String, _ font: Double) -> Double { Double(s.count) * font * 0.6 }

    /// The layers for a `w`x`h` frame when `p` (0-1) of the way in, bottom
    /// up, with `remaining` seconds left (for a countdown).
    public func layers(w: Double, h: Double, p: Double, remaining: Double?) -> [Placed] {
        let e = smoothstep(p)
        guard e > 0, !isBlank else { return [] }
        let u = h / 1080
        let img = hasImage
        var v: [Placed] = []
        func color(_ r: Rect, _ c: RGB, _ o: Double, _ key: String) -> Placed {
            Placed(key: "announce-\(key)", content: .color(c), rect: r, fit: .cover, opacity: o)
        }
        func picture(_ r: Rect) -> Placed {
            Placed(key: "announce-image", content: .image(path: image), rect: r, fit: .contain, opacity: e)
        }
        func text(_ r: Rect, _ l: Line, _ i: Int) -> Placed {
            Placed(key: "announce-text-\(i)", content: .text(l.s, color: l.color), rect: r, fit: .contain, opacity: e)
        }
        switch style {
        case .lowerThird:
            let ls = lines(remaining: remaining, big: false)
            let (pad, gap, stripe) = (22 * u, 6 * u, 22 * u)
            let heights = ls.map { $0.font / 0.8 * u }
            let contentH = heights.reduce(0, +) + gap * Double(max(heights.count - 1, 0))
            let barH = max(contentH + 2 * pad, img ? 120 * u : 0)
            let tagW = img ? barH : stripe
            let textW = ls.map { Self.textWidth($0.s, $0.font * u) }.max() ?? 0
            let bodyW = ls.isEmpty ? 0 : min(textW + 80 * u, w * 0.8 - tagW)
            let total = tagW + bodyW
            let x = (e - 1) * total
            let y = h * 0.93 - barH
            if bodyW > 0 { v.append(color(Rect(x: x, y: y, w: total, h: barH), RGB(16, 18, 22), 0.93 * e, "bar")) }
            v.append(color(Rect(x: x, y: y, w: tagW, h: barH), accent, e, "tag"))
            if img {
                let m = 10 * u
                v.append(picture(Rect(x: x + m, y: y + m, w: tagW - 2 * m, h: barH - 2 * m)))
            }
            var ty = y + (barH - contentH) / 2
            for (i, (l, hh)) in zip(ls, heights).enumerated() {
                v.append(text(Rect(x: x + tagW + 40 * u, y: ty, w: max(1, bodyW - 80 * u), h: hh), l, i))
                ty += hh + gap
            }
        case .centerStage:
            let ls = lines(remaining: remaining, big: true)
            let (gap, pic, barW, barT) = (14 * u, 280 * u, 220 * u, 8 * u)
            let heights = ls.map { $0.font / 0.8 * u }
            var contentH = heights.reduce(0, +) + gap * Double(max(heights.count - 1, 0))
            if img { contentH += pic + (ls.isEmpty ? 0 : 3 * gap) }
            if !ls.isEmpty || img { contentH += 3 * gap + barT }
            // Rises into place while it fades in.
            var y = (h - contentH) / 2 + (1 - e) * 60 * u
            v.append(color(Rect(x: 0, y: 0, w: w, h: h), RGB(6, 7, 11), 0.9 * e, "dim"))
            if img {
                v.append(picture(Rect(x: (w - pic) / 2, y: y, w: pic, h: pic)))
                y += pic + (ls.isEmpty ? 0 : 3 * gap)
            }
            for (i, (l, hh)) in zip(ls, heights).enumerated() {
                let tw = min(Self.textWidth(l.s, l.font * u), w * 0.9)
                v.append(text(Rect(x: (w - tw) / 2, y: y, w: tw, h: hh), l, i))
                y += hh + gap
            }
            if !ls.isEmpty || img {
                v.append(color(Rect(x: (w - barW) / 2, y: y + 2 * gap, w: barW, h: barT), accent, e, "underline"))
            }
        }
        return v
    }
}

/// An announcement as shown during a recording, in recording seconds, so
/// the editor and export play it back the same.
public struct ShownAnnouncement: Codable, Hashable, Identifiable, Sendable {
    public var id = UUID()
    public var announcement: Announcement
    public var start: Double
    public var hideAt: Double?

    public init(announcement: Announcement, start: Double, hideAt: Double? = nil) {
        self.announcement = announcement; self.start = start; self.hideAt = hideAt
    }

    enum CodingKeys: String, CodingKey { case id, announcement, start, hideAt }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.decode(.id, or: UUID())
        announcement = try c.decode(Announcement.self, forKey: .announcement)
        start = try c.decode(Double.self, forKey: .start)
        hideAt = try? c.decodeIfPresent(Double.self, forKey: .hideAt)
    }

    /// Its layers at recording time `s`, if it's up.
    public func layers(at s: Double, w: Double, h: Double) -> [Placed] {
        guard let p = Announcement.progress(start: start, hideAt: hideAt, secs: announcement.secs, t: s) else { return [] }
        let remaining = announcement.secs.map { start + $0 - s }
        return announcement.layers(w: w, h: h, p: p, remaining: remaining)
    }
}
