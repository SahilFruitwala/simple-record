@preconcurrency import AVFoundation
import CoreVideo
import Foundation
import QuartzCore

/// Plays the movie files of video layers for the live preview: each looped
/// and muted, with its newest frame ready for the compositor.
public final class VideoLayerPlayers: @unchecked Sendable {
    private final class Entry {
        let player: AVPlayer
        let output: AVPlayerItemVideoOutput
        let looping: NSObjectProtocol
        var last: CVPixelBuffer?

        init(player: AVPlayer, output: AVPlayerItemVideoOutput, looping: NSObjectProtocol) {
            self.player = player; self.output = output; self.looping = looping
        }

        deinit { NotificationCenter.default.removeObserver(looping) }
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]

    public init() {}

    /// Plays exactly `paths` (starting new ones, stopping the rest).
    public func play(_ paths: [String]) {
        // Players are set up on the main thread, in the order asked for.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            MainActor.assumeIsolated { self.update(paths) }
        }
    }

    @MainActor
    private func update(_ paths: [String]) {
        lock.lock(); defer { lock.unlock() }
        for (p, e) in entries where !paths.contains(p) {
            e.player.pause()
            entries[p] = nil
        }
        for p in paths where entries[p] == nil && FileManager.default.fileExists(atPath: p) {
            // One item that starts over at its end: a video output can only
            // be on one, so a looper's copies couldn't share it.
            let item = AVPlayerItem(url: URL(fileURLWithPath: p))
            let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferMetalCompatibilityKey as String: true,
            ])
            item.add(output)
            let player = AVPlayer(playerItem: item)
            player.isMuted = true
            player.actionAtItemEnd = .none
            let looping = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak player] _ in
                guard let player else { return }
                MainActor.assumeIsolated { player.seek(to: .zero) }
            }
            player.play()
            entries[p] = Entry(player: player, output: output, looping: looping)
        }
    }

    /// The newest frame of each playing video, by path.
    public func frames() -> [String: CVPixelBuffer] {
        lock.lock(); defer { lock.unlock() }
        var out: [String: CVPixelBuffer] = [:]
        let now = CACurrentMediaTime()
        for (p, e) in entries {
            let t = e.output.itemTime(forHostTime: now)
            if e.output.hasNewPixelBuffer(forItemTime: t),
               let pb = e.output.copyPixelBuffer(forItemTime: t, itemTimeForDisplay: nil) {
                e.last = pb
            }
            if let pb = e.last { out[p] = pb }
        }
        return out
    }
}
