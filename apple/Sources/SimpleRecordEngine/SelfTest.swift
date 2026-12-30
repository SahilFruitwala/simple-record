@preconcurrency import AVFoundation
import CoreMedia
import Foundation
import Metal
import SimpleRecordKit
import VideoToolbox

/// Records made-up media (`SyntheticSource`) through the real recorder,
/// exports it through the real compositor, and reads both movies back to
/// check that picture and sound are complete and in step. Needs no screen,
/// microphone, camera or permission, so it runs on a build server.
public enum SelfTest {
    /// Raw frames keep their exact capture times, so sound and picture must
    /// match far closer than anyone could notice.
    static let rawLimit = 0.005
    /// An exported frame shows whatever was newest when it was drawn, so a
    /// flash can come up to a frame late on top of the raw limit.
    static let exportFPS = 60
    static let exportLimit = 1.0 / Double(exportFPS) + rawLimit
    /// Keeping the pitch at 2x smears a 20 ms beep over the stretcher's
    /// window; its loudest point still has to be this near.
    static let stretchedLimit = 0.1
    /// A case that takes longer than this has hung.
    static let hangSeconds = 240.0

    // MARK: Cases

    struct Case: Sendable {
        var name: String
        var summary: String
        var source = SyntheticSource.Options()
        /// Pause and resume at these times of the source.
        var pause: (from: Double, to: Double)?
        /// Cut a second out and play the end at 2x.
        var edit = false
        var codec = VideoCodec.hevc
        var container = SimpleRecordKit.Container.mov
    }

    static let cases: [Case] = [
        Case(name: "plain", summary: "screen, system audio and microphone"),
        {
            var c = Case(name: "camera", summary: "screen + camera layout, exported as H.264 in an MP4")
            c.source.cameraSize = (640, 360)
            c.codec = .h264
            c.container = .mp4
            return c
        }(),
        {
            var c = Case(name: "pause", summary: "a pause in the middle is cut out and nothing shifts")
            c.source.seconds = 4.8
            c.pause = (1.95, 3.05)
            return c
        }(),
        {
            var c = Case(name: "audio-gaps", summary: "every 50th audio buffer lost")
            c.source.dropAudioEvery = 50
            return c
        }(),
        {
            var c = Case(name: "late-mic", summary: "the microphone starts 2 s late")
            c.source.micStart = 2
            return c
        }(),
        {
            // More than AVAssetExportSession encodes at 60 fps.
            var c = Case(name: "large-h264", summary: "a 16:10 screen exported as H.264 larger than 1440p")
            c.source.screenSize = (2560, 1664)
            c.codec = .h264
            return c
        }(),
        {
            // By the last beep an uncorrected clock is 9.75 ms off.
            var c = Case(name: "drift", summary: "audio clock 1500 ppm fast")
            c.source.seconds = 6.8
            c.source.audioDriftPPM = 1500
            return c
        }(),
        {
            var c = Case(name: "edit", summary: "a cut and a clip at 2x")
            c.source.seconds = 5.8
            c.source.flashFrames = 2
            c.edit = true
            return c
        }(),
    ]

    /// The cases' names, and what each covers.
    public static var list: [(name: String, summary: String)] { cases.map { ($0.name, $0.summary) } }

