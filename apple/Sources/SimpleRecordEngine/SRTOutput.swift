import CommonCrypto
import CoreMedia
import Darwin
import Foundation
import SimpleRecordKit

/// SRT packet encryption: AES-CTR with a random stream key, sent to the
/// receiver wrapped (RFC 3394) in a key derived from the passphrase.
struct SRTCrypto {
    let salt: [UInt8]
    let sek: [UInt8]
    /// The keying material message (KMREQ).
    let km: [UInt8]

    init(passphrase: String, keyLength: Int) throws {
        var salt = [UInt8](repeating: 0, count: 16), sek = [UInt8](repeating: 0, count: keyLength)
        _ = SecRandomCopyBytes(kSecRandomDefault, 16, &salt)
        _ = SecRandomCopyBytes(kSecRandomDefault, keyLength, &sek)
        try self.init(passphrase: passphrase, salt: salt, sek: sek)
    }

    init(passphrase: String, salt: [UInt8], sek: [UInt8]) throws {
        self.salt = salt
        self.sek = sek
        // KEK = PBKDF2-HMAC-SHA1(passphrase, last 8 bytes of the salt, 2048).
        var kek = [UInt8](repeating: 0, count: sek.count)
        let pw = Array(passphrase.utf8)
        let s = Array(salt[8...])
        let r = pw.withUnsafeBufferPointer { p in
            CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), p.baseAddress.map { UnsafeRawPointer($0).assumingMemoryBound(to: Int8.self) },
                                 pw.count, s, s.count, CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1), 2048, &kek, kek.count)
        }
        guard r == kCCSuccess else { throw EngineError("Can't derive the SRT key") }
        var wrapped = [UInt8](repeating: 0, count: sek.count + 8)
        var wrappedLen = wrapped.count
        let w = CCSymmetricKeyWrap(CCWrappingAlgorithm(kCCWRAPAES), CCrfc3394_iv, CCrfc3394_ivLen, kek, kek.count,
                                   sek, sek.count, &wrapped, &wrappedLen)
        guard w == kCCSuccess else { throw EngineError("Can't wrap the SRT key") }
        km = [0x12, 0x20, 0x29, 0x01, 0, 0, 0, 0, 2, 0, 2, 0, 0, 0, 4, UInt8(sek.count / 4)] + salt + wrapped
    }

    /// Encrypts (or decrypts) a payload of packet `seq` in place.
    func apply(seq: UInt32, _ data: inout [UInt8]) {
        var iv = Array(salt[0..<14]) + [0, 0]
        iv[10] ^= UInt8(seq >> 24); iv[11] ^= UInt8(seq >> 16 & 0xff); iv[12] ^= UInt8(seq >> 8 & 0xff); iv[13] ^= UInt8(seq & 0xff)
        var cryptor: CCCryptorRef?
        guard CCCryptorCreateWithMode(CCOperation(kCCEncrypt), CCMode(kCCModeCTR), CCAlgorithm(kCCAlgorithmAES),
                                      CCPadding(ccNoPadding), iv, sek, sek.count, nil, 0, 0,
                                      CCModeOptions(kCCModeOptionCTR_BE), &cryptor) == kCCSuccess, let cryptor else { return }
        defer { CCCryptorRelease(cryptor) }
        var out = [UInt8](repeating: 0, count: data.count)
        var moved = 0
        CCCryptorUpdate(cryptor, data, data.count, &out, out.count, &moved)
        data = out
    }
}

/// A socket, closed exactly once however its owner ends: closing it twice
/// could close a file someone else just opened.
private final class SocketHandle {
    let fd: Int32
    init(_ fd: Int32) { self.fd = fd }
    deinit { if fd >= 0 { close(fd) } }
}

/// An SRT caller connection over a UDP socket: handshake, data packets,
/// ACK/ACKACK, retransmission on NAK, keepalives, too-late drop.
final class SRTConnection {
    private let socketHandle: SocketHandle
    private var fd: Int32 { socketHandle.fd }
    private var peer: UInt32 = 0
    private let start = Date()
    private var nextSeq: UInt32
    private var nextMsg: UInt32 = 1
    private var unacked: [(seq: UInt32, at: Date, packet: [UInt8])] = []
    private let dropAfter: TimeInterval
    private let crypto: SRTCrypto?
    private var lastHeard = Date()
    private var lastSent = Date()
    private(set) var sentBytes = 0

