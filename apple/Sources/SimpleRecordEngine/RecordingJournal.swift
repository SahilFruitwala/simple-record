@preconcurrency import AVFoundation
import Foundation
import SimpleRecordKit

/// Saves a running recording's project and pointer log every couple of
/// seconds, off the main thread, so that a crash loses no more than that.
/// While it lives, the package is marked as being recorded.
final class RecordingJournal: @unchecked Sendable {
    let files: ProjectFiles
    private let marker: RecordingMarker?
    private let queue = DispatchQueue(label: "record.journal", qos: .utility)
    /// A failure was logged (on `queue`).
    private var failed = false

    init(_ files: ProjectFiles) throws {
        self.files = files
        try files.create()
        do {
            marker = try RecordingMarker.create(files)
        } catch {
            // Better a recording that can't be recovered than none.
            Log.record.error("Couldn't mark the recording: \(error.localizedDescription, privacy: .public)")
            marker = nil
        }
    }

    /// Adds `part` to the pointer log and saves `project` as it stands.
    func save(_ part: EventLog, _ project: EditProject) {
        queue.async { [self] in
            do {
                try files.append(part)
                try files.save(project)
            } catch {
                if !failed { Log.record.error("Couldn't save the recording's progress: \(error.localizedDescription, privacy: .public)") }
                failed = true
            }
        }
    }

    /// Saves the finished recording, with zooms found from the clicks.
    func complete(_ log: EventLog, _ project: EditProject) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            queue.async { [self] in
                do {
                    var edit = project
                    edit.autoZoom(log)
                    try files.save(log)
                    try files.save(edit)
                    try? FileManager.default.removeItem(at: files.partialEvents)
                    marker?.remove()
                    c.resume()
                } catch {
                    c.resume(throwing: error)
                }
            }
        }
    }

    /// Saves what there is and leaves the recording to `RecordingRecovery`.
    func leave(_ log: EventLog, _ project: EditProject) async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                if (try? files.save(log)) != nil { try? FileManager.default.removeItem(at: files.partialEvents) }
                try? files.save(project)
                marker?.release()
                c.resume()
            }
        }
    }
}

/// Completes recordings that were cut off by a crash, a power loss or a full
/// disk. `ProjectFiles.unfinished(in:)` finds them.
public enum RecordingRecovery {
    /// Makes a project of what survived: its length comes from the screen's
    /// file, and zooms are found from the pointer log. Files that don't play
    /// are left out. Throws, and changes nothing, if the recording is still
    /// running or there is no picture to recover.
    @discardableResult
    public static func recover(_ files: ProjectFiles) async throws -> EditProject {
        let marker: RecordingMarker
        do {
            marker = try RecordingMarker.claim(files)
        } catch {
            throw EngineError(files.state == .recording ? "This recording is still running" : "There is nothing to recover")
        }
        guard let duration = await length(of: files.screen) else {
            marker.release()
            throw EngineError("The recording was cut off before any of it was saved")
        }
        do {
            let project = try await complete(files, duration: duration)
            marker.remove()
            Log.record.info("Recovered \(files.folder.lastPathComponent, privacy: .public): \(duration, format: .fixed(precision: 1)) s")
            return project
        } catch {
            marker.release()
            throw error
        }
    }

    /// Seconds of picture in a movie that may have been cut off, or nil if
    /// it has none.
    static func length(of url: URL) async -> Double? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let range = try? await track.load(.timeRange) else { return nil }
        let end = range.end.seconds
        return end.isFinite && range.duration.seconds > 0 ? end : nil
    }

    private static func size(of url: URL) async throws -> (Int, Int) {
        guard let track = try await AVURLAsset(url: url).loadTracks(withMediaType: .video).first else { return (0, 0) }
        let size = try await track.load(.naturalSize)
        return (Int(size.width), Int(size.height))
    }

    private static func complete(_ files: ProjectFiles, duration: Double) async throws -> EditProject {
        var project: EditProject
        if let saved = try? files.load() {
            project = saved
        } else {
            // Cut off in its first moments: only the movies say what it was.
            let (w, h) = try await size(of: files.screen)
            var info = RecordingInfo(fps: 60, duration: duration, screenWidth: w, screenHeight: h)
            if await length(of: files.camera) != nil {
                let (cw, ch) = try await size(of: files.camera)
                info.cameraWidth = cw
                info.cameraHeight = ch
            }
            project = EditProject(name: files.folder.deletingPathExtension().lastPathComponent, recording: info, look: Look())
        }
        project.recoverLength(duration)
        if project.recording.hasCamera, await length(of: files.camera) == nil {
            project.recording.cameraWidth = nil
            project.recording.cameraHeight = nil
        }
        var feeds: [String: String] = [:]
        for (key, name) in project.recording.feeds ?? [:] {
            if await length(of: files.folder.appendingPathComponent(name)) != nil { feeds[key] = name }
        }
        project.recording.feeds = feeds.isEmpty ? nil : feeds

        let partial = try? files.loadPartialEvents()
        if var log = partial ?? (try? files.loadEvents()) {
            log.frames.removeAll { $0.t > duration }
            if project.zooms.isEmpty { project.autoZoom(log) }
            try files.save(log)
        }
        try files.save(project)
        try? FileManager.default.removeItem(at: files.partialEvents)
        return project
    }
}