    /// Runs the cases called `names` (all when empty) and says one line for
    /// each. The movies stay in `keep`, or are deleted when it's nil. True
    /// when nothing failed and at least one case ran to the end.
    public static func run(_ names: [String] = [], keep: URL? = nil,
                           say: @escaping @Sendable (String) -> Void) async -> Bool {
        let folder = keep ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("simplerecord-selftest-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            say("FAIL  folder  (\(describe(error)))")
            return false
        }
        defer { if keep == nil { try? FileManager.default.removeItem(at: folder) } }
        // Timers aren't put off while this runs.
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical],
                                                             reason: "Self-test")
        defer { ProcessInfo.processInfo.endActivity(activity) }

        var passed = 0, failed = 0, skipped = 0
        for c in cases where names.isEmpty || names.contains(c.name) {
            // Nothing can interrupt a stuck encoder or export, so say which
            // case it was and give up.
            let watchdog = DispatchWorkItem {
                say("FAIL  \(c.name)  (no result after \(Int(hangSeconds)) s)")
                exit(1)
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + hangSeconds, execute: watchdog)
            let r = await run(c, in: folder)
            watchdog.cancel()
            if !r.problems.isEmpty {
                failed += 1
                say("FAIL  \(c.name)  (\((r.problems + r.notes).joined(separator: "; ")))")
            } else if let why = r.skipped {
                skipped += 1
                say("SKIP  \(c.name)  (\(([why] + r.notes).joined(separator: "; ")))")
            } else {
                passed += 1
                say("PASS  \(c.name)  (\(r.notes.joined(separator: "; ")))")
            }
        }
        say("\(passed) passed, \(failed) failed, \(skipped) skipped")
        if passed == 0, failed == 0 { say("Nothing was checked, which counts as a failure") }
        return failed == 0 && passed > 0
    }

    // MARK: Running a case

    /// What a case found. Any problem fails it, whatever was skipped.
    private struct Report {
        var problems: [String] = []
        var notes: [String] = []
        /// Something this Mac can't do.
        var skipped: String?

        mutating func check(_ ok: Bool, _ problem: @autoclosure () -> String) {
            if !ok { problems.append(problem()) }
        }
    }

    private static func run(_ c: Case, in folder: URL) async -> Report {
        var report = Report()
        guard hasHEVCEncoder() else {
            report.skipped = "this Mac has no HEVC encoder"
            return report
        }
        do {
            let files = ProjectFiles.new(in: folder, name: c.name)
            let take = try await record(c, files: files)
            let flashes = try await checkRaw(c, take, files: files, &report)
            if let device = MTLCreateSystemDefaultDevice() {
                report.notes.append(device.name)
                try await checkExport(c, take, files: files, flashes: flashes, &report)
            } else {
                report.skipped = "no Metal device, so no export; only the recording was checked"
            }
        } catch {
            report.problems.append(describe(error))
        }
        return report
    }

    private static func describe(_ error: Error) -> String {
        let e = error as NSError
        return error is EngineError ? e.localizedDescription : "\(e.localizedDescription) [\(e.domain) \(e.code)]"
    }

    private static func ms(_ seconds: Double) -> String { String(format: "%+.1f ms", seconds * 1000) }

    /// Whether video can be encoded at all, in hardware or software: some
    /// virtual machines have neither.
    private static func hasHEVCEncoder() -> Bool {
        var session: VTCompressionSession?
        let status = VTCompressionSessionCreate(allocator: nil, width: 1280, height: 720, codecType: kCMVideoCodecType_HEVC,
                                                encoderSpecification: nil, imageBufferAttributes: nil,
                                                compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
                                                compressionSessionOut: &session)
        if let session { VTCompressionSessionInvalidate(session) }
        return status == noErr
    }

    // MARK: Recording

    /// A finished recording and where the source's times landed in it.
    private struct Take {
        let source: SyntheticSource
        /// The length the recorder reports.
        var duration: Double
        /// The source's zero in the recording.
        var origin: Double
        /// The pause in the source's time, and how much the recorder cut.
        var pause: (from: Double, to: Double)?
        var paused = 0.0

        /// Where the source's time `s` is in the recording; nil when that is
        /// in the pause or within `margin` of it.
        func recorded(_ s: Double, margin: Double = 0) -> Double? {
            guard let p = pause else { return origin + s }
            if s < p.from - margin { return origin + s }
            if s > p.to + margin { return origin + s - paused }
            return nil
        }

        /// The flashes that should be there, clear of the pause by more than
        /// a beep and the output latency.
        var flashes: [Double] {
            source.flashTimes.compactMap { recorded($0, margin: 0.1 + SyntheticSource.latency.seconds) }
        }
    }

    private static func record(_ c: Case, files: ProjectFiles) async throws -> Take {
        let source = SyntheticSource(c.source)
        // Like the app, start with the picture on screen now.
        let recorder = try RawRecorder(files: files, fps: c.source.fps, screenSize: c.source.screenSize,
                                       cameraSize: c.source.cameraSize, systemAudio: true, microphone: true,
                                       firstScreen: source.screenPicture(0), firstCamera: source.cameraPicture(0))
        source.onScreen = { recorder.screenFrame($0, at: $1) }
        source.onCamera = { recorder.cameraFrame($0, at: $1) }
        source.onAudio = { recorder.audio($0, kind: $1) }
        let zero = clockZero(recorder)
        let start = source.start().seconds
        var take = Take(source: source, duration: 0, origin: start - zero)
        if let p = c.pause {
            // Where the pause really falls depends on when this wakes up, so
            // note it rather than trust the plan.
            try await sleep(until: start + p.from)
            let from = RawRecorder.hostNow().seconds
            recorder.setPaused(true)
            try await sleep(until: start + p.to)
            recorder.setPaused(false)
            take.pause = (from - start, RawRecorder.hostNow().seconds - start)
            take.paused = clockZero(recorder) - zero
        }
        await source.finished()
        take.duration = try await recorder.finish()
        return take
    }

    private static func sleep(until host: Double) async throws {
        let ahead = host - RawRecorder.hostNow().seconds
        if ahead > 0 { try await Task.sleep(nanoseconds: UInt64(ahead * 1_000_000_000)) }
    }

    /// The host time at the recorder's time 0, later by what pauses cut. Its
    /// clock is read between two readings of the host's, again if something
    /// got in between.
    private static func clockZero(_ r: RawRecorder) -> Double {
        var best = (spread: Double.infinity, zero: 0.0)
        for _ in 0..<50 {
            let a = RawRecorder.hostNow().seconds, elapsed = r.elapsed, b = RawRecorder.hostNow().seconds
            if b - a < best.spread { best = (b - a, (a + b) / 2 - elapsed) }
            if best.spread < 0.00005 { break }
        }
        return best.zero
    }

    // MARK: Checking the recording

    /// Returns the flashes found, in the recording's time.
    private static func checkRaw(_ c: Case, _ take: Take, files: ProjectFiles, _ report: inout Report) async throws -> [Double] {
        let source = take.source
        report.check(source.failures == 0, "\(source.failures) source buffers couldn't be made")
        report.notes.append(String(format: "source at most %.0f ms late", source.worstLateness * 1000))

        let screen = try await Movie.read(files.screen)
        report.check(screen.playable, "screen.mov isn't playable")
        report.check(screen.videoTracks == 1 && screen.sounds.count == 2,
                     "screen.mov has \(screen.videoTracks) video and \(screen.sounds.count) audio tracks, not 1 and 2")
        let expectedLength = take.origin + c.source.seconds - take.paused
        report.check(take.duration > expectedLength - 0.05 && take.duration < expectedLength + 0.5,
                     String(format: "recorded %.2f s of %.2f s", take.duration, expectedLength))
        report.check(abs(screen.duration - take.duration) < 0.05,
                     String(format: "screen.mov is %.3f s, the recorder said %.3f s", screen.duration, take.duration))
        let flashes = checkFrames("screen", screen, c, take, &report)

        // Sound against the picture as recorded, and against the time both
        // were made: shifting the two together is wrong as well.
        var worst = 0.0
        for (i, sound) in screen.sounds.enumerated() {
            let name = i == 0 ? "system audio" : "mic"
            report.check(sound.ordered, "\(name) goes back in time")
            report.check(sound.peak > SyntheticSource.beepLevel / 2 && sound.peak < 0.99,
                         String(format: "%@ peaks at %.2f", name, sound.peak))
            let from = i == 0 ? 0 : c.source.micStart
            let expected = take.flashes.filter { $0 > take.origin + from }
            let onsets = sound.onsets()
            report.check(onsets.count == expected.count, "\(name) has \(onsets.count) beeps, not \(expected.count)")
            for e in expected {
                guard let beep = nearest(onsets, to: e, within: 0.25) else {
                    report.problems.append(String(format: "%@ has no beep at %.2f s", name, e))
                    continue
                }
                report.check(abs(beep - e) <= rawLimit, "\(name) is \(ms(beep - e))" + String(format: " off at %.2f s", e))
                guard let flash = nearest(flashes, to: e, within: 0.25) else { continue }
                let off = beep - flash
                if abs(off) > abs(worst) { worst = off }
                report.check(abs(off) <= rawLimit, "\(name) is \(ms(off)) from its flash" + String(format: " at %.2f s", e))
            }
        }
        report.notes.append("raw sound \(ms(worst)) at worst")

        if c.source.cameraSize != nil {
            let camera = try await Movie.read(files.camera)
            report.check(camera.playable, "camera.mov isn't playable")
            report.check(camera.videoTracks == 1 && camera.sounds.isEmpty, "camera.mov should be one video track")
            report.check(abs(camera.duration - take.duration) < 0.05,
                         String(format: "camera.mov is %.3f s, the recorder said %.3f s", camera.duration, take.duration))
            _ = checkFrames("camera", camera, c, take, &report)
        }
        return flashes
    }

    /// Checks a raw track's frames; returns its flashes.
    private static func checkFrames(_ name: String, _ movie: Movie, _ c: Case, _ take: Take,
                                    _ report: inout Report) -> [Double] {
        let period = 1 / Double(c.source.fps)
        let times = movie.frames.map(\.time)
        report.check(zip(times, times.dropFirst()).allSatisfy { $0 < $1 }, "\(name) frames go back in time")
        report.check((times.first ?? 1) < 0.02, "\(name) doesn't start with a picture")

        // The first picture is held until the source starts.
        let sent = (0..<take.source.frameCount).compactMap { take.recorded(Double($0) * period) }.count
        let kept = times.filter { $0 > take.origin - period / 2 }
        let missing = max(0, sent - kept.count)
        report.notes.append("\(name) \(kept.count)/\(sent) frames")
        // A busy virtual machine may lose the odd frame, but not a run.
        report.check(kept.count >= sent * 9 / 10, "\(name) lost \(missing) of \(sent) frames")
        report.check(kept.count <= sent + 3, "\(name) has \(kept.count - sent) frames too many")
        let gap = zip(kept, kept.dropFirst()).map { $1 - $0 }.max() ?? .infinity
        report.check(gap <= period * 4, String(format: "%@ stands still for %.0f ms", name, gap * 1000))

        // When a flash holds for several frames and one was lost just before
        // it, that may have been its first: it doesn't mark a time.
        let flashes = movie.flashes().filter { f in
            guard c.source.flashFrames > 1, let i = times.firstIndex(of: f), i > 0 else { return true }
            return times[i] - times[i - 1] < period * 1.5
        }
        let expected = take.flashes
        report.check(flashes.count >= max(2, expected.count - missing) && flashes.count <= expected.count,
                     "\(name) has \(flashes.count) flashes, not \(expected.count)")
        for f in flashes {
            guard let e = nearest(expected, to: f, within: 0.25) else {
                report.problems.append(String(format: "%@ has a stray flash at %.2f s", name, f))
                continue
            }
            report.check(abs(f - e) <= rawLimit, "\(name) flash is \(ms(f - e))" + String(format: " off at %.2f s", e))
        }
        return flashes
    }

    private static func nearest(_ list: [Double], to t: Double, within limit: Double) -> Double? {
        guard let n = list.min(by: { abs($0 - t) < abs($1 - t) }), abs(n - t) <= limit else { return nil }
        return n
    }

    // MARK: Checking the export

    /// Saves the project as a finished recording does, opens it as the
    /// editor does, and exports it.
    private static func checkExport(_ c: Case, _ take: Take, files: ProjectFiles, flashes: [Double],
                                    _ report: inout Report) async throws {
        let info = RecordingInfo(fps: c.source.fps, duration: take.duration, screenWidth: c.source.screenSize.0,
                                 screenHeight: c.source.screenSize.1, cameraWidth: c.source.cameraSize?.0,
                                 cameraHeight: c.source.cameraSize?.1, systemAudioTrack: 0, micTrack: 1)
        var look = Look()
        look.scene = c.source.cameraSize == nil ? .screen : .screenCam
        try files.save(EditProject(name: c.name, recording: info, look: look))
        var project = try files.load()
        if c.edit {
            // Recording time o+2 to o+3 goes, and from o+4 on it's twice as
            // fast; every flash is half a second from the nearest edge.
            let o = take.origin
            project.split(at: o + 2)
            project.split(at: o + 3)
            guard project.clips.count == 3 else { throw EngineError("Splitting gave \(project.clips.count) clips, not 3") }
            project.removeClip(project.clips[1].id)
            project.split(at: o + 3)
            guard project.clips.count == 3 else { throw EngineError("Splitting gave \(project.clips.count) clips, not 3") }
            project.setSpeed(2, for: project.clips[2].id)
            let expected = o + 3 + (take.duration - o - 4) / 2
            report.check(abs(project.duration - expected) < 0.001,
                         String(format: "the edit is %.3f s, not %.3f s", project.duration, expected))
            try files.save(project)
        }

        // A device that can't build the pipelines is a defect, not a limit.
        let compositor = Compositor(metal: try MetalContext())
        let box = ProjectRenderBox(ProjectRenderState(project: project, log: nil, cursors: nil, compositor: compositor))
        let url = files.exportURL(ext: c.container.rawValue)
        let options = ProjectExporter.Options(longSide: c.source.screenSize.0, fps: exportFPS, codec: c.codec,
                                              container: c.container)
        do {
            try await ProjectExporter.export(files: files, box: box, options: options, to: url) { _ in }
        } catch {
            throw EngineError("The export failed: \(describe(error))")
        }

        let size = ProjectComposition.renderSize(project, longSide: options.longSide)
        var cameraRegion: Movie.Region?
        if project.recording.hasCamera {
            // The middle half of the camera bubble.
            let r = project.look.pip.rect(w: Double(size.width), h: Double(size.height), camAspect: project.recording.cameraAspect)
            cameraRegion = Movie.Region(x: (r.x + r.w / 4) / Double(size.width), y: (r.y + r.h / 4) / Double(size.height),
                                        w: r.w / 2 / Double(size.width), h: r.h / 2 / Double(size.height))
        }
        let movie = try await Movie.read(url, region: cameraRegion)
        report.check(movie.playable, "the export isn't playable")
        report.check(movie.videoTracks == 1 && movie.sounds.count == 1,
                     "the export has \(movie.videoTracks) video and \(movie.sounds.count) audio tracks, not 1 and 1")
        report.check(movie.size == size, "the export is \(movie.size), not \(size)")
        report.check(abs(movie.duration - project.duration) < 0.1,
                     String(format: "the export is %.3f s, not %.3f s", movie.duration, project.duration))

        // Exports don't run in real time, so nothing excuses a lost frame.
        let period = 1 / Double(exportFPS)
        let times = movie.frames.map(\.time)
        let frames = Int((project.duration / period).rounded())
        report.check(abs(times.count - frames) <= 3, "the export has \(times.count) frames, not \(frames)")
        report.check(zip(times, times.dropFirst()).allSatisfy { $0 < $1 }, "exported frames go back in time")
        let gap = zip(times, times.dropFirst()).map { $1 - $0 }.max() ?? .infinity
        report.check(gap < period * 2, String(format: "the export stands still for %.0f ms", gap * 1000))

        guard let sound = movie.sounds.first else { return }
        report.check(sound.ordered, "exported sound goes back in time")
        let expected = flashes.filter { project.outputTime(at: $0) != nil }
        let found = movie.flashes()
        report.check(found.count == expected.count, "the export has \(found.count) flashes, not \(expected.count)")
        let onsets = sound.onsets()
        var worst = 0.0
        for raw in expected {
            guard let at = project.outputTime(at: raw) else { continue }
            guard let flash = nearest(found, to: at, within: 0.2) else {
                report.problems.append(String(format: "no exported flash at %.2f s", at))
                continue
            }
            report.check(abs(flash - at) <= exportLimit, "exported flash is \(ms(flash - at))" + String(format: " off at %.2f s", at))
            if let clip = project.clipIndex(at: at), project.clips[clip.index].speed != 1 {
                let beep = sound.loudest(from: at - 0.24, to: at + 0.24)
                report.check(beep.level > 0.05 && abs(beep.time - at) <= stretchedLimit,
                             String(format: "2x sound at %.2f s: loudest (%.2f) ", at, beep.level) + ms(beep.time - at) + " away")
                report.notes.append("2x sound \(ms(beep.time - at))")
                continue
            }
            guard let beep = nearest(onsets, to: at, within: 0.2) else {
                report.problems.append(String(format: "no exported beep at %.2f s", at))
                continue
            }
            let off = beep - flash
            if abs(off) > abs(worst) { worst = off }
            report.check(abs(off) <= exportLimit, "exported sound is \(ms(off)) from its flash" + String(format: " at %.2f s", at))
        }
        report.notes.append("exported sound \(ms(worst)) at worst")

        if cameraRegion != nil {
            // The camera is a mid gray over a darker screen: without it the
            // region would show the screen.
            let levels = movie.frames.map(\.region).sorted()
            let middle = levels.isEmpty ? 0 : levels[levels.count / 2]
            report.check(middle > 90 && middle < 150, String(format: "the camera isn't in the layout (level %.0f)", middle))
            let inBubble = movie.flashes(\.region)
            report.check(inBubble.count == found.count, "the camera flashes \(inBubble.count) times, the screen \(found.count)")
            for (a, b) in zip(inBubble, found) {
                report.check(abs(a - b) <= period * 1.5, "the camera is \(ms(a - b)) from the screen")
            }
        }
    }
}

