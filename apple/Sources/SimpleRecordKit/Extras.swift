import Foundation

/// A part of the screen hidden behind a blur for a stretch of the
/// recording: passwords, emails, notifications. In fractions of the
/// captured screen, so it follows zooms and moves with the screen.
public struct BlurRegion: Codable, Hashable, Identifiable, Sendable {
    public var id = UUID()
    /// Recording seconds.
    public var start: Double
    public var end: Double
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double
    /// 0-1: how strongly it's hidden.
    public var strength = 0.7

    public init(start: Double, end: Double, x: Double = 0.35, y: Double = 0.4, width: Double = 0.3, height: Double = 0.12) {
        self.start = start; self.end = end; self.x = x; self.y = y; self.width = width; self.height = height
    }

    enum CodingKeys: String, CodingKey { case id, start, end, x, y, width, height, strength }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.decode(.id, or: UUID())
        start = try c.decode(Double.self, forKey: .start)
        end = try c.decode(Double.self, forKey: .end)
        x = try c.decode(Double.self, forKey: .x)
        y = try c.decode(Double.self, forKey: .y)
        width = try c.decode(Double.self, forKey: .width)
        height = try c.decode(Double.self, forKey: .height)
        strength = c.decode(.strength, or: 0.7)
    }

    public func covers(_ s: Double) -> Bool { s >= start && s < end }

    public var normalized: BlurRegion {
        var b = self
        b.width = b.width.clamped(0.01, 1)
        b.height = b.height.clamped(0.01, 1)
        b.x = b.x.clamped(0, 1 - b.width)
        b.y = b.y.clamped(0, 1 - b.height)
        b.strength = b.strength.clamped(0, 1)
        if b.end < b.start + 0.1 { b.end = b.start + 0.1 }
        return b
    }
}

/// One line of captions, timed in recording seconds.
public struct Caption: Codable, Hashable, Identifiable, Sendable {
    public var id = UUID()
    public var start: Double
    public var end: Double
    public var text: String

    public init(start: Double, end: Double, text: String) {
        self.start = start; self.end = end; self.text = text
    }

    enum CodingKeys: String, CodingKey { case id, start, end, text }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.decode(.id, or: UUID())
        start = try c.decode(Double.self, forKey: .start)
        end = try c.decode(Double.self, forKey: .end)
        text = c.decode(.text, or: "")
    }
}

/// How captions are drawn.
public struct CaptionStyle: Codable, Hashable, Sendable {
    public var show = true
    /// Text height as a share of the frame height.
    public var size = 0.055
    /// Distance of the line's centre from the bottom, as a share of height.
    public var lift = 0.1
    public var color = RGB(255, 255, 255)
    /// Opacity of the dark band behind the text.
    public var band = 0.55

    public init() {}

    enum CodingKeys: String, CodingKey { case show, size, lift, color, band }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = CaptionStyle()
        show = c.decode(.show, or: d.show)
        size = c.decode(.size, or: d.size)
        lift = c.decode(.lift, or: d.lift)
        color = c.decode(.color, or: d.color)
        band = c.decode(.band, or: d.band)
    }
}

/// A word with its time, as speech recognition hands it back.
public struct TimedWord: Hashable, Sendable {
    public var text: String
    public var start: Double
    public var end: Double
    public init(_ text: String, start: Double, end: Double) { self.text = text; self.start = start; self.end = end }

    /// `heard` with the words of a newer result, which replaces it from
    /// where it begins: recognition starts afresh after a pause, so its last
    /// result may hold only the last phrase.
    public static func merging(_ heard: [TimedWord], with newer: [TimedWord]) -> [TimedWord] {
        guard let first = newer.first else { return heard }
        return heard.filter { $0.start < first.start - 0.01 } + newer
    }
}

extension Caption {
    /// Words grouped into readable lines: at most `maxWords` and about
    /// `maxChars`, broken at pauses longer than `pause` seconds or after a
    /// sentence ends.
    public static func lines(from words: [TimedWord], maxWords: Int = 8, maxChars: Int = 42,
                             pause: Double = 0.6) -> [Caption] {
        var out: [Caption] = []
        var line: [TimedWord] = []
        func flush() {
            guard let a = line.first, let b = line.last else { return }
            out.append(Caption(start: a.start, end: max(b.end, a.start + 0.5), text: line.map(\.text).joined(separator: " ")))
            line = []
        }
        for w in words {
            if let last = line.last {
                let chars = line.reduce(0) { $0 + $1.text.count + 1 } + w.text.count
                if w.start - last.end > pause || line.count >= maxWords || chars > maxChars
                    || last.text.last.map({ ".?!".contains($0) }) == true {
                    flush()
                }
            }
            line.append(w)
        }
        flush()
        // Hold each line until the next starts (up to a second), so text doesn't flicker.
        for i in out.indices.dropLast() {
            out[i].end = min(max(out[i].end, min(out[i + 1].start, out[i].end + 1)), out[i + 1].start)
        }
        return out
    }
}

