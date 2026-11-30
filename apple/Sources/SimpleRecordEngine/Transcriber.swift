@preconcurrency import AVFoundation
import Foundation
import SimpleRecordKit
@preconcurrency import Speech

/// Captions from a recording's microphone, recognised on this Mac (nothing
/// is sent anywhere). Uses the cleaned-up mic when there is one.
public enum Transcriber {
    public static func authorize() async -> Bool {
        let status = await withCheckedContinuation { c in
            SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0) }
        }
        return status == .authorized
    }

    public static func captions(files: ProjectFiles, micTrack: Int, locale: Locale = .current,
                                progress: @escaping @Sendable (Double) -> Void) async throws -> [Caption] {
        guard await authorize() else {
            throw EngineError("Allow Speech Recognition in System Settings › Privacy & Security to make captions")
        }
        guard let recognizer = SFSpeechRecognizer(locale: locale) ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US")),
              recognizer.isAvailable else { throw EngineError("Speech recognition isn't available") }
        guard recognizer.supportsOnDeviceRecognition else {
            throw EngineError("On-device speech recognition isn't available for \(recognizer.locale.identifier)")
        }
        let audio = try await micAudio(files: files, micTrack: micTrack)
        defer { if audio != files.enhancedMic { try? FileManager.default.removeItem(at: audio) } }
        let duration = try await AVURLAsset(url: audio).load(.duration).seconds

        let request = SFSpeechURLRecognitionRequest(url: audio)
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        request.taskHint = .dictation

        let words: [TimedWord] = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<[TimedWord], Error>) in
                let done = Once()
                var collected: [TimedWord] = []
                _ = recognizer.recognitionTask(with: request) { result, error in
                    if let result {
                        let segs = result.bestTranscription.segments
                        collected = segs.map { TimedWord($0.substring, start: $0.timestamp, end: $0.timestamp + $0.duration) }
                        if let last = segs.last, duration > 0 { progress(min(0.99, last.timestamp / duration)) }
                        if result.isFinal { done.run { c.resume(returning: collected) } }
                    } else if let error {
                        // Silence or no speech ends with an error but nothing to show.
                        done.run { collected.isEmpty ? c.resume(throwing: error) : c.resume(returning: collected) }
                    }
                }
            }
        } onCancel: {}
        progress(1)
        return Caption.lines(from: words)
    }

    /// The microphone on its own, as a file speech recognition can read.
    private static func micAudio(files: ProjectFiles, micTrack: Int) async throws -> URL {
        if FileManager.default.fileExists(atPath: files.enhancedMic.path) { return files.enhancedMic }
        let asset = AVURLAsset(url: files.screen)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard micTrack < tracks.count else { throw EngineError("The recording has no microphone track") }
        let comp = AVMutableComposition()
        guard let t = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw EngineError("Can't read the microphone")
        }
        try t.insertTimeRange(try await tracks[micTrack].load(.timeRange), of: tracks[micTrack], at: .zero)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mic-\(UUID().uuidString).m4a")
        guard let session = AVAssetExportSession(asset: comp, presetName: AVAssetExportPresetAppleM4A) else {
            throw EngineError("Can't read the microphone")
        }
        try await session.export(to: url, as: .m4a)
        return url
    }
}

/// Runs its closure once, from whichever callback gets there first.
private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    func run(_ f: () -> Void) {
        lock.lock()
        guard !fired else { lock.unlock(); return }
        fired = true
        lock.unlock()
        f()
    }
}