// MARK: Reading movies back

/// A movie decoded in full: when each frame shows and how bright it is, and
/// every audio track's samples.
private struct Movie {
    /// Part of the picture, as fractions of it.
    struct Region {
        var x = 0.0, y = 0.0, w = 1.0, h = 1.0
    }

    struct Picture {
        var time: Double
        /// Mean brightness of the whole picture, 0-255.
        var level: Double
        /// And of the region asked for.
        var region: Double
    }

    struct Sound {
        static let rate = 48000.0
        /// The louder of the two channels, from time 0; silence where the
        /// track has nothing.
        var samples: [Float] = []
        /// No buffer started before the end of the last one.
        var ordered = true

        var peak: Float { samples.reduce(0) { max($0, abs($1)) } }

        /// When each beep starts: loud after at least 0.2 s of quiet, the
        /// rule scripts/synccheck.py uses.
        func onsets() -> [Double] {
            var out: [Double] = []
            var last = -Self.rate
            for (i, v) in samples.enumerated() where abs(v) > 0.1 {
                if Double(i) - last > 0.2 * Self.rate { out.append(Double(i) / Self.rate) }
                last = Double(i)
            }
            return out
        }

        func loudest(from: Double, to: Double) -> (time: Double, level: Float) {
            let a = max(0, Int(from * Self.rate)), b = min(samples.count, Int(to * Self.rate))
            var best = (time: from, level: Float(0))
            guard a < b else { return best }
            for i in a..<b where abs(samples[i]) > best.level {
                best = (Double(i) / Self.rate, abs(samples[i]))
            }
            return best
        }
    }

