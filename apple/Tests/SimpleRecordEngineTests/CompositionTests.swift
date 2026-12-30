@preconcurrency import AVFoundation
import Metal
import SimpleRecordKit
import XCTest
@testable import SimpleRecordEngine

final class CompositionTests: XCTestCase {
    private var folder = FileManager.default.temporaryDirectory

    override func setUpWithError() throws {
        try XCTSkipIf(MTLCreateSystemDefaultDevice() == nil, "No graphics processor")
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("composition-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
    }

    private func movie(_ url: URL, frames: Int) async throws {
        let w = try MovieWriter(url: url, width: 320, height: 240, fps: 30, codec: .h264, megabits: 2)
        w.start(at: .zero)
        for i in 0..<frames {
            var pb: CVPixelBuffer?
            CVPixelBufferCreate(nil, 320, 240, kCVPixelFormatType_32BGRA, MetalContext.bgraAttributes as CFDictionary, &pb)
            w.append(try XCTUnwrap(pb), at: CMTime(value: CMTimeValue(i), timescale: 30))
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        try await w.finish(at: CMTime(value: CMTimeValue(frames), timescale: 30))
    }

    /// `clips` of a two second screen with a one second camera.
    private func composition(clips: [Clip]) async throws -> ProjectComposition {
        let files = ProjectFiles(folder)
        try await movie(files.screen, frames: 60)
        try await movie(files.camera, frames: 30)
        return try await build(clips: clips)
    }

    /// `clips` of the movies already in the folder.
    private func build(clips: [Clip]) async throws -> ProjectComposition {
        let files = ProjectFiles(folder)
        let rec = RecordingInfo(fps: 30, duration: 2, screenWidth: 320, screenHeight: 240, cameraWidth: 320, cameraHeight: 240)
        var project = EditProject(name: "Test", recording: rec, look: Look())
        project.clips = clips
        let state = ProjectRenderState(project: project, log: nil, cursors: nil, compositor: Compositor())
        return try await ProjectComposition.make(files: files, box: ProjectRenderBox(state),
                                                 renderSize: CGSize(width: 320, height: 240), frameRate: 30)
    }

    func testAShortCameraHoldsItsLastFrame() async throws {
        let comp = try await composition(clips: [Clip(start: 0, end: 2)])
        let tracks = try await comp.asset.loadTracks(withMediaType: .video)
        XCTAssertEqual(tracks.count, 2)
        for t in tracks {
            let range = try await t.load(.timeRange)
            XCTAssertEqual(range.end.seconds, 2, accuracy: 0.05)
        }
    }

    func testClipsPastTheCamerasEndHoldItToo() async throws {
        let comp = try await composition(clips: [Clip(start: 1.25, end: 1.75)])
        let tracks = try await comp.asset.loadTracks(withMediaType: .video)
        XCTAssertEqual(tracks.count, 2, "the camera is gone")
        for t in tracks {
            let range = try await t.load(.timeRange)
            XCTAssertEqual(range.end.seconds, 0.5, accuracy: 0.05)
        }
    }

    /// Every moment has exactly one instruction, whatever the speeds.
    func testInstructionsCoverTheEditWithoutGaps() async throws {
        let comp = try await composition(clips: [Clip(start: 0, end: 0.333), Clip(start: 0.5, end: 1.111, speed: 1.5),
                                                 Clip(start: 1.2, end: 2)])
        var at = CMTime.zero
        for i in comp.video.instructions {
            XCTAssertEqual(CMTimeCompare(i.timeRange.start, at), 0)
            at = i.timeRange.end
        }
        let length = try await comp.asset.load(.duration)
        XCTAssertEqual(at.seconds, length.seconds, accuracy: 0.002)
    }

    /// AVFoundation rounds scaled times to nanoseconds, which can put the end
    /// of a sped-up clip past the last instruction: exports then fail
    /// (-11841), or run on after the edit's end if they're let to.
    func testSpedUpEndingsStopExactlyWhereTheEditDoes() async throws {
        let files = ProjectFiles(folder)
        try await movie(files.screen, frames: 60)
        try await movie(files.camera, frames: 30)
        for i in 0..<60 {
            let start = 0.5 + Double(i) / 600
            for speed in [1.5, 2, 3] {
                let comp = try await build(clips: [Clip(start: 0, end: 0.4), Clip(start: start, end: 2, speed: speed)])
                let whole = CMTimeRange(start: .zero, duration: try await comp.asset.load(.duration))
                let valid = try await comp.video.isValid(for: comp.asset, timeRange: whole, validationDelegate: nil)
                XCTAssertTrue(valid, "from \(start) s at \(speed)x")
                for t in comp.asset.tracks {
                    XCTAssertEqual(CMTimeCompare(t.timeRange.end, try XCTUnwrap(comp.video.instructions.last).timeRange.end), 0,
                                   "\(t.mediaType.rawValue) from \(start) s at \(speed)x")
                }
                let ticks = whole.end.seconds * 600
                XCTAssertEqual(ticks, ticks.rounded(), accuracy: 1e-7, "from \(start) s at \(speed)x")
            }
        }
    }

    /// Changing the speed of sound leaves some over after the edit's end.
    func testSpedUpSoundEndsWithThePicture() async throws {
        let files = ProjectFiles(folder)
        let silent = folder.appendingPathComponent("silent.mov"), tone = folder.appendingPathComponent("tone.caf")
        try await movie(silent, frames: 60)
        do {
            let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2))
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 96000))
            buffer.frameLength = 96000
            for c in 0..<2 { for i in 0..<96000 { buffer.floatChannelData![c][i] = 0.3 * sin(Float(i) * 0.0576) } }
            try AVAudioFile(forWriting: tone, settings: format.settings).write(from: buffer)
        }
        let both = AVMutableComposition()
        let sources = [(AVURLAsset(url: silent), AVMediaType.video), (AVURLAsset(url: tone), .audio)]
        for (asset, type) in sources {
            let from = try await asset.loadTracks(withMediaType: type)[0]
            let to = try XCTUnwrap(both.addMutableTrack(withMediaType: type, preferredTrackID: kCMPersistentTrackID_Invalid))
            try to.insertTimeRange(CMTimeRange(start: .zero, duration: CMTime(value: 2, timescale: 1)), of: from, at: .zero)
        }
        let session = try XCTUnwrap(AVAssetExportSession(asset: both, presetName: AVAssetExportPresetPassthrough))
        try await session.export(to: files.screen, as: .mov)

        var project = EditProject(name: "Test", recording: RecordingInfo(fps: 30, duration: 2, screenWidth: 320, screenHeight: 240,
                                                                         systemAudioTrack: 0), look: Look())
        project.clips = [Clip(start: 0, end: 1), Clip(start: 1, end: 2, speed: 2)]
        let box = ProjectRenderBox(ProjectRenderState(project: project, log: nil, cursors: nil, compositor: Compositor()))
        let url = folder.appendingPathComponent("sped.mp4")
        try await ProjectExporter.export(files: files, box: box, options: .init(longSide: 320, fps: 30, codec: .h264, container: .mp4),
                                         to: url) { _ in }
        let made = AVURLAsset(url: url)
        for type in [AVMediaType.video, .audio] {
            let range = try await made.loadTracks(withMediaType: type)[0].load(.timeRange)
            XCTAssertEqual(range.end.seconds, 1.5, accuracy: 0.02, type.rawValue)
        }
    }

    /// H.264 above 1440p is encoded without AVAssetExportSession: it has the
    /// whole frame rate, and cancelling ends it and keeps the earlier file.
    func testLargeH264KeepsItsFrameRateAndCanBeCancelled() async throws {
        let files = ProjectFiles(folder)
        try await movie(files.screen, frames: 60)
        var project = EditProject(name: "Test", recording: RecordingInfo(fps: 30, duration: 2, screenWidth: 3840, screenHeight: 2160),
                                  look: Look())
        project.clips = [Clip(start: 0, end: 2)]
        let box = ProjectRenderBox(ProjectRenderState(project: project, log: nil, cursors: nil, compositor: Compositor()))
        let options = ProjectExporter.Options(longSide: 3840, fps: 60, codec: .h264, container: .mp4)
        let url = folder.appendingPathComponent("large.mp4")

        try Data("earlier".utf8).write(to: url)
        let started = expectation(description: "started")
        started.assertForOverFulfill = false
        let task = Task {
            try await ProjectExporter.export(files: files, box: box, options: options, to: url) { if $0 > 0 { started.fulfill() } }
        }
        await fulfillment(of: [started], timeout: 20)
        task.cancel()
        do { try await task.value; XCTFail("it went on") } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        XCTAssertEqual(try Data(contentsOf: url), Data("earlier".utf8))
        let left = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.contains("unfinished") }
        XCTAssertEqual(left, [])

        try await ProjectExporter.export(files: files, box: box, options: options, to: url) { _ in }
        let track = try await AVURLAsset(url: url).loadTracks(withMediaType: .video)[0]
        let (size, rate) = try await track.load(.naturalSize, .nominalFrameRate)
        XCTAssertEqual(size, CGSize(width: 3840, height: 2160))
        XCTAssertEqual(rate, 60, accuracy: 0.5)
    }

    func testNothingLeftToPlayIsAnError() async throws {
        do {
            _ = try await composition(clips: [])
            XCTFail("an edit without clips was built")
        } catch {
            XCTAssertTrue(error is EngineError, "\(error)")
        }
    }
}

