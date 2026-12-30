import Foundation

// MPEG transport stream muxing (ISO/IEC 13818-1) for SRT: H.264 video and
// AAC audio, with the tables ahead of every keyframe and the clock
// reference on the video. Ported from zerorec's live/ts.rs.

public enum TS {
    public static let packet = 188
    static let pidPAT: UInt16 = 0, pidPMT: UInt16 = 0x1000, pidVideo: UInt16 = 0x100, pidAudio: UInt16 = 0x101
    /// Presentation times run this far (90 kHz, 0.7 s) ahead of the clock
    /// reference: the receiver's decoder buffer.
    public static let pcrLead: UInt64 = 63_000

    /// CRC-32/MPEG-2 of PSI sections.
    public static func crc32(_ data: [UInt8]) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for b in data {
            crc ^= UInt32(b) << 24
            for _ in 0..<8 { crc = crc & 0x8000_0000 != 0 ? (crc << 1) ^ 0x04C1_1DB7 : crc << 1 }
        }
        return crc
    }

    /// A 33-bit timestamp in the 5-byte PES form with a 4-bit prefix.
    public static func pesTimestamp(_ prefix: UInt8, _ t: UInt64) -> [UInt8] {
        let t = t & 0x1_FFFF_FFFF
        return [(prefix << 4) | (UInt8(truncatingIfNeeded: t >> 29) & 0x0E) | 1, UInt8(truncatingIfNeeded: t >> 22),
                (UInt8(truncatingIfNeeded: t >> 14) & 0xFE) | 1, UInt8(truncatingIfNeeded: t >> 7),
                (UInt8(truncatingIfNeeded: t << 1) & 0xFE) | 1]
    }

    /// An ADTS header for a raw AAC-LC frame of `len` bytes (48 kHz stereo).
    public static func adts(_ len: Int, freqIndex: UInt8 = 3, channels: UInt8 = 2) -> [UInt8] {
        let n = len + 7
        return [0xFF, 0xF1, (1 << 6) | (freqIndex << 2) | ((channels >> 2) & 1),
                ((channels & 3) << 6) | UInt8(n >> 11 & 3), UInt8(n >> 3 & 0xff), UInt8((n & 7) << 5) | 0x1F, 0xFC]
    }

    /// 4-byte length-prefixed NAL units as Annex B, with an access unit
    /// delimiter first and, on keyframes, the parameter sets.
    public static func annexB(_ data: [UInt8], key: Bool, paramSets: [[UInt8]]) -> [UInt8] {
        let start: [UInt8] = [0, 0, 0, 1]
        var out = start + [0x09, 0xF0]
        out.reserveCapacity(data.count + 64)
        if key { for p in paramSets { out += start + p } }
        var i = 0
        while i + 4 <= data.count {
            let n = Int(data[i]) << 24 | Int(data[i + 1]) << 16 | Int(data[i + 2]) << 8 | Int(data[i + 3])
            i += 4
            let end = min(i + n, data.count)
            out += start
            out += data[i..<end]
            i = end
        }
        return out
    }

    public struct Muxer {
        private var cc: [UInt8] = [0, 0, 0, 0]
        public init() {}

        private mutating func nextCC(_ pid: UInt16) -> UInt8 {
            let i = pid == pidPAT ? 0 : pid == pidPMT ? 1 : pid == pidVideo ? 2 : 3
            let c = cc[i]
            cc[i] = (c + 1) & 0x0F
            return c
        }

        private mutating func section(_ pid: UInt16, _ s: [UInt8], _ out: inout [UInt8]) {
            var p = [UInt8](repeating: 0xFF, count: packet)
            p[0] = 0x47
            p[1] = 0x40 | UInt8(pid >> 8)
            p[2] = UInt8(pid & 0xff)
            p[3] = 0x10 | nextCC(pid)
            p[4] = 0
            p.replaceSubrange(5..<(5 + s.count), with: s)
            let crc = crc32(s)
            p.replaceSubrange((5 + s.count)..<(9 + s.count),
                              with: [UInt8(crc >> 24), UInt8(crc >> 16 & 0xff), UInt8(crc >> 8 & 0xff), UInt8(crc & 0xff)])
            out += p
        }

        public mutating func tables(_ out: inout [UInt8]) {
            let pat: [UInt8] = [0x00, 0xB0, 13, 0x00, 0x01, 0xC1, 0x00, 0x00, 0x00, 0x01,
                                0xE0 | UInt8(pidPMT >> 8), UInt8(pidPMT & 0xff)]
            section(pidPAT, pat, &out)
            let len = 9 + 5 * 2 + 4
            let pmt: [UInt8] = [0x02, 0xB0 | UInt8(len >> 8), UInt8(len & 0xff), 0x00, 0x01, 0xC1, 0x00, 0x00,
                                0xE0 | UInt8(pidVideo >> 8), UInt8(pidVideo & 0xff), 0xF0, 0x00,
                                0x1B, 0xE0 | UInt8(pidVideo >> 8), UInt8(pidVideo & 0xff), 0xF0, 0x00,
                                0x0F, 0xE0 | UInt8(pidAudio >> 8), UInt8(pidAudio & 0xff), 0xF0, 0x00]
            section(pidPMT, pmt, &out)
        }

        private mutating func pes(_ pid: UInt16, streamID: UInt8, pts: UInt64, pcr: UInt64?, randomAccess: Bool,
                                  _ payload: [UInt8], _ out: inout [UInt8]) {
            var pes: [UInt8] = [0, 0, 1, streamID]
            let len = 3 + 5 + payload.count
            let pesLen = streamID & 0xF0 == 0xE0 || len > 0xFFFF ? 0 : len
            pes += [UInt8(pesLen >> 8), UInt8(pesLen & 0xff), 0x84, 0x80, 5]
            pes += pesTimestamp(0b0010, pts)
            pes += payload
            var pos = 0
            var first = true
            while pos < pes.count {
                var af: [UInt8] = []
                if first && (pcr != nil || randomAccess) {
                    af.append((randomAccess ? 0x40 : 0) | (pcr != nil ? 0x10 : 0))
                    if let p = pcr {
                        let b = p & 0x1_FFFF_FFFF
                        af += [UInt8(b >> 25 & 0xff), UInt8(b >> 17 & 0xff), UInt8(b >> 9 & 0xff), UInt8(b >> 1 & 0xff),
                               UInt8((b & 1) << 7) | 0x7E, 0]
                    }
                }
                let remaining = pes.count - pos
                var afTotal = af.isEmpty ? 0 : 1 + af.count
                if remaining < 184 - afTotal {
                    afTotal = 184 - remaining
                    if af.isEmpty && afTotal >= 2 { af.append(0) }
                    while 1 + af.count < afTotal { af.append(0xFF) }
                }
                let n = min(remaining, 184 - afTotal)
                var p = [UInt8](repeating: 0, count: packet)
                p[0] = 0x47
                p[1] = (first ? 0x40 : 0) | UInt8(pid >> 8) & 0x1F
                p[2] = UInt8(pid & 0xff)
                p[3] = (afTotal > 0 ? 0x30 : 0x10) | nextCC(pid)
                var i = 4
                if afTotal > 0 {
                    p[4] = UInt8(afTotal - 1)
                    p.replaceSubrange(5..<(5 + af.count), with: af)
                    i = 4 + afTotal
                }
                p.replaceSubrange(i..<(i + n), with: pes[pos..<(pos + n)])
                out += p
                pos += n
                first = false
            }
        }

        /// A video access unit (Annex B) at `pts` (90 kHz); tables first on keyframes.
        public mutating func video(pts: UInt64, key: Bool, _ annexB: [UInt8], _ out: inout [UInt8]) {
            if key { tables(&out) }
            pes(pidVideo, streamID: 0xE0, pts: pts, pcr: pts >= pcrLead ? pts - pcrLead : 0, randomAccess: key, annexB, &out)
        }

        /// ADTS audio at `pts` (90 kHz).
        public mutating func audio(pts: UInt64, _ adts: [UInt8], _ out: inout [UInt8]) {
            pes(pidAudio, streamID: 0xC0, pts: pts, pcr: nil, randomAccess: false, adts, &out)
        }
    }
}
