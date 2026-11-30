import CoreGraphics
import CoreVideo
import Foundation
import Metal

/// The GPU objects everything shares: one device, one queue, the compiled
/// pipelines and a texture cache that wraps IOSurface-backed pixel buffers
/// as Metal textures without copying them.
public final class MetalContext: @unchecked Sendable {
    public let device: MTLDevice
    public let queue: MTLCommandQueue
    let layerPipeline: MTLRenderPipelineState
    let backgroundPipeline: MTLRenderPipelineState
    let linearSampler: MTLSamplerState
    let textureCache: CVMetalTextureCache

    public static let shared: MetalContext = {
        do { return try MetalContext() } catch { fatalError("Metal isn't available: \(error)") }
    }()

    public init() throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw EngineError("This Mac has no Metal device")
        }
        self.device = device
        self.queue = queue
        queue.label = "SimpleRecord compositor"
        let options = MTLCompileOptions()
        options.mathMode = .fast
        let library = try device.makeLibrary(source: shaderSource, options: options)
        layerPipeline = try Self.pipeline(device, library, "layer_vertex", "layer_fragment", blend: true)
        backgroundPipeline = try Self.pipeline(device, library, "fullscreen_vertex", "background_fragment", blend: false)

        let sd = MTLSamplerDescriptor()
        sd.minFilter = .linear
        sd.magFilter = .linear
        sd.mipFilter = .linear
        sd.sAddressMode = .clampToEdge
        sd.tAddressMode = .clampToEdge
        guard let sampler = device.makeSamplerState(descriptor: sd) else { throw EngineError("No sampler") }
        linearSampler = sampler

        var cache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(nil, nil, device, nil, &cache)
        guard let cache else { throw EngineError("No Metal texture cache") }
        textureCache = cache
    }

    private static func pipeline(_ device: MTLDevice, _ library: MTLLibrary, _ vertex: String, _ fragment: String,
                                 blend: Bool) throws -> MTLRenderPipelineState {
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = library.makeFunction(name: vertex)
        d.fragmentFunction = library.makeFunction(name: fragment)
        let a = d.colorAttachments[0]!
        a.pixelFormat = .bgra8Unorm
        if blend {
            // Premultiplied alpha.
            a.isBlendingEnabled = true
            a.rgbBlendOperation = .add
            a.alphaBlendOperation = .add
            a.sourceRGBBlendFactor = .one
            a.sourceAlphaBlendFactor = .one
            a.destinationRGBBlendFactor = .oneMinusSourceAlpha
            a.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        }
        return try device.makeRenderPipelineState(descriptor: d)
    }

    /// A Metal view of a BGRA pixel buffer (no copy). Keep the returned
    /// `CVMetalTexture` alive until the GPU is done with the texture.
    public func texture(_ pb: CVPixelBuffer) -> (MTLTexture, CVMetalTexture)? {
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        var cv: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(nil, textureCache, pb, nil, .bgra8Unorm, w, h, 0, &cv)
        guard status == kCVReturnSuccess, let cv, let t = CVMetalTextureGetTexture(cv) else { return nil }
        return (t, cv)
    }

    /// A texture holding `image`, premultiplied (pointer images, pictures).
    public func texture(_ image: CGImage) -> MTLTexture? {
        let w = image.width, h = image.height
        guard w > 0, h > 0 else { return nil }
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        let info = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let ctx = CGContext(data: &pixels, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: info) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
        d.usage = .shaderRead
        guard let t = device.makeTexture(descriptor: d) else { return nil }
        t.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: pixels, bytesPerRow: w * 4)
        return t
    }

    /// A pool of IOSurface-backed BGRA buffers the GPU can render into and
    /// the hardware encoder can read.
    public func makePool(width: Int, height: Int, minimumCount: Int = 4) -> CVPixelBufferPool? {
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        let poolAttrs: [CFString: Any] = [kCVPixelBufferPoolMinimumBufferCountKey: minimumCount]
        var pool: CVPixelBufferPool?
        CVPixelBufferPoolCreate(nil, poolAttrs as CFDictionary, attrs as CFDictionary, &pool)
        return pool
    }

    /// Attributes for BGRA, Metal-compatible IOSurface buffers (readers,
    /// capture outputs, video compositors).
    public static let bgraAttributes: [String: any Sendable] = [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferMetalCompatibilityKey as String: true,
        kCVPixelBufferIOSurfacePropertiesKey as String: [String: any Sendable](),
    ]
}

public struct EngineError: LocalizedError, CustomStringConvertible {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
    public var description: String { message }
}
