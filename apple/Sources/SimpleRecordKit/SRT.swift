import Foundation

// The byte-level parts of SRT (Secure Reliable Transport, HSv5 caller):
// URLs, sequence numbers, handshakes and control packets. Ported from
// zerorec's live/srt.rs; sockets and crypto are in the engine.

public enum SRT {
    /// TS packets per payload (7 x 188 = 1316 bytes).
    public static let payload = 7 * 188
    public static let seqMask: UInt32 = 0x7FFF_FFFF
    public static let version: UInt32 = 0x0001_0502
    public static let mtu: UInt32 = 1500
    public static let flowWindow: UInt32 = 8192

    public static let ctrlHandshake: UInt16 = 0, ctrlKeepalive: UInt16 = 1, ctrlAck: UInt16 = 2, ctrlNak: UInt16 = 3
    public static let ctrlShutdown: UInt16 = 5, ctrlAckAck: UInt16 = 6
    public static let hsInduction: UInt32 = 1, hsConclusion: UInt32 = 0xFFFF_FFFF, hsMagic: UInt16 = 0x4A17
    public static let extHSReq: UInt16 = 1, extHSRsp: UInt16 = 2, extKMReq: UInt16 = 3, extKMRsp: UInt16 = 4, extSID: UInt16 = 5
    public static let flagHSReq: UInt16 = 1, flagKMReq: UInt16 = 2, flagConfig: UInt16 = 4
    /// TSBPD send and receive, crypto, too-late drop, periodic NAK, retransmit flag.
    public static let srtFlags: UInt32 = 0x3F

    /// `a - b` for 31-bit sequence numbers (wrapping), signed.
    public static func seqDiff(_ a: UInt32, _ b: UInt32) -> Int32 {
        let d = (a &- b) & seqMask
        return d & 0x4000_0000 != 0 ? Int32(bitPattern: d | 0x8000_0000) : Int32(d)
    }

    /// The stream ID as SRT carries it: padded to 4 bytes, each 4-byte
    /// group reversed.
    public static func sidBytes(_ s: String) -> [UInt8] {
        var b = Array(s.utf8.prefix(512))
        while b.count % 4 != 0 { b.append(0) }
        var out: [UInt8] = []
        for i in stride(from: 0, to: b.count, by: 4) { out += b[i..<(i + 4)].reversed() }
        return out
    }

    /// A control packet: header (type, type info, timestamp, destination) and body.
    public static func control(_ kind: UInt16, info: UInt32, ts: UInt32, dest: UInt32, _ cif: [UInt8] = []) -> [UInt8] {
        be32(0x8000_0000 | UInt32(kind) << 16) + be32(info) + be32(ts) + be32(dest) + cif
    }

    public static func rejectReason(_ kind: UInt32) -> String {
        let code = kind &- 1000
        let reasons = ["unknown reason", "system error on the server", "rejected by the server", "server out of resources",
                       "rogue handshake", "server backlog full", "server internal error", "server closing",
                       "SRT version not supported", "rendezvous cookie collision", "wrong passphrase",
                       "the server requires a passphrase", "message API mismatch", "congestion control mismatch",
                       "packet filter mismatch", "group mismatch", "connection timeout", "crypto error"]
        if code < UInt32(reasons.count) { return "\(reasons[Int(code)]) (\(kind))" }
        if (1000..<2000).contains(code) { return "rejected by the server application (code \(code)); check the stream ID" }
        return "rejected (\(kind))"
    }
}

public struct SRTHandshake: Equatable, Sendable {
    public var version: UInt32
    public var enc: UInt16
    public var ext: UInt16
    public var isn: UInt32
    public var kind: UInt32
    public var socket: UInt32
    public var cookie: UInt32
    public var exts: [Ext]

    public struct Ext: Equatable, Sendable {
        public var type: UInt16
        public var data: [UInt8]
        public init(_ type: UInt16, _ data: [UInt8]) { self.type = type; self.data = data }
    }

    public init(version: UInt32, enc: UInt16, ext: UInt16, isn: UInt32, kind: UInt32, socket: UInt32, cookie: UInt32,
                exts: [Ext] = []) {
        self.version = version; self.enc = enc; self.ext = ext; self.isn = isn; self.kind = kind
        self.socket = socket; self.cookie = cookie; self.exts = exts
    }