/// An export only ever replaces a file with a whole one.
final class WholeFileTests: XCTestCase {
    private var folder = FileManager.default.temporaryDirectory
    private var url: URL { folder.appendingPathComponent("Recording.mp4") }

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("whole-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: url)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
    }

    private func contents() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path)
    }

    func testReplacesTheFileWhenDone() async throws {
        let old = url
        try await WholeFile.write(to: url) { part in
            XCTAssertEqual(try String(contentsOf: old, encoding: .utf8), "old")
            try Data("new".utf8).write(to: part)
        }
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "new")
        XCTAssertEqual(try contents(), ["Recording.mp4"])
    }

    func testAFailureLeavesTheEarlierFile() async throws {
        do {
            try await WholeFile.write(to: url) { part in
                try Data("half".utf8).write(to: part)
                throw EngineError("disk full")
            }
            XCTFail("the failure was swallowed")
        } catch {
            XCTAssertEqual(error.localizedDescription, "disk full")
        }
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "old")
        XCTAssertEqual(try contents(), ["Recording.mp4"])
    }

    func testCancellingLeavesTheEarlierFile() async throws {
        let url = url
        let task = Task {
            try await WholeFile.write(to: url) { part in
                try Data("half".utf8).write(to: part)
                try? await Task.sleep(nanoseconds: 10_000_000_000)
            }
        }
        task.cancel()
        let result = await task.result
        XCTAssertThrowsError(try result.get())
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "old")
        XCTAssertEqual(try contents(), ["Recording.mp4"])
    }
}
