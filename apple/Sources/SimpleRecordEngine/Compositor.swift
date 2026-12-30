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
    var keyColor = SIMD4<Float>(0, 0, 0, 0)
    var keyParams = SIMD4<Float>(0, 0, 0, 0)
    var colorAdjust = SIMD4<Float>(0, 1, 1, 0)
}

struct BackgroundUniforms {
    var top: SIMD4<Float>
    var bottom: SIMD4<Float>
    var outputSize: SIMD2<Float>
    var hasImage: Int32
    var pad: Int32 = 0
    var imageUV: SIMD4<Float>
}

/// Draws a `RenderSnapshot` in one render pass: the background, then each
/// layer's shadow and the layer, with motion blur. A still layer costs one
/// tap per pixel. Knows nothing about where frames come from
/// (`TextureProvider`) or what the frame shows (`RenderSnapshot`).
public final class Compositor: @unchecked Sendable {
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

    /// Encodes the frame into `target`, scaled from the snapshot's size to
    /// the target's.
    public func encode(_ snap: RenderSnapshot, textures: TextureProvider, into target: MTLTexture,
                       commandBuffer: MTLCommandBuffer) {
        let backgroundImage = textures.backgroundImage
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let enc = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        enc.label = "Compose"
        let size = SIMD2<Float>(Float(target.width), Float(target.height))
        let scale = Double(target.width) / max(snap.width, 1)

        var bg = BackgroundUniforms(top: color(snap.background.top), bottom: color(snap.background.bottom),
                                    outputSize: size, hasImage: backgroundImage == nil ? 0 : 1,
                                    imageUV: SIMD4<Float>(0, 0, 1, 1))
        if let img = backgroundImage {
            bg.imageUV = v4(coverCrop(sourceAspect: img.aspect, boxAspect: Double(target.width) / Double(target.height)))
        }
        enc.setRenderPipelineState(metal.backgroundPipeline)
        enc.setVertexBytes(&bg, length: MemoryLayout<BackgroundUniforms>.stride, index: 0)
        enc.setFragmentBytes(&bg, length: MemoryLayout<BackgroundUniforms>.stride, index: 0)
        enc.setFragmentTexture(backgroundImage?.texture ?? dummy, index: 0)
        enc.setFragmentSamplerState(metal.linearSampler, index: 0)
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)