    public func encode() -> [UInt8] {
        var c = be32(version) + be16(Int(enc)) + be16(Int(ext)) + be32(isn) + be32(SRT.mtu) + be32(SRT.flowWindow)
        c += be32(kind) + be32(socket) + be32(cookie) + [UInt8](repeating: 0, count: 16)
        for e in exts { c += be16(Int(e.type)) + be16(e.data.count / 4) + e.data }
        return c
    }

    public static func decode(_ cif: [UInt8]) -> SRTHandshake? {
        guard cif.count >= 48 else { return nil }
        func u(_ i: Int) -> UInt32 { UInt32(cif[i]) << 24 | UInt32(cif[i + 1]) << 16 | UInt32(cif[i + 2]) << 8 | UInt32(cif[i + 3]) }
        var exts: [Ext] = []
        var i = 48
        while i + 4 <= cif.count {
            let t = UInt16(cif[i]) << 8 | UInt16(cif[i + 1])
            let n = (Int(cif[i + 2]) << 8 | Int(cif[i + 3])) * 4
            i += 4
            guard i + n <= cif.count else { break }
            exts.append(Ext(t, Array(cif[i..<(i + n)])))
            i += n
        }
        return SRTHandshake(version: u(0), enc: UInt16(u(4) >> 16), ext: UInt16(u(4) & 0xFFFF), isn: u(8), kind: u(20),
                            socket: u(24), cookie: u(28), exts: exts)
    }
}

/// `srt://host:port?streamid=...&passphrase=...&latency=MS&pbkeylen=16`.
public struct SRTURL: Equatable, Sendable {
    public var host: String
    public var port: UInt16
    public var streamID: String?
    public var passphrase: String?
    public var latencyMs: UInt32 = 200
    public var keyLength = 16

    public enum Problem: Error, Equatable { case notSRT, noPort, badValue(String) }

    /// A query value without its percent escapes. A stray "%" stays as it
    /// is: dropping the value would lose a passphrase or stream ID silently.
    static func unescape(_ s: Substring) -> String {
        let b = Array(s.utf8)
        func hex(_ c: UInt8) -> UInt8? { Character(UnicodeScalar(c)).hexDigitValue.map { UInt8($0) } }
        var out: [UInt8] = []
        var i = 0
        while i < b.count {
            if b[i] == 0x25, i + 2 < b.count, let h = hex(b[i + 1]), let l = hex(b[i + 2]) {
                out.append(h << 4 | l)
                i += 3
            } else {
                out.append(b[i] == 0x2B ? 0x20 : b[i])
                i += 1
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// A `key` (from the keychain) is the stream ID when the URL has none.
    public static func parse(_ url: String, key: String = "") -> Result<SRTURL, Problem> {
        let u = url.trimmingCharacters(in: .whitespaces)
        guard u.hasPrefix("srt://") else { return .failure(.notSRT) }
        let rest = u.dropFirst(6)
        let parts = rest.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        var addr = String(parts[0])
        while addr.hasSuffix("/") { addr.removeLast() }
        guard let colon = addr.lastIndex(of: ":"), let port = UInt16(addr[addr.index(after: colon)...]) else {
            return .failure(.noPort)
        }
        let host = addr[..<colon].trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        var out = SRTURL(host: host, port: port)
        if parts.count > 1 {
            for kv in parts[1].split(separator: "&") {
                let p = kv.split(separator: "=", maxSplits: 1)
                let k = p.first.map(String.init) ?? ""
                let v = p.count > 1 ? unescape(p[1]) : ""
                switch k {
                case "streamid": out.streamID = v
                case "passphrase": out.passphrase = v
                case "latency":
                    guard let n = UInt32(v) else { return .failure(.badValue("latency")) }
                    out.latencyMs = n
                case "pbkeylen":
                    guard let n = Int(v) else { return .failure(.badValue("pbkeylen")) }
                    out.keyLength = n
                default: break
                }
            }
        }
        if out.streamID == nil, !key.isEmpty { out.streamID = key }
        if let p = out.passphrase, !(10...79).contains(p.utf8.count) { return .failure(.badValue("passphrase (10 to 79 characters)")) }
        guard [16, 24, 32].contains(out.keyLength) else { return .failure(.badValue("pbkeylen (16, 24 or 32)")) }
        out.latencyMs = min(max(out.latencyMs, 20), 8000)
        return .success(out)
    }
}
