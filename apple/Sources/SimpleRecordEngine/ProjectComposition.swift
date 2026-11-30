@preconcurrency import AVFoundation
import CoreMedia
import QuartzCore
import Foundation
import SimpleRecordKit

/// What the video compositor needs to draw an edited project: the project,
/// its precomputed motion and the pointer images. Swapped as a whole when
/// the edit changes, so a frame never sees half an edit.
public final class ProjectRenderState: @unchecked Sendable {
    public let project: EditProject
    public let motion: ProjectMotion
    let cursors: CursorTextures?
    let compositor: Compositor
    /// A layout change being shown as motion in the editor: the edit before
    /// it and when (host time) the change was made.
    let glide: (from: EditProject, start: CFTimeInterval)?

    public init(project: EditProject, log: EventLog?, cursors: CursorTextures?, compositor: Compositor,
                glideFrom: EditProject? = nil) {
        self.project = project
        glide = glideFrom.map { ($0, CACurrentMediaTime()) }
        self.motion = ProjectMotion(project: project, log: log)
        self.cursors = cursors
        self.compositor = compositor
    }
}

/// Holds the current render state; the editor replaces it on each edit.
public final class ProjectRenderBox: @unchecked Sendable {
    private let lock = NSLock()
    private var state: ProjectRenderState

    public init(_ state: ProjectRenderState) { self.state = state }

    public var current: ProjectRenderState {
        get { lock.lock(); defer { lock.unlock() }; return state }
        set { lock.lock(); state = newValue; lock.unlock() }
    }
}

/// One clip of the edit, as an instruction to the video compositor: which
/// tracks it reads, and how output time maps to recording time.
final class ClipInstruction: NSObject, AVVideoCompositionInstructionProtocol, @unchecked Sendable {
    let timeRange: CMTimeRange
    let enablePostProcessing = false
    let containsTweening = true
    let requiredSourceTrackIDs: [NSValue]?
    let passthroughTrackID = kCMPersistentTrackID_Invalid

    let screenTrack: CMPersistentTrackID
    let cameraTrack: CMPersistentTrackID?
    /// Video layers' tracks, by file path.
    let videoTracks: [String: CMPersistentTrackID]
    /// Recording time at the clip's start, and its speed.
    let sourceStart: Double
    let speed: Double
    let box: ProjectRenderBox

    init(timeRange: CMTimeRange, screenTrack: CMPersistentTrackID, cameraTrack: CMPersistentTrackID?,
         videoTracks: [String: CMPersistentTrackID] = [:], sourceStart: Double, speed: Double, box: ProjectRenderBox) {
        self.timeRange = timeRange
        self.screenTrack = screenTrack
        self.cameraTrack = cameraTrack
        self.videoTracks = videoTracks
        self.sourceStart = sourceStart
        self.speed = speed
        self.box = box
        requiredSourceTrackIDs = ([screenTrack] + (cameraTrack.map { [$0] } ?? []) + Array(videoTracks.values))
            .map { NSNumber(value: $0) }
    }

    func sourceTime(_ output: CMTime) -> Double {
        sourceStart + (output - timeRange.start).seconds * speed
    }
}

/// Draws each frame of an edited project with the Metal compositor. AVFoundation
/// calls it for playback, scrubbing and export alike, so the preview is the
/// export.
final class ProjectVideoCompositor: NSObject, AVVideoCompositing, @unchecked Sendable {
    var sourcePixelBufferAttributes: [String: any Sendable]? { MetalContext.bgraAttributes }
    var requiredPixelBufferAttributesForRenderContext: [String: any Sendable] { MetalContext.bgraAttributes }
    var supportsWideColorSourceFrames: Bool { false }

    func renderContextChanged(_ newRenderContext: AVVideoCompositionRenderContext) {}

    func startRequest(_ request: AVAsynchronousVideoCompositionRequest) {
        guard let ins = request.videoCompositionInstruction as? ClipInstruction,
              let out = request.renderContext.newPixelBuffer() else {
            request.finish(with: EngineError("Nothing to draw"))
            return
        }
        let state = ins.box.current
        let project = state.project
        let size = request.renderContext.size
        let fps = Double(project.recording.fps)
        let s = ins.sourceTime(request.compositionTime)
        let shutter = project.look.shutterFraction / fps * ins.speed
        var blend: (EditProject, Double)?
        if let g = state.glide {
            let k = (CACurrentMediaTime() - g.start) / sceneTransition
            if k < 1 { blend = (g.from, k) }
        }
        let snap = FrameDescriber.describe(project, motion: state.motion, at: s, shutter: shutter,
                                           width: Double(size.width), height: Double(size.height), blendFrom: blend)
        let filters = FrameFilters.shared
        let screen = request.sourceFrame(byTrackID: ins.screenTrack).map { filters.redact($0, regions: project.blurs(at: s)) }
        var camera = ins.cameraTrack.flatMap { request.sourceFrame(byTrackID: $0) }
        if let c = camera, project.look(at: s).pip.effects.removeBackground {
            camera = filters.cutOut(c) ?? c
        }
        let textures = FrameTextures(metal: state.compositor.metal,
                                     screen: screen,
                                     camera: camera,
                                     cursors: state.cursors,
                                     background: BackgroundImages.shared.texture(for: project.look.background,
                                                                                 aspect: Double(size.width / size.height)),
                                     videos: ins.videoTracks.compactMapValues { request.sourceFrame(byTrackID: $0) })
        let job = Unchecked((request, out))
        state.compositor.render(snap, textures: textures, into: out) {
            job.value.0.finish(withComposedVideoFrame: job.value.1)
        }
    }