    private var ts: UInt32 { UInt32(truncatingIfNeeded: Int64(Date().timeIntervalSince(start) * 1_000_000)) }

    init(_ u: SRTURL) throws {
        var hints = addrinfo(ai_flags: 0, ai_family: AF_UNSPEC, ai_socktype: SOCK_DGRAM, ai_protocol: IPPROTO_UDP,
                             ai_addrlen: 0, ai_canonname: nil, ai_addr: nil, ai_next: nil)
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(u.host, String(u.port), &hints, &res) == 0, let ai = res else {
            throw EngineError("\(u.host) has no address")
        }
        defer { freeaddrinfo(res) }
        let fd = socket(ai.pointee.ai_family, SOCK_DGRAM, IPPROTO_UDP)
        socketHandle = SocketHandle(fd)
        guard fd >= 0, connect(fd, ai.pointee.ai_addr, ai.pointee.ai_addrlen) == 0 else {
            throw EngineError("Can't reach \(u.host)")
        }
        var size: Int32 = 4 << 20
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &size, socklen_t(MemoryLayout<Int32>.size))
        crypto = try u.passphrase.map { try SRTCrypto(passphrase: $0, keyLength: u.keyLength) }
        let me = (UInt32.random(in: 0...UInt32.max) & 0x3FFF_FFFF) | 1
        let isn = UInt32.random(in: 0...UInt32.max) & SRT.seqMask
        nextSeq = isn
        dropAfter = max(1, Double(u.latencyMs) * 1.25 / 1000 + 0.02)