    var playable: Bool
    var duration: Double
    var videoTracks: Int
    var size: CGSize
    var frames: [Picture]
    var sounds: [Sound]

    /// The frames where the picture turns white, by synccheck.py's levels.
    func flashes(_ level: KeyPath<Picture, Double> = \.level) -> [Double] {
        var out: [Double] = []
        var before = 0.0
        for f in frames {
            let l = f[keyPath: level]
            if l > 180, before < 140 { out.append(f.time) }
            before = l
        }
        return out
    }

    static func read(_ url: URL, region: Region? = nil) async throws -> Movie {
        let asset = AVURLAsset(url: url)
        let playable = try await asset.load(.isPlayable)
        let duration = try await asset.load(.duration).seconds
        let video = try await asset.loadTracks(withMediaType: .video)
        let audio = try await asset.loadTracks(withMediaType: .audio)
        guard let picture = video.first else { throw EngineError("\(url.lastPathComponent) has no video") }
        let size = try await picture.load(.naturalSize)
        let frames = try readFrames(asset, picture, region: region ?? Region(), name: url.lastPathComponent)
        let sounds = try audio.map { try readSound(asset, $0, name: url.lastPathComponent) }
        return Movie(playable: playable, duration: duration, videoTracks: video.count, size: size, frames: frames,
                     sounds: sounds)
    }

