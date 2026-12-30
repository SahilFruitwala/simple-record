@preconcurrency import AVFoundation
import CoreMedia
import Foundation
import SimpleRecordKit

/// Writes a recording's raw tracks into a project package: the screen at
/// native resolution with system audio and the mic, and the camera, each
/// frame as it arrives (nothing is composed while recording, so recording
/// costs little more than encoding). Every track shares one clock: time 0
/// is the start and pauses are cut out.
///
/// Media is placed by when it was captured, on the writer's queue, so it may
/// arrive late or in the middle of a pause. A camera or feed that fails
/// never takes the screen recording with it: see `problem`.
final class RawRecorder: @unchecked Sendable {
    let files: ProjectFiles
    let fps: Int
    private let screen: MovieWriter
    private let camera: MovieWriter?
    /// Extra cameras and displays, by feed key.
    private let feeds: [String: MovieWriter]
    /// Feed key to file name in the package.
    let feedFiles: [String: String]
    private let queue = DispatchQueue(label: "record.write", qos: .userInitiated)
    let systemAudioTrack: Int?
    let micTrack: Int?
    /// The size of the pictures in `screen.mov` and `camera.mov`.
    let screenSize: (Int, Int)
    private let cameraSize: (Int, Int)?
    /// System audio is heard this long after it's captured: shift it later.
    private let outputLatency: Double
    private let clock: @Sendable () -> CMTime
    /// How long to wait for media captured just before the end.
    private let tail: Double
    /// Time 0 on the host clock.
    let start: CMTime

    private let lock = NSLock()
    // Under `lock`. Times are seconds since `start`, paused time included.
    private var pauses = PauseSpans()
    private var stopped: Double?
    private var screenError: Error?
    private var sideProblems: [String] = []
    private var lost: Set<String> = []

    // On `queue`.
    private var timer: DispatchSourceTimer?
    /// The newest frame of each source captured during the current pause.
    private var held: [String: CVPixelBuffer] = [:]
    /// Sound that isn't heard yet (output latency): a pause may still cut it.
    private var early: [Sound] = []
    private var failed: Set<String> = []
    /// `finish` has taken over the writers, which work from one place at a
    /// time: media that comes later is too late.
    private var handedOver = false

    private struct Sound {
        var pcm: PCMSamples
        var heard: Double
        var track: Int
        var end: Double { heard + pcm.seconds }
    }

    static func hostNow() -> CMTime { CMClockGetTime(CMClockGetHostTimeClock()) }

