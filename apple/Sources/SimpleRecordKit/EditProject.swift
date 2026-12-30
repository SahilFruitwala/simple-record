import Foundation

/// A part of the recording kept in the edit, played at `speed`.
public struct Clip: Codable, Hashable, Identifiable, Sendable {
    public var id = UUID()
    /// Seconds into the recording.
    public var start: Double
    public var end: Double
    /// 0.25-16.
    public var speed: Double = 1

    public init(start: Double, end: Double, speed: Double = 1) {
        self.start = start; self.end = end; self.speed = speed
    }

    enum CodingKeys: String, CodingKey { case id, start, end, speed }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.decode(.id, or: UUID())
        start = try c.decode(Double.self, forKey: .start)
        end = try c.decode(Double.self, forKey: .end)
        speed = c.decode(.speed, or: 1)
    }

    public var sourceDuration: Double { max(0, end - start) }
    public var duration: Double { sourceDuration / max(speed, 0.01) }

    public static let speeds: ClosedRange<Double> = 0.25...16
}

/// What the recorder captured.
public struct RecordingInfo: Codable, Hashable, Sendable {
    public var fps: Int
    public var duration: Double
    public var screenWidth: Int
    public var screenHeight: Int
    public var cameraWidth: Int?
    public var cameraHeight: Int?
    /// Which audio track of `screen.mov` holds what (nil when not recorded).
    public var systemAudioTrack: Int?
    public var micTrack: Int?
    /// Extra cameras and displays recorded for layers: feed key to file name
    /// in the package.
    public var feeds: [String: String]? = nil

    public init(fps: Int, duration: Double, screenWidth: Int, screenHeight: Int, cameraWidth: Int? = nil,
                cameraHeight: Int? = nil, systemAudioTrack: Int? = nil, micTrack: Int? = nil) {
        self.fps = fps; self.duration = duration; self.screenWidth = screenWidth; self.screenHeight = screenHeight
        self.cameraWidth = cameraWidth; self.cameraHeight = cameraHeight
        self.systemAudioTrack = systemAudioTrack; self.micTrack = micTrack
    }

    public var hasCamera: Bool { cameraWidth != nil }
    public var screenAspect: Double { Double(screenWidth) / Double(max(screenHeight, 1)) }
    public var cameraAspect: Double {
        guard let w = cameraWidth, let h = cameraHeight else { return 16.0 / 9.0 }
        return Double(w) / Double(max(h, 1))
    }
}

/// The sound of an edit.
public struct AudioEdit: Codable, Hashable, Sendable {
    /// 0-2 (1 as recorded).
    public var systemVolume = 1.0
    public var micVolume = 1.0
    /// Use the cleaned-up microphone (`ProjectFiles.enhancedMic`): low cut,
    /// voice isolation and gentle compression.
    public var enhanceMic = false
    /// Music under the edit.
    public var music: MusicTrack?

    public init() {}

    enum CodingKeys: String, CodingKey { case systemVolume, micVolume, enhanceMic, music }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = AudioEdit()
        systemVolume = c.decode(.systemVolume, or: d.systemVolume)
        micVolume = c.decode(.micVolume, or: d.micVolume)
        enhanceMic = c.decode(.enhanceMic, or: d.enhanceMic)
        music = c.decode(.music, or: nil)
    }
}

/// A recording and everything done to it: the look, the zooms and the cuts.
/// Nothing is baked in until export, so every change can be undone.
///
/// Saved as `project.json` in a `.simplerecord` package next to the
/// recording's raw tracks (see `ProjectFiles`).
public struct EditProject: Codable, Hashable, Sendable {
    public var version = 1
    public var name: String
    public var recording: RecordingInfo
    public var look: Look
    public var zooms: [ZoomSegment]
    /// In order, not overlapping.
    public var clips: [Clip]
    public var audio = AudioEdit()
    /// Layout switches made while recording, in time order.
    public var sceneChanges: [SceneChange] = []
    public var blurRegions: [BlurRegion] = []
    public var captions: [Caption] = []
    public var captionStyle = CaptionStyle()
    /// Announcements shown while recording.
    public var announcements: [ShownAnnouncement] = []

    public init(name: String, recording: RecordingInfo, look: Look, zooms: [ZoomSegment] = []) {
        self.name = name
        self.recording = recording
        self.look = look
        self.zooms = zooms
        self.clips = [Clip(start: 0, end: recording.duration)]
    }