        // Induction: learn the listener's cookie.
        let induction = SRTHandshake(version: 4, enc: 0, ext: 2, isn: isn, kind: SRT.hsInduction, socket: me, cookie: 0)
        let reply = try exchange(SRT.control(SRT.ctrlHandshake, info: 0, ts: 0, dest: 0, induction.encode())) { $0.kind == SRT.hsInduction }
        guard reply.version == 5, reply.ext == SRT.hsMagic else {
            throw EngineError("The server doesn't speak SRT 1.3+ (handshake version \(reply.version))")
        }
        // Conclusion: our settings.
        let latency = min(u.latencyMs, 0xFFFF)
        var exts = [SRTHandshake.Ext(SRT.extHSReq, be32w(SRT.version) + be32w(SRT.srtFlags) + be32w(latency << 16 | latency))]
        var flags = SRT.flagHSReq
        if let c = crypto { exts.append(.init(SRT.extKMReq, c.km)); flags |= SRT.flagKMReq }
        if let sid = u.streamID { exts.append(.init(SRT.extSID, SRT.sidBytes(sid))); flags |= SRT.flagConfig }
        let conclusion = SRTHandshake(version: 5, enc: crypto == nil ? 0 : UInt16(u.keyLength / 8), ext: flags, isn: isn,
                                      kind: SRT.hsConclusion, socket: me, cookie: reply.cookie, exts: exts)
        let done = try exchange(SRT.control(SRT.ctrlHandshake, info: 0, ts: ts, dest: 0, conclusion.encode())) { $0.kind != SRT.hsInduction }
        guard done.kind == SRT.hsConclusion else {
            throw EngineError("The SRT server refused the connection: \(SRT.rejectReason(done.kind))")
        }
        if crypto != nil {
            guard let km = done.exts.first(where: { $0.type == SRT.extKMRsp }) else {
                throw EngineError("The SRT server didn't accept encryption")
            }
            if km.data.count == 4 {
                throw EngineError("SRT encryption refused: \(km.data[3] == 3 ? "wrong passphrase" : km.data[3] == 4 ? "the server has no passphrase" : "key exchange failed")")
            }
        }
        guard done.exts.contains(where: { $0.type == SRT.extHSRsp }) else {
            throw EngineError("The SRT server sent no handshake response")
        }
        peer = done.socket
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        lastHeard = Date()
    }

    /// Sends a handshake until a matching reply arrives (3 s).
    private func exchange(_ packet: [UInt8], want: (SRTHandshake) -> Bool) throws -> SRTHandshake {
        var tv = timeval(tv_sec: 0, tv_usec: 250_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        let deadline = Date().addingTimeInterval(3)
        var buf = [UInt8](repeating: 0, count: 2048)
        while Date() < deadline {
            _ = packet.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, packet.count, 0) }
            while true {
                let n = recv(fd, &buf, buf.count, 0)
                if n < 0 {
                    // Nothing listens there: say so, instead of asking again at full speed.
                    if errno == ECONNREFUSED { throw EngineError("The SRT server refused the connection (is it listening?)") }
                    break
                }
                if n >= 16, buf[0] & 0x80 != 0, (UInt16(buf[0]) << 8 | UInt16(buf[1])) & 0x7FFF == SRT.ctrlHandshake,
                   let h = SRTHandshake.decode(Array(buf[16..<n])), want(h) {
                    return h
                }
            }
        }
        throw EngineError("The SRT server didn't answer (is it listening, and is UDP allowed?)")
    }

    private func rawSend(_ p: [UInt8]) throws {
        let r = p.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, p.count, 0) }
        if r < 0 {
            if errno == EAGAIN || errno == EWOULDBLOCK || errno == ENOBUFS { return } // lost; the receiver asks again
            if errno == ECONNREFUSED { throw EngineError("The SRT server went away") }
            throw EngineError("SRT send failed (\(errno))")
        }
        lastSent = Date()
        sentBytes += p.count
    }

    /// One payload (at most 1316 bytes of TS) as a data packet.
    func send(_ payload: [UInt8]) throws {
        let seq = nextSeq
        nextSeq = (seq + 1) & SRT.seqMask
        let msg = nextMsg
        nextMsg = msg >= 0x03FF_FFFF ? 1 : msg + 1
        let kk: UInt32 = crypto == nil ? 0 : 1
        var body = payload
        crypto?.apply(seq: seq, &body)
        let p = be32w(seq) + be32w(0b11 << 30 | kk << 27 | msg) + be32w(ts) + be32w(peer) + body
        try rawSend(p)
        unacked.append((seq, Date(), p))
        sent += 1
        if unacked.count > Int(SRT.flowWindow) { unacked.removeFirst() }
    }

    /// Handles what the receiver sent (ACKs, loss reports), drops packets
    /// too late to play, keeps the connection alive.
    func poll() throws {
        var buf = [UInt8](repeating: 0, count: 1500)
        while true {
            let n = recv(fd, &buf, buf.count, 0)
            if n < 0 {
                if errno == ECONNREFUSED { throw EngineError("The SRT server went away") }
                break
            }
            guard n >= 16, buf[0] & 0x80 != 0 else { continue }
            lastHeard = Date()
            let kind = (UInt16(buf[0]) << 8 | UInt16(buf[1])) & 0x7FFF
            let info = UInt32(buf[4]) << 24 | UInt32(buf[5]) << 16 | UInt32(buf[6]) << 8 | UInt32(buf[7])
            let cif = Array(buf[16..<n])
            func word(_ i: Int) -> UInt32 {
                UInt32(cif[4 * i]) << 24 | UInt32(cif[4 * i + 1]) << 16 | UInt32(cif[4 * i + 2]) << 8 | UInt32(cif[4 * i + 3])
            }
            switch kind {
            case SRT.ctrlAck where cif.count >= 4:
                let acked = word(0) & SRT.seqMask
                unacked.removeAll { SRT.seqDiff($0.seq, acked) < 0 }
                if cif.count >= 16 { try rawSend(SRT.control(SRT.ctrlAckAck, info: info, ts: ts, dest: peer)) }
            case SRT.ctrlNak:
                var lost: [(UInt32, UInt32)] = []
                var i = 0
                while 4 * i + 4 <= cif.count {
                    let w = word(i)
                    if w & 0x8000_0000 != 0, 4 * i + 8 <= cif.count {
                        lost.append((w & SRT.seqMask, word(i + 1) & SRT.seqMask)); i += 2
                    } else {
                        lost.append((w & SRT.seqMask, w & SRT.seqMask)); i += 1
                    }
                }
                for (a, b) in lost {
                    for u in unacked where SRT.seqDiff(u.seq, a) >= 0 && SRT.seqDiff(u.seq, b) <= 0 {
                        var p = u.packet
                        p[4] |= 0x04 // retransmitted
                        try rawSend(p)
                    }
                }
            case SRT.ctrlShutdown:
                throw EngineError("The SRT server closed the connection")
            default: break
            }
        }
        let now = Date()
        let waiting = unacked.count
        unacked.removeAll { now.timeIntervalSince($0.at) > dropAfter }
        late += waiting - unacked.count
        if now.timeIntervalSince(lastHeard) > 5 { throw EngineError("The SRT server stopped answering") }
        if now.timeIntervalSince(lastSent) > 1 { try rawSend(SRT.control(SRT.ctrlKeepalive, info: 0, ts: ts, dest: peer)) }
    }

    /// Packets sent, and those never acknowledged in time to be played.
    private var sent = 0, late = 0

    /// The share of packets the network lost for good since the last call.
    func takeLoss() -> Double {
        defer { sent = 0; late = 0 }
        return Double(late) / Double(max(sent, 1))
    }

    func shutdown() {
        let p = SRT.control(SRT.ctrlShutdown, info: 0, ts: ts, dest: peer, [0, 0, 0, 0])
        _ = p.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, p.count, 0) }
    }
}