/// A song or bed under the recording.
public struct MusicTrack: Codable, Hashable, Sendable {
    public var path: String
    /// 0-1.
    public var volume = 0.25
    public var loop = true
    /// Seconds of fade at the end of the edit.
    public var fadeOut = 2.0

    public init(path: String) { self.path = path }

    enum CodingKeys: String, CodingKey { case path, volume, loop, fadeOut }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        path = try c.decode(String.self, forKey: .path)
        volume = c.decode(.volume, or: 0.25)
        loop = c.decode(.loop, or: true)
        fadeOut = c.decode(.fadeOut, or: 2)
    }

    public var name: String { URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent }
}

extension EditProject {
    /// The caption showing at recording time `s`, if any.
    public func caption(at s: Double) -> Caption? {
        guard captionStyle.show else { return nil }
        return captions.first { s >= $0.start && s < $0.end }
    }

    /// The captions as SubRip subtitles for the edited video: what was cut
    /// is left out and the rest is timed in the output.
    public func subRip() -> String {
        func stamp(_ s: Double) -> String {
            let ms = Int((s * 1000).rounded())
            return String(format: "%02d:%02d:%02d,%03d", ms / 3_600_000, ms / 60_000 % 60, ms / 1000 % 60, ms % 1000)
        }
        var lines: [(start: Double, end: Double, text: String)] = []
        for c in captions.sorted(by: { $0.start < $1.start }) {
            let text = c.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, let span = outputSpan(from: c.start, to: c.end) else { continue }
            lines.append((span.start, span.end, text))
        }
        var out = ""
        for (i, l) in lines.enumerated() {
            // Long enough to read, but never over the next line.
            var end = max(l.end, l.start + 0.3)
            if i + 1 < lines.count { end = max(l.end, min(end, lines[i + 1].start)) }
            out += "\(i + 1)\n\(stamp(l.start)) --> \(stamp(end))\n\(l.text)\n\n"
        }
        return out
    }

    /// Blur regions on screen at recording time `s`.
    public func blurs(at s: Double) -> [BlurRegion] { blurRegions.filter { $0.covers(s) } }
}

extension Frame {
    /// A caption drawn as a band and a line of text over everything.
    public func adding(caption: Caption?, style: CaptionStyle, w: Double, h: Double) -> Frame {
        guard let caption, !caption.text.isEmpty else { return self }
        var f = self
        let th = (style.size * h).rounded()
        let cy = h * (1 - style.lift)
        let textRect = Rect(x: w * 0.08, y: cy - th / 2, w: w * 0.84, h: th)
        if style.band > 0 {
            // Sized to the text's likely width (bold system font, about 0.55 em a character).
            let est = min(w * 0.9, Double(caption.text.count) * th * 0.55 * 160 / 120 * 0.62 + th)
            let band = Rect(x: (w - est) / 2, y: cy - th * 0.8, w: est, h: th * 1.6)
            f.layers.append(Placed(key: "caption-band", content: .color(RGB(0, 0, 0)), rect: band, fit: .cover,
                                   style: Style(shape: .rounded, roundness: 0.5), opacity: style.band))
        }
        f.layers.append(Placed(key: "caption-text", content: .text(caption.text, color: style.color), rect: textRect,
                               fit: .contain))
        return f
    }
}

/// Frame times of a GIF, which counts in whole hundredths of a second: the
/// remainder is spread over the frames, so 15 fps doesn't run 5% fast.
public enum GIFTiming {
    /// Browsers play delays under 2 hundredths at a tenth of a second.
    public static let rates = 1...50

    /// How long frame `i` shows, in hundredths of a second.
    public static func delay(_ i: Int, fps: Int) -> Int {
        let fps = fps.clamped(rates.lowerBound, rates.upperBound)
        func at(_ n: Int) -> Int { (n * 100 + fps / 2) / fps }
        return at(i + 1) - at(i)
    }
}
