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

/// An SRT caller connection over a UDP socket: handshake, data packets,
/// ACK/ACKACK, retransmission on NAK, keepalives, too-late drop.
final class SRTConnection {
    private let fd: Int32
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
        fd = socket(ai.pointee.ai_family, SOCK_DGRAM, IPPROTO_UDP)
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
            close(fd)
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
            close(fd)
            throw EngineError("The SRT server refused the connection: \(SRT.rejectReason(done.kind))")
        }
        if crypto != nil {
            guard let km = done.exts.first(where: { $0.type == SRT.extKMRsp }) else {
                close(fd); throw EngineError("The SRT server didn't accept encryption")
            }
            if km.data.count == 4 {
                close(fd)
                throw EngineError("SRT encryption refused: \(km.data[3] == 3 ? "wrong passphrase" : km.data[3] == 4 ? "the server has no passphrase" : "key exchange failed")")
            }
        }
        guard done.exts.contains(where: { $0.type == SRT.extHSRsp }) else {
            close(fd); throw EngineError("The SRT server sent no handshake response")
        }
        peer = done.socket
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        lastHeard = Date()
    }

    deinit { close(fd) }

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
                if n < 0 { break }
                if n >= 16, buf[0] & 0x80 != 0, (UInt16(buf[0]) << 8 | UInt16(buf[1])) & 0x7FFF == SRT.ctrlHandshake,
                   let h = SRTHandshake.decode(Array(buf[16..<n])), want(h) {
                    return h
                }
            }
        }
        close(fd)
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
        unacked.removeAll { now.timeIntervalSince($0.at) > dropAfter }
        if now.timeIntervalSince(lastHeard) > 5 { throw EngineError("The SRT server stopped answering") }
        if now.timeIntervalSince(lastSent) > 1 { try rawSend(SRT.control(SRT.ctrlKeepalive, info: 0, ts: ts, dest: peer)) }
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
    private var ts: [UInt8] = []
    private var muxer = TS.Muxer()
    private var startPTS: Double?
    private var sentKeyframe = false
    private var stopped = false
    private var thread: Thread?
    public var onState: ((RTMPOutput.State) -> Void)?

    public init(url: SRTURL) { self.url = url }

    public func start() {
        let t = Thread { [weak self] in self?.run() }
        t.name = "srt"
        t.qualityOfService = .userInitiated
        thread = t
        t.start()
    }

    public func stop() {
        lock.withLock { stopped = true }
        onState?(.stopped)
    }

    private func pts90(_ seconds: Double) -> UInt64 {
        if startPTS == nil { startPTS = seconds }
        return UInt64(max(0, (seconds - (startPTS ?? seconds)) * 90_000)) + TS.pcrLead
    }

    public func video(_ sb: CMSampleBuffer) {
        guard let data = sb.dataBuffer, let fmt = sb.formatDescription else { return }
        let key = sb.isKeyframe
        var bytes = [UInt8](repeating: 0, count: CMBlockBufferGetDataLength(data))
        CMBlockBufferCopyDataBytes(data, atOffset: 0, dataLength: bytes.count, destination: &bytes)
        let annexB = TS.annexB(bytes, key: key, paramSets: key ? Self.parameterSets(fmt) : [])
        lock.withLock {
            if !sentKeyframe { guard key else { return }; sentKeyframe = true }
            muxer.video(pts: pts90(sb.presentationTimeStamp.seconds), key: key, annexB, &ts)
            if ts.count > 4_000_000 { ts.removeAll(); sentKeyframe = false } // far behind: start at the next keyframe
        }
    }

    public func audio(_ p: LiveAudio.Packet) {
        lock.withLock {
            guard sentKeyframe else { return }
            muxer.audio(pts: pts90(p.pts), TS.adts(p.data.count) + p.data, &ts)
        }
    }

    private func run() {
        var attempt = 0
        while !lock.withLock({ stopped }) {
            onState?(attempt == 0 ? .connecting : .reconnecting("Reconnecting…"))
            do {
                let conn = try SRTConnection(url)
                attempt = 0
                lock.withLock { ts.removeAll(); sentKeyframe = false; muxer = TS.Muxer() }
                onState?(.live(kbps: 0))
                var window = Date(), bytesAt = 0
                while !lock.withLock({ stopped }) {
                    let chunk: [UInt8] = lock.withLock {
                        let n = min(ts.count, SRT.payload * 32)
                        let n2 = n - n % SRT.payload
                        let c = Array(ts.prefix(n2 > 0 ? n2 : (ts.count >= SRT.payload ? SRT.payload : 0)))
                        ts.removeFirst(c.count)
                        return c
                    }
                    var i = 0
                    while i < chunk.count {
                        try conn.send(Array(chunk[i..<min(i + SRT.payload, chunk.count)]))
                        i += SRT.payload
                    }
                    try conn.poll()
                    if Date().timeIntervalSince(window) >= 2 {
                        onState?(.live(kbps: Int(Double(conn.sentBytes - bytesAt) * 8 / Date().timeIntervalSince(window) / 1000)))
                        bytesAt = conn.sentBytes
                        window = Date()
                    }
                    if chunk.isEmpty { usleep(3000) }
                }
                conn.shutdown()
                return
            } catch {
                if lock.withLock({ stopped }) { return }
                attempt += 1
                Log.app.error("SRT: \(error.localizedDescription, privacy: .public)")
                if attempt >= 6 { onState?(.failed(error.localizedDescription)); return }
                onState?(.reconnecting(error.localizedDescription))
                Thread.sleep(forTimeInterval: Double(min(attempt * 2, 10)))
            }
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
}

extension LiveStreamOutput {
    public var backlog: Double { 0 }
}