    enum CodingKeys: String, CodingKey { case version, name, recording, look, zooms, clips, audio, sceneChanges, blurRegions, captions, captionStyle, announcements }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = c.decode(.version, or: 1)
        name = c.decode(.name, or: "Recording")
        recording = try c.decode(RecordingInfo.self, forKey: .recording)
        recording.fps = max(1, recording.fps)
        look = c.decode(.look, or: Look())
        zooms = c.decodeEach(.zooms)
        clips = Self.playable(c.decodeEach(.clips), duration: recording.duration)
        audio = c.decode(.audio, or: AudioEdit())
        // The last switch at or before a time wins, so they must be in order.
        sceneChanges = c.decodeEach(.sceneChanges).sorted { (a: SceneChange, b: SceneChange) in a.time < b.time }
        blurRegions = c.decodeEach(.blurRegions)
        captions = c.decodeEach(.captions)
        captionStyle = c.decode(.captionStyle, or: CaptionStyle())
        announcements = c.decodeEach(.announcements)
    }

    /// `clips` as playback needs them: in order, not overlapping, inside the
    /// recording and at a speed it can play. The whole recording if none is.
    static func playable(_ clips: [Clip], duration: Double) -> [Clip] {
        var out: [Clip] = []
        for var c in clips.sorted(by: { $0.start < $1.start }) {
            c.start = max(c.start, out.last?.end ?? 0)
            c.end = min(c.end, duration)
            c.speed = c.speed.clamped(Clip.speeds.lowerBound, Clip.speeds.upperBound)
            if c.end > c.start { out.append(c) }
        }
        return out.isEmpty ? [Clip(start: 0, end: duration)] : out
    }

    // MARK: Time

    /// Length of the edited video.
    public var duration: Double { clips.reduce(0) { $0 + $1.duration } }

    /// Where the clip containing output time `t` starts in the output.
    public func clipIndex(at t: Double) -> (index: Int, outputStart: Double)? {
        var at = 0.0
        for (i, c) in clips.enumerated() {
            if t < at + c.duration || i == clips.count - 1 { return (i, at) }
            at += c.duration
        }
        return nil
    }

    /// The recording's time shown at output time `t`.
    public func sourceTime(at t: Double) -> Double {
        guard let hit = clipIndex(at: t) else { return 0 }
        let c = clips[hit.index]
        return (c.start + (t - hit.outputStart) * c.speed).clamped(c.start, c.end)
    }

    /// The output time showing recording time `s`, if it wasn't cut.
    public func outputTime(at s: Double) -> Double? {
        var at = 0.0
        for c in clips {
            if s >= c.start && s <= c.end { return at + (s - c.start) / c.speed }
            at += c.duration
        }
        return nil
    }

    /// Whether the edit shows recording time `s`.
    public func keeps(_ s: Double) -> Bool {
        clips.contains { s >= $0.start && s < $0.end }
    }

    /// Where the kept parts of recording time `a` to `b` fall in the output,
    /// from the first to the last; nil when all of it was cut.
    public func outputSpan(from a: Double, to b: Double) -> (start: Double, end: Double)? {
        var at = 0.0
        var span: (start: Double, end: Double)?
        for c in clips {
            let lo = max(a, c.start), hi = min(b, c.end)
            if hi > lo {
                span = (start: span?.start ?? at + (lo - c.start) / c.speed, end: at + (hi - c.start) / c.speed)
            }
            at += c.duration
        }
        return span
    }

    /// Recording time `s` moved by `d` seconds of the output: the drag of a
    /// handle on the timeline, across cuts and at each clip's speed.
    public func recordingTime(_ s: Double, movedBy d: Double) -> Double {
        guard d != 0 else { return s }
        var at = 0.0
        for c in clips {
            // Inside this clip, or in the cut before it.
            if s <= c.end {
                return sourceTime(at: (at + max(0, s - c.start) / c.speed + d).clamped(0, duration))
            }
            at += c.duration
        }
        return sourceTime(at: (at + d).clamped(0, duration))
    }

    // MARK: Edits

    /// Splits the clip at output time `t` in two.
    public mutating func split(at t: Double) {
        guard let hit = clipIndex(at: t) else { return }
        let (i, start) = (hit.index, hit.outputStart)
        let s = sourceTime(at: t)
        let c = clips[i]
        guard s - c.start >= Self.minClip, c.end - s >= Self.minClip, t > start else { return }
        var a = c, b = c
        a.end = s
        b.id = UUID()
        b.start = s
        clips.replaceSubrange(i...i, with: [a, b])
    }

    public mutating func removeClip(_ id: Clip.ID) {
        guard clips.count > 1 else { return }
        clips.removeAll { $0.id == id }
    }

    /// The shortest clip a trim or a split leaves.
    public static let minClip = 0.1

    /// Moves a clip's edges in the recording (`start`/`end` in recording
    /// seconds), kept off its neighbours and inside the recording.
    public mutating func trim(_ id: Clip.ID, start: Double? = nil, end: Double? = nil) {
        guard let i = clips.firstIndex(where: { $0.id == id }) else { return }
        let lo = i > 0 ? clips[i - 1].end : 0
        let hi = i + 1 < clips.count ? clips[i + 1].start : recording.duration
        var c = clips[i]
        // A clip already shorter than `minClip` still stays off its neighbours.
        if let start { c.start = start.clamped(lo, max(lo, c.end - Self.minClip)) }
        if let end { c.end = end.clamped(min(hi, c.start + Self.minClip), hi) }
        clips[i] = c
    }

    public mutating func setSpeed(_ speed: Double, for id: Clip.ID) {
        guard let i = clips.firstIndex(where: { $0.id == id }) else { return }
        clips[i].speed = speed.clamped(Clip.speeds.lowerBound, Clip.speeds.upperBound)
    }

    /// Finds the zooms again from the clicks, at the look's zoom level.
    public mutating func autoZoom(_ log: EventLog) {
        zooms = SmartZoom.segments(for: log, level: look.zoomLevel)
    }

    public mutating func setZoomLevel(_ level: Double) {
        look.zoomLevel = level
        for i in zooms.indices { zooms[i].level = level }
    }
}

