import CoreImage
import Foundation
import Metal
import QuartzCore
import SimpleRecordKit

/// Background pictures, scaled to cover the frame and blurred once, then
/// kept as textures: a blurred 4K background costs nothing per frame.
public final class BackgroundImages: @unchecked Sendable {
    public static let shared = BackgroundImages()

    private struct Key: Hashable {
        var path: String
        var blur: Double
        var aspect: Int
    }

    private let metal: MetalContext
    private let context: CIContext
    private let lock = NSLock()
    private var cache: [Key: MTLTexture] = [:]
    private var order: [Key] = []
    /// Pictures that couldn't be read, and when: tried again now and then
    /// (the disk may come back), not on every frame.
    private var missing: [Key: CFTimeInterval] = [:]
    /// Long side of the cached picture; the compositor scales it to the output.
    private let longSide = 2560

    public init(metal: MetalContext = .shared) {
        self.metal = metal
        context = CIContext(mtlDevice: metal.device, options: [.cacheIntermediates: false])
    }

    /// The picture of `bg` for a frame of `aspect` (width / height), or nil
    /// when it has none or it can't be read (the gradient shows instead).
    public func texture(for bg: Background, aspect: Double) -> SourceTexture? {
        guard let path = bg.imagePath else { return nil }
        let key = Key(path: path, blur: (bg.blur * 1000).rounded() / 1000, aspect: Int((aspect * 100).rounded()))
        lock.lock()
        if let t = cache[key] { lock.unlock(); return SourceTexture(t) }
        if let at = missing[key], CACurrentMediaTime() - at < 2 { lock.unlock(); return nil }
        lock.unlock()
        guard let t = render(path: path, blur: key.blur, aspect: aspect) else {
            lock.lock()
            missing[key] = CACurrentMediaTime()
            lock.unlock()
            return nil
        }
        lock.lock()
        missing[key] = nil
        if cache.updateValue(t, forKey: key) == nil { order.append(key) }
        if order.count > 4 { cache[order.removeFirst()] = nil }
        lock.unlock()
        return SourceTexture(t)
    }

    private func render(path: String, blur: Double, aspect: Double) -> MTLTexture? {
        guard let image = CIImage(contentsOf: URL(fileURLWithPath: path),
                                  options: [.applyOrientationProperty: true]), !image.extent.isEmpty else { return nil }
        let (w, h) = evenSize(aspect: aspect, longSide: longSide)
        let tw = CGFloat(w), th = CGFloat(h)
        let e = image.extent
        let s = max(tw / e.width, th / e.height)
        var img = image.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY).scaledBy(x: s, y: s))
        img = img.transformed(by: CGAffineTransform(translationX: (tw - e.width * s) / 2, y: (th - e.height * s) / 2))
        let frame = CGRect(x: 0, y: 0, width: tw, height: th)
        if blur > 0 {
            img = img.clampedToExtent().applyingGaussianBlur(sigma: blur * Double(min(tw, th)))
        }
        // CoreImage's origin is the bottom left; the texture's is the top left.
        img = img.cropped(to: frame).transformed(by: CGAffineTransform(scaleX: 1, y: -1).translatedBy(x: 0, y: -th))

        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
        d.usage = [.shaderRead, .shaderWrite, .renderTarget]
        guard let tex = metal.device.makeTexture(descriptor: d), let cb = metal.queue.makeCommandBuffer() else { return nil }
        context.render(img, to: tex, commandBuffer: cb, bounds: frame, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        cb.commit()
        cb.waitUntilCompleted()
        return tex
    }
}
