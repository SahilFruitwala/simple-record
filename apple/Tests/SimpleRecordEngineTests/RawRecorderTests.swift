import AVFoundation
import SimpleRecordKit
import XCTest
@testable import SimpleRecordEngine

/// Recordings made of synthetic frames and sound on a clock the test sets,
/// read back from the files.
final class RawRecorderTests: XCTestCase {
    private var folder = URL(fileURLWithPath: "/")

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("recorder-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    // MARK: Pauses

    /// A pause in the middle of a buffer is cut out to the sample: the parts
    /// around it are kept, nothing inside is heard, and later sound follows.
    func testAPauseIsCutOut() async throws {
        let take = try Take(in: folder)
        take.loud = [1.1...3, 3.55...3.75]
        await take.feed(until: 1)
        take.pause(true, at: 1.05)
        await take.feed(until: 3)
        take.pause(false, at: 3.05)
        await take.feed(until: 4.5)
        let length = try await take.finish(at: 4.5)
        XCTAssertEqual(length, 2.5, accuracy: 0.001)
        try await expect([1.55...1.75], in: take)
        let picture = try await videoRange(take.files.screen)
        XCTAssertEqual(picture.end.seconds, 2.5, accuracy: 0.05)
    }

    /// Sound captured before a pause but delivered during it, or after it,
    /// still lands before it.
    func testLateSoundFromBeforeAPause() async throws {
        for delivery in [1.2, 2.05] {
            let take = try Take(in: folder)
            take.loud = [0.8...1]
            await take.feed(until: 0.8)
            take.pause(true, at: 1)
            if delivery > 2 { take.pause(false, at: 2) }
            take.clock.now = delivery
            take.deliverSound(from: 0.8, to: 1)
            if delivery < 2 { take.pause(false, at: 2) }
            take.position = 2
            await take.feed(until: 3)
            let length = try await take.finish(at: 3)
            XCTAssertEqual(length, 2, accuracy: 0.001)
            try await expect([0.8...1], in: take)
        }
    }

    func testStoppingWhilePaused() async throws {
        let take = try Take(in: folder)
        await take.feed(until: 1)
        take.pause(true, at: 1)
        await take.feed(until: 3)
        let length = try await take.finish(at: 3)
        XCTAssertEqual(length, 1, accuracy: 0.001)
        let picture = try await videoRange(take.files.screen)
        XCTAssertEqual(picture.end.seconds, 1, accuracy: 0.05)
    }

    /// The screen sends nothing while it stands still, so a change made
    /// during a pause has to show once the recording goes on.
    func testAChangeDuringAPauseShowsAfterIt() async throws {
        let take = try Take(in: folder)
        await take.feed(until: 1)
        take.pause(true, at: 1)
        take.clock.now = 1.5
        take.recorder.screenFrame(picture(255), at: take.clock.at(1.4))
        await take.recorder.settle()
        take.pause(false, at: 2)
        await take.recorder.settle()
        _ = try await take.finish(at: 3)
        let last = try await lastBrightness(take.files.screen)
        XCTAssertGreaterThan(last, 200)
    }

    // MARK: Sound

    /// Lost buffers become silence: later sound keeps its time.
    func testLostBuffersDontMoveLaterSound() async throws {
        let take = try Take(in: folder)
        take.loud = [2...2.2]
        await take.feed(until: 0.5)
        await take.feed(until: 1, sound: false)
        await take.feed(until: 2.5)
        _ = try await take.finish(at: 2.5)
        try await expect([2...2.2], in: take)
    }

    func testAMicrophoneThatStartsLate() async throws {
        let take = try Take(in: folder)
        take.loud = [2...2.2]
        await take.feed(until: 1.5, sound: false)
        await take.feed(until: 2.5)
        _ = try await take.finish(at: 2.5)
        try await expect([2...2.2], in: take)
    }

    /// A microphone that never sends anything still has its track, or the
    /// project's track numbers would be wrong.
    func testASilentTrackIsStillThere() async throws {
        let take = try Take(in: folder)
        await take.feed(until: 1, sound: false)
        _ = try await take.finish(at: 1)
        let tracks = try await AVURLAsset(url: take.files.screen).loadTracks(withMediaType: .audio)
        XCTAssertEqual(tracks.count, 1)
    }

    /// Other rates and layouts, with a gap in them.
    func testDeviceFormats() async throws {
        for format in [Format(rate: 44100, channels: 2, planar: true), Format(rate: 16000, channels: 1, planar: false),
                       Format(rate: 48000, channels: 2, planar: false)] {
            let take = try Take(in: folder, format: format)
            take.loud = [1.5...1.7]
            await take.feed(until: 0.5)
            await take.feed(until: 1, sound: false)
            await take.feed(until: 2)
            _ = try await take.finish(at: 2)
            try await expect([1.5...1.7], in: take, "\(format)")
        }
    }

    /// A clock 0.35% slow puts samples laid end to end 40 ms early after 12
    /// seconds; eased, they stay in place.
    func testDriftIsCorrected() async throws {
        let take = try Take(in: folder)
        take.loud = [11...11.3]
        let slow = 1.0035
        var sent = 0
        while sent < 12 * 48000 {
            let from = Double(sent) / 48000
            take.clock.now = (from + 1024.0 / 48000) * slow
            let sb = try XCTUnwrap(sound(take.format, from: from, frames: 1024, at: take.clock.at(from * slow), loud: take.loud))
            take.recorder.audio(sb, kind: .microphone)
            if sent % (1024 * 20) == 0 {
                take.recorder.screenFrame(picture(100), at: take.clock.at(from * slow))
                await take.recorder.settle()
            }
            sent += 1024
        }
        _ = try await take.finish(at: 12 * slow)
        try await expect([(11 * slow)...(11.3 * slow)], in: take)
    }

    // MARK: Ends

    /// One frame each and then nothing: both tracks still last to the end.
    func testAStillPictureLastsToTheEnd() async throws {
        let take = try Take(in: folder, camera: true)
        await take.recorder.settle()
        let length = try await take.finish(at: 3)
        XCTAssertEqual(length, 3, accuracy: 0.001)
        for url in [take.files.screen, take.files.camera] {
            let r = try await videoRange(url)
            XCTAssertEqual(r.start.seconds, 0, accuracy: 0.01, url.lastPathComponent)
            XCTAssertEqual(r.end.seconds, 3, accuracy: 0.04, url.lastPathComponent)
        }
        XCTAssertNotNil(take.recorder.savedCamera)
        XCTAssertNil(take.recorder.problem)
    }

    /// A camera that never delivers must not cost the screen recording.
    func testACameraWithoutFramesIsLeftOut() async throws {
        let take = try Take(in: folder, camera: true, firstCamera: false)
        await take.feed(until: 1)
        let length = try await take.finish(at: 1)
        XCTAssertEqual(length, 1, accuracy: 0.001)
        XCTAssertNil(take.recorder.savedCamera)
        XCTAssertNotNil(take.recorder.problem)
        XCTAssertNil(take.recorder.error)
        XCTAssertFalse(FileManager.default.fileExists(atPath: take.files.camera.path))
    }

    // MARK: Recovery

    /// The package as it is on disk while recording, as after a power loss,
    /// makes a project that opens.
    func testRecoversARecordingThatWasCutOff() async throws {
        let take = try Take(in: folder)
        let marker = try RecordingMarker.create(take.files)
        var info = RecordingInfo(fps: 10, duration: 0, screenWidth: 320, screenHeight: 240, cameraWidth: 320, cameraHeight: 240)
        info.micTrack = 0
        try take.files.save(EditProject(name: "Cut off", recording: info, look: Look()))
        var log = EventLog(fps: 10, width: 320, height: 240, pointsWide: 160)
        log.frames = (0..<80).map { CursorSample(t: Double($0) / 10, x: 0.5, y: 0.5, click: $0 == 10) }
        try take.files.append(log)
        await take.feed(until: 8)

        // The encoders write in their own time.
        var cut: ProjectFiles?
        for i in 0..<200 {
            let copy = folder.appendingPathComponent("copy-\(i).simplerecord")
            try FileManager.default.copyItem(at: take.files.folder, to: copy)
            if let s = await RecordingRecovery.length(of: ProjectFiles(copy).screen), s >= 2 {
                cut = ProjectFiles(copy)
                break
            }
            try FileManager.default.removeItem(at: copy)
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        let files = try XCTUnwrap(cut, "nothing readable on disk while recording")
        XCTAssertEqual(ProjectFiles.unfinished(in: folder).map(\.folder.lastPathComponent), [files.folder.lastPathComponent])
        try await RecordingRecovery.recover(files)
        XCTAssertEqual(files.state, .complete)
        let project = try files.load()
        XCTAssertEqual(project.name, "Cut off")
        XCTAssertGreaterThanOrEqual(project.recording.duration, 2)
        XCTAssertLessThan(project.recording.duration, 8.1)
        XCTAssertEqual(project.clips.map(\.end), [project.recording.duration])
        XCTAssertEqual(project.zooms.count, 1)
        XCTAssertFalse(project.recording.hasCamera, "there is no camera file")
        XCTAssertFalse(try files.loadEvents().frames.isEmpty)

        do {
            try await RecordingRecovery.recover(take.files)
            XCTFail("recovered a running recording")
        } catch {}
        _ = try await take.finish(at: 8)
        marker.remove()
    }

    // MARK: Reading back

    private func expect(_ bursts: [ClosedRange<Double>], in take: Take, _ what: String = "",
                        line: UInt = #line) async throws {
        let found = try await loudParts(take.files.screen)
        XCTAssertEqual(found.count, bursts.count, "\(what) \(found)", line: line)
        for (a, b) in zip(found, bursts) {
            XCTAssertEqual(a.lowerBound, b.lowerBound, accuracy: 0.02, what, line: line)
            XCTAssertEqual(a.upperBound, b.upperBound, accuracy: 0.03, what, line: line)
        }
    }

    /// Where the first audio track is loud, in seconds.
    private func loudParts(_ url: URL) async throws -> [ClosedRange<Double>] {
        let asset = AVURLAsset(url: url)
        let track = try await asset.loadTracks(withMediaType: .audio).first
        let reader = try AVAssetReader(asset: asset)
        let out = AVAssetReaderAudioMixOutput(audioTracks: [try XCTUnwrap(track)], audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false,
            AVLinearPCMIsBigEndianKey: false,
        ])
        reader.add(out)
        XCTAssertTrue(reader.startReading())
        var parts: [ClosedRange<Double>] = []
        while let sb = out.copyNextSampleBuffer() {
            guard let pcm = PCMSamples(sb, channels: 1) else { continue }
            let start = sb.presentationTimeStamp.seconds
            for (i, v) in pcm.samples.enumerated() where abs(v) > 0.2 {
                let t = start + Double(i) / pcm.rate
                if let last = parts.last, t - last.upperBound < 0.02 {
                    parts[parts.count - 1] = last.lowerBound...max(t, last.upperBound)
                } else {
                    parts.append(t...t)
                }
            }
        }
        XCTAssertEqual(reader.status, .completed)
        return parts
    }

    private func videoRange(_ url: URL) async throws -> CMTimeRange {
        let track = try await AVURLAsset(url: url).loadTracks(withMediaType: .video).first
        return try await XCTUnwrap(track).load(.timeRange)
    }

    /// The blue of the last frame's middle pixel.
    private func lastBrightness(_ url: URL) async throws -> Int {
        let asset = AVURLAsset(url: url)
        let track = try await asset.loadTracks(withMediaType: .video).first
        let reader = try AVAssetReader(asset: asset)
        let out = AVAssetReaderTrackOutput(track: try XCTUnwrap(track), outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ])
        reader.add(out)
        XCTAssertTrue(reader.startReading())
        var last = -1
        while let sb = out.copyNextSampleBuffer() {
            guard let pb = sb.imageBuffer else { continue }
            CVPixelBufferLockBaseAddress(pb, .readOnly)
            if let base = CVPixelBufferGetBaseAddress(pb) {
                last = Int(base.load(fromByteOffset: CVPixelBufferGetBytesPerRow(pb) * 120 + 160 * 4, as: UInt8.self))
            }
            CVPixelBufferUnlockBaseAddress(pb, .readOnly)
        }
        return last
    }
}