/// Where a project's files live. A project is a folder package:
///
///     Recording 2026-11-30 at 10.00.00.simplerecord/
///       project.json   the edit (EditProject)
///       screen.mov     the screen at native resolution, with system audio and the mic
///       camera.mov     the camera, if it was on
///       events.json    the pointer (EventLog)
///       cursors/       pointer images
public struct ProjectFiles: Sendable {
    public static let pathExtension = "simplerecord"

    public let folder: URL

    public init(_ folder: URL) { self.folder = folder }

    public var project: URL { folder.appendingPathComponent("project.json") }
    public var screen: URL { folder.appendingPathComponent("screen.mov") }
    public var camera: URL { folder.appendingPathComponent("camera.mov") }
    public var events: URL { folder.appendingPathComponent("events.json") }
    public var cursors: URL { folder.appendingPathComponent("cursors", isDirectory: true) }
    /// The microphone cleaned up, made on demand.
    public var enhancedMic: URL { folder.appendingPathComponent("mic-enhanced.m4a") }
    public func cursorImage(_ c: CursorImage) -> URL { cursors.appendingPathComponent(c.file) }

    /// `folder/name.simplerecord`, not overwriting anything.
    public static func new(in folder: URL, name: String) -> ProjectFiles {
        var url = folder.appendingPathComponent("\(name).\(pathExtension)", isDirectory: true)
        var n = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = folder.appendingPathComponent("\(name) \(n).\(pathExtension)", isDirectory: true)
            n += 1
        }
        return ProjectFiles(url)
    }

    public func create() throws {
        try FileManager.default.createDirectory(at: cursors, withIntermediateDirectories: true)
    }

    public func load() throws -> EditProject {
        try JSONDecoder().decode(EditProject.self, from: Data(contentsOf: project))
    }

    public func save(_ p: EditProject) throws {
        try Self.encoder.encode(p).write(to: project, options: .atomic)
    }

    public func loadEvents() throws -> EventLog {
        try JSONDecoder().decode(EventLog.self, from: Data(contentsOf: events))
    }

    public func save(_ log: EventLog) throws {
        try JSONEncoder().encode(log).write(to: events, options: .atomic)
    }

    /// The exported movie next to the package.
    public func exportURL(ext: String) -> URL {
        folder.deletingPathExtension().appendingPathExtension(ext)
    }

    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }()
}
