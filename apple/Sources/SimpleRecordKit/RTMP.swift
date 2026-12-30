import Foundation

// The parts of RTMP that are plain bytes: AMF0 values, URLs, chunking and
// FLV tag bodies. Ported from zerorec's live/rtmp.rs; the network side is
// in the engine.

/// An AMF0 value.
public indirect enum AMF: Equatable, Sendable {
    case number(Double)
    case bool(Bool)
    case string(String)
    case object([(String, AMF)])
    case null
    case undefined
    case ecma([(String, AMF)])
    case array([AMF])

    public static func == (a: AMF, b: AMF) -> Bool {
        switch (a, b) {
        case let (.number(x), .number(y)): x == y
        case let (.bool(x), .bool(y)): x == y
        case let (.string(x), .string(y)): x == y
        case (.null, .null), (.undefined, .undefined): true
        case let (.object(x), .object(y)), let (.ecma(x), .ecma(y)):
            x.count == y.count && zip(x, y).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }
        case let (.array(x), .array(y)): x == y
        default: false
        }
    }

    public func encode(into out: inout [UInt8]) {
        func props(_ kv: [(String, AMF)]) {
            for (k, v) in kv {
                let b = Array(k.utf8)
                out += be16(b.count)
                out += b
                v.encode(into: &out)
            }
            out += [0, 0, 9]
        }
        switch self {
        case .number(let n):
            out.append(0)
            out += withUnsafeBytes(of: n.bitPattern.bigEndian, Array.init)
        case .bool(let b): out += [1, b ? 1 : 0]
        case .string(let s):
            let b = Array(s.utf8)
            out.append(2)
            out += be16(b.count)
            out += b
        case .object(let kv):
            out.append(3)
            props(kv)
        case .null: out.append(5)
        case .undefined: out.append(6)
        case .ecma(let kv):
            out.append(8)
            out += be32(UInt32(kv.count))
            props(kv)
        case .array(let items):
            out.append(0x0A)
            out += be32(UInt32(items.count))
            for v in items { v.encode(into: &out) }
        }
    }

    /// One value from the start of `b` and the bytes it used.
    public static func decode(_ b: ArraySlice<UInt8>) -> (AMF, Int)? {
        let s = b.startIndex
        func at(_ i: Int) -> UInt8? { s + i < b.endIndex ? b[s + i] : nil }
        func props(_ from: Int) -> ([(String, AMF)], Int)? {
            var i = from
            var kv: [(String, AMF)] = []
            while true {
                guard let h = at(i), let l = at(i + 1) else { return nil }
                let n = Int(h) << 8 | Int(l)
                i += 2
                if n == 0, at(i) == 9 { return (kv, i + 1) }
                guard s + i + n <= b.endIndex else { return nil }
                let k = String(decoding: b[(s + i)..<(s + i + n)], as: UTF8.self)
                i += n
                guard let (v, used) = decode(b[(s + i)...]) else { return nil }
                i += used
                kv.append((k, v))
            }
        }
        guard let t = at(0) else { return nil }
        switch t {
        case 0:
            guard s + 9 <= b.endIndex else { return nil }
            let bits = b[(s + 1)..<(s + 9)].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            return (.number(Double(bitPattern: bits)), 9)
        case 1: return at(1).map { (.bool($0 != 0), 2) }
        case 2:
            guard let h = at(1), let l = at(2) else { return nil }
            let n = Int(h) << 8 | Int(l)
            guard s + 3 + n <= b.endIndex else { return nil }
            return (.string(String(decoding: b[(s + 3)..<(s + 3 + n)], as: UTF8.self)), 3 + n)
        case 3: return props(1).map { (.object($0.0), $0.1) }
        case 5: return (.null, 1)
        case 6: return (.undefined, 1)
        case 8: return props(5).map { (.ecma($0.0), $0.1) }
        case 0x0A:
            guard s + 5 <= b.endIndex else { return nil }
            let n = Int(b[(s + 1)..<(s + 5)].reduce(UInt32(0)) { $0 << 8 | UInt32($1) })
            var items: [AMF] = []
            var i = 5
            for _ in 0..<n {
                guard let (v, used) = decode(b[(s + i)...]) else { return nil }
                items.append(v)
                i += used
            }
            return (.array(items), i)
        default: return nil
        }
    }

    /// Every value in `b`, in order.
    public static func all(_ b: [UInt8]) -> [AMF] {
        var v: [AMF] = []
        var i = 0
        while i < b.count, let (a, n) = decode(b[i...]) {
            v.append(a)
            i += n
        }
        return v
    }

    public subscript(key: String) -> AMF? {
        switch self {
        case .object(let kv), .ecma(let kv): kv.first { $0.0 == key }?.1
        default: nil
        }
    }

    public var string: String? { if case .string(let s) = self { s } else { nil } }

    public static func command(_ values: [AMF]) -> [UInt8] {
        var out: [UInt8] = []
        for v in values { v.encode(into: &out) }
        return out
    }
}

