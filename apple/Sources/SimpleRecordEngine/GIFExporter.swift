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
        // What's edited while this runs doesn't leak in.
        let box = box.current.frozen()
        let project = box.current.project
        let fps = fps.clamped(GIFTiming.rates.lowerBound, GIFTiming.rates.upperBound)
        let size = ProjectComposition.renderSize(project, longSide: longSide)
        let comp = try await ProjectComposition.make(files: files, box: box, renderSize: size, frameRate: fps)
        let generator = AVAssetImageGenerator(asset: comp.asset)
        generator.videoComposition = comp.video
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        generator.maximumSize = size
        let count = max(1, Int((project.duration * Double(fps) - 1e-3).rounded(.up)))
        let times = (0..<count).map { CMTime(value: CMTimeValue($0), timescale: CMTimeScale(fps)) }

        try await WholeFile.write(to: url) { part in
            guard let dest = CGImageDestinationCreateWithURL(part as CFURL, UTType.gif.identifier as CFString, count, nil) else {
                throw EngineError("Can't write \(url.lastPathComponent)")
            }
            CGImageDestinationSetProperties(dest, [
                kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0],
            ] as CFDictionary)
            var done = 0
            // A frame that can't be drawn repeats the one before: leaving it
            // out would shorten the GIF.
            var last: CGImage?
            for await result in generator.images(for: times) {
                try Task.checkCancellation()
                last = (try? result.image) ?? last
                guard let image = last else { throw EngineError("Couldn't draw the first frame") }
                let delay = Double(GIFTiming.delay(done, fps: fps)) / 100
                CGImageDestinationAddImage(dest, image, [kCGImagePropertyGIFDictionary: [
                    kCGImagePropertyGIFDelayTime: delay,
                    kCGImagePropertyGIFUnclampedDelayTime: delay,
                ]] as CFDictionary)
                done += 1
                progress(Double(done) / Double(count))
            }
            try Task.checkCancellation()
            guard CGImageDestinationFinalize(dest) else { throw EngineError("Couldn't finish \(url.lastPathComponent)") }
        }
    }
}