// MARK: - Synthetic media

private struct Format {
    var rate = 48000.0
    var channels = 1
    var planar = false
}

/// A host clock that stands where the test puts it.
private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var seconds = 0.0

    /// Seconds since the recording started.
    var now: Double {
        get { lock.withLock { seconds } }
        set { lock.withLock { seconds = newValue } }
    }

    /// The host time `t` seconds after the recording started.
    func at(_ t: Double) -> CMTime { CMTime(seconds: 1000 + t, preferredTimescale: 1_000_000_000) }
}

/// A recording fed ten frames and ten sound buffers a second.
private final class Take {
    let clock = TestClock()
    let files: ProjectFiles
    let recorder: RawRecorder
    let format: Format
    /// When the microphone hears a tone, on the host clock.
    var loud: [ClosedRange<Double>] = []
    var position = 0.0

    init(in folder: URL, format: Format = Format(), camera: Bool = false, firstCamera: Bool = true) throws {
        self.format = format
        files = ProjectFiles.new(in: folder, name: "Take")
        let clock = clock
        recorder = try RawRecorder(files: files, fps: 30, screenSize: (320, 240), cameraSize: camera ? (320, 240) : nil,
                                   systemAudio: false, microphone: true, firstScreen: picture(100),
                                   firstCamera: camera && firstCamera ? picture(100) : nil, codec: .h264,
                                   outputLatency: 0, tail: 0, clock: { clock.at(clock.now) })
    }

