import CoreMedia
import Foundation
import Network
import SimpleRecordKit

/// Publishes the live encode to an RTMP(S) server (Twitch, YouTube, Kick,
/// your own): handshake, connect and publish, then FLV-tagged H.264 and
/// AAC. Reconnects on its own if the connection drops, and drops video
/// until the next keyframe when the network falls behind.
public final class RTMPOutput: LiveStreamOutput, @unchecked Sendable {
    public enum State: Equatable, Sendable {
        case connecting
        case live(kbps: Int)
        case reconnecting(String)
        case failed(String)
        case stopped
    }

    private struct Tag { var type: UInt8; var ts: UInt32; var body: [UInt8]; var key: Bool }

    private let url: RTMPURL
    private let key: String
    private let lock = NSLock()
    private var queue: [Tag] = []
    private var wake: CheckedContinuation<Void, Never>?
    private var stopped = false
    private var task: Task<Void, Never>?
    // Media state (fed from encoder threads, under the lock).
    private var avcC: [UInt8]?
    private var startPTS: Double?
    private var needKeyframe = true
    /// The state, on any thread.
    public var onState: ((State) -> Void)?

    public init?(url: String, key: String) {
        guard let u = RTMPURL(url) else { return nil }
        self.url = u
        self.key = key
    }

    public func start() {
        task = Task.detached { [self] in await run() }
    }

    public func stop() {
        lock.lock()
        stopped = true
        let w = wake; wake = nil
        lock.unlock()
        w?.resume()
        task?.cancel()
        onState?(.stopped)
    }

    // MARK: Feeding

    public func video(_ sb: CMSampleBuffer) {
        guard let data = sb.dataBuffer, let fmt = sb.formatDescription else { return }
        let key = sb.isKeyframe
        var bytes = [UInt8](repeating: 0, count: CMBlockBufferGetDataLength(data))
        CMBlockBufferCopyDataBytes(data, atOffset: 0, dataLength: bytes.count, destination: &bytes)
        let pts = sb.presentationTimeStamp.seconds
        lock.lock()
        if avcC == nil, let record = Self.avcC(fmt) { avcC = record }
        if startPTS == nil { startPTS = pts }
        let ts = UInt32(max(0, (pts - (startPTS ?? pts)) * 1000))
        lock.unlock()
        push(Tag(type: 9, ts: ts, body: FLV.video(key: key, data: bytes), key: key))
    }

    public func audio(_ p: LiveAudio.Packet) {
        lock.lock()
        guard let start = startPTS else { lock.unlock(); return }
        let ts = UInt32(max(0, (p.pts - start) * 1000))
        lock.unlock()
        push(Tag(type: 8, ts: ts, body: FLV.audio(p.data), key: false))
    }

    public var backlog: Double {
        lock.withLock {
            guard let first = queue.first, let last = queue.last, last.ts > first.ts else { return 0 }
            return Double(last.ts - first.ts) / 1000
        }
    }

    private func push(_ t: Tag) {
        lock.lock()
        // More than three seconds queued: the network isn't keeping up.
        if let first = queue.first, t.ts > first.ts + 3000 {
            queue.removeAll { $0.type == 9 }
            needKeyframe = true
        }
        if t.type == 9 && needKeyframe {
            guard t.key else { lock.unlock(); return }
            needKeyframe = false
        }
        queue.append(t)
        let w = wake; wake = nil
        lock.unlock()
        w?.resume()
    }

