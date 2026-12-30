import Foundation

/// Frames waiting for a busy encoder, each with its own time, so a short
/// stall costs no frames. Times are ticks of 1/`timescale` s.
///
/// Bounded by count and not by age: a waiting frame holds one of the
/// capture's few buffers, and a capture that runs out of them stops sending,
/// which would lose newer frames to keep older ones. Age alone costs
/// nothing, so a frame of a still screen may wait as long as it takes.
public struct PictureQueue<Picture> {
    public static var timescale: Int32 { 60000 }

    public struct Entry {
        public var picture: Picture
        public var time: Int64
    }

    public let limit: Int
    public private(set) var waiting: [Entry] = []
    /// The time of the last frame taken in.
    public private(set) var newest: Int64?
    /// Frames given up: no room, or out of order.
    public private(set) var dropped = 0
    private var started = false

    public init(limit: Int) { self.limit = max(limit, 2) }

    /// Takes a frame shown from `time` on. Frames come in the order they
    /// were captured, but several can fall on one moment (changes made
    /// during a pause all show where it resumes): those go a tick after each
    /// other, so the newest is the one that stays. A frame that is really
    /// out of order is dropped.
    public mutating func add(_ picture: Picture, at time: Int64) {
        var t = time
        if let newest, t <= newest {
            guard newest - t <= Int64(Self.timescale) / 200 else { dropped += 1; return }
            t = newest + 1
        }
        waiting.append(Entry(picture: picture, time: t))
        newest = t
    }

    /// The next frame to write.
    public mutating func next() -> Entry? {
        guard !waiting.isEmpty else { return nil }
        started = true
        return waiting.removeFirst()
    }

    /// Drops frames over the limit, oldest first: the newest must survive,
    /// since a still screen may not send another. The recording's first
    /// frame survives too, so the picture starts at time 0.
    public mutating func trim() {
        while waiting.count > limit {
            waiting.remove(at: started ? 0 : 1)
            dropped += 1
        }
    }

    /// Forgets the frames at or after `end`.
    public mutating func cut(from end: Int64) {
        waiting.removeAll { $0.time >= end }
    }

    /// Gives up on what is still waiting.
    public mutating func clear() {
        dropped += waiting.count
        waiting.removeAll()
    }
}
