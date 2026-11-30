@preconcurrency import AVFoundation
import Foundation

/// Plays the microphone back to you while you record, so you hear your
/// level and tone. Uses the system's default input and output with the
/// lowest buffer the hardware allows; best with headphones, since speakers
/// feed back into the mic.
public final class MicMonitor: @unchecked Sendable {
    private var engine: AVAudioEngine?
    public private(set) var isRunning = false

    public init() {}

    /// 0-1, applied on top of the input.
    public var volume: Float = 1 {
        didSet { engine?.mainMixerNode.outputVolume = volume }
    }

    public func start() throws {
        guard engine == nil else { return }
        let e = AVAudioEngine()
        let input = e.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw EngineError("No microphone to listen to") }
        // Mono mic into both ears.
        let mono = AVAudioFormat(standardFormatWithSampleRate: format.sampleRate, channels: 1)
        e.connect(input, to: e.mainMixerNode, format: mono ?? format)
        e.mainMixerNode.outputVolume = volume
        e.prepare()
        try e.start()
        engine = e
        isRunning = true
    }

    public func stop() {
        engine?.stop()
        engine = nil
        isRunning = false
    }

    /// True when the default output looks like headphones or earbuds, so
    /// the app can warn about feedback otherwise.
    public static var outputIsHeadphones: Bool {
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id) == noErr
        else { return false }
        // Built-in speakers report a "speaker" data source; Bluetooth and USB headsets don't.
        var transport = UInt32(0)
        size = UInt32(MemoryLayout<UInt32>.size)
        addr.mSelector = kAudioDevicePropertyTransportType
        AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &transport)
        if transport != kAudioDeviceTransportTypeBuiltIn { return true }
        var source = UInt32(0)
        size = UInt32(MemoryLayout<UInt32>.size)
        addr.mSelector = kAudioDevicePropertyDataSource
        addr.mScope = kAudioDevicePropertyScopeOutput
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &source) == noErr else { return false }
        return source == 0x6864_706E // 'hdpn'
    }
}
