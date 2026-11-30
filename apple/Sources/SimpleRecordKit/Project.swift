import Foundation

/// What a smart-zoom recording keeps next to the movie, in a hidden folder
/// (`.<name>.smartzoom/`): the screen and camera on their own, the cursor log,
/// the zooms and the scene, so the editor can rebuild and zoom the picture.
public struct Project: Codable, Sendable {
    public static let screenFile = "screen.mov"
    public static let cameraFile = "camera.mov"
    public static let eventsFile = "events.json"
    public static let zoomFile = "zoom.json"
    public static let projectFile = "project.json"

    public var version = 1
    public var settings: RecorderSettings
    public var width: Int
    public var height: Int
    public var hasCamera: Bool

    public init(settings: RecorderSettings, width: Int, height: Int, hasCamera: Bool) {
        self.settings = settings; self.width = width; self.height = height; self.hasCamera = hasCamera
    }

    /// `rec.mov` -> `.rec.smartzoom/`.
    public static func directory(for recording: URL) -> URL {
        let stem = recording.deletingPathExtension().lastPathComponent
        return recording.deletingLastPathComponent().appendingPathComponent(".\(stem).smartzoom", isDirectory: true)
    }

    /// `rec.mov` -> `rec-zoomed.mov`.
    public static func zoomedURL(for recording: URL) -> URL {
        let stem = recording.deletingPathExtension().lastPathComponent
        let ext = recording.pathExtension.isEmpty ? "mov" : recording.pathExtension
        return recording.deletingLastPathComponent().appendingPathComponent("\(stem)-zoomed.\(ext)")
    }

    public func save(in dir: URL) throws {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        try e.encode(self).write(to: dir.appendingPathComponent(Self.projectFile))
    }

    public static func load(_ dir: URL) throws -> Project {
        try JSONDecoder().decode(Project.self, from: Data(contentsOf: dir.appendingPathComponent(projectFile)))
    }

    public static func loadEvents(_ dir: URL) throws -> EventLog {
        try JSONDecoder().decode(EventLog.self, from: Data(contentsOf: dir.appendingPathComponent(eventsFile)))
    }

    /// The saved zooms, or ones found from the clicks (and saved).
    public static func loadZooms(_ dir: URL, log: EventLog, level: Double) -> [ZoomSegment] {
        let url = dir.appendingPathComponent(zoomFile)
        if let data = try? Data(contentsOf: url), let segs = try? JSONDecoder().decode([ZoomSegment].self, from: data) {
            return segs.filter { $0.end > $0.start && !$0.focus.isEmpty }
        }
        let segs = SmartZoom.segments(for: log, level: level)
        try? saveZooms(segs, in: dir)
        return segs
    }

    public static func saveZooms(_ segs: [ZoomSegment], in dir: URL) throws {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted]
        try e.encode(segs.sorted { $0.start < $1.start }).write(to: dir.appendingPathComponent(zoomFile))
    }
}