    private func next() async -> Tag? {
        while true {
            enum Step { case stop, tag(Tag), wait }
            let step: Step = lock.withLock {
                if stopped { return .stop }
                if !queue.isEmpty { return .tag(queue.removeFirst()) }
                return .wait
            }
            switch step {
            case .stop: return nil
            case .tag(let t): return t
            case .wait: break
            }
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                lock.lock()
                if stopped || !queue.isEmpty { lock.unlock(); c.resume(); return }
                wake = c
                lock.unlock()
            }
        }
    }

    // MARK: Connection

    private func run() async {
        var attempt = 0
        while !isStopped {
            onState?(attempt == 0 ? .connecting : .reconnecting("Reconnecting…"))
            do {
                let conn = try await Connection.open(url)
                defer { conn.close() }
                try await handshake(conn)
                let sid = try await publish(conn)
                attempt = 0
                lock.withLock { needKeyframe = true; queue.removeAll() }
                try await stream(conn, sid: sid)
            } catch {
                if isStopped { break }
                attempt += 1
                Log.app.error("RTMP: \(error.localizedDescription, privacy: .public)")
                if attempt >= 6 { onState?(.failed(error.localizedDescription)); return }
                onState?(.reconnecting(error.localizedDescription))
                try? await Task.sleep(nanoseconds: UInt64(min(attempt * 2, 10)) * 1_000_000_000)
            }
        }
    }

    private var isStopped: Bool { lock.withLock { stopped } }

    private func handshake(_ c: Connection) async throws {
        var c1 = [UInt8](repeating: 0, count: 1536)
        for i in 8..<1536 { c1[i] = UInt8.random(in: 0...255) }
        try await c.send([3] + c1)
        let s0s1 = try await c.read(1537)
        guard s0s1[0] == 3 else { throw EngineError("Unexpected RTMP version \(s0s1[0])") }
        try await c.send(Array(s0s1[1...]))
        _ = try await c.read(1536)
    }

    private static let outChunk = 4096

    private func send(_ c: Connection, csid: UInt8, type: UInt8, sid: UInt32, ts: UInt32, _ payload: [UInt8]) async throws {
        try await c.send(RTMPChunk.message(csid: csid, type: type, streamID: sid, ts: ts, payload: payload,
                                           chunkSize: Self.outChunk))
    }

    private func command(_ c: Connection, sid: UInt32, _ v: [AMF]) async throws {
        try await send(c, csid: RTMPChunk.command, type: 20, sid: sid, ts: 0, AMF.command(v))
    }

    private func wait(_ c: Connection, for what: String, _ pred: ([AMF]) -> Bool) async throws -> [AMF] {
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            for m in try await c.messages() {
                try await answerPing(c, m)
                guard m.type == 20 else { continue }
                let v = AMF.all(m.payload)
                let name = v.first?.string ?? ""
                if name == "_error" || (name == "onStatus" && AMF.status(v)?["level"]?.string == "error") {
                    throw EngineError("\(what) refused: \(AMF.statusText(v))")
                }
                if pred(v) { return v }
            }
        }
        throw EngineError("Timed out waiting for \(what)")
    }

    private func answerPing(_ c: Connection, _ m: RTMPMessage) async throws {
        if m.type == 4, m.payload.count >= 6, m.payload[0] == 0, m.payload[1] == 6 {
            try await send(c, csid: RTMPChunk.control, type: 4, sid: 0, ts: 0, [0, 7] + m.payload[2..<6])
        }
    }

    private func publish(_ c: Connection) async throws -> UInt32 {
        try await send(c, csid: RTMPChunk.control, type: 1, sid: 0, ts: 0,
                       [UInt8(Self.outChunk >> 24 & 0xff), UInt8(Self.outChunk >> 16 & 0xff),
                        UInt8(Self.outChunk >> 8 & 0xff), UInt8(Self.outChunk & 0xff)])
        try await command(c, sid: 0, [.string("connect"), .number(1), .object([
            ("app", .string(url.app)), ("type", .string("nonprivate")),
            ("flashVer", .string("FMLE/3.0 (compatible; SimpleRecord)")), ("tcUrl", .string(url.tcURL)),
        ])])
        _ = try await wait(c, for: "connect") { $0.first?.string == "_result" && $0.count > 1 && $0[1] == .number(1) }
        try await command(c, sid: 0, [.string("releaseStream"), .number(2), .null, .string(key)])
        try await command(c, sid: 0, [.string("FCPublish"), .number(3), .null, .string(key)])
        try await command(c, sid: 0, [.string("createStream"), .number(4), .null])
        let r = try await wait(c, for: "createStream") { $0.first?.string == "_result" && $0.count > 1 && $0[1] == .number(4) }
        var sid: UInt32 = 1
        if r.count > 3, case .number(let n) = r[3] { sid = UInt32(n) }
        try await command(c, sid: sid, [.string("publish"), .number(5), .null, .string(key), .string("live")])
        _ = try await wait(c, for: "publish") {
            $0.first?.string == "onStatus" && (AMF.status($0)?["code"]?.string?.contains("Publish.Start") ?? false)
        }
        return sid
    }

    private func stream(_ c: Connection, sid: UInt32) async throws {
        var sentHeaders = false
        var bytes = 0
        var window = Date()
        onState?(.live(kbps: 0))
        // Answer pings while streaming.
        let pinger = Task { [self] in
            while !Task.isCancelled {
                guard let msgs = try? await c.messages() else { return }
                for m in msgs { try? await answerPing(c, m) }
            }
        }
        defer { pinger.cancel() }
        while let t = await next() {
            if !sentHeaders {
                // Wait for the first keyframe's parameter sets.
                let record = lock.withLock { avcC }
                guard let record, t.type == 9, t.key else { continue }
                try await send(c, csid: RTMPChunk.video, type: 9, sid: sid, ts: 0, FLV.videoHeader(avcC: record))
                try await send(c, csid: RTMPChunk.audio, type: 8, sid: sid, ts: 0, FLV.audioHeader())
                sentHeaders = true
            }
            try await send(c, csid: t.type == 9 ? RTMPChunk.video : RTMPChunk.audio, type: t.type, sid: sid, ts: t.ts, t.body)
            bytes += t.body.count
            let dt = Date().timeIntervalSince(window)
            if dt >= 2 {
                onState?(.live(kbps: Int(Double(bytes) * 8 / dt / 1000)))
                bytes = 0
                window = Date()
            }
        }
    }

    /// The `avcC` decoder configuration record of an H.264 format.
    static func avcC(_ fmt: CMFormatDescription) -> [UInt8]? {
        guard let ext = CMFormatDescriptionGetExtension(fmt, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms)
                as? [String: Any], let data = ext["avcC"] as? Data else { return nil }
        return [UInt8](data)
    }
}