func be16(_ n: Int) -> [UInt8] { [UInt8(n >> 8 & 0xff), UInt8(n & 0xff)] }
func be24(_ n: UInt32) -> [UInt8] { [UInt8(n >> 16 & 0xff), UInt8(n >> 8 & 0xff), UInt8(n & 0xff)] }
func be32(_ n: UInt32) -> [UInt8] { [UInt8(n >> 24), UInt8(n >> 16 & 0xff), UInt8(n >> 8 & 0xff), UInt8(n & 0xff)] }

/// Where to publish.
public struct RTMPURL: Equatable, Sendable {
    public var tls: Bool
    public var host: String
    public var port: UInt16
    public var app: String
    public var tcURL: String

    public init?(_ url: String) {
        let u = url.trimmingCharacters(in: .whitespaces)
        let rest: Substring
        if u.hasPrefix("rtmps://") { tls = true; rest = u.dropFirst(8) }
        else if u.hasPrefix("rtmp://") { tls = false; rest = u.dropFirst(7) }
        else { return nil }
        let slash = rest.firstIndex(of: "/")
        let hostport = slash.map { rest[..<$0] } ?? rest
        var app = slash.map { String(rest[rest.index(after: $0)...]) } ?? ""
        while app.hasSuffix("/") { app.removeLast() }
        if let colon = hostport.lastIndex(of: ":") {
            host = String(hostport[..<colon])
            guard let p = UInt16(hostport[hostport.index(after: colon)...]) else { return nil }
            port = p
        } else {
            host = String(hostport)
            port = tls ? 443 : 1935
        }
        guard !host.isEmpty else { return nil }
        self.app = app
        tcURL = "\(tls ? "rtmps" : "rtmp")://\(hostport)/\(app)"
    }
}

public enum RTMPChunk {
    public static let control: UInt8 = 2
    public static let command: UInt8 = 3
    public static let audio: UInt8 = 4
    public static let video: UInt8 = 6

    /// One message split into chunks: a full header, then continuation
    /// headers.
    public static func message(csid: UInt8, type: UInt8, streamID: UInt32, ts: UInt32, payload: [UInt8],
                               chunkSize: Int) -> [UInt8] {
        let ext = ts >= 0xFF_FFFF
        var out: [UInt8] = []
        out.reserveCapacity(payload.count + 16 + payload.count / chunkSize * 5)
        out.append(csid & 0x3f)
        out += be24(ext ? 0xFF_FFFF : ts)
        out += be24(UInt32(payload.count))
        out.append(type)
        out += withUnsafeBytes(of: streamID.littleEndian, Array.init)
        if ext { out += be32(ts) }
        var i = 0
        while i < payload.count {
            if i > 0 {
                out.append(0xC0 | (csid & 0x3f))
                if ext { out += be32(ts) }
            }
            let n = min(chunkSize, payload.count - i)
            out += payload[i..<(i + n)]
            i += n
        }
        return out
    }
}

/// A whole incoming message.
public struct RTMPMessage: Equatable, Sendable {
    public var type: UInt8
    public var streamID: UInt32
    public var payload: [UInt8]
}