private func be32w(_ n: UInt32) -> [UInt8] { [UInt8(n >> 24), UInt8(n >> 16 & 0xff), UInt8(n >> 8 & 0xff), UInt8(n & 0xff)] }

/// Streams the live encode as MPEG-TS over SRT (OBS, vMix, MediaMTX,
/// FFmpeg/libsrt listeners). Reconnects on its own.
public final class SRTOutput: LiveStreamOutput, @unchecked Sendable {
    private let url: SRTURL
    private let lock = NSLock()
    /// Frames and sound already muxed: whole TS packets, one item each.
    private var queue = StreamQueue<[UInt8]>(dropsAudio: true)
    private var muxer = TS.Muxer()
    /// Host time of the first frame: 0 on the stream's clock.
    private var startPTS: Double?
    private var wantKeyframe = false
    /// Over 2% of the packets were lost for good in the last two seconds.
    private var losing = false
    private var stopped = false
    public var onState: ((RTMPOutput.State) -> Void)?

    public init(url: SRTURL) { self.url = url }

    public func start() {
        let t = Thread { [weak self] in self?.run() }
        t.name = "srt"
        t.qualityOfService = .userInitiated
        t.start()
    }

    public func stop() {
        let was = lock.withLock { () -> Bool in
            defer { stopped = true }
            return stopped
        }
        if !was { onState?(.stopped) }
    }

    private var isStopped: Bool { lock.withLock { stopped } }

    /// Reports a state, unless `stop` already reported the last one.
    private func report(_ s: RTMPOutput.State) {
        if !isStopped { onState?(s) }
    }

    /// 90 kHz stream time, far enough in that the clock reference is never
    /// negative.
    private static func pts90(_ pts: Double, from start: Double) -> UInt64 {
        UInt64(max(0, (pts - start) * 90_000).rounded()) + TS.pcrLead
    }

    public func video(_ sb: CMSampleBuffer) {
        guard let data = sb.dataBuffer, let fmt = sb.formatDescription else { return }
        let key = sb.isKeyframe
        let pts = sb.presentationTimeStamp.seconds
        guard pts.isFinite, lock.withLock({ queue.admits(video: true, key: key, at: pts) }) else { return }
        var bytes = [UInt8](repeating: 0, count: CMBlockBufferGetDataLength(data))
        CMBlockBufferCopyDataBytes(data, atOffset: 0, dataLength: bytes.count, destination: &bytes)
        let annexB = TS.annexB(bytes, key: key, paramSets: key ? Self.parameterSets(fmt) : [])
        lock.withLock {
            let start = startPTS ?? pts
            startPTS = start
            var out: [UInt8] = []
            muxer.video(pts: Self.pts90(pts, from: start), key: key, annexB, &out)
            queue.append(out, video: true, at: pts)
        }
    }

    public func audio(_ p: LiveAudio.Packet) {
        lock.withLock {
            // None from before the first frame: it has no place on the stream's clock.
            guard let start = startPTS, p.pts >= start, queue.admits(video: false, key: false, at: p.pts) else { return }
            var out: [UInt8] = []
            muxer.audio(pts: Self.pts90(p.pts, from: start), TS.adts(p.data.count) + p.data, &out)
            queue.append(out, video: false, at: p.pts)
        }
    }

