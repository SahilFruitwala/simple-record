import AVFoundation
import SimpleRecordKit
import XCTest
@testable import SimpleRecordEngine

/// Values gathered from callbacks on other threads.
private final class Bag<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [T] = []
    func add(_ v: T) { lock.withLock { items.append(v) } }
    var all: [T] { lock.withLock { items } }
}

private let origin = 1000.0

private func pcm(_ samples: [Float], channels: Int = 2, at time: Double) throws -> CMSampleBuffer {
    try XCTUnwrap(PCM.buffer(samples, channels: channels, at: CMTime(seconds: time, preferredTimescale: 48000)))
}

/// Mono 16-bit PCM, as many microphones deliver it.
private func pcm16(_ samples: [Int16], rate: Double, at time: Double) throws -> CMSampleBuffer {
    var asbd = AudioStreamBasicDescription(mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
                                           mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
                                           mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2,
                                           mChannelsPerFrame: 1, mBitsPerChannel: 16, mReserved: 0)
    var format: CMAudioFormatDescription?
    CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0,
                                   magicCookie: nil, extensions: nil, formatDescriptionOut: &format)
    let bytes = samples.count * 2
    var memory: CMBlockBuffer?
    CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: bytes, blockAllocator: nil,
                                       customBlockSource: nil, offsetToData: 0, dataLength: bytes,
                                       flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &memory)
    let block = try XCTUnwrap(memory)
    _ = samples.withUnsafeBytes {
        CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: bytes)
    }
    var out: CMSampleBuffer?
    CMAudioSampleBufferCreateReadyWithPacketDescriptions(
        allocator: nil, dataBuffer: block, formatDescription: try XCTUnwrap(format), sampleCount: samples.count,
        presentationTimeStamp: CMTime(seconds: time, preferredTimescale: 1_000_000), packetDescriptions: nil,
        sampleBufferOut: &out)
    return try XCTUnwrap(out)
}

/// `seconds` of silence from `start` in 10 ms buffers, with a 1 ms click at `click`.
private func feed(_ audio: LiveAudio, from start: Double, seconds: Double, click: Double) throws {
    let at = Int(((click - start) * 48000).rounded())
    for b in 0..<Int((seconds * 100).rounded()) {
        var s = [Float](repeating: 0, count: 960)
        for i in 0..<480 where (at..<(at + 48)).contains(b * 480 + i) { s[i * 2] = 0.8; s[i * 2 + 1] = 0.8 }
        audio.add(try pcm(s, at: start + Double(b) / 100), kind: .system)
    }
}

