import Darwin
import Foundation

// A recording that is still running, or was cut off by a crash or power loss,
// has two more files in its package:
//
//     recording.lock         present until the project is complete, and locked
//                            by the process recording it
//     events.partial.jsonl   the pointer so far (one EventLog per line)
//
// The lock (flock) goes with its process however that ends, so a package
// whose marker is there but not locked is one to recover, and one being
// recorded, here or in another process, never looks like that.

extension ProjectFiles {
    public var marker: URL { folder.appendingPathComponent("recording.lock") }
    public var partialEvents: URL { folder.appendingPathComponent("events.partial.jsonl") }

    public enum State: Equatable, Sendable {
        case complete, recording
        /// Cut off before it was finished: recover it.
        case unfinished
    }

    public var state: State {
        let fd = Darwin.open(marker.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return .complete }
        defer { Darwin.close(fd) }
        if flock(fd, LOCK_SH | LOCK_NB) == 0 { return .unfinished }
        if errno == EWOULDBLOCK { return .recording }
        // A volume without locks: go by whether the process is still there.
        return RecordingMarker.ownerRuns(marker) ? .recording : .unfinished
    }

    /// The recordings in `folder` that were cut off and can be recovered,
    /// oldest first by name.
    public static func unfinished(in folder: URL) -> [ProjectFiles] {
        let items = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return items.filter { $0.pathExtension == pathExtension }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .map { ProjectFiles($0) }
            .filter { $0.state == .unfinished }
    }

    /// Adds to the pointer log of a running recording: `part` holds the new
    /// samples and every pointer image so far. Appending keeps the cost the
    /// same however long the recording is.
    public func append(_ part: EventLog) throws {
        var line = try JSONEncoder().encode(part)
        line.append(0x0A)
        if !FileManager.default.fileExists(atPath: partialEvents.path) {
            try line.write(to: partialEvents)
            return
        }
        let file = try FileHandle(forWritingTo: partialEvents)
        defer { try? file.close() }
        try file.seekToEnd()
        try file.write(contentsOf: line)
    }

    /// The pointer log of a recording that was cut off, without a last line
    /// that was only half written.
    public func loadPartialEvents() throws -> EventLog {
        let lines = try Data(contentsOf: partialEvents).split(separator: 0x0A)
        var log: EventLog?
        for line in lines {
            guard let part = try? JSONDecoder().decode(EventLog.self, from: Data(line)) else { break }
            if log == nil {
                log = part
            } else {
                log?.frames += part.frames
                log?.cursors = part.cursors
            }
        }
        guard let log else { throw CocoaError(.fileReadCorruptFile) }
        return log
    }
}

/// Holds a recording's "in progress" marker for as long as it is recorded
/// (or recovered).
public final class RecordingMarker: @unchecked Sendable {
    private let url: URL
    private let lock = NSLock()
    private var fd: Int32

    private init(url: URL, fd: Int32) { self.url = url; self.fd = fd }

    /// Marks a recording that starts now. The marker is locked before it
    /// gets its name, so it is never seen unlocked.
    public static func create(_ files: ProjectFiles) throws -> RecordingMarker {
        let new = files.folder.appendingPathComponent(".recording-\(UUID().uuidString).lock")
        let fd = Darwin.open(new.path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, 0o644)
        guard fd >= 0 else { throw posixError() }
        // Fails only on a volume without locks; the process ID stands in.
        _ = flock(fd, LOCK_EX | LOCK_NB)
        writeOwner(fd)
        guard rename(new.path, files.marker.path) == 0 else {
            let error = posixError()
            Darwin.close(fd)
            unlink(new.path)
            throw error
        }
        return RecordingMarker(url: files.marker, fd: fd)
    }

    /// Takes over the marker of a recording that was cut off, to recover it.
    /// Throws if it is still being recorded or has no marker.
    public static func claim(_ files: ProjectFiles) throws -> RecordingMarker {
        guard files.state == .unfinished else { throw CocoaError(.fileLocking) }
        let fd = Darwin.open(files.marker.path, O_RDWR | O_CLOEXEC)
        guard fd >= 0 else { throw posixError() }
        if flock(fd, LOCK_EX | LOCK_NB) != 0, errno == EWOULDBLOCK {
            Darwin.close(fd)
            throw CocoaError(.fileLocking)
        }
        writeOwner(fd)
        return RecordingMarker(url: files.marker, fd: fd)
    }

    deinit { release() }

    /// The project is complete: removes the marker.
    public func remove() {
        lock.lock(); defer { lock.unlock() }
        guard fd >= 0 else { return }
        unlink(url.path)
        Darwin.close(fd)
        fd = -1
    }

    /// Lets go without completing: the recording shows as unfinished.
    public func release() {
        lock.lock(); defer { lock.unlock() }
        guard fd >= 0 else { return }
        // For volumes without locks: this process may run on for hours.
        ftruncate(fd, 0)
        Darwin.close(fd)
        fd = -1
    }

    private static func writeOwner(_ fd: Int32) {
        let text = Array("\(getpid())\n".utf8)
        ftruncate(fd, 0)
        _ = pwrite(fd, text, text.count, 0)
    }

    /// Whether the process named in the marker is running.
    static func ownerRuns(_ marker: URL) -> Bool {
        guard let text = try? String(contentsOf: marker, encoding: .utf8),
              let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 0 else { return false }
        return kill(pid, 0) == 0 || errno == EPERM
    }

    private static func posixError() -> Error { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}

extension EditProject {
    /// Sets the length found in the surviving movie. A project that was
    /// opened and cut before it was recovered keeps its cuts.
    public mutating func recoverLength(_ duration: Double) {
        let whole = clips.count == 1 && clips[0].start == 0 && clips[0].end == recording.duration && clips[0].speed == 1
        recording.duration = duration
        if !whole {
            clips = clips.compactMap { c in
                var c = c
                c.end = min(c.end, duration)
                return c.end - c.start >= Self.minClip ? c : nil
            }
        }
        if whole || clips.isEmpty { clips = [Clip(start: 0, end: duration)] }
        sceneChanges.removeAll { $0.time > duration }
        announcements.removeAll { $0.start > duration }
    }
}
