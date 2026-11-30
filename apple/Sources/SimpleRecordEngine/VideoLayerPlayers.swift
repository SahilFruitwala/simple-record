@preconcurrency import AVFoundation
import CoreVideo
import Foundation
import QuartzCore

/// Plays the movie files of video layers for the live preview: each looped
/// and muted, with its newest frame ready for the compositor.
public final class VideoLayerPlayers: @unchecked Sendable {
    private struct Entry {
        let player: AVQueuePlayer
        let looper: AVPlayerLooper
        let output: AVPlayerItemVideoOutput
        var last: CVPixelBuffer?
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]

    public init() {}

    /// Plays exactly `paths` (starting new ones, stopping the rest).
    public func play(_ paths: [String]) {
        lock.lock(); defer { lock.unlock() }
        for (p, e) in entries where !paths.contains(p) {
            e.player.pause()
            entries[p] = nil
        }
        for p in paths where entries[p] == nil {
            let url = URL(fileURLWithPath: p)
            guard FileManager.default.fileExists(atPath: p) else { continue }
            let item = AVPlayerItem(url: url)
            let player = AVQueuePlayer()
            player.isMuted = true
            let looper = AVPlayerLooper(player: player, templateItem: item)
            let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferMetalCompatibilityKey as String: true,
            ])
            // The looper plays copies of the item: give each copy the output.
            for copy in looper.loopingPlayerItems { copy.add(output) }
            player.play()
            entries[p] = Entry(player: player, looper: looper, output: output, last: nil)
        }
    }

    /// The newest frame of each playing video, by path.
    public func frames() -> [String: CVPixelBuffer] {
        lock.lock(); defer { lock.unlock() }
        var out: [String: CVPixelBuffer] = [:]
        let now = CACurrentMediaTime()
        for (p, var e) in entries {
            let t = e.output.itemTime(forHostTime: now)
            if e.output.hasNewPixelBuffer(forItemTime: t),
               let pb = e.output.copyPixelBuffer(forItemTime: t, itemTimeForDisplay: nil) {
                e.last = pb
                entries[p] = e
            }
            if let pb = e.last { out[p] = pb }
        }
        return out
    }
}