    func cancelAllPendingVideoCompositionRequests() {}
}

/// An edited project as AVFoundation objects: the cuts and speed changes in
/// an `AVComposition` (video and sound together, so they stay in sync), and a
/// video composition that draws each frame with `ProjectVideoCompositor`.
public struct ProjectComposition: @unchecked Sendable {
    public let asset: AVComposition
    public let video: AVVideoComposition
    /// Track volumes.
    public let audioMix: AVAudioMix?

    /// The output size for `project` with its longest side `longSide`.
    public static func renderSize(_ project: EditProject, longSide: Int) -> CGSize {
        let r = project.recording
        let (w, h) = outputSize(canvas: project.look.canvas, sourceW: Double(r.screenWidth),
                                sourceH: Double(r.screenHeight), longSide: min(longSide, max(r.screenWidth, r.screenHeight)))
        return CGSize(width: w, height: h)
    }

    public static func make(files: ProjectFiles, box: ProjectRenderBox, renderSize: CGSize,
                            frameRate: Int) async throws -> ProjectComposition {
        let project = box.current.project
        let comp = AVMutableComposition()
        // A track only reads while its asset is alive: keep every asset
        // until the composition is built.
        var assets: [AVURLAsset] = []
        func open(_ url: URL) -> AVURLAsset {
            let a = AVURLAsset(url: url)
            assets.append(a)
            return a
        }
        defer { withExtendedLifetime(assets) {} }
        let screenAsset = open(files.screen)
        guard let screenVideo = try await screenAsset.loadTracks(withMediaType: .video).first else {
            throw EngineError("The screen recording is missing")
        }
        let screenTrack = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)!
        var sources: [(AVAssetTrack, AVMutableCompositionTrack)] = [(screenVideo, screenTrack)]
        var mixes: [AVMutableAudioMixInputParameters] = []
        let audio = project.audio
        let rec = project.recording
        for (i, recorded) in try await screenAsset.loadTracks(withMediaType: .audio).enumerated() {
            guard let t = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
                continue
            }
            var src = recorded
            // The cleaned-up microphone, when it's made and wanted.
            if i == rec.micTrack, audio.enhanceMic, FileManager.default.fileExists(atPath: files.enhancedMic.path),
               let enhanced = try await open(files.enhancedMic).loadTracks(withMediaType: .audio).first {
                src = enhanced
            }
            sources.append((src, t))
            let volume = i == rec.micTrack ? audio.micVolume : i == rec.systemAudioTrack ? audio.systemVolume : 1
            let p = AVMutableAudioMixInputParameters(track: t)
            p.setVolume(Float(volume.clamped(0, 2)), at: .zero)
            mixes.append(p)
        }
        var cameraTrack: AVMutableCompositionTrack?
        if project.recording.hasCamera, FileManager.default.fileExists(atPath: files.camera.path),
           let cam = try await open(files.camera).loadTracks(withMediaType: .video).first,
           let t = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) {
            cameraTrack = t
            sources.append((cam, t))
        }

        // Video layers: one looping track each, laid over the finished timeline below.
        var videoLayers: [(AVAssetTrack, AVMutableCompositionTrack, String)] = []
        for path in OverlayLayer.videoPaths(project.look.overlays) where FileManager.default.fileExists(atPath: path) {
            if let v = try await open(URL(fileURLWithPath: path)).loadTracks(withMediaType: .video).first,
               let t = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) {
                videoLayers.append((v, t, path))
            }
        }
        var videoTracks = Dictionary(uniqueKeysWithValues: videoLayers.map { ($0.2, $0.1.trackID) })
        // Extra cameras and displays recorded with the screen: cut like it.
        for (key, name) in project.recording.feeds ?? [:] {
            let url = files.folder.appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: url.path),
                  let v = try await open(url).loadTracks(withMediaType: .video).first,
                  let t = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
            else { continue }
            sources.append((v, t))
            videoTracks[key] = t.trackID
        }

        let timescale: CMTimeScale = 600
        func time(_ s: Double) -> CMTime { CMTime(seconds: s, preferredTimescale: timescale) }
        var at = CMTime.zero
        var instructions: [ClipInstruction] = []
        for clip in project.clips where clip.sourceDuration > 0.01 {
            let range = CMTimeRange(start: time(clip.start), end: time(clip.end))
            for (src, dst) in sources {
                let srcRange = try await src.load(.timeRange)
                let r = range.intersection(srcRange)
                guard !r.isEmpty else { continue }
                try dst.insertTimeRange(r, of: src, at: at + (r.start - range.start))
            }
            let scaled = time(clip.duration)
            if abs(clip.speed - 1) > 1e-3 {
                comp.scaleTimeRange(CMTimeRange(start: at, duration: range.duration), toDuration: scaled)
            }
            instructions.append(ClipInstruction(timeRange: CMTimeRange(start: at, duration: scaled),
                                                screenTrack: screenTrack.trackID, cameraTrack: cameraTrack?.trackID,
                                                videoTracks: videoTracks, sourceStart: clip.start, speed: clip.speed, box: box))
            at = at + scaled
        }

        for (src, dst, _) in videoLayers {
            let r = try await src.load(.timeRange)
            guard r.duration.seconds > 0.05 else { continue }
            var cursor = CMTime.zero
            while cursor < at {
                let n = min(r.duration, at - cursor)
                try dst.insertTimeRange(CMTimeRange(start: r.start, duration: n), of: src, at: cursor)
                cursor = cursor + n
            }
        }

        // Music under the whole edit: looped to fill it, faded out at the end.
        if let music = audio.music, FileManager.default.fileExists(atPath: music.path),
           let song = try await open(URL(fileURLWithPath: music.path)).loadTracks(withMediaType: .audio).first,
           let t = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
            let songRange = try await song.load(.timeRange)
            var cursor = CMTime.zero
            while cursor < at, songRange.duration.seconds > 0.1 {
                let n = min(songRange.duration, at - cursor)
                try t.insertTimeRange(CMTimeRange(start: songRange.start, duration: n), of: song, at: cursor)
                cursor = cursor + n
                if !music.loop { break }
            }
            let p = AVMutableAudioMixInputParameters(track: t)
            let v = Float(music.volume.clamped(0, 1))
            p.setVolume(v, at: .zero)
            let fade = min(music.fadeOut, at.seconds / 2)
            if fade > 0.05 {
                p.setVolumeRamp(fromStartVolume: v, toEndVolume: 0,
                                timeRange: CMTimeRange(start: at - time(fade), duration: time(fade)))
            }
            mixes.append(p)
        }

        let video = AVMutableVideoComposition()
        video.customVideoCompositorClass = ProjectVideoCompositor.self
        video.renderSize = renderSize
        video.frameDuration = CMTime(value: 1, timescale: CMTimeScale(frameRate))
        video.instructions = instructions
        let mix = AVMutableAudioMix()
        mix.inputParameters = mixes
        return ProjectComposition(asset: comp, video: video, audioMix: mix)
    }

    /// A player item showing the edit, with speed changes keeping the pitch.
    public func playerItem() -> AVPlayerItem {
        let item = AVPlayerItem(asset: asset)
        item.videoComposition = video
        item.audioMix = audioMix
        item.audioTimePitchAlgorithm = .spectral
        return item
    }
}