private func frame(_ shade: Int) throws -> CVPixelBuffer {
    var made: CVPixelBuffer?
    CVPixelBufferCreate(nil, 320, 240, kCVPixelFormatType_32BGRA,
                        [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary, &made)
    let pb = try XCTUnwrap(made)
    CVPixelBufferLockBaseAddress(pb, [])
    if let p = CVPixelBufferGetBaseAddress(pb) { memset(p, Int32(shade % 256), CVPixelBufferGetDataSize(pb)) }
    CVPixelBufferUnlockBaseAddress(pb, [])
    return pb
}

/// `count` encoded frames at 30 fps from `origin`.
private func video(_ count: Int) throws -> [CMSampleBuffer] {
    let bag = Bag<CMSampleBuffer>()
    let e = try LiveEncoder(width: 320, height: 240, fps: 30, bitrate: 1_000_000, keyframeSeconds: 1, onSample: { bag.add($0) })
    for i in 0..<count { e.encode(try frame(i * 4), at: origin + Double(i) / 30) }
    e.stop()
    return bag.all
}

/// The loudest moment, in seconds.
private func loudest(_ parts: [(time: Double, samples: [Float])]) -> (time: Double, level: Float) {
    var best = (time: 0.0, level: Float(0))
    for p in parts {
        for i in 0..<(p.samples.count / 2) where abs(p.samples[i * 2]) > best.level {
            best = (p.time + Double(i) / 48000, abs(p.samples[i * 2]))
        }
    }
    return best
}

final class LiveAudioTests: XCTestCase {
    private func assertUnbroken(_ packets: [LiveAudio.Packet], file: StaticString = #filePath, line: UInt = #line) {
        for (a, b) in zip(packets, packets.dropFirst()) {
            XCTAssertEqual(b.pts - a.pts, 1024 / 48000, accuracy: 1e-6, file: file, line: line)
        }
    }

    /// Two sources at different rates, one with a hole, give one unbroken run of packets.
    func testPacketsFollowOnWithoutGaps() throws {
        let audio = try LiveAudio()
        let bag = Bag<LiveAudio.Packet>()
        audio.onPacket = { bag.add($0) }
        for i in 0..<300 {
            let t = Double(i) / 100
            if !(1.0..<1.3).contains(t) {
                audio.add(try pcm([Float](repeating: 0.1, count: 960), at: origin + t), kind: .system)
            }
            if t >= 0.2 {
                audio.add(try pcm16([Int16](repeating: 1000, count: 441), rate: 44100, at: origin + t), kind: .microphone)
            }
        }
        let packets = bag.all
        assertUnbroken(packets)
        XCTAssertEqual(try XCTUnwrap(packets.first).pts, origin, accuracy: 0.06)
        XCTAssertGreaterThan(try XCTUnwrap(packets.last).pts, origin + 2.8)
    }

    /// Services drop a stream without sound: silence is sent when nothing plays.
    func testSilenceWithoutSources() throws {
        let audio = try LiveAudio()
        let bag = Bag<LiveAudio.Packet>()
        audio.onPacket = { bag.add($0) }
        for i in 0..<300 { audio.advance(to: origin + Double(i) / 100) }
        XCTAssertGreaterThan(bag.all.count, 120)
        assertUnbroken(bag.all)
    }

    /// The encoder's delay (44 ms) is in the timestamps, so sound decodes in place.
    func testSoundStaysInPlace() throws {
        let audio = try LiveAudio()
        let bag = Bag<LiveAudio.Packet>()
        audio.onPacket = { bag.add($0) }
        try feed(audio, from: origin, seconds: 1.5, click: origin + 0.7)
        let decoder = try AACDecoder()
        let found = loudest(bag.all.map { ($0.pts, decoder.decode($0)) })
        XCTAssertGreaterThan(found.level, 0.2)
        XCTAssertEqual(found.time, origin + 0.7, accuracy: 0.005)
    }

    /// The latencies move the sound, later for a positive shift.
    func testShiftMovesTheSound() throws {
        let audio = try LiveAudio()
        let bag = Bag<LiveAudio.Packet>()
        audio.onPacket = { bag.add($0) }
        for i in 0..<20 { audio.add(try pcm([Float](repeating: 0, count: 960), at: origin + Double(i) / 100), kind: .system, shift: 0.25) }
        XCTAssertEqual(try XCTUnwrap(bag.all.first).pts, origin + 0.25, accuracy: 0.06)
    }
}

final class LiveEncoderTests: XCTestCase {
    func testForcedKeyframeAndFilledPlaces() throws {
        let bag = Bag<CMSampleBuffer>()
        let e = try LiveEncoder(width: 320, height: 240, fps: 30, bitrate: 1_000_000, keyframeSeconds: 10,
                                onSample: { bag.add($0) })
        for i in 0..<10 { e.encode(try frame(i), at: origin + Double(i) / 30) }
        e.forceKeyframe()
        e.encode(try frame(200), at: origin + 10.0 / 30)
        // Two places nothing was composed for.
        e.encode(try frame(210), at: origin + 13.0 / 30, missed: [origin + 11.0 / 30, origin + 12.0 / 30])
        e.stop()
        let frames = bag.all.map { (place: Int((($0.presentationTimeStamp.seconds - origin) * 30).rounded()), key: $0.isKeyframe) }
        XCTAssertEqual(frames.map { $0.place }, Array(0..<14))
        XCTAssertEqual(frames.filter { $0.key }.map { $0.place }, [0, 10])
    }
}

final class ReplayBufferTests: XCTestCase {
    /// A save plays, is as long as what was kept, and has its sound in place
    /// in one track.
    func testSavesAPlayableClip() async throws {
        let replay = ReplayBuffer(seconds: 30)
        for sb in try video(60) { replay.video(sb) }
        let audio = try LiveAudio()
        audio.onPacket = { replay.audio($0) }
        try feed(audio, from: origin - 0.5, seconds: 2.8, click: origin + 1.2)

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("replay-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        try await replay.save(to: url)

        let asset = AVURLAsset(url: url)
        let playable = try await asset.load(.isPlayable)
        XCTAssertTrue(playable)
        let seconds = try await asset.load(.duration).seconds
        XCTAssertEqual(seconds, 2, accuracy: 0.05)
        let pictures = try await asset.loadTracks(withMediaType: .video)
        XCTAssertEqual(pictures.count, 1)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        XCTAssertEqual(tracks.count, 1)

        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false,
            AVLinearPCMIsBigEndianKey: false,
        ])
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        var parts: [(time: Double, samples: [Float])] = []
        while let sb = output.copyNextSampleBuffer() {
            if let s = PCM.stereo(sb) { parts.append((sb.presentationTimeStamp.seconds, s.samples)) }
        }
        let found = loudest(parts)
        XCTAssertGreaterThan(found.level, 0.1)
        XCTAssertEqual(found.time, 1.2, accuracy: 0.01)
    }

    func testNothingToSaveIsAnError() async {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("replay-\(UUID().uuidString).mp4")
        do {
            try await ReplayBuffer(seconds: 30).save(to: url)
            XCTFail("Saved an empty buffer")
        } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }
}

final class SRTCryptoTests: XCTestCase {
    func testKeyingMaterial() throws {
        let sek = (0..<16).map { UInt8($0 * 0x11 & 0xff) }
        let c = try SRTCrypto(passphrase: "0123456789", salt: [UInt8](repeating: 7, count: 16), sek: sek)
        XCTAssertEqual(c.km.count, 16 + 16 + 24)
        XCTAssertEqual(Array(c.km[..<4]), [0x12, 0x20, 0x29, 0x01])
        XCTAssertEqual(c.km[15], 4)
        // CTR undoes itself, and depends on the sequence number.
        let plain = Array("hello transport stream".utf8)
        var a = plain, b = plain
        c.apply(seq: 42, &a)
        c.apply(seq: 43, &b)
        XCTAssertNotEqual(a, plain)
        XCTAssertNotEqual(a, b)
        c.apply(seq: 42, &a)
        XCTAssertEqual(a, plain)
    }
}

