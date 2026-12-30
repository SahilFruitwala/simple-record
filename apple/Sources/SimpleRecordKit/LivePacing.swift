import Foundation

// The rules of the live outputs that are plain bookkeeping: when frames are
// stamped, what is queued for a slow network, and when to reconnect.

/// Puts composed frames on an exact 1/fps grid, whatever the jitter of the
/// timer that asked for them, and says which places nothing was composed for.
public struct FrameGrid: Sendable {
    public let fps: Int
    /// A hole up to this long is filled; after a longer one the stream just goes on.
    private let maxFill: Double
    private var origin: Double?
    private var slot = 0
    private let earliest: Double

    /// `after`: the last time another grid gave out, which this one stays past.
    public init(fps: Int, after: Double? = nil, maxFill: Double = 3) {
        self.fps = max(fps, 1)
        self.maxFill = maxFill
        earliest = after.map { $0 + 1 / Double(max(fps, 1)) } ?? -.infinity
    }

    /// The last time given out.
    public var last: Double? { origin.map { $0 + Double(slot) / Double(fps) } }

    /// The time of a frame composed at `now`, and the earlier places left
    /// empty since the last one (to repeat the last frame at). Nil when this
    /// place already has its frame.
    public mutating func step(at now: Double) -> (time: Double, missed: [Double])? {
        guard let start = origin else {
            let first = max(now, earliest)
            origin = first
            return (first, [])
        }
        let rate = Double(fps)
        let next = Int(((now - start) * rate).rounded())
        guard next > slot else { return nil }
        var missed: [Double] = []
        if Double(next - slot) / rate <= maxFill {
            missed = ((slot + 1)..<next).map { start + Double($0) / rate }
        }
        slot = next
        return (start + Double(next) / rate, missed)
    }
}

/// Media waiting for the network. Nothing waits while disconnected (it would
/// go out late, in one burst), each connection starts at a keyframe, and
/// when the queue spans too much time video is dropped to the next keyframe.
public struct StreamQueue<Value> {
    public struct Item {
        public var time: Double
        public var video: Bool
        public var value: Value
    }

    public private(set) var items: [Item] = []
    private var open = false
    private var started = false
    private var skipToKey = true
    private let maxSpan: Double
    private let maxAudio: Int
    private let dropsAudio: Bool

    /// `dropsAudio`: falling behind drops the audio waiting too, for outputs
    /// that play in real time.
    public init(maxSpan: Double = 3, maxAudio: Int = 2000, dropsAudio: Bool) {
        self.maxSpan = maxSpan
        self.maxAudio = maxAudio
        self.dropsAudio = dropsAudio
    }

    /// A new connection is ready for media.
    public mutating func connected() {
        items = []
        open = true
        started = false
        skipToKey = true
    }

    public mutating func disconnected() {
        items = []
        open = false
    }

    /// Whether to queue media of this kind now; falling behind drops what waits.
    public mutating func admits(video: Bool, key: Bool, at time: Double) -> Bool {
        guard open else { return false }
        guard video else {
            return started && !(dropsAudio && skipToKey) && items.count < maxAudio
        }
        if skipToKey {
            guard key else { return false }
            skipToKey = false
            started = true
        } else if !key, let first = items.first, time - first.time > maxSpan {
            if dropsAudio { items = [] } else { items.removeAll { $0.video } }
            skipToKey = true
            return false
        }
        return true
    }

    public mutating func append(_ value: Value, video: Bool, at time: Double) {
        items.append(Item(time: time, video: video, value: value))
    }

    public mutating func next() -> Item? { items.isEmpty ? nil : items.removeFirst() }

    public mutating func takeAll() -> [Item] {
        defer { items = [] }
        return items
    }

    /// Seconds of media waiting.
    public var span: Double {
        guard let a = items.first, let b = items.last else { return 0 }
        return max(0, b.time - a.time)
    }
}

/// When to try a dropped connection again. A stream that has been live keeps
/// trying (a router restart takes minutes); one that never got going is most
/// likely a wrong address or key, and gives up.
public struct ReconnectPolicy: Sendable {
    /// Connected this long counts as live: servers accept a wrong key and
    /// then hang up.
    private static let settle = 10.0
    private static let tries = 6
    private var failures = 0
    private var settled = false

    public init() {}

    /// Seconds to wait after a connection that carried media for `live`
    /// seconds ended (0 if it never connected), or nil to give up.
    public mutating func wait(afterLive live: Double) -> Double? {
        if live >= Self.settle {
            settled = true
            failures = 0
        }
        failures += 1
        if !settled && failures >= Self.tries { return nil }
        return min(pow(2, Double(min(failures, 10) - 1)), 30)
    }
}

/// `text` without the stream keys and passphrases a server may have echoed,
/// for logs and the UI.
public func redacting(_ secrets: [String], in text: String) -> String {
    // Longest first, so one secret inside another can't leave a piece behind.
    secrets.filter { $0.utf8.count >= 4 }.sorted { $0.count > $1.count }
        .reduce(text) { $0.replacingOccurrences(of: $1, with: "••••") }
}
