import Foundation

/// What a replay ring keeps of each packet.
public struct RingTiming: Sendable {
    public var pts: Double
    public var key: Bool
    public var size: Int
    public init(pts: Double, key: Bool = true, size: Int) { self.pts = pts; self.key = key; self.size = size }
}

/// The last `seconds` of video and audio packets, always starting at a video
/// keyframe so a save plays from its first frame. Pure bookkeeping: the
/// engine stores the packets alongside.
public struct ReplayRing<V, A> {
    public var seconds: Double
    public private(set) var video: [(RingTiming, V)] = []
    public private(set) var audio: [(RingTiming, A)] = []
    public private(set) var bytes = 0

    /// How much audio before the first frame is kept, for a decoder's warm-up.
    private let audioLead: Double

    public init(seconds: Double, audioLead: Double = 0.05) {
        self.seconds = seconds
        self.audioLead = audioLead
    }

    public mutating func add(video v: V, _ t: RingTiming) {
        // Wait for a keyframe to start.
        if video.isEmpty && !t.key { return }
        video.append((t, v))
        bytes += t.size
        trim()
    }

    public mutating func add(audio a: A, _ t: RingTiming) {
        // Without new video nothing is trimmed, so stop at a whole window's worth.
        guard let first = video.first?.0.pts, let last = video.last?.0.pts,
              t.pts >= first - audioLead, t.pts <= last + max(seconds, 1) else { return }
        audio.append((t, a))
        bytes += t.size
    }

    /// Drops whole keyframe groups from the front while the rest still
    /// covers `seconds`.
    private mutating func trim() {
        guard let last = video.last?.0.pts else { return }
        while true {
            // The next keyframe after the first packet.
            guard let next = video.dropFirst().firstIndex(where: { $0.0.key }) else { break }
            guard last - video[next].0.pts >= seconds else { break }
            for p in video[..<next] { bytes -= p.0.size }
            video.removeFirst(next)
        }
        let start = video.first?.0.pts ?? last
        let drop = audio.prefix { $0.0.pts < start - audioLead }.count
        for p in audio.prefix(drop) { bytes -= p.0.size }
        audio.removeFirst(drop)
    }

    /// How many seconds are kept now.
    public var span: Double {
        guard let a = video.first?.0.pts, let b = video.last?.0.pts else { return 0 }
        return b - a
    }

    public mutating func clear() {
        video = []; audio = []; bytes = 0
    }
}
