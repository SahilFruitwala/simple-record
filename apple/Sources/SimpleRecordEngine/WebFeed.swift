import AppKit
import CoreMedia
import CoreVideo
import WebKit

/// A web page as a live source: loaded off screen and snapshotted about
/// ten times a second (a chat, an alert box, a dashboard).
@MainActor
final class WebFeed {
    private let web: WKWebView
    private var timer: Timer?
    private var busy = false
    private let deliver: (CVPixelBuffer, CMTime) -> Void
    private let size: CGSize
    private var pool: CVPixelBufferPool?
    private var poolSize = (0, 0)

    init(url: URL, size: CGSize = CGSize(width: 1280, height: 720), deliver: @escaping (CVPixelBuffer, CMTime) -> Void) {
        self.size = size
        self.deliver = deliver
        let config = WKWebViewConfiguration()
        config.mediaTypesRequiringUserActionForPlayback = []
        web = WKWebView(frame: CGRect(origin: .zero, size: size), configuration: config)
        web.setValue(false, forKey: "drawsBackground")
        web.load(URLRequest(url: url))
        let t = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.snap() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        web.stopLoading()
    }

    private func snap() {
        guard !busy else { return }
        busy = true
        let config = WKSnapshotConfiguration()
        config.afterScreenUpdates = false
        web.takeSnapshot(with: config) { [weak self] image, _ in
            guard let self else { return }
            self.busy = false
            guard let image, let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
                  let pb = self.buffer(cg) else { return }
            self.deliver(pb, CMClockGetTime(CMClockGetHostTimeClock()))
        }
    }

    private func buffer(_ image: CGImage) -> CVPixelBuffer? {
        let w = image.width & ~1, h = image.height & ~1
        guard w > 0, h > 0 else { return nil }
        if pool == nil || poolSize != (w, h) {
            poolSize = (w, h)
            let attrs: [CFString: Any] = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                                          kCVPixelBufferWidthKey: w, kCVPixelBufferHeightKey: h,
                                          kCVPixelBufferMetalCompatibilityKey: true,
                                          kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
            CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool)
        }
        guard let pool else { return nil }
        var pb: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb)
        guard let pb else { return nil }
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        let info = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let ctx = CGContext(data: CVPixelBufferGetBaseAddress(pb), width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: CVPixelBufferGetBytesPerRow(pb),
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: info) else { return nil }
        ctx.clear(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return pb
    }
}
