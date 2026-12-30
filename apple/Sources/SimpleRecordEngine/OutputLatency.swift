import CoreAudio
import Foundation

/// How long after system audio is mixed it is heard on the default output
/// (device, safety offset, buffer and stream latency). Screen frames are
/// stamped when shown, so system audio is shifted later by this to match
/// what you saw and heard: about 25 ms on built-in speakers, far more on
/// Bluetooth. Ported from zerorec's outlatency.rs.
enum OutputLatency {
    private static func get<T>(_ obj: AudioObjectID, _ selector: AudioObjectPropertySelector,
                               _ scope: AudioObjectPropertyScope, _ zero: T) -> T? {
        var addr = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var v = zero
        var size = UInt32(MemoryLayout<T>.size)
        let st = withUnsafeMutableBytes(of: &v) { AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, $0.baseAddress!) }
        return st == noErr ? v : nil
    }

    /// Seconds, or nil if it can't be read.
    static func seconds() -> Double? {
        guard let dev: AudioDeviceID = get(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice,
                                           kAudioObjectPropertyScopeGlobal, AudioDeviceID(0)),
              let rate: Float64 = get(dev, kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, Float64(0)),
              rate > 0 else { return nil }
        let out = kAudioDevicePropertyScopeOutput
        let device: UInt32 = get(dev, kAudioDevicePropertyLatency, out, UInt32(0)) ?? 0
        let safety: UInt32 = get(dev, kAudioDevicePropertySafetyOffset, out, UInt32(0)) ?? 0
        let buffer: UInt32 = get(dev, kAudioDevicePropertyBufferFrameSize, kAudioObjectPropertyScopeGlobal, UInt32(0)) ?? 0
        var stream: UInt32 = 0
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: out, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        if AudioObjectGetPropertyDataSize(dev, &addr, 0, nil, &size) == noErr, size >= 4 {
            var ids = [AudioStreamID](repeating: 0, count: Int(size) / 4)
            if AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, &ids) == noErr {
                stream = get(ids[0], kAudioStreamPropertyLatency, kAudioObjectPropertyScopeGlobal, UInt32(0)) ?? 0
            }
        }
        return Double(device + safety + buffer + stream) / rate
    }
}
