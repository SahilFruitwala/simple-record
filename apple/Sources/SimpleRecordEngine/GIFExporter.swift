@preconcurrency import AVFoundation
import Foundation
import ImageIO
import SimpleRecordKit
import UniformTypeIdentifiers

/// Exports an edited project as an animated GIF (looping), drawn by the
/// same composition as the video export.
public enum GIFExporter {
    public static func export(files: ProjectFiles, box: ProjectRenderBox, to url: URL, fps: Int = 15,
                              longSide: Int = 960, progress: @escaping @Sendable (Double) -> Void) async throws {
        let project = box.current.project
        let size = ProjectComposition.renderSize(project, longSide: longSide)
        let comp = try await ProjectComposition.make(files: files, box: box, renderSize: size, frameRate: fps)
        let generator = AVAssetImageGenerator(asset: comp.asset)
        generator.videoComposition = comp.video
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        generator.maximumSize = size

        let duration = project.duration
        let count = max(1, Int(duration * Double(fps)))
        try? FileManager.default.removeItem(at: url)
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.gif.identifier as CFString, count, nil) else {
            throw EngineError("Can't write \(url.lastPathComponent)")
        }
        CGImageDestinationSetProperties(dest, [
            kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0],
        ] as CFDictionary)
        let frameProps = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 1.0 / Double(fps)]] as CFDictionary

        let times = (0..<count).map { CMTime(seconds: Double($0) / Double(fps), preferredTimescale: 600) }
        var done = 0
        for await result in generator.images(for: times) {
            try Task.checkCancellation()
            if let image = try? result.image {
                CGImageDestinationAddImage(dest, image, frameProps)
            }
            done += 1
            progress(Double(done) / Double(count))
        }
        guard CGImageDestinationFinalize(dest) else { throw EngineError("Couldn't finish \(url.lastPathComponent)") }
    }
}
