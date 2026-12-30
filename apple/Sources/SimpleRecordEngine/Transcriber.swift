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
        let (audio, offset) = try await micAudio(files: files, micTrack: micTrack)
        defer { if audio != files.enhancedMic { try? FileManager.default.removeItem(at: audio) } }
        let duration = try await AVURLAsset(url: audio).load(.duration).seconds

        let request = SFSpeechURLRecognitionRequest(url: audio)
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        request.taskHint = .dictation

        let listener = Listener(duration: duration, progress: progress)
        let words = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<[TimedWord], Error>) in
                listener.start(recognizer, request, c)
            }
        } onCancel: {
            listener.cancel()
        }
        progress(1)
        return Caption.lines(from: words.map { TimedWord($0.text, start: $0.start + offset, end: $0.end + offset) })
    }

    /// The microphone on its own, as a file speech recognition can read, and
    /// how far into the recording it starts.
    private static func micAudio(files: ProjectFiles, micTrack: Int) async throws -> (URL, Double) {
        if FileManager.default.fileExists(atPath: files.enhancedMic.path) { return (files.enhancedMic, 0) }
        let asset = AVURLAsset(url: files.screen)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard micTrack < tracks.count else { throw EngineError("The recording has no microphone track") }
        let comp = AVMutableComposition()
        guard let t = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw EngineError("Can't read the microphone")
        }
        let range = try await tracks[micTrack].load(.timeRange)
        try t.insertTimeRange(range, of: tracks[micTrack], at: .zero)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mic-\(UUID().uuidString).m4a")
        guard let session = AVAssetExportSession(asset: comp, presetName: AVAssetExportPresetAppleM4A) else {
            throw EngineError("Can't read the microphone")
        }
        try await session.export(to: url, as: .m4a)
        return (url, range.start.seconds)
    }
}

/// One recognition: gathers its results and answers once, with the words,
/// the error or the cancellation.
private final class Listener: @unchecked Sendable {
    private let lock = NSLock()
    private let duration: Double
    private let progress: @Sendable (Double) -> Void
    private var recognizer: SFSpeechRecognizer?
    private var task: SFSpeechRecognitionTask?
    private var answer: CheckedContinuation<[TimedWord], Error>?
    private var cancelled = false
    /// Words of finished phrases.
    private var heard: [TimedWord] = []
    /// Words of the phrase being recognised.
    private var hearing: [TimedWord] = []

    init(duration: Double, progress: @escaping @Sendable (Double) -> Void) {
        self.duration = duration; self.progress = progress
    }

    func start(_ recognizer: SFSpeechRecognizer, _ request: SFSpeechRecognitionRequest,
               _ answer: CheckedContinuation<[TimedWord], Error>) {
        lock.lock()
        self.answer = answer
        self.recognizer = recognizer
        let stop = cancelled
        lock.unlock()
        if stop { finish(.failure(CancellationError())); return }
        let task = recognizer.recognitionTask(with: request) { [self] result, error in
            if let result { hear(result) } else if let error { end(error) }
        }
        lock.lock()
        self.task = task
        let stopNow = cancelled
        lock.unlock()
        if stopNow { task.cancel() }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let task = task
        lock.unlock()
        task?.cancel()
        finish(.failure(CancellationError()))
    }

    private func hear(_ result: SFSpeechRecognitionResult) {
        let words = result.bestTranscription.segments.map {
            TimedWord($0.substring, start: $0.timestamp, end: $0.timestamp + $0.duration)
        }
        lock.lock()
        // Metadata comes with the end of a phrase; its words' times are then
        // final, and the next result may start afresh after them.
        if result.isFinal || result.speechRecognitionMetadata != nil {
            heard = TimedWord.merging(heard, with: words)
            hearing = []
        } else {
            hearing = words
        }
        let all = heard
        lock.unlock()
        if let last = words.last, duration > 0 { progress(min(0.99, last.start / duration)) }
        if result.isFinal { finish(.success(all)) }
    }

    private func end(_ error: Error) {
        lock.lock()
        // An unfinished phrase counts once its words have times.
        let timed = (hearing.last?.start ?? 0) > 0
        let all = heard.isEmpty ? hearing : timed ? TimedWord.merging(heard, with: hearing) : heard
        lock.unlock()
        // Silence at the end is an error too, but what was heard stands.
        finish(all.isEmpty ? .failure(error) : .success(all))
    }

    private func finish(_ result: Result<[TimedWord], Error>) {
        lock.lock()
        let answer = answer
        self.answer = nil
        task = nil
        recognizer = nil
        lock.unlock()
        answer?.resume(with: result)
    }
}
