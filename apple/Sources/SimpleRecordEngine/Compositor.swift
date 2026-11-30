import CoreVideo
import Foundation
import Metal
import SimpleRecordKit
import simd

/// Mirrors `LayerUniforms` in the shader (same order, same alignment).
struct LayerUniforms {
    var rectOpen: SIMD4<Float>
    var rectClose: SIMD4<Float>
    var uvOpen: SIMD4<Float>
    var uvClose: SIMD4<Float>
    var color: SIMD4<Float>
    var borderColor: SIMD4<Float>
    var shadowColor: SIMD4<Float>
    var outputSize: SIMD2<Float>
    var shadowOffset: SIMD2<Float>
    var sourceSize: SIMD2<Float>
    var radiusFrac: Float
    var border: Float
    var exponent: Float
    var shadowBlur: Float
    var opacityOpen: Float
    var opacityClose: Float
    var shape: Int32
    var content: Int32
    var mirror: Int32
    var taps: Int32
    var pass: Int32
    var footprint: Int32
}

struct BackgroundUniforms {
    var top: SIMD4<Float>
    var bottom: SIMD4<Float>
    var outputSize: SIMD2<Float>
    var hasImage: Int32
    var pad: Int32 = 0
    var imageUV: SIMD4<Float>
}

/// A source frame for one render: a texture and its size in pixels.
public struct SourceTexture {
    public var texture: MTLTexture
    public var width: Int
    public var height: Int

    public init(_ texture: MTLTexture) {
        self.texture = texture
        width = texture.width
        height = texture.height
    }

    public var aspect: Double { Double(width) / Double(max(height, 1)) }
}

/// Draws a `RenderSnapshot` into a texture in one render pass: the
/// background, then each layer's shadow and the layer itself, with motion
/// blur. Costs one tap per pixel for still layers.
public final class Compositor {
    public let metal: MetalContext
    private let dummy: MTLTexture
    /// Most taps per pixel for motion blur.
    public var maxTaps = 24

