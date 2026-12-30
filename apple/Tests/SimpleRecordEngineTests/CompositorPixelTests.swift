import CoreVideo
import Metal
import SimpleRecordKit
import XCTest
@testable import SimpleRecordEngine

/// Frames drawn by the real compositor and read back pixel by pixel.
final class CompositorPixelTests: XCTestCase {
    private struct Pixel: Equatable {
        var r: Int, g: Int, b: Int
        init(_ r: Int, _ g: Int, _ b: Int) { self.r = r; self.g = g; self.b = b }
    }

    override func setUpWithError() throws {
        // Before anything touches `MetalContext.shared`, which needs one.
        try XCTSkipIf(MTLCreateSystemDefaultDevice() == nil, "No graphics processor")
    }

    // MARK: Buffers

    private func buffer(_ w: Int, _ h: Int, _ color: (Int, Int) -> Pixel) throws -> CVPixelBuffer {
        var made: CVPixelBuffer?
        CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_32BGRA, MetalContext.bgraAttributes as CFDictionary, &made)
        let pb = try XCTUnwrap(made)
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(pb)).assumingMemoryBound(to: UInt8.self)
        let row = CVPixelBufferGetBytesPerRow(pb)
        for y in 0..<h {
            for x in 0..<w {
                let c = color(x, y), p = base + y * row + x * 4
                p[0] = UInt8(c.b); p[1] = UInt8(c.g); p[2] = UInt8(c.r); p[3] = 255
            }
        }
        return pb
    }

    private func pixel(_ pb: CVPixelBuffer, _ x: Int, _ y: Int) throws -> Pixel {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(pb)).assumingMemoryBound(to: UInt8.self)
        let p = base + y * CVPixelBufferGetBytesPerRow(pb) + x * 4
        return Pixel(Int(p[2]), Int(p[1]), Int(p[0]))
    }

    private func assertPixel(_ p: Pixel, _ q: Pixel, within d: Int = 1, _ note: String = "",
                             file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(abs(p.r - q.r) <= d && abs(p.g - q.g) <= d && abs(p.b - q.b) <= d,
                      "\(p) isn't \(q) \(note)", file: file, line: line)
    }

    /// `layers` over a plain `background`, drawn 200x200.
    private func draw(_ layers: [Placed], background: RGB = RGB(0, 0, 255), screen: CVPixelBuffer? = nil,
                      camera: CVPixelBuffer? = nil) throws -> CVPixelBuffer {
        let snap = RenderSnapshot(width: 200, height: 200, background: Background(top: background, bottom: background),
                                  layers: layers.map { .still($0) })
        let out = try buffer(200, 200) { _, _ in Pixel(1, 2, 3) }
        let textures = FrameTextures(metal: .shared, screen: screen, camera: camera, cursors: nil)
        let drawn = expectation(description: "drawn")
        Compositor().compose(snap, textures: textures, into: out) { error in
            XCTAssertNil(error)
            drawn.fulfill()
        }
        wait(for: [drawn], timeout: 20)
        return out
    }

    private let full = Rect(x: 0, y: 0, w: 200, h: 200)

    // MARK: Colours

    func testColoursComeThroughUnchanged() throws {
        for c in [Pixel(128, 128, 128), Pixel(255, 0, 0), Pixel(0, 255, 0), Pixel(0, 0, 255), Pixel(16, 200, 90),
                  Pixel(0, 0, 0), Pixel(255, 255, 255)] {
            let screen = try buffer(200, 200) { _, _ in c }
            let out = try draw([Placed(key: "screen", content: .screen, rect: full, fit: .cover)], screen: screen)
            assertPixel(try pixel(out, 100, 100), c)
        }
    }

    func testBlurRegionsLeaveTheRestAlone() throws {
        // Grey with a sharp black and white pattern where the blur goes.
        let screen = try buffer(200, 200) { x, y in
            x < 100 ? Pixel(128, 64, 200) : (x / 2 + y / 2) % 2 == 0 ? Pixel(255, 255, 255) : Pixel(0, 0, 0)
        }
        let region = BlurRegion(start: 0, end: 1, x: 0.5, y: 0, width: 0.5, height: 1)
        let out = FrameFilters().redact(screen, regions: [region])
        XCTAssertFalse(out === screen, "nothing was blurred")
        assertPixel(try pixel(out, 40, 100), Pixel(128, 64, 200), "outside the region")
        // Black next to white before.
        let a = try pixel(out, 150, 100), b = try pixel(out, 152, 100)
        XCTAssertLessThan(abs(a.r - b.r), 60, "the pattern still shows")
    }

    // MARK: Shapes

    func testRoundedCornersShowTheBackground() throws {
        let screen = try buffer(200, 200) { _, _ in Pixel(255, 0, 0) }
        let layer = Placed(key: "screen", content: .screen, rect: full, fit: .cover,
                           style: Style(shape: .rounded, roundness: 0.5))
        let out = try draw([layer], screen: screen)
        for (x, y) in [(1, 1), (198, 1), (1, 198), (198, 198)] {
            assertPixel(try pixel(out, x, y), Pixel(0, 0, 255), "corner \(x), \(y)")
        }
        assertPixel(try pixel(out, 100, 1), Pixel(255, 0, 0), "edge")
        assertPixel(try pixel(out, 100, 100), Pixel(255, 0, 0), "middle")
    }

    /// The edge between a border and a see-through inside mixes the border
    /// with what's behind, with nothing dark in between.
    func testBordersHaveNoDarkFringe() throws {
        let ring = Placed(key: "ring", content: .ripple, rect: Rect(x: 20.3, y: 20.3, w: 159.4, h: 159.4),
                          style: Style(shape: .circle, roundness: 1, border: 80, borderColor: .white))
        let out = try draw([ring], background: RGB(255, 255, 255))
        for x in 0..<200 {
            assertPixel(try pixel(out, x, 100), Pixel(255, 255, 255), within: 2, "at \(x)")
        }
    }

    // MARK: Chroma key

    /// What a camera of one colour becomes over blue with the green keyed out.
    private func keyed(_ c: Pixel) throws -> Pixel {
        var e = CameraEffects()
        e.chromaKey = true
        let camera = try buffer(200, 200) { _, _ in c }
        let out = try draw([Placed(key: "camera", content: .camera, rect: full, fit: .cover, effects: e)], camera: camera)
        return try pixel(out, 100, 100)
    }

    func testGreenGoesWhateverItsBrightness() throws {
        for green in [Pixel(0, 255, 0), Pixel(26, 128, 26)] {
            assertPixel(try keyed(green), Pixel(0, 0, 255), "\(green)")
        }
    }

    func testEverythingElseStays() throws {
        for c in [Pixel(230, 179, 153), Pixel(128, 128, 128), Pixel(255, 255, 255), Pixel(0, 0, 0), Pixel(51, 77, 204)] {
            assertPixel(try keyed(c), c, within: 2)
        }
    }
}
