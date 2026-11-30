@preconcurrency import AVFoundation
import CoreMedia
import Foundation
import Metal
import SimpleRecordKit

/// Renders a smart-zoom recording with its zooms: the screen and camera kept
/// on their own are composed again into the recorded scene, the screen
/// following the zoom spring with motion blur, and the sound is copied from
/// the recording. Runs faster than real time.
public final class ZoomExporter: @unchecked Sendable {
    let metal: MetalContext
    let compositor: Compositor

    public init(metal: MetalContext = .shared) {
        self.metal = metal
        compositor = Compositor(metal: metal)
        compositor.maxTaps = 32
    }

    /// Reads BGRA frames from the first video track of `url`.
    final class FrameReader {
        let reader: AVAssetReader
        let output: AVAssetReaderTrackOutput
        let size: (Int, Int)
        var next: CMSampleBuffer?

        init(_ url: URL) async throws {
            let asset = AVURLAsset(url: url)
            guard let track = try await asset.loadTracks(withMediaType: .video).first else {
                throw EngineError("\(url.lastPathComponent) has no video")
            }
            let natural = try await track.load(.naturalSize)
            size = (Int(natural.width), Int(natural.height))
            reader = try AVAssetReader(asset: asset)
            output = AVAssetReaderTrackOutput(track: track, outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferMetalCompatibilityKey as String: true,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
            ])
            output.alwaysCopiesSampleData = false
            reader.add(output)
            guard reader.startReading() else { throw reader.error ?? EngineError("Can't read \(url.lastPathComponent)") }
        }

        func read() -> CMSampleBuffer? {
            if let n = next { next = nil; return n }
            return output.copyNextSampleBuffer()
        }

        /// The latest frame at or before `t` (keeps the one after for later).
        func frame(at t: CMTime, current: inout CVPixelBuffer?) {
            while let sb = read() {
                if sb.presentationTimeStamp > t { next = sb; return }
                if let pb = sb.imageBuffer { current = pb }
            }
        }
    }

    public func export(recording: URL, segments: [ZoomSegment], to output: URL,
                       progress: @escaping @Sendable (Double) -> Void) async throws {
        let dir = Project.directory(for: recording)
        let project = try Project.load(dir)
        let s = project.settings.normalized
        let fps = s.fps

        let screen = try await FrameReader(dir.appendingPathComponent(Project.screenFile))
        let cameraURL = dir.appendingPathComponent(Project.cameraFile)
        let camera = project.hasCamera && FileManager.default.fileExists(atPath: cameraURL.path)
            ? try await FrameReader(cameraURL) : nil

        // Sound, copied as it is.
        let recAsset = AVURLAsset(url: recording)
        let duration = try await recAsset.load(.duration).seconds
        let audioTracks = try await recAsset.loadTracks(withMediaType: .audio)
        let audioReader = try AVAssetReader(asset: recAsset)
        var audioOutputs: [AVAssetReaderTrackOutput] = []
        var hints: [CMFormatDescription] = []
        for t in audioTracks {
            guard let hint = try await t.load(.formatDescriptions).first else { continue }
            let o = AVAssetReaderTrackOutput(track: t, outputSettings: nil)
            if audioReader.canAdd(o) {
                audioReader.add(o)
                audioOutputs.append(o)
                hints.append(hint)
            }
        }
        if !audioOutputs.isEmpty { audioReader.startReading() }

        let writer = try MovieWriter(url: output, width: project.width, height: project.height, fps: fps,
                                     codec: s.codec, megabits: s.megabits, container: s.container,
                                     realTime: false, passthroughAudio: hints)
        writer.startSessionIfNeeded(at: .zero)

        var pending = [CMSampleBuffer?](repeating: nil, count: audioOutputs.count)
        var audioDone = [Bool](repeating: false, count: audioOutputs.count)
        // Feeds sound up to `limit`; true if anything went in.
        func pumpAudio(upTo limit: CMTime) -> Bool {
            var moved = false
            for i in audioOutputs.indices {
                while !audioDone[i], writer.isReady(track: i) {
                    if pending[i] == nil {
                        pending[i] = audioOutputs[i].copyNextSampleBuffer()
                        if pending[i] == nil { audioDone[i] = true; break }
                    }
                    guard let sb = pending[i], sb.presentationTimeStamp <= limit else { break }
                    writer.appendAudio(sb, track: i)
                    pending[i] = nil
                    moved = true
                }
            }
            return moved
        }

        // The scene as recorded; the zoom moves on its spring.
        let animator = SceneAnimator()
        let env = Env(w: Double(project.width), h: Double(project.height),
                      screenAspect: Double(screen.size.0) / Double(max(screen.size.1, 1)),
                      camAspect: camera.map { Double($0.size.0) / Double(max($0.size.1, 1)) } ?? 16.0 / 9.0,
                      pip: s.pip, background: s.background)
        var scene = s.scene
        if camera == nil { scene = .screen }
        animator.setFrame(scene.resolve(env), animate: false)
        animator.advance(to: 0)

        guard let pool = metal.makePool(width: project.width, height: project.height) else {
            throw EngineError("Out of video memory")
        }
        let shutter = s.shutterFraction / Double(fps)
        var first: CMTime?
        var cameraFrame: CVPixelBuffer?
        var frames = 0

        while let sb = screen.read() {
            try Task.checkCancellation()
            guard let screenPB = sb.imageBuffer else { continue }
            let pts = sb.presentationTimeStamp
            if first == nil { first = pts }
            let rel = pts - first!
            let t = rel.seconds

            animator.setZoom(SmartZoom.target(segments, at: t))
            animator.advance(to: t)
            let snap = animator.snapshot(shutter: shutter)
            camera?.frame(at: pts, current: &cameraFrame)

            var out: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out)
            guard let out, let target = metal.texture(out), let cb = metal.queue.makeCommandBuffer() else {
                throw EngineError("Out of video memory")
            }
            let st = metal.texture(screenPB)
            let ct = cameraFrame.flatMap { metal.texture($0) }
            compositor.encode(snap, screen: st.map { SourceTexture($0.0) }, camera: ct.map { SourceTexture($0.0) },
                              into: target.0, commandBuffer: cb)
            cb.commit()
            cb.waitUntilCompleted()
            withExtendedLifetime((st, ct, target)) {}

            _ = pumpAudio(upTo: rel + CMTime(seconds: 0.5, preferredTimescale: 600))
            while !writer.isReady(track: -1) {
                if !pumpAudio(upTo: rel + CMTime(seconds: 5, preferredTimescale: 600)) {
                    try await Task.sleep(nanoseconds: 1_000_000)
                }
            }
            writer.append(out, at: rel)
            frames += 1
            if frames % 10 == 0, duration > 0 { progress(min(t / duration, 1)) }
        }
        let end = writer.lastVideoTime + CMTime(value: 1, timescale: CMTimeScale(fps))
        writer.finishVideo()
        while audioDone.contains(false) {
            if !pumpAudio(upTo: .positiveInfinity) { try await Task.sleep(nanoseconds: 1_000_000) }
        }
        try await writer.finish(at: end)
        progress(1)
    }
}
