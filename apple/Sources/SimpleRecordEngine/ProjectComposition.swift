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

    /// `previous` is the state before an edit, whose motion is kept where
    /// the edit doesn't change it.
    public init(project: EditProject, log: EventLog?, cursors: CursorTextures?, compositor: Compositor,
                glideFrom: EditProject? = nil, previous: ProjectRenderState? = nil) {
        self.project = project
        glide = glideFrom.map { ($0, CACurrentMediaTime()) }
        self.motion = ProjectMotion(project: project, log: log, previous: previous?.motion)
        self.cursors = cursors
        self.compositor = compositor
    }

    private init(settling s: ProjectRenderState) {
        project = s.project
        motion = s.motion
        cursors = s.cursors
        compositor = s.compositor
        glide = nil
    }

    /// The same edit without the editor's glide, in a box of its own: an
    /// export draws this, whatever is edited while it runs.
    func frozen() -> ProjectRenderBox { ProjectRenderBox(ProjectRenderState(settling: self)) }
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
        let fps = Double(max(project.recording.fps, 1))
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
        if let c = camera, snap.layers.contains(where: { $0.placed.content == .camera && $0.placed.effects?.removeBackground == true }) {
            camera = filters.cutOut(c) ?? c
        }
        let textures = FrameTextures(metal: state.compositor.metal,
                                     screen: screen,
                                     camera: camera,
                                     cursors: state.cursors,
                                     background: BackgroundImages.shared.texture(for: snap.background,
                                                                                 aspect: Double(size.width / size.height)),
                                     videos: ins.videoTracks.compactMapValues { request.sourceFrame(byTrackID: $0) })
        let job = Unchecked((request, out))
        state.compositor.compose(snap, textures: textures, into: out) { error in
            if let error {
                job.value.0.finish(with: error)
            } else {
                job.value.0.finish(withComposedVideoFrame: job.value.1)
            }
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
        /// A recorded track, the part of it that holds anything, and where it goes.
        struct Source {
            let track: AVAssetTrack
            let range: CMTimeRange
            let target: AVMutableCompositionTrack
            let isVideo: Bool
        }
        var sources = [Source(track: screenVideo, range: try await screenVideo.load(.timeRange), target: screenTrack, isVideo: true)]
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
            sources.append(Source(track: src, range: try await src.load(.timeRange), target: t, isVideo: false))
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
            sources.append(Source(track: cam, range: try await cam.load(.timeRange), target: t, isVideo: true))
        }

        // Video layers: one looping track each, laid over the finished timeline below.
        var videoLayers: [(AVAssetTrack, AVMutableCompositionTrack, String)] = []
        for path in project.videoLayerPaths where FileManager.default.fileExists(atPath: path) {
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
            sources.append(Source(track: v, range: try await v.load(.timeRange), target: t, isVideo: true))
            videoTracks[key] = t.trackID
        }

        let timescale: CMTimeScale = 600
        func time(_ s: Double) -> CMTime { CMTime(seconds: s, preferredTimescale: timescale) }
        var at = CMTime.zero
        var parts: [(range: CMTimeRange, sourceStart: Double, speed: Double)] = []
        for clip in project.clips {
            let range = CMTimeRange(start: time(clip.start), end: time(clip.end))
            guard range.duration > .zero else { continue }
            // At normal speed exactly what was inserted: a tick more or less
            // would push the next clip's pictures off its sound.
            let scaled = abs(clip.speed - 1) > 1e-3
            let length = scaled ? CMTimeMaximum(time(clip.duration), CMTime(value: 1, timescale: timescale)) : range.duration
            /// Where a moment of the recording goes. Each piece is scaled on
            /// its own to whole ticks: scaling the clip in one go rounds the
            /// pieces to nanoseconds, and they can end after the last
            /// instruction, which makes the export fail.
            func place(_ t: CMTime) -> CMTime {
                guard scaled else { return at + (t - range.start) }
                let part = (t - range.start).seconds / range.duration.seconds
                return at + CMTime(value: CMTimeValue((part * Double(length.value)).rounded()), timescale: timescale)
            }
            for source in sources {
                let r = range.intersection(source.range)
                if !r.isEmpty, place(r.end) > place(r.start) {
                    let to = CMTimeRange(start: place(r.start), end: place(r.end))
                    try source.target.insertTimeRange(r, of: source.track, at: to.start)
                    if scaled { source.target.scaleTimeRange(CMTimeRange(start: to.start, duration: r.duration), toDuration: to.duration) }
                }
                // Only where the video ends first: CMTimeRange turns a
                // backwards range around.
                let from = CMTimeMaximum(source.range.end, range.start)
                if source.isVideo, from < range.end {
                    try Self.hold(source.track, source.range, over: CMTimeRange(start: place(from), end: at + length), in: source.target)
                }
            }
            parts.append((range: CMTimeRange(start: at, duration: length), sourceStart: range.start.seconds,
                          speed: range.duration.seconds / length.seconds))
            at = at + length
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
            // Where the music ends: with the edit, or before it for a song
            // that's shorter and doesn't loop.
            let fade = min(music.fadeOut, cursor.seconds / 2)
            if fade > 0.05 {
                p.setVolumeRamp(fromStartVolume: v, toEndVolume: 0,
                                timeRange: CMTimeRange(start: cursor - time(fade), duration: time(fade)))
            }
            mixes.append(p)
        }

        // A track nothing went into makes the export fail.
        var used = Set<CMPersistentTrackID>()
        for t in comp.tracks {
            if t.segments.contains(where: { !$0.isEmpty }) { used.insert(t.trackID) } else { comp.removeTrack(t) }
        }
        guard used.contains(screenTrack.trackID) else { throw EngineError("The screen recording is empty") }
        mixes.removeAll { !used.contains($0.trackID) }
        videoTracks = videoTracks.filter { used.contains($0.value) }
        let camera = cameraTrack.map(\.trackID).flatMap { used.contains($0) ? $0 : nil }
        let instructions = parts.map {
            ClipInstruction(timeRange: $0.range, screenTrack: screenTrack.trackID, cameraTrack: camera,
                            videoTracks: videoTracks, sourceStart: $0.sourceStart, speed: $0.speed, box: box)
        }

        let video = AVMutableVideoComposition()
        video.customVideoCompositorClass = ProjectVideoCompositor.self
        video.renderSize = renderSize
        video.frameDuration = CMTime(value: 1, timescale: CMTimeScale(frameRate))
        video.instructions = instructions
        // The recording's own colours, so nothing is converted on the way
        // through and the export says what it holds.
        video.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
        video.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        video.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
        let mix = AVMutableAudioMix()
        mix.inputParameters = mixes
        return ProjectComposition(asset: comp, video: video, audioMix: mix)
    }

    /// Keeps the last frame of a video up over `range` of the edit, where a
    /// clip runs past the video's end: the camera and extra feeds can stop a
    /// little before the screen, and without a frame the picture would go
    /// black.
    private static func hold(_ track: AVAssetTrack, _ have: CMTimeRange, over range: CMTimeRange,
                             in target: AVMutableCompositionTrack) throws {
        guard range.duration > .zero, have.duration > .zero else { return }
        // A sliver of the last frame, stretched.
        let sliver = CMTimeMinimum(CMTime(value: 2, timescale: 600), have.duration)
        try target.insertTimeRange(CMTimeRange(start: have.end - sliver, duration: sliver), of: track, at: range.start)
        target.scaleTimeRange(CMTimeRange(start: range.start, duration: sliver), toDuration: range.duration)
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

    /// Exports what `box` holds now to `url`, replacing a file there only
    /// once the new one is whole.
    public static func export(files: ProjectFiles, box: ProjectRenderBox, options: Options, to url: URL,
                              progress: @escaping @Sendable (Double) -> Void) async throws {
        let box = box.current.frozen()
        // Macs encode H.264 up to 4096 pixels wide.
        let longSide = options.codec == .h264 ? min(options.longSide, 4096) : options.longSide
        let size = ProjectComposition.renderSize(box.current.project, longSide: longSide)
        let comp = try await ProjectComposition.make(files: files, box: box, renderSize: size, frameRate: max(options.fps, 1))
        let type: AVFileType = options.codec == .prores || options.container == .mov ? .mov : .mp4
        if options.codec == .h264, LargeH264Exporter.isNeeded(size: size, fps: options.fps) {
            try await WholeFile.write(to: url) { part in
                try await LargeH264Exporter.export(comp, size: size, fps: options.fps, to: part, as: type, progress: progress)
            }
            progress(1)
            return
        }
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
        // Changing the speed of sound leaves up to an eighth of a second
        // over at the end, which would go on after the picture.
        session.timeRange = CMTimeRange(start: .zero, duration: try await comp.asset.load(.duration))

        let watcher = Task {
            for await state in session.states(updateInterval: 0.1) {
                if case .exporting(let p) = state { progress(p.fractionCompleted) }
            }
        }
        defer { watcher.cancel() }
        try await WholeFile.write(to: url) { part in
            try await session.export(to: part, as: type)
        }
        progress(1)
    }
}

/// Files that appear only when they're finished.
enum WholeFile {
    /// Has `make` write a hidden file next to `url`, then puts it in its
    /// place. When that fails or is cancelled nothing is left behind, and a
    /// file already at `url` stays as it was.
    static func write(to url: URL, _ make: (URL) async throws -> Void) async throws {
        let files = FileManager.default
        let name = ".\(url.deletingPathExtension().lastPathComponent).unfinished.\(url.pathExtension)"
        let part = url.deletingLastPathComponent().appendingPathComponent(name)
        try? files.removeItem(at: part) // left by a crash
        do {
            try await make(part)
            try Task.checkCancellation()
            if files.fileExists(atPath: url.path) {
                _ = try files.replaceItemAt(url, withItemAt: part)
            } else {
                try files.moveItem(at: part, to: url)
            }
        } catch {
            try? files.removeItem(at: part)
            throw error
        }
    }
}
