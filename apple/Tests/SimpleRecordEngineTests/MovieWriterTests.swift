import AVFoundation
import SimpleRecordKit
import XCTest
@testable import SimpleRecordEngine

final class MovieWriterTests: XCTestCase {
    /// Frames appended by hand come out as a playable movie of that length.
    func testWritesAPlayableMovie() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("writer-\(UUID().uuidString).mov")
        defer { try? FileManager.default.removeItem(at: url) }
        let w = try MovieWriter(url: url, width: 320, height: 240, fps: 30, codec: .h264, megabits: 2)
        w.start(at: .zero)
        for i in 0..<30 {
            var pb: CVPixelBuffer?
            CVPixelBufferCreate(nil, 320, 240, kCVPixelFormatType_32BGRA,
                                [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary, &pb)
            w.append(try XCTUnwrap(pb), at: CMTime(value: CMTimeValue(i), timescale: 30))
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        try await w.finish(at: CMTime(value: 30, timescale: 30))
        let asset = AVURLAsset(url: url)
        let seconds = try await asset.load(.duration).seconds
        XCTAssertEqual(seconds, 1, accuracy: 0.05)
        let playable = try await asset.load(.isPlayable)
        XCTAssertTrue(playable)
    }
}
