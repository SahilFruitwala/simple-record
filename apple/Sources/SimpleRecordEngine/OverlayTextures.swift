import AppKit
import CoreText
import Foundation
import ImageIO
import Metal
import SimpleRecordKit

/// Pictures and text for overlay layers, made once and kept as textures.
/// Text is drawn large and scaled down by the compositor, so it stays sharp.
public final class OverlayTextures: @unchecked Sendable {
    public static let shared = OverlayTextures()

    private let metal: MetalContext
    private let lock = NSLock()
    private var cache: [Content: MTLTexture] = [:]
    private var missing: Set<Content> = []

    public init(metal: MetalContext = .shared) { self.metal = metal }

    public func texture(for content: Content) -> SourceTexture? {
        lock.lock()
        if let t = cache[content] { lock.unlock(); return SourceTexture(t, premultiplied: true) }
        if missing.contains(content) { lock.unlock(); return nil }
        lock.unlock()
        let image: CGImage? = switch content {
        case .image(let path): Self.picture(path)
        case .text(let s, let color): Self.text(s, color: color)
        default: nil
        }
        let t = image.flatMap { metal.texture($0) }
        lock.lock()
        if let t { cache[content] = t } else { missing.insert(content) }
        if cache.count > 32 { cache.removeAll() }
        lock.unlock()
        return t.map { SourceTexture($0, premultiplied: true) }
    }

    private static func picture(_ path: String) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil) else { return nil }
        let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                     kCGImageSourceThumbnailMaxPixelSize: 2048,
                                     kCGImageSourceCreateThumbnailWithTransform: true]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
    }

    /// One line of bold text on a transparent strip, 160 px tall.
    private static func text(_ s: String, color: RGB) -> CGImage? {
        let string = s.isEmpty ? " " : s
        let font = NSFont.systemFont(ofSize: 120, weight: .bold)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor(srgbRed: CGFloat(color.r) / 255, green: CGFloat(color.g) / 255,
                                      blue: CGFloat(color.b) / 255, alpha: 1),
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: attrs))
        let bounds = CTLineGetImageBounds(line, nil)
        let h = 160, w = max(16, Int(ceil(max(bounds.maxX, CTLineGetTypographicBounds(line, nil, nil, nil)))) + 16)
        let info = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: info) else { return nil }
        ctx.setShouldSmoothFonts(false)
        ctx.textPosition = CGPoint(x: 8, y: (Double(h) + font.descender - font.ascender) / 2 - font.descender)
        CTLineDraw(line, ctx)
        return ctx.makeImage()
    }
}