    /// Goes on to `end`, each frame and buffer arriving a tenth of a second
    /// after its start.
    func feed(until end: Double, sound: Bool = true) async {
        while position < end - 0.001 {
            let next = min(position + 0.1, end)
            clock.now = next
            recorder.screenFrame(picture(100), at: clock.at(position))
            if sound { deliverSound(from: position, to: next) }
            position = next
            await recorder.settle()
        }
    }

    func deliverSound(from: Double, to: Double) {
        let first = (from * format.rate).rounded(), last = (to * format.rate).rounded()
        if let sb = sound(format, from: first / format.rate, frames: Int(last - first), at: clock.at(from), loud: loud) {
            recorder.audio(sb, kind: .microphone)
        }
    }

    func pause(_ paused: Bool, at t: Double) {
        clock.now = t
        recorder.setPaused(paused)
    }

    func finish(at t: Double) async throws -> Double {
        clock.now = t
        return try await recorder.finish()
    }
}

private func picture(_ level: UInt8) -> CVPixelBuffer {
    var pb: CVPixelBuffer?
    CVPixelBufferCreate(nil, 320, 240, kCVPixelFormatType_32BGRA,
                        [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary, &pb)
    let buffer = pb!
    CVPixelBufferLockBaseAddress(buffer, [])
    if let base = CVPixelBufferGetBaseAddress(buffer) {
        memset(base, Int32(level), CVPixelBufferGetBytesPerRow(buffer) * 240)
    }
    CVPixelBufferUnlockBaseAddress(buffer, [])
    return buffer
}

/// `frames` samples from second `from` of a microphone that hears a 1 kHz
/// tone during `loud`, stamped `at`.
private func sound(_ f: Format, from: Double, frames: Int, at: CMTime, loud: [ClosedRange<Double>]) -> CMSampleBuffer? {
    var data = [Float](repeating: 0, count: frames * f.channels)
    for i in 0..<frames {
        let t = from + Double(i) / f.rate
        guard loud.contains(where: { $0.contains(t) }) else { continue }
        let v = Float(sin(2 * Double.pi * 1000 * t) * 0.5)
        for c in 0..<f.channels { data[f.planar ? c * frames + i : i * f.channels + c] = v }
    }
    let frameBytes = UInt32(f.planar ? 4 : 4 * f.channels)
    var asbd = AudioStreamBasicDescription(
        mSampleRate: f.rate, mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | (f.planar ? kAudioFormatFlagIsNonInterleaved : 0),
        mBytesPerPacket: frameBytes, mFramesPerPacket: 1, mBytesPerFrame: frameBytes,
        mChannelsPerFrame: UInt32(f.channels), mBitsPerChannel: 32, mReserved: 0)
    var format: CMAudioFormatDescription?
    CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0,
                                   magicCookie: nil, extensions: nil, formatDescriptionOut: &format)
    let bytes = data.count * 4
    var block: CMBlockBuffer?
    CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: bytes, blockAllocator: nil,
                                       customBlockSource: nil, offsetToData: 0, dataLength: bytes,
                                       flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
    guard let format, let block else { return nil }
    CMBlockBufferReplaceDataBytes(with: data, blockBuffer: block, offsetIntoDestination: 0, dataLength: bytes)
    var out: CMSampleBuffer?
    CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block, formatDescription: format,
                                                         sampleCount: frames, presentationTimeStamp: at,
                                                         packetDescriptions: nil, sampleBufferOut: &out)
    return out
}