    init(files: ProjectFiles, fps: Int, screenSize: (Int, Int), cameraSize: (Int, Int)?, systemAudio: Bool,
         microphone: Bool, firstScreen: CVPixelBuffer?, firstCamera: CVPixelBuffer?,
         feedSizes: [String: (Int, Int)] = [:], quality: RecordingQuality = .high, codec: VideoCodec = .hevc,
         outputLatency: Double? = nil, tail: Double = 0.15, clock: @escaping @Sendable () -> CMTime = { RawRecorder.hostNow() }) throws {
        self.files = files
        self.fps = fps
        self.screenSize = screenSize
        self.cameraSize = cameraSize
        self.outputLatency = min(outputLatency ?? OutputLatency.seconds() ?? 0, 0.5)
        self.tail = tail
        self.clock = clock
        try files.create()
        var tracks: [MovieWriter.AudioTrack] = []
        systemAudioTrack = systemAudio ? 0 : nil
        if systemAudio { tracks.append(.init(name: "System Audio", channels: 2)) }
        micTrack = microphone ? tracks.count : nil
        if microphone { tracks.append(.init(name: "Microphone", channels: 1)) }

        let (sw, sh) = screenSize
        // Plenty for text to stay crisp when zoomed in later.
        screen = try MovieWriter(url: files.screen, width: sw, height: sh, fps: fps, codec: codec,
                                 megabits: quality.screenMegabits(width: sw, height: sh, fps: fps), audioTracks: tracks)
        if let cs = cameraSize {
            camera = try MovieWriter(url: files.camera, width: cs.0, height: cs.1, fps: fps, codec: codec,
                                     megabits: 16 * quality.factor, maxWaiting: 5)
        } else {
            camera = nil
        }
        var writers: [String: MovieWriter] = [:], names: [String: String] = [:]
        for (i, (key, size)) in feedSizes.sorted(by: { $0.key < $1.key }).enumerated() {
            let name = "feed-\(i + 1).mov"
            let (w, h) = (size.0 & ~1, size.1 & ~1)
            guard w > 16, h > 16 else { continue }
            let mbps = (Double(w * h) / 1_000_000 * 6).clamped(8, 40)
            writers[key] = try MovieWriter(url: files.folder.appendingPathComponent(name), width: w, height: h,
                                           fps: fps, codec: codec, megabits: mbps)
            names[key] = name
        }
        feeds = writers
        feedFiles = names
        start = clock()
        screen.start(at: .zero)
        camera?.start(at: .zero)
        for w in feeds.values { w.start(at: .zero) }
        // The screen only sends frames when it changes: start with the
        // picture it shows now.
        if let firstScreen { screenFrame(firstScreen, at: start) }
        if let firstCamera { cameraFrame(firstCamera, at: start) }
        // A busy encoder is tried again even when no new media comes.
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 0.05, repeating: 0.05, leeway: .milliseconds(10))
        t.setEventHandler { [weak self] in self?.tick() }
        timer = t
        t.resume()
    }

    deinit { timer?.cancel() }

    /// Every file being written, by a name for the log. The camera's is
    /// "camera", feeds go by their key.
    private var all: [(name: String, writer: MovieWriter)] {
        var out = [(name: "screen", writer: screen)]
        if let camera { out.append((name: "camera", writer: camera)) }
        for (key, w) in feeds { out.append((name: key, writer: w)) }
        return out
    }

    private func seconds(_ host: CMTime) -> Double { (host - start).seconds }

    // MARK: State

    var elapsed: Double {
        let now = seconds(clock())
        return lock.withLock { pauses.recorded(at: stopped ?? now) }
    }

    var isPaused: Bool { lock.withLock { pauses.isPaused } }

    func setPaused(_ paused: Bool) {
        let changed = lock.withLock { () -> Bool in
            guard stopped == nil else { return false }
            let now = seconds(clock())
            return paused ? pauses.pause(at: now) : pauses.resume(at: now)
        }
        // Show at once what changed on screen meanwhile.
        if changed, !paused { queue.async { self.releaseHeld() } }
    }

    /// Why the screen recording failed, as soon as it has. What was written
    /// before is still in the file (see `RecordingRecovery`).
    var error: Error? { lock.withLock { screenError } }

    /// What went wrong so far, for the user: the screen first, else a side
    /// track. The recording goes on without a side track that failed.
    var problem: String? {
        lock.withLock {
            screenError.map { "The recording can't be saved any further: \($0.localizedDescription)" } ?? sideProblems.first
        }
    }

    /// The camera's picture size, if `camera.mov` is worth having (final
    /// after `finish`).
    var savedCamera: (Int, Int)? { lock.withLock { lost.contains("camera") ? nil : cameraSize } }

    /// The feeds worth having: key to file name (final after `finish`).
    var savedFeeds: [String: String] { lock.withLock { feedFiles.filter { !lost.contains($0.key) } } }

    // MARK: Media

    func screenFrame(_ pb: CVPixelBuffer, at host: CMTime) { frame("screen", screen, pb, at: host) }

    func cameraFrame(_ pb: CVPixelBuffer, at host: CMTime) {
        if let camera { frame("camera", camera, pb, at: host) }
    }

    func feedFrame(_ key: String, _ pb: CVPixelBuffer, at host: CMTime) {
        if let w = feeds[key] { frame(key, w, pb, at: host) }
    }

    private func frame(_ source: String, _ writer: MovieWriter, _ pb: CVPixelBuffer, at host: CMTime) {
        let picture = Unchecked(pb), t = seconds(host)
        queue.async { self.place(picture.value, from: source, in: writer, at: t) }
    }

    /// Writes a frame captured at `t`, or keeps it if the recording is
    /// paused. A screen that changes and then stands still sends nothing
    /// more, so a frame from a pause (or from just before the start) isn't
    /// thrown away: the last one shows from where the recording goes on.
    private func place(_ pb: CVPixelBuffer, from source: String, in writer: MovieWriter, at t: Double) {
        guard !handedOver else { return }
        let (pauses, stopped) = lock.withLock { (self.pauses, self.stopped) }
        if let stopped, t >= stopped { return }
        if pauses.isPaused {
            if pauses.isPaused(at: t) { held[source] = pb; return }
        } else if let waited = held.removeValue(forKey: source) {
            writer.append(waited, at: Self.time(pauses.recorded(at: pauses.lastResume ?? 0)))
        }
        writer.append(pb, at: Self.time(pauses.recorded(at: t)))
        noteFailures()
    }

    private func releaseHeld() {
        guard !handedOver else { return }
        let (pauses, stopped) = lock.withLock { (self.pauses, self.stopped) }
        guard !pauses.isPaused, stopped == nil, let last = pauses.lastResume else { return }
        for (name, writer) in all {
            if let pb = held.removeValue(forKey: name) { writer.append(pb, at: Self.time(pauses.recorded(at: last))) }
        }
    }

    /// `delay`: how late `sb` already is (the mic filters' look-ahead), so
    /// it is put back in step with the picture.
    func audio(_ sb: CMSampleBuffer, kind: ScreenCapture.AudioKind, delay: Double = 0) {
        guard let track = kind == .system ? systemAudioTrack : micTrack else { return }
        let heard = seconds(sb.presentationTimeStamp) - delay + (kind == .system ? outputLatency : 0)
        let sound = Unchecked(sb), channels = kind == .system ? 2 : 1
        queue.async {
            guard !self.handedOver else { return }
            guard let pcm = PCMSamples(sound.value, channels: channels) else {
                self.note("Some sound came in a format that can't be recorded")
                return
            }
            self.early.append(Sound(pcm: pcm, heard: heard, track: track))
            self.placeSound(heardBy: self.seconds(self.clock()))
        }
    }

    /// Writes the sound heard by `now` (all of it if nil), without the parts
    /// that fall in a pause or after the end.
    private func placeSound(heardBy now: Double?) {
        let (pauses, stopped) = lock.withLock { (self.pauses, self.stopped) }
        var later: [Sound] = []
        for s in early {
            if let now, s.end > now { later.append(s); continue }
            for part in pauses.parts(from: s.heard, to: min(s.end, stopped ?? .infinity)) {
                let from = Int(((part.from - s.heard) * s.pcm.rate).rounded())
                let to = Int(((part.to - s.heard) * s.pcm.rate).rounded())
                guard to > from else { continue }
                screen.appendAudio(s.pcm.slice(from..<to), at: part.at, track: s.track)
            }
        }
        early = later
        noteFailures()
    }

    private func tick() {
        guard !handedOver else { return }
        let now = seconds(clock())
        placeSound(heardBy: now)
        let at = Self.time(lock.withLock { pauses.recorded(at: stopped ?? now) })
        for (_, writer) in all { writer.keepUp(to: at) }
        noteFailures()
    }

    private static func time(_ seconds: Double) -> CMTime {
        CMTime(seconds: seconds, preferredTimescale: PictureQueue<CVPixelBuffer>.timescale)
    }

    // MARK: Failures

    /// Notes files that can't be written any more, once each.
    private func noteFailures() {
        for (name, writer) in all {
            guard let e = writer.error, failed.insert(name).inserted else { continue }
            if name == "screen" {
                lock.withLock { screenError = e }
                Log.record.error("Writing the screen failed: \(e.localizedDescription, privacy: .public)")
            } else {
                note("The \(Self.label(name)) stopped recording: \(e.localizedDescription)")
            }
        }
    }

    private static func label(_ name: String) -> String { name == "camera" ? "camera" : "extra camera or display" }

    private func note(_ problem: String) {
        let new = lock.withLock { () -> Bool in
            guard !sideProblems.contains(problem) else { return false }
            sideProblems.append(problem)
            return true
        }
        if new { Log.record.error("\(problem, privacy: .public)") }
    }

    // MARK: End

    private func onQueue<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { (c: CheckedContinuation<T, Never>) in queue.async { c.resume(returning: work()) } }
    }

    /// Waits until the encoders have taken what they were given (at most ten
    /// seconds). For tests, which send media faster than real time.
    func settle() async {
        for _ in 0..<1000 {
            let idle = await onQueue { () -> Bool in
                for (_, w) in self.all { w.pump() }
                return !self.all.contains { $0.writer.hasWaiting }
            }
            if idle { return }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    /// Finishes the files; returns the recording's length. Throws only if
    /// the screen couldn't be finished; the other files are finished anyway.
    func finish() async throws -> Double {
        let now = seconds(clock())
        let (length, waits) = try lock.withLock { () throws -> (Double, Bool) in
            guard stopped == nil else { throw EngineError("The recording has already ended") }
            stopped = now
            return (pauses.recorded(at: now), !pauses.isPaused)
        }
        // Frames and sound from just before the end are still on their way.
        if waits, tail > 0 { try? await Task.sleep(nanoseconds: UInt64(tail * 1_000_000_000)) }
        await onQueue {
            self.timer?.cancel()
            self.placeSound(heardBy: nil)
            self.held.removeAll()
            self.handedOver = true
        }
        let end = Self.time(length)
        var failure: Error?
        for (name, writer) in all {
            do {
                try await writer.finish(at: end)
            } catch {
                if name == "screen" { failure = error; continue }
                // A file cut short is still worth having if it plays.
                if await RecordingRecovery.length(of: writer.url) == nil {
                    lock.withLock { _ = lost.insert(name) }
                    try? FileManager.default.removeItem(at: writer.url)
                }
                note("The \(Self.label(name)) wasn't recorded to the end: \(error.localizedDescription)")
            }
            let (frames, sounds) = (writer.framesDropped, writer.soundsDropped)
            if frames + sounds > 0 {
                Log.record.error("\(writer.url.lastPathComponent, privacy: .public): \(frames) frames and \(sounds) sound buffers dropped")
            }
        }
        if let failure {
            lock.withLock { screenError = screenError ?? failure }
            throw failure
        }
        return end.seconds
    }
}

/// The recorder in use, shared between the main thread, which starts and
/// stops it, and the capture queues, which feed it. One that is ending still
/// gets the media captured before its end.
final class RecorderSlot: @unchecked Sendable {
    private let lock = NSLock()
    private var running: RawRecorder?
    private var ending: [RawRecorder] = []
    private var last: String?

    var current: RawRecorder? { lock.withLock { running } }

    /// Everything that takes media now.
    var receiving: [RawRecorder] { lock.withLock { running.map { ending + [$0] } ?? ending } }

    func start(_ r: RawRecorder) {
        lock.withLock { running = r; last = nil }
    }

    /// Ends the running recorder; call `done` once it has finished.
    func stop() -> RawRecorder? {
        lock.withLock {
            guard let r = running else { return nil }
            running = nil
            ending.append(r)
            return r
        }
    }

    func done(_ r: RawRecorder) {
        let problem = r.problem
        lock.withLock {
            ending.removeAll { $0 === r }
            if running == nil { last = problem }
        }
    }

    /// What went wrong with the running recording, or else the last one.
    var problem: String? {
        let (r, last) = lock.withLock { (running, self.last) }
        return r.map { $0.problem } ?? last
    }
}
