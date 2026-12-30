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

    private struct Tag {
        var type: UInt8
        var ts: UInt32
        var body: [UInt8]
        /// On keyframes: the decoder configuration and frame size, sent
        /// ahead of the first one and whenever they change.
        var config: Config?
    }
    private struct Config: Equatable { var record: [UInt8]; var width: Int; var height: Int }

    private let url: RTMPURL
    private let key: String
    private let lock = NSLock()
    private var queue = StreamQueue<Tag>(dropsAudio: false)
    private var wake: CheckedContinuation<Void, Never>?
    private var stopped = false
    private var wantKeyframe = false
    private var task: Task<Void, Never>?
    /// Host time of the first frame: 0 on the stream's clock.
    private var startPTS: Double?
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

    /// Ends the stream: the server is told in the background.
    public func stop() {
        lock.lock()
        let was = stopped
        stopped = true
        let w = wake; wake = nil
        lock.unlock()
        w?.resume()
        task?.cancel()
        if !was { onState?(.stopped) }
    }

    /// Reports a state, unless `stop` already reported the last one.
    private func report(_ s: State) {
        if !isStopped { onState?(s) }
    }

    // MARK: Feeding

    public func video(_ sb: CMSampleBuffer) {
        guard let data = sb.dataBuffer, let fmt = sb.formatDescription else { return }
        let key = sb.isKeyframe
        let pts = sb.presentationTimeStamp.seconds
        guard pts.isFinite, lock.withLock({ queue.admits(video: true, key: key, at: pts) }) else { return }
        var bytes = [UInt8](repeating: 0, count: CMBlockBufferGetDataLength(data))
        CMBlockBufferCopyDataBytes(data, atOffset: 0, dataLength: bytes.count, destination: &bytes)
        var config: Config?
        if key, let record = Self.avcC(fmt) {
            let size = CMVideoFormatDescriptionGetDimensions(fmt)
            config = Config(record: record, width: Int(size.width), height: Int(size.height))
        }
        push(type: 9, body: FLV.video(key: key, data: bytes), at: pts, config: config)
    }

    public func audio(_ p: LiveAudio.Packet) {
        // None from before the first frame: it has no place on the stream's clock.
        guard lock.withLock({ startPTS.map { p.pts >= $0 } ?? false && queue.admits(video: false, key: false, at: p.pts) }) else { return }
        push(type: 8, body: FLV.audio(p.data), at: p.pts, config: nil)
    }

    public var backlog: Double { lock.withLock { queue.span } }

    /// Just connected: a fresh keyframe gets the stream going at once.
    public func takeKeyframeRequest() -> Bool {
        lock.withLock {
            defer { wantKeyframe = false }
            return wantKeyframe
        }
    }

    private func push(type: UInt8, body: [UInt8], at pts: Double, config: Config?) {
        lock.lock()
        let start = startPTS ?? pts
        startPTS = start
        // 32 bits of milliseconds: wraps after 49 days, as RTMP has it.
        let ts = UInt32(truncatingIfNeeded: Int64(max(0, (pts - start) * 1000).rounded()))
        queue.append(Tag(type: type, ts: ts, body: body, config: config), video: type == 9, at: pts)
        let w = wake; wake = nil
        lock.unlock()
        w?.resume()
    }

    private func next() async -> Tag? {
        while true {
            enum Step { case stop, tag(Tag), wait }
            let step: Step = lock.withLock {
                if stopped { return .stop }
                if let item = queue.next() { return .tag(item.value) }
                return .wait
            }
            switch step {
            case .stop: return nil
            case .tag(let t): return t
            case .wait: break
            }
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                lock.lock()
                if stopped || !queue.items.isEmpty { lock.unlock(); c.resume(); return }
                wake = c
                lock.unlock()
            }
        }
    }

    // MARK: Connection

    private func run() async {
        var retry = ReconnectPolicy()
        report(.connecting)
        while !isStopped {
            var liveSince: Date?
            do {
                let conn = try await Connection.open(url)
                defer { conn.close() }
                try await handshake(conn)
                let sid = try await publish(conn)
                conn.published()
                liveSince = Date()
                lock.withLock { queue.connected(); wantKeyframe = true }
                try await stream(conn, sid: sid)
            } catch {
                lock.withLock { queue.disconnected() }
                if isStopped { break }
                // Servers may quote the key back.
                let why = redacting([key], in: error.localizedDescription)
                Log.app.error("RTMP \(self.url.host, privacy: .public): \(why, privacy: .public)")
                guard let wait = retry.wait(afterLive: liveSince.map { Date().timeIntervalSince($0) } ?? 0) else {
                    report(.failed(why))
                    return
                }
                report(.reconnecting(why))
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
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
                // releaseStream and FCPublish (2 and 3) are optional: some servers don't know them.
                let optional = v.count > 1 && (v[1] == .number(2) || v[1] == .number(3))
                if (name == "_error" && !optional) || (name == "onStatus" && AMF.status(v)?["level"]?.string == "error") {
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
        if r.count > 3, case .number(let n) = r[3] { sid = UInt32(exactly: n) ?? 1 }
        try await command(c, sid: sid, [.string("publish"), .number(5), .null, .string(key), .string("live")])
        _ = try await wait(c, for: "publish") {
            $0.first?.string == "onStatus" && (AMF.status($0)?["code"]?.string?.contains("Publish.Start") ?? false)
        }
        return sid
    }

    private func stream(_ c: Connection, sid: UInt32) async throws {
        var sent: Config?
        var bytes = 0
        var window = Date()
        report(.live(kbps: 0))
        // Answers pings, and ends the connection when the server does or
        // reports an error.
        let reader = Task { [self] in
            do {
                while !Task.isCancelled {
                    for m in try await c.messages() {
                        try await answerPing(c, m)
                        guard m.type == 20 else { continue }
                        let v = AMF.all(m.payload)
                        if AMF.status(v)?["level"]?.string == "error" {
                            throw EngineError("The server ended the stream: \(AMF.statusText(v))")
                        }
                    }
                }
            } catch {
                c.fail(error)
            }
        }
        defer { reader.cancel() }
        while let t = await next() {
            if let config = t.config, config != sent {
                try await send(c, csid: RTMPChunk.audio, type: 18, sid: sid, ts: t.ts, Self.metadata(config))
                try await send(c, csid: RTMPChunk.video, type: 9, sid: sid, ts: t.ts, FLV.videoHeader(avcC: config.record))
                if sent == nil { try await send(c, csid: RTMPChunk.audio, type: 8, sid: sid, ts: t.ts, FLV.audioHeader()) }
                sent = config
            }
            // Nothing plays without the parameter sets.
            guard sent != nil else { continue }
            try await send(c, csid: t.type == 9 ? RTMPChunk.video : RTMPChunk.audio, type: t.type, sid: sid, ts: t.ts, t.body)
            bytes += t.body.count
            let dt = Date().timeIntervalSince(window)
            if dt >= 2 {
                report(.live(kbps: Int(Double(bytes) * 8 / dt / 1000)))
                bytes = 0
                window = Date()
            }
        }
        // Stopped: tell the server, so it doesn't wait for us to come back.
        try? await command(c, sid: 0, [.string("FCUnpublish"), .number(6), .null, .string(key)])
        try? await command(c, sid: 0, [.string("deleteStream"), .number(7), .null, .number(Double(sid))])
    }

    private static func metadata(_ c: Config) -> [UInt8] {
        AMF.command([.string("@setDataFrame"), .string("onMetaData"), .ecma([
            ("width", .number(Double(c.width))), ("height", .number(Double(c.height))),
            ("videocodecid", .number(7)), ("audiocodecid", .number(10)),
            ("audiosamplerate", .number(48000)), ("stereo", .bool(true)), ("encoder", .string("SimpleRecord")),
        ])])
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

    /// Longest a connection may take to publish, and a send to be taken.
    private static let openTime = 25.0, sendTime = 10.0
    private let lock = NSLock()
    /// Why the connection was ended from this side.
    private var reason: Error?
    private var openBy: DispatchTime?
    private var sending = 0
    private var sendBy: DispatchTime?
    private var watchdog: DispatchSourceTimer?

    private init(_ c: NWConnection) { conn = c }

    /// Ends the connection if the server stops answering or taking data: a
    /// network that goes silent reports nothing for minutes.
    private func watch(on queue: DispatchQueue) {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 1, repeating: 1.0)
        t.setEventHandler { [weak self] in
            guard let self else { return }
            let now = DispatchTime.now()
            let late = self.lock.withLock { (self.openBy.map { now > $0 } ?? false) || (self.sendBy.map { now > $0 } ?? false) }
            if late { self.fail(EngineError("The server stopped answering")) }
        }
        lock.withLock {
            openBy = DispatchTime.now() + Self.openTime
            watchdog = t
        }
        t.resume()
    }

    /// Published: from here only sends are timed.
    func published() { lock.withLock { openBy = nil } }

    /// Ends the connection; what waits on it throws `error`.
    func fail(_ error: Error) {
        lock.withLock { if reason == nil { reason = error } }
        close()
    }

    private func why(_ error: Error) -> Error { lock.withLock { reason } ?? error }

    static func open(_ u: RTMPURL) async throws -> Connection {
        let params: NWParameters = u.tls ? .tls : .tcp
        if let tcp = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options { tcp.noDelay = true }
        let c = NWConnection(host: NWEndpoint.Host(u.host), port: NWEndpoint.Port(rawValue: u.port)!, using: params)
        let me = Connection(c)
        let queue = DispatchQueue(label: "rtmp.net")
        do {
            try await me.connect(on: queue, host: u.host)
        } catch {
            me.close()
            throw error
        }
        me.watch(on: queue)
        return me
    }

    private func connect(on queue: DispatchQueue, host: String) async throws {
        let c = conn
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
            c.start(queue: queue)
            DispatchQueue.global().asyncAfter(deadline: .now() + 10) {
                once.run { k.resume(throwing: EngineError("Can't connect to \(host)")) }
            }
        }
        c.stateUpdateHandler = nil
    }

    func close() {
        lock.withLock {
            watchdog?.cancel()
            watchdog = nil
        }
        conn.cancel()
    }

    func send(_ bytes: [UInt8]) async throws {
        lock.withLock {
            sending += 1
            if sendBy == nil { sendBy = DispatchTime.now() + Self.sendTime }
        }
        try await withCheckedThrowingContinuation { (k: CheckedContinuation<Void, Error>) in
            conn.send(content: Data(bytes), completion: .contentProcessed { [self] e in
                lock.withLock {
                    sending -= 1
                    sendBy = sending > 0 ? DispatchTime.now() + Self.sendTime : nil
                }
                if let e { k.resume(throwing: why(e)) } else { k.resume() }
            })
        }
    }

    private func receive() async throws -> [UInt8] {
        try await withCheckedThrowingContinuation { (k: CheckedContinuation<[UInt8], Error>) in
            conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [self] data, _, done, e in
                if let e { k.resume(throwing: why(e)); return }
                if let data, !data.isEmpty { k.resume(returning: [UInt8](data)); return }
                k.resume(throwing: why(EngineError(done ? "The server closed the connection" : "No data")))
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
