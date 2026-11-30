import AVFoundation
import CoreMedia
import Foundation
import SimpleRecordKit

/// Peak levels of the sound coming in, for the meters. Updated from the
/// audio queue, read from the main thread.
final class AudioLevels: @unchecked Sendable {
    private let lock = NSLock()
    private var system: Float = 0
    private var mic: Float = 0

    /// The meter's floor in dBFS.
    static let floor: Float = -60

    func update(_ sb: CMSampleBuffer, kind: ScreenCapture.AudioKind) {
        let level = Self.meter(Self.peak(sb))
        lock.lock()
        if kind == .system { system = max(level, system * 0.85) } else { mic = max(level, mic * 0.85) }
        lock.unlock()
    }

    /// (system, mic), 0-1 on a dB scale.
    var current: (Float, Float) {
        lock.lock(); defer { lock.unlock() }
        return (system, mic)
    }

    /// 0-1 for a linear peak, on a dB scale from `floor` to 0 dBFS.
    static func meter(_ peak: Float) -> Float {
        guard peak > 0 else { return 0 }
        return ((20 * log10(peak) - floor) / -floor).clamped(0, 1)
    }

    /// The largest sample magnitude in a buffer of 32-bit float or 16-bit
    /// integer PCM (what ScreenCaptureKit delivers).
    static func peak(_ sb: CMSampleBuffer) -> Float {
        guard let fmt = sb.formatDescription?.audioStreamBasicDescription else { return 0 }
        let isFloat = fmt.mFormatFlags & kAudioFormatFlagIsFloat != 0
        let bits = fmt.mBitsPerChannel
        // Handles interleaved and planar (one buffer per channel) layouts.
        return (try? sb.withAudioBufferList { list, _ -> Float in
            var peak: Float = 0
            for buffer in list {
                guard let data = buffer.mData else { continue }
                if isFloat {
                    let n = Int(buffer.mDataByteSize) / MemoryLayout<Float>.size
                    let p = data.assumingMemoryBound(to: Float.self)
                    for i in 0..<n { peak = max(peak, abs(p[i])) }
                } else if bits == 16 {
                    let n = Int(buffer.mDataByteSize) / MemoryLayout<Int16>.size
                    let p = data.assumingMemoryBound(to: Int16.self)
                    for i in 0..<n { peak = max(peak, abs(Float(p[i])) / 32768) }
                }
            }
            return peak
        }) ?? 0
    }
}