/// Exports an edited project to a movie, through the same composition the
/// editor plays.
public enum ProjectExporter {
    public struct Options: Sendable {
        public var longSide: Int
        public var fps: Int
        public var codec: VideoCodec
        public var container: Container

        public init(longSide: Int, fps: Int, codec: VideoCodec, container: Container) {
            self.longSide = longSide; self.fps = fps; self.codec = codec; self.container = container
        }
    }

    public static func export(files: ProjectFiles, box: ProjectRenderBox, options: Options, to url: URL,
                              progress: @escaping @Sendable (Double) -> Void) async throws {
        let size = ProjectComposition.renderSize(box.current.project, longSide: options.longSide)
        let comp = try await ProjectComposition.make(files: files, box: box, renderSize: size, frameRate: options.fps)
        let preset: String
        switch options.codec {
        case .hevc: preset = AVAssetExportPresetHEVCHighestQuality
        case .h264: preset = AVAssetExportPresetHighestQuality
        case .prores: preset = AVAssetExportPresetAppleProRes422LPCM
        }
        guard let session = AVAssetExportSession(asset: comp.asset, presetName: preset) else {
            throw EngineError("Can't export with \(options.codec.label)")
        }
        session.videoComposition = comp.video
        session.audioMix = comp.audioMix
        session.audioTimePitchAlgorithm = .spectral
        try? FileManager.default.removeItem(at: url)
        let type: AVFileType = options.codec == .prores || options.container == .mov ? .mov : .mp4

        let watcher = Task {
            for await state in session.states(updateInterval: 0.1) {
                if case .exporting(let p) = state { progress(p.fractionCompleted) }
            }
        }
        defer { watcher.cancel() }
        try await session.export(to: url, as: type)
        progress(1)
    }
}