    public init(metal: MetalContext = .shared) {
        self.metal = metal
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 1, height: 1, mipmapped: false)
        d.usage = .shaderRead
        dummy = metal.device.makeTexture(descriptor: d)!
        var black: UInt32 = 0xff00_0000
        dummy.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &black, bytesPerRow: 4)
    }

    /// Encodes the frame into `target` on `commandBuffer`.
    public func encode(_ snap: RenderSnapshot, screen: SourceTexture?, camera: SourceTexture?,
                       background image: SourceTexture? = nil,
                       into target: MTLTexture, commandBuffer: MTLCommandBuffer, scale: Double = 1) {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let enc = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        enc.label = "Compose"
        let size = SIMD2<Float>(Float(target.width), Float(target.height))

        // Background.
        var bg = BackgroundUniforms(top: color(snap.background.top), bottom: color(snap.background.bottom),
                                    outputSize: size, hasImage: image == nil ? 0 : 1,
                                    imageUV: SIMD4<Float>(0, 0, 1, 1))
        if let image {
            let c = coverCrop(sourceAspect: image.aspect, boxAspect: Double(target.width) / Double(target.height))
            bg.imageUV = SIMD4<Float>(Float(c.x), Float(c.y), Float(c.w), Float(c.h))
        }
        enc.setRenderPipelineState(metal.backgroundPipeline)
        enc.setVertexBytes(&bg, length: MemoryLayout<BackgroundUniforms>.stride, index: 0)
        enc.setFragmentBytes(&bg, length: MemoryLayout<BackgroundUniforms>.stride, index: 0)
        enc.setFragmentTexture(image?.texture ?? dummy, index: 0)
        enc.setFragmentSamplerState(metal.linearSampler, index: 0)
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)

        enc.setRenderPipelineState(metal.layerPipeline)
        enc.setFragmentSamplerState(metal.linearSampler, index: 0)
        let outH = Double(target.height)
        for layer in snap.layers {
            let source: SourceTexture?
            switch layer.placed.content {
            case .screen: source = screen
            case .camera: source = camera
            default: source = nil
            }
            guard var u = uniforms(layer, source: source, snap: snap, size: size, scale: scale, outH: outH) else { continue }
            enc.setFragmentTexture(source?.texture ?? dummy, index: 0)
            if layer.placed.style.shadow {
                u.pass = 1
                enc.setVertexBytes(&u, length: MemoryLayout<LayerUniforms>.stride, index: 0)
                enc.setFragmentBytes(&u, length: MemoryLayout<LayerUniforms>.stride, index: 0)
                enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                u.pass = 0
            }
            enc.setVertexBytes(&u, length: MemoryLayout<LayerUniforms>.stride, index: 0)
            enc.setFragmentBytes(&u, length: MemoryLayout<LayerUniforms>.stride, index: 0)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }
        enc.endEncoding()
    }

    /// `scale` maps the snapshot's pixels to the target's (a preview drawn
    /// smaller than the output).
    private func uniforms(_ layer: LayerState, source: SourceTexture?, snap: RenderSnapshot,
                          size: SIMD2<Float>, scale: Double, outH: Double) -> LayerUniforms? {
        let p = layer.placed
        var rOpen = layer.rectOpen.scaled(scale, scale)
        var rClose = layer.rectClose.scaled(scale, scale)
        var uvOpen = Rect(x: 0, y: 0, w: 1, h: 1)
        var uvClose = uvOpen
        var content: Int32 = 1
        var fill = SIMD4<Float>(0, 0, 0, 1)

        switch p.content {
        case .screen, .camera:
            guard let source else { return nil }
            content = 0
            let sa = source.aspect
            let cover = p.fit == .cover || p.style.shape.isSquare
            if cover {
                uvOpen = coverCrop(sourceAspect: sa, boxAspect: rOpen.aspect)
                uvClose = coverCrop(sourceAspect: sa, boxAspect: rClose.aspect)
            } else if !sameAspect(sa, rClose.aspect) {
                rOpen = contain(sa, rOpen)
                rClose = contain(sa, rClose)
            }
            if p.content == .screen {
                uvOpen = sub(uvOpen, snap.zoomOpen.rect)
                uvClose = sub(uvClose, snap.zoomClose.rect)
            }
        case .color(let c):
            fill = color(c)
        case .image, .text:
            // Phase 3.
            return nil
        }

        // Motion blur taps from how far anything moves in output pixels.
        var travel = max(abs(rOpen.x - rClose.x), abs(rOpen.y - rClose.y),
                         abs(rOpen.maxX - rClose.maxX), abs(rOpen.maxY - rClose.maxY))
        if content == 0 {
            for l in [(0.0, 0.0), (1.0, 1.0), (0.5, 0.5)] {
                let a = (uvOpen.x + l.0 * uvOpen.w, uvOpen.y + l.1 * uvOpen.h)
                let b = (uvClose.x + l.0 * uvClose.w, uvClose.y + l.1 * uvClose.h)
                let px = abs(a.0 - b.0) / max(uvClose.w, 1e-6) * rClose.w
                let py = abs(a.1 - b.1) / max(uvClose.h, 1e-6) * rClose.h
                travel = max(travel, px, py)
            }
        }
        travel = max(travel, abs(layer.opacityOpen - layer.opacityClose) * 8)
        let taps = travel < 0.75 ? 1 : Int((travel / 1.25).rounded(.up)).clamped(2, maxTaps)

        var footprint: Int32 = 1
        if let source, content == 0 {
            let ratio = max(uvClose.w * Double(source.width) / max(rClose.w, 1),
                            uvClose.h * Double(source.height) / max(rClose.h, 1))
            footprint = Int32(Int(ratio.rounded(.up)).clamped(1, 4))
            if ratio < 1.2 { footprint = 1 }
        }

        let style = p.style
        let unit = outH / 1080 // borders are given at 1080p
        let short = min(rClose.w, rClose.h)
        let blur = short * 0.045
        let border = style.border * unit
        let mirror = p.mirror && p.content == .camera
        return LayerUniforms(
            rectOpen: v4(rOpen), rectClose: v4(rClose), uvOpen: v4(uvOpen), uvClose: v4(uvClose),
            color: fill, borderColor: color(style.borderColor),
            shadowColor: SIMD4<Float>(0, 0, 0, 0.38),
            outputSize: size, shadowOffset: SIMD2<Float>(0, Float(blur * 0.45)),
            sourceSize: SIMD2<Float>(Float(source?.width ?? 1), Float(source?.height ?? 1)),
            radiusFrac: Float(style.shape == .rect ? 0 : style.roundness),
            border: Float(border),
            exponent: Float(squircleExponent(style.roundness)),
            shadowBlur: Float(blur),
            opacityOpen: Float(layer.opacityOpen), opacityClose: Float(layer.opacityClose),
            shape: style.shape.shaderIndex, content: content, mirror: mirror ? 1 : 0,
            taps: Int32(taps), pass: 0, footprint: footprint)
    }

    /// Draws `texture` over the whole of `target` (the preview).
    public func blit(_ texture: MTLTexture, into target: MTLTexture, commandBuffer: MTLCommandBuffer) {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let enc = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        enc.setRenderPipelineState(metal.blitPipeline)
        enc.setFragmentTexture(texture, index: 0)
        enc.setFragmentSamplerState(metal.linearSampler, index: 0)
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        enc.endEncoding()
    }
}

/// `inner` (0-1 of `outer`) in `outer`'s coordinates.
func sub(_ outer: Rect, _ inner: Rect) -> Rect {
    Rect(x: outer.x + inner.x * outer.w, y: outer.y + inner.y * outer.h, w: inner.w * outer.w, h: inner.h * outer.h)
}

func v4(_ r: Rect) -> SIMD4<Float> {
    SIMD4<Float>(Float(r.x), Float(r.y), Float(r.w), Float(r.h))
}

func color(_ c: RGB) -> SIMD4<Float> {
    SIMD4<Float>(Float(c.r) / 255, Float(c.g) / 255, Float(c.b) / 255, 1)
}
