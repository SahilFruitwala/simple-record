import CoreImage
import CoreVideo
import Foundation
import Metal
import SimpleRecordKit
@preconcurrency import Vision

/// Per-frame picture work done before compositing, on the GPU through
/// CoreImage: hiding blur regions of the screen, and cutting a person out
/// of the camera. The raw recording is never changed; this runs on playback,
/// export and the live preview.
public final class FrameFilters: @unchecked Sendable {
    public static let shared = FrameFilters()

    private let context: CIContext
    private let lock = NSLock()
    private var pools: [String: CVPixelBufferPool] = [:]
    // The last camera frame cut out, so a 30 fps camera isn't segmented twice
    // for a 60 or 120 fps output.
    private var lastCamera: (input: CVPixelBuffer, output: CVPixelBuffer)?

    public init(metal: MetalContext = .shared) {
        // No colour management: these work on the pixels as they are, and
        // the compositor reads what comes out as it reads any other frame.
        // Converting would shift the whole screen while a blur is up.
        context = CIContext(mtlDevice: metal.device, options: [
            .cacheIntermediates: false, .name: "FrameFilters",
            .workingColorSpace: NSNull(), .outputColorSpace: NSNull(),
        ])
    }

    private func image(_ pb: CVPixelBuffer) -> CIImage {
        CIImage(cvPixelBuffer: pb, options: [.colorSpace: NSNull()])
    }

    // MARK: Blur regions

    /// `screen` with `regions` (fractions of it, top-left origin) blurred and
    /// pixelated, or `screen` itself when there are none.
    public func redact(_ screen: CVPixelBuffer, regions: [BlurRegion]) -> CVPixelBuffer {
        guard !regions.isEmpty else { return screen }
        let w = CGFloat(CVPixelBufferGetWidth(screen)), h = CGFloat(CVPixelBufferGetHeight(screen))
        let base = image(screen)
        var out = base
        for r in regions {
            // CoreImage's origin is the bottom left.
            let rect = CGRect(x: r.x * w, y: (1 - r.y - r.height) * h, width: r.width * w, height: r.height * h).integral
            let scale = max(4, CGFloat(r.strength) * min(w, h) * 0.03)
            let hidden = base.cropped(to: rect).clampedToExtent()
                .applyingFilter("CIPixellate", parameters: [kCIInputScaleKey: scale,
                                                           kCIInputCenterKey: CIVector(x: rect.midX, y: rect.midY)])
                .applyingGaussianBlur(sigma: Double(scale) * 0.6)
                .cropped(to: rect)
            out = hidden.composited(over: out)
        }
        return render(out, like: screen) ?? screen
    }

    // MARK: Person segmentation

    /// `camera` with everything but the person transparent (premultiplied),
    /// or nil when segmentation fails.
    public func cutOut(_ camera: CVPixelBuffer, quality: VNGeneratePersonSegmentationRequest.QualityLevel = .balanced)
        -> CVPixelBuffer? {
        lock.lock()
        if let last = lastCamera, last.input === camera { lock.unlock(); return last.output }
        lock.unlock()
        let request = VNGeneratePersonSegmentationRequest()
        request.qualityLevel = quality
        request.outputPixelFormat = kCVPixelFormatType_OneComponent8
        let handler = VNImageRequestHandler(cvPixelBuffer: camera, options: [:])
        guard (try? handler.perform([request])) != nil, let mask = request.results?.first?.pixelBuffer else { return nil }
        let src = image(camera)
        var m = image(mask)
        m = m.transformed(by: CGAffineTransform(scaleX: src.extent.width / m.extent.width,
                                                y: src.extent.height / m.extent.height))
            .applyingGaussianBlur(sigma: 1.5).cropped(to: src.extent)
        let cut = src.applyingFilter("CIBlendWithRedMask", parameters: [
            kCIInputBackgroundImageKey: CIImage(color: .clear).cropped(to: src.extent),
            kCIInputMaskImageKey: m,
        ])
        guard let out = render(cut, like: camera) else { return nil }
        lock.lock(); lastCamera = (camera, out); lock.unlock()
        return out
    }

    // MARK: Rendering

    private func render(_ image: CIImage, like source: CVPixelBuffer) -> CVPixelBuffer? {
        let w = CVPixelBufferGetWidth(source), h = CVPixelBufferGetHeight(source)
        guard let pool = pool(w, h) else { return nil }
        var out: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out)
        guard let out else { return nil }
        context.render(image, to: out, bounds: CGRect(x: 0, y: 0, width: w, height: h), colorSpace: nil)
        return out
    }

    private func pool(_ w: Int, _ h: Int) -> CVPixelBufferPool? {
        let key = "\(w)x\(h)"
        lock.lock(); defer { lock.unlock() }
        if let p = pools[key] { return p }
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: w, kCVPixelBufferHeightKey: h,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        var p: CVPixelBufferPool?
        CVPixelBufferPoolCreate(nil, [kCVPixelBufferPoolMinimumBufferCountKey: 4] as CFDictionary, attrs as CFDictionary, &p)
        if pools.count > 6 { pools.removeAll() }
        pools[key] = p
        return p
    }
}