/// Reassembles incoming chunks into messages.
public struct RTMPChunkReader {
    private struct State { var ts: UInt32 = 0; var len = 0; var type: UInt8 = 0; var sid: UInt32 = 0; var buf: [UInt8] = []; var extended = false }
    private var chunkSize = 128
    private var states: [UInt32: State] = [:]
    private var data: [UInt8] = []

    public init() {}

    public mutating func feed(_ bytes: [UInt8]) -> [RTMPMessage] {
        data += bytes
        var out: [RTMPMessage] = []
        while let (used, msg) = one() {
            data.removeFirst(used)
            if let m = msg {
                if m.type == 1, m.payload.count >= 4 {
                    chunkSize = Int(m.payload[0..<4].reduce(UInt32(0)) { $0 << 8 | UInt32($1) } & 0x7fff_ffff)
                }
                out.append(m)
            }
        }
        return out
    }

    private mutating func one() -> (Int, RTMPMessage?)? {
        let d = data
        guard let b0 = d.first else { return nil }
        let fmt = Int(b0 >> 6)
        var csid: UInt32, i: Int
        switch b0 & 0x3f {
        case 0:
            guard d.count > 1 else { return nil }
            csid = UInt32(d[1]) + 64; i = 2
        case 1:
            guard d.count > 2 else { return nil }
            csid = UInt32(d[1]) + 64 + UInt32(d[2]) * 256; i = 3
        default: csid = UInt32(b0 & 0x3f); i = 1
        }
        var st = states[csid] ?? State()
        let hdr = [11, 7, 3, 0][fmt]
        guard d.count >= i + hdr else { return nil }
        func be3(_ o: Int) -> UInt32 { UInt32(d[o]) << 16 | UInt32(d[o + 1]) << 8 | UInt32(d[o + 2]) }
        var tsField: UInt32?
        if fmt <= 2 { tsField = be3(i) }
        if fmt <= 1 {
            st.len = Int(be3(i + 3)); st.type = d[i + 6]
            // A new message: what a broken server left unfinished is dropped.
            st.buf = []
        }
        if fmt == 0 { st.sid = d[(i + 7)..<(i + 11)].reversed().reduce(UInt32(0)) { $0 << 8 | UInt32($1) } }
        i += hdr
        if fmt <= 2 { st.extended = tsField == 0xFF_FFFF }
        // Continuation chunks repeat an extended timestamp.
        if st.extended {
            guard d.count >= i + 4 else { return nil }
            let ext = d[i..<(i + 4)].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            if fmt <= 2 { tsField = ext }
            i += 4
        }
        if let t = tsField { st.ts = fmt == 0 ? t : st.ts &+ t }
        let want = min(st.len - st.buf.count, chunkSize)
        guard d.count >= i + want else { return nil }
        st.buf += d[i..<(i + want)]
        i += want
        var msg: RTMPMessage?
        if st.buf.count >= st.len {
            msg = RTMPMessage(type: st.type, streamID: st.sid, payload: st.buf)
            st.buf = []
        }
        states[csid] = st
        return (i, msg)
    }
}

/// FLV tag bodies for H.264 and AAC.
public enum FLV {
    /// AAC-LC, 48 kHz, stereo.
    public static let aacConfig: [UInt8] = [0x11, 0x90]

    public static func videoHeader(avcC: [UInt8]) -> [UInt8] { [0x17, 0, 0, 0, 0] + avcC }

    /// One access unit of 4-byte length-prefixed NAL units.
    public static func video(key: Bool, data: [UInt8]) -> [UInt8] { [key ? 0x17 : 0x27, 1, 0, 0, 0] + data }

    public static func audioHeader() -> [UInt8] { [0xAF, 0] + aacConfig }

    public static func audio(_ raw: [UInt8]) -> [UInt8] { [0xAF, 1] + raw }
}

extension AMF {
    /// The status object of an `onStatus` or `_error` command.
    public static func status(_ v: [AMF]) -> AMF? {
        v.dropFirst(2).first { if case .object = $0 { true } else { false } }
    }

    public static func statusText(_ v: [AMF]) -> String {
        let o = status(v)
        return "\(o?["code"]?.string ?? "") \(o?["description"]?.string ?? "")".trimmingCharacters(in: .whitespaces)
    }
}