        enc.setRenderPipelineState(metal.layerPipeline)
        enc.setFragmentSamplerState(metal.linearSampler, index: 0)
        for layer in snap.layers {
            let source = textures.texture(for: layer.placed.content)
            guard var u = uniforms(layer, source: source, snap: snap, size: size, scale: scale) else { continue }
            enc.setFragmentTexture(source?.texture ?? dummy, index: 0)
            if layer.placed.style.shadow > 0 {
                u.pass = 1
                draw(enc, &u)
                u.pass = 0
            }
            draw(enc, &u)
        }
        enc.endEncoding()
    }

    private func draw(_ enc: MTLRenderCommandEncoder, _ u: inout LayerUniforms) {
        enc.setVertexBytes(&u, length: MemoryLayout<LayerUniforms>.stride, index: 0)
        enc.setFragmentBytes(&u, length: MemoryLayout<LayerUniforms>.stride, index: 0)
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
    }

    /// Renders into a pixel buffer and calls `done` when the GPU has
    /// finished (on a Metal thread).
    public func render(_ snap: RenderSnapshot, textures: TextureProvider, into pb: CVPixelBuffer,
                       done: @escaping @Sendable () -> Void) {
        compose(snap, textures: textures, into: pb) { _ in done() }
    }

    /// Like `render`, saying what went wrong when the frame couldn't be
    /// drawn: an export must stop then, not write a broken frame.
    public func compose(_ snap: RenderSnapshot, textures: TextureProvider, into pb: CVPixelBuffer,
                        finished: @escaping @Sendable (Error?) -> Void) {
        guard let target = metal.texture(pb), let cb = metal.queue.makeCommandBuffer() else {
            finished(EngineError("The graphics processor couldn't take a frame"))
            return
        }
        encode(snap, textures: textures, into: target.0, commandBuffer: cb)
        let keep = Unchecked((target.1, textures as AnyObject))
        cb.addCompletedHandler { cb in
            withExtendedLifetime(keep) {}
            finished(cb.error)
        }
        cb.commit()
    }

    private func uniforms(_ layer: LayerState, source: SourceTexture?, snap: RenderSnapshot,
                          size: SIMD2<Float>, scale: Double) -> LayerUniforms? {
        let p = layer.placed
        var rOpen = layer.rectOpen.scaled(scale, scale)
        var rClose = layer.rectClose.scaled(scale, scale)
        var uvOpen = Rect(x: 0, y: 0, w: 1, h: 1)
        var uvClose = uvOpen
        var content: Int32
        var fill = SIMD4<Float>(0, 0, 0, 1)

        switch p.content {
        case .screen, .camera, .video, .feed:
            guard let source else { return nil }
            content = 0
            let sa = source.aspect
            rOpen = p.drawnRect(rOpen, sourceAspect: sa)
            rClose = p.drawnRect(rClose, sourceAspect: sa)
            (uvOpen, uvClose) = snap.visibleSource(layer, open: rOpen, close: rClose, sourceAspect: sa)
        case .cursor:
            guard source != nil else { return nil }
            content = 3
        case .ripple:
            content = 2
        case .color(let c):
            content = 1
            fill = color(c)
        case .image, .text:
            guard let source else { return nil }
            content = 3
            // Pictures and text keep their shape inside the box.
            rOpen = p.drawnRect(rOpen, sourceAspect: source.aspect)
            rClose = p.drawnRect(rClose, sourceAspect: source.aspect)
        }

        let taps = Self.taps(rOpen, rClose, uvOpen, uvClose, opacity: abs(layer.opacityOpen - layer.opacityClose),
                             textured: content == 0, max: maxTaps)
        var footprint: Int32 = 1
        if let source, content == 0 || content == 3 {
            let ratio = max(uvClose.w * Double(source.width) / max(rClose.w, 1),
                            uvClose.h * Double(source.height) / max(rClose.h, 1))
            footprint = ratio < 1.2 ? 1 : Int32(Int(ratio.rounded(.up)).clamped(1, 4))
        }

        let style = p.style
        let unit = Double(size.y) / 1080 // borders are given at 1080p
        let blur = min(rClose.w, rClose.h) * 0.045
        var u = LayerUniforms(
            rectOpen: v4(rOpen), rectClose: v4(rClose), uvOpen: v4(uvOpen), uvClose: v4(uvClose),
            color: fill, borderColor: color(style.borderColor),
            shadowColor: SIMD4<Float>(0, 0, 0, Float(0.6 * style.shadow.clamped(0, 1))),
            outputSize: size, shadowOffset: SIMD2<Float>(0, Float(blur * 0.45)),
            sourceSize: SIMD2<Float>(Float(source?.width ?? 1), Float(source?.height ?? 1)),
            radiusFrac: Float(style.shape == .rect ? 0 : style.roundness),
            border: Float(style.border * unit),
            exponent: Float(squircleExponent(style.roundness)),
            shadowBlur: Float(blur),
            opacityOpen: Float(layer.opacityOpen), opacityClose: Float(layer.opacityClose),
            shape: style.shape.shaderIndex, content: content,
            mirror: p.mirror && p.content == .camera ? 1 : 0,
            taps: Int32(taps), pass: 0, footprint: footprint)
        if let e = p.effects, content == 0 {
            if e.chromaKey {
                u.keyColor = SIMD4<Float>(color(e.keyColor).x, color(e.keyColor).y, color(e.keyColor).z, 1)
                u.keyParams = SIMD4<Float>(Float(e.similarity), Float(e.smoothness), Float(e.spill), 0)
            }
            // `FrameFilters.cutOut` leaves premultiplied alpha.
            if e.removeBackground { u.keyParams.w = 1 }
            if e.correctsColor {
                u.colorAdjust = SIMD4<Float>(Float(e.brightness), Float(e.contrast), Float(e.saturation), 1)
            }
        }
        return u
    }

    /// Motion blur taps from how far anything moves in output pixels during
    /// the shutter: one per 1.25 px, none when still.
    static func taps(_ rOpen: Rect, _ rClose: Rect, _ uvOpen: Rect, _ uvClose: Rect, opacity: Double,
                     textured: Bool, max maxTaps: Int) -> Int {
        var travel = max(abs(rOpen.x - rClose.x), abs(rOpen.y - rClose.y),
                         abs(rOpen.maxX - rClose.maxX), abs(rOpen.maxY - rClose.maxY))
        if textured {
            for l in [(0.0, 0.0), (1.0, 1.0), (0.5, 0.5)] {
                let ax = uvOpen.x + l.0 * uvOpen.w, bx = uvClose.x + l.0 * uvClose.w
                let ay = uvOpen.y + l.1 * uvOpen.h, by = uvClose.y + l.1 * uvClose.h
                travel = max(travel, abs(ax - bx) / max(uvClose.w, 1e-6) * rClose.w,
                             abs(ay - by) / max(uvClose.h, 1e-6) * rClose.h)
            }
        }
        travel = max(travel, opacity * 8)
        return travel < 0.75 ? 1 : Int((travel / 1.25).rounded(.up)).clamped(2, maxTaps)
    }
}

func v4(_ r: Rect) -> SIMD4<Float> {
    SIMD4<Float>(Float(r.x), Float(r.y), Float(r.w), Float(r.h))
}

func color(_ c: RGB) -> SIMD4<Float> {
    SIMD4<Float>(Float(c.r) / 255, Float(c.g) / 255, Float(c.b) / 255, 1)
}