/// Just enough of an RTMP server for one publisher, on a local port.
private final class RTMPServer: @unchecked Sendable {
    let port: UInt16
    private let listener: Int32
    let messages = Bag<RTMPMessage>()
    /// Called for each message, on the server's thread.
    var onMessage: ((RTMPMessage) -> Void)?

    init() throws {
        listener = socket(AF_INET, SOCK_STREAM, 0)
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let fd = listener
        let bound = withUnsafeMutablePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { a in
                bind(fd, a, size) == 0 && listen(fd, 1) == 0 && getsockname(fd, a, &size) == 0
            }
        }
        port = UInt16(bigEndian: addr.sin_port)
        if !bound { throw EngineError("No local port") }
    }

    func start() {
        let t = Thread { [self] in serve() }
        t.start()
    }

    private func serve() {
        let c = accept(listener, nil, nil)
        close(listener)
        guard c >= 0 else { return }
        defer { close(c) }
        var on: Int32 = 1
        setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        func write(_ b: [UInt8]) { _ = b.withUnsafeBytes { Darwin.send(c, $0.baseAddress, b.count, 0) } }
        func reply(_ v: [AMF]) {
            write(RTMPChunk.message(csid: RTMPChunk.command, type: 20, streamID: 0, ts: 0, payload: AMF.command(v), chunkSize: 128))
        }
        var pending: [UInt8] = []
        func more() -> Bool {
            var buf = [UInt8](repeating: 0, count: 65536)
            let n = recv(c, &buf, buf.count, 0)
            guard n > 0 else { return false }
            pending += buf[0..<n]
            return true
        }
        while pending.count < 1537 { guard more() else { return } }
        let c1 = Array(pending[1..<1537])
        pending.removeFirst(1537)
        write([3] + [UInt8](repeating: 0, count: 1536) + c1)
        while pending.count < 1536 { guard more() else { return } }
        pending.removeFirst(1536)
        var reader = RTMPChunkReader()
        while true {
            for m in reader.feed(pending) {
                messages.add(m)
                onMessage?(m)
                guard m.type == 20 else { continue }
                let v = AMF.all(m.payload)
                switch v.first?.string {
                case "connect": reply([.string("_result"), .number(1), .null, .null])
                // Optional commands a server may not know.
                case "releaseStream": reply([.string("_error"), .number(2), .null, .null])
                case "createStream": reply([.string("_result"), .number(4), .null, .number(1)])
                case "publish":
                    reply([.string("onStatus"), .number(0), .null,
                           .object([("level", .string("status")), ("code", .string("NetStream.Publish.Start"))])])
                case "deleteStream": return
                default: break
                }
            }
            pending = []
            guard more() else { return }
        }
    }
}

final class RTMPOutputTests: XCTestCase {
    /// Publishes to a local server: headers ahead of the media, and a clean end.
    func testPublishesToAServer() throws {
        let server = try RTMPServer()
        let frames = try video(5)
        let gotMedia = expectation(description: "sound arrived"), ended = expectation(description: "stream ended")
        gotMedia.assertForOverFulfill = false
        server.onMessage = { m in
            if m.type == 8, m.payload.count > 1, m.payload[1] == 1 { gotMedia.fulfill() }
            if m.type == 20, AMF.all(m.payload).first?.string == "deleteStream" { ended.fulfill() }
        }
        server.start()
        let out = try XCTUnwrap(RTMPOutput(url: "rtmp://127.0.0.1:\(server.port)/live", key: "secret-key"))
        let live = expectation(description: "live")
        live.assertForOverFulfill = false
        out.onState = { if case .live = $0 { live.fulfill() } }
        out.start()
        wait(for: [live], timeout: 30)
        XCTAssertTrue(out.takeKeyframeRequest())
        XCTAssertFalse(out.takeKeyframeRequest())
        // Sound from before the first frame has no place in the stream.
        out.audio(LiveAudio.Packet(data: [1, 2, 3], pts: origin - 1))
        for f in frames { out.video(f) }
        out.audio(LiveAudio.Packet(data: [4, 5, 6], pts: origin + 0.1))
        wait(for: [gotMedia], timeout: 30)
        out.stop()
        wait(for: [ended], timeout: 30)

        let media = server.messages.all.filter { [8, 9, 18].contains($0.type) }
        XCTAssertEqual(media.map(\.type), [18, 9, 8] + [UInt8](repeating: 9, count: 5) + [8])
        // Decoder settings first, then a keyframe.
        XCTAssertEqual(Array(media[1].payload[..<2]), [0x17, 0])
        XCTAssertEqual(Array(media[3].payload[..<2]), [0x17, 1])
        XCTAssertEqual(Array(media[8].payload.suffix(3)), [4, 5, 6])
    }
}