    /// UDP always takes what it is given and SRT drops what is late, so a
    /// slow network shows as loss rather than a queue: reported as a backlog
    /// long enough to lower the bitrate.
    public var backlog: Double { lock.withLock { max(queue.span, losing ? 1.5 : 0) } }

    /// Just connected: a fresh keyframe gets the stream going at once.
    public func takeKeyframeRequest() -> Bool {
        lock.withLock {
            defer { wantKeyframe = false }
            return wantKeyframe
        }
    }

    private func run() {
        var retry = ReconnectPolicy()
        report(.connecting)
        while !isStopped {
            var liveSince: Date?
            do {
                let conn = try SRTConnection(url)
                if isStopped { conn.shutdown(); return }
                liveSince = Date()
                lock.withLock {
                    queue.connected()
                    muxer = TS.Muxer()
                    wantKeyframe = true
                    losing = false
                }
                report(.live(kbps: 0))
                try send(over: conn)
                conn.shutdown()
                return
            } catch {
                lock.withLock { queue.disconnected(); losing = false }
                if isStopped { return }
                // Servers may quote the stream ID back.
                let why = redacting([url.passphrase ?? "", url.streamID ?? ""], in: error.localizedDescription)
                Log.app.error("SRT \(self.url.host, privacy: .public): \(why, privacy: .public)")
                guard let wait = retry.wait(afterLive: liveSince.map { Date().timeIntervalSince($0) } ?? 0) else {
                    report(.failed(why))
                    return
                }
                report(.reconnecting(why))
                let until = Date().addingTimeInterval(wait)
                while Date() < until, !isStopped { Thread.sleep(forTimeInterval: 0.05) }
            }
        }
    }

    /// Sends what is queued until `stop`.
    private func send(over conn: SRTConnection) throws {
        var window = Date(), bytesAt = 0
        while !isStopped {
            let items = lock.withLock { queue.takeAll() }
            for item in items {
                // The tail too, so a frame goes out as soon as it is ready.
                var i = 0
                while i < item.value.count {
                    let end = min(i + SRT.payload, item.value.count)
                    try conn.send(Array(item.value[i..<end]))
                    i = end
                }
            }
            try conn.poll()
            let dt = Date().timeIntervalSince(window)
            if dt >= 2 {
                let loss = conn.takeLoss()
                lock.withLock { losing = loss > 0.02 }
                report(.live(kbps: Int(Double(conn.sentBytes - bytesAt) * 8 / dt / 1000)))
                bytesAt = conn.sentBytes
                window = Date()
            }
            if items.isEmpty { usleep(3000) }
        }
    }

    /// SPS and PPS of an H.264 format.
    static func parameterSets(_ fmt: CMFormatDescription) -> [[UInt8]] {
        var count = 0
        CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: 0, parameterSetPointerOut: nil,
                                                           parameterSetSizeOut: nil, parameterSetCountOut: &count,
                                                           nalUnitHeaderLengthOut: nil)
        return (0..<count).compactMap { i in
            var p: UnsafePointer<UInt8>?
            var n = 0
            guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: i, parameterSetPointerOut: &p,
                                                                     parameterSetSizeOut: &n, parameterSetCountOut: nil,
                                                                     nalUnitHeaderLengthOut: nil) == noErr, let p else { return nil }
            return Array(UnsafeBufferPointer(start: p, count: n))
        }
    }
}

/// What a live stream output takes: the shared encode and mixed audio.
public protocol LiveStreamOutput: AnyObject, Sendable {
    var onState: ((RTMPOutput.State) -> Void)? { get set }
    func start()
    func stop()
    func video(_ sb: CMSampleBuffer)
    func audio(_ p: LiveAudio.Packet)
    /// Seconds of media waiting to be sent: grows when the network can't keep up.
    var backlog: Double { get }
    /// Whether it needs a keyframe now (it just connected); asking clears it.
    func takeKeyframeRequest() -> Bool
}

extension LiveStreamOutput {
    public var backlog: Double { 0 }
    public func takeKeyframeRequest() -> Bool { false }
}
