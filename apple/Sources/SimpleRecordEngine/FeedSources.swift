import CoreMedia
import CoreVideo
import Foundation

/// Extra cameras and displays shown as layers: each captured on its own,
/// with its newest frame kept for the preview and every frame handed to the
/// recorder.
public final class FeedSources: @unchecked Sendable {
    private enum Source {
        case camera(CameraCapture)
        case display(ScreenCapture)
        case web(WebFeed)
    }

    private let lock = NSLock()
    private var sources: [String: Source] = [:]
    private var latest: [String: CVPixelBuffer] = [:]
    private var sizes: [String: (Int, Int)] = [:]
    /// Every frame of a feed, on its capture queue (key, frame, host time).
    var onFrame: ((String, CVPixelBuffer, CMTime) -> Void)?

    public init() {}

    /// Captures exactly `keys`; the main camera's device is left to it.
    func run(_ keys: [String], mainCameraID: String?) {
        lock.lock()
        let gone = sources.keys.filter { !keys.contains($0) }
        var stop: [Source] = []
        for k in gone {
            if let s = sources.removeValue(forKey: k) { stop.append(s) }
            latest[k] = nil
            sizes[k] = nil
        }
        let new = keys.filter { sources[$0] == nil }
        lock.unlock()
        for s in stop {
            switch s {
            case .camera(let c): c.stop()
            case .display(let d): Task { await d.stop() }
            case .web(let w): Task { @MainActor in w.stop() }
            }
        }
        for key in new {
            let parts = key.split(separator: ":", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { continue }
            let deliver: (CVPixelBuffer, CMTime) -> Void = { [weak self] pb, t in
                guard let self else { return }
                self.lock.lock()
                self.latest[key] = pb
                self.sizes[key] = (CVPixelBufferGetWidth(pb), CVPixelBufferGetHeight(pb))
                let cb = self.onFrame
                self.lock.unlock()
                cb?(key, pb, t)
            }
            if parts[0] == "camera" {
                // One device can't feed two capture sessions well: skip the main camera.
                if parts[1] == mainCameraID { continue }
                let cam = CameraCapture()
                cam.onFrame = deliver
                do { try cam.start(deviceID: parts[1]) } catch { continue }
                lock.lock(); sources[key] = .camera(cam); lock.unlock()
            } else if parts[0] == "web", let url = URL(string: parts[1]) {
                // WebKit lives on the main thread.
                let make = { [weak self] in
                    MainActor.assumeIsolated {
                        let feed = WebFeed(url: url, deliver: deliver)
                        self?.lock.lock(); self?.sources[key] = .web(feed); self?.lock.unlock()
                    }
                }
                if Thread.isMainThread { make() } else { DispatchQueue.main.async(execute: make) }
            } else if parts[0] == "display", let id = UInt32(parts[1]) {
                let screen = ScreenCapture()
                screen.onFrame = deliver
                lock.lock(); sources[key] = .display(screen); lock.unlock()
                Task {
                    try? await screen.start(.init(displayID: id, fps: 30, showCursor: true, systemAudio: false,
                                                  microphone: false, microphoneID: nil))
                }
            }
        }
    }

    /// The newest frame of each feed, by key.
    func frames() -> [String: CVPixelBuffer] {
        lock.lock(); defer { lock.unlock() }
        return latest
    }

    /// Frame sizes of feeds that have sent one, by key.
    func frameSizes() -> [String: (Int, Int)] {
        lock.lock(); defer { lock.unlock() }
        return sizes
    }
}