/// A TCP (or TLS) connection with async send and exact reads.
private final class Connection: @unchecked Sendable {
    private let conn: NWConnection
    private var reader = RTMPChunkReader()
    private var pending: [UInt8] = []

    private init(_ c: NWConnection) { conn = c }

    static func open(_ u: RTMPURL) async throws -> Connection {
        let params: NWParameters = u.tls ? .tls : .tcp
        if let tcp = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options { tcp.noDelay = true }
        let c = NWConnection(host: NWEndpoint.Host(u.host), port: NWEndpoint.Port(rawValue: u.port)!, using: params)
        let me = Connection(c)
        try await withCheckedThrowingContinuation { (k: CheckedContinuation<Void, Error>) in
            let once = OnceFlag()
            c.stateUpdateHandler = { state in
                switch state {
                case .ready: once.run { k.resume() }
                case .failed(let e), .waiting(let e): once.run { k.resume(throwing: e) }
                case .cancelled: once.run { k.resume(throwing: EngineError("Cancelled")) }
                default: break
                }
            }
            c.start(queue: DispatchQueue(label: "rtmp.net"))
            DispatchQueue.global().asyncAfter(deadline: .now() + 10) {
                once.run { k.resume(throwing: EngineError("Can't connect to \(u.host)")) }
            }
        }
        return me
    }

    func close() { conn.cancel() }

    func send(_ bytes: [UInt8]) async throws {
        try await withCheckedThrowingContinuation { (k: CheckedContinuation<Void, Error>) in
            conn.send(content: Data(bytes), completion: .contentProcessed { e in
                if let e { k.resume(throwing: e) } else { k.resume() }
            })
        }
    }

    private func receive() async throws -> [UInt8] {
        try await withCheckedThrowingContinuation { (k: CheckedContinuation<[UInt8], Error>) in
            conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, done, e in
                if let e { k.resume(throwing: e); return }
                if let data, !data.isEmpty { k.resume(returning: [UInt8](data)); return }
                k.resume(throwing: EngineError(done ? "The server closed the connection" : "No data"))
            }
        }
    }

    /// Exactly `n` bytes.
    func read(_ n: Int) async throws -> [UInt8] {
        while pending.count < n { pending += try await receive() }
        let out = Array(pending.prefix(n))
        pending.removeFirst(n)
        return out
    }

    /// Whatever whole messages the next read completes.
    func messages() async throws -> [RTMPMessage] {
        let bytes = pending.isEmpty ? try await receive() : pending
        pending = []
        return reader.feed(bytes)
    }
}

private final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func run(_ f: () -> Void) {
        lock.lock()
        guard !done else { lock.unlock(); return }
        done = true
        lock.unlock()
        f()
    }
}