    private static func readFrames(_ asset: AVAsset, _ track: AVAssetTrack, region: Region, name: String) throws -> [Picture] {
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw EngineError("Can't decode the picture of \(name)") }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? EngineError("Can't read \(name)") }
        var out: [Picture] = []
        var more = true
        while more {
            autoreleasepool {
                guard let sb = output.copyNextSampleBuffer() else { more = false; return }
                guard let pb = CMSampleBufferGetImageBuffer(sb) else { return }
                out.append(Picture(time: sb.presentationTimeStamp.seconds, level: brightness(pb, Region()),
                                   region: brightness(pb, region)))
            }
        }
        guard reader.status == .completed else {
            throw reader.error ?? EngineError("Reading the picture of \(name) stopped early")
        }
        return out
    }

    /// Mean of a grid of luma samples, stretched from video range to 0-255.
    private static func brightness(_ pb: CVPixelBuffer, _ r: Region) -> Double {
        guard CVPixelBufferLockBaseAddress(pb, .readOnly) == kCVReturnSuccess else { return 0 }
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(pb, 0) else { return 0 }
        let luma = base.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        let w = Double(CVPixelBufferGetWidth(pb)), h = Double(CVPixelBufferGetHeight(pb))
        let across = 64, down = 36
        var sum = 0
        for j in 0..<down {
            let v = (Double(j) + 0.5) / Double(down)
            let y = Int((r.y + r.h * v) * h)
            for i in 0..<across {
                let u = (Double(i) + 0.5) / Double(across)
                let x = Int((r.x + r.w * u) * w)
                sum += Int(luma[y * stride + x])
            }
        }
        return (Double(sum) / Double(across * down) - 16) * 255 / 219
    }

    /// The track as it plays: read through the audio mixer, which leaves out
    /// the encoder's lead-in and honours the track's start.
    private static func readSound(_ asset: AVAsset, _ track: AVAssetTrack, name: String) throws -> Sound {
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderAudioMixOutput(audioTracks: [track], audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: Sound.rate,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ])
        guard reader.canAdd(output) else { throw EngineError("Can't decode the sound of \(name)") }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? EngineError("Can't read the sound of \(name)") }
        var sound = Sound()
        var more = true
        while more {
            autoreleasepool {
                guard let sb = output.copyNextSampleBuffer() else { more = false; return }
                guard let data = CMSampleBufferGetDataBuffer(sb) else { return }
                var pcm = [Float](repeating: 0, count: CMBlockBufferGetDataLength(data) / 4)
                let bytes = pcm.count * 4
                let status = pcm.withUnsafeMutableBytes { p -> OSStatus in
                    guard let to = p.baseAddress else { return noErr }
                    return CMBlockBufferCopyDataBytes(data, atOffset: 0, dataLength: bytes, destination: to)
                }
                guard status == noErr else { return }
                // Placed by its timestamp, so a gap stays a gap.
                let at = Int((sb.presentationTimeStamp.seconds * Sound.rate).rounded())
                if !sound.samples.isEmpty, at < sound.samples.count - 1 { sound.ordered = false }
                if at > sound.samples.count {
                    sound.samples.append(contentsOf: repeatElement(0, count: at - sound.samples.count))
                }
                for i in 0..<(pcm.count / 2) where at + i >= sound.samples.count {
                    sound.samples.append(max(abs(pcm[i * 2]), abs(pcm[i * 2 + 1])))
                }
            }
        }
        guard reader.status == .completed else {
            throw reader.error ?? EngineError("Reading the sound of \(name) stopped early")
        }
        return sound
    }
}
