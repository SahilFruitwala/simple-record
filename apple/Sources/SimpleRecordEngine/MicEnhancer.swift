@preconcurrency import AVFoundation
import Foundation
import SimpleRecordKit

/// Cleans up a recording's microphone offline, through Apple's audio units:
/// a noise gate (quiet between phrases), a low cut (rumble, desk knocks), voice isolation (hiss, keyboard, room
/// noise; the same unit as Control Center's Voice Isolation, where macOS
/// offers it), and a gentle compressor so the voice sits evenly. Writes an
/// AAC file the editor uses instead of the raw mic.
public enum MicEnhancer {
    /// Apple's voice isolation unit ('vois'), when this Mac has it.
    static let soundIsolation = AudioComponentDescription(
        componentType: kAudioUnitType_Effect, componentSubType: 0x766F_6973 /* 'vois' */,
        componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)

    public static var hasVoiceIsolation: Bool {
        var d = soundIsolation
        return AudioComponentFindNext(nil, &d) != nil
    }

    public static func enhance(files: ProjectFiles, micTrack: Int,
                               progress: @escaping @Sendable (Double) -> Void) async throws {
        let asset = AVURLAsset(url: files.screen)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard micTrack < tracks.count else { throw EngineError("The recording has no microphone track") }
        let duration = try await asset.load(.duration).seconds
        let rate = 48000.0
        guard let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1) else {
            throw EngineError("No audio format")
        }

        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: tracks[micTrack], outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: rate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: true,
        ])
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? EngineError("Can't read the microphone") }
        let source = PCMQueue(output: output, gate: NoiseGate(sampleRate: rate))

        // The chain, rendered offline as fast as the CPU allows.
        let engine = AVAudioEngine()
        let player = AVAudioSourceNode(format: format) { _, _, frames, list -> OSStatus in
            source.fill(UnsafeMutableAudioBufferListPointer(list), frames: Int(frames))
            return noErr
        }
        let lowCut = AVAudioUnitEQ(numberOfBands: 1)
        lowCut.bands[0].filterType = .highPass
        lowCut.bands[0].frequency = 85
        lowCut.bands[0].bypass = false
        let compressor = AVAudioUnitEffect(audioComponentDescription: AudioComponentDescription(
            componentType: kAudioUnitType_Effect, componentSubType: kAudioUnitSubType_DynamicsProcessor,
            componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0))
        var nodes: [AVAudioNode] = [player, lowCut]
        if hasVoiceIsolation { nodes.append(AVAudioUnitEffect(audioComponentDescription: soundIsolation)) }
        nodes.append(compressor)
        nodes.forEach(engine.attach)
        for (a, b) in zip(nodes, nodes.dropFirst()) { engine.connect(a, to: b, format: format) }
        engine.connect(nodes.last!, to: engine.mainMixerNode, format: format)
        if let au = compressor.auAudioUnit.parameterTree {
            au.parameter(withAddress: AUParameterAddress(kDynamicsProcessorParam_Threshold))?.value = -24
            au.parameter(withAddress: AUParameterAddress(kDynamicsProcessorParam_HeadRoom))?.value = 6
            au.parameter(withAddress: AUParameterAddress(kDynamicsProcessorParam_AttackTime))?.value = 0.005
            au.parameter(withAddress: AUParameterAddress(kDynamicsProcessorParam_ReleaseTime))?.value = 0.12
            au.parameter(withAddress: AUParameterAddress(kDynamicsProcessorParam_OverallGain))?.value = 4
        }

        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 4096)
        try engine.start()
        defer { engine.stop() }

        try? FileManager.default.removeItem(at: files.enhancedMic)
        let out = try AVAudioFile(forWriting: files.enhancedMic, settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: rate,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 160_000,
        ], commonFormat: .pcmFormatFloat32, interleaved: false)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat,
                                            frameCapacity: engine.manualRenderingMaximumFrameCount) else {
            throw EngineError("No audio buffer")
        }
        let total = AVAudioFramePosition(duration * rate)
        while engine.manualRenderingSampleTime < total {
            try Task.checkCancellation()
            let n = min(AVAudioFrameCount(total - engine.manualRenderingSampleTime), buffer.frameCapacity)
            let status = try engine.renderOffline(n, to: buffer)
            guard status == .success else { break }
            try out.write(from: buffer)
            progress(Double(engine.manualRenderingSampleTime) / Double(max(total, 1)))
        }
        progress(1)
    }
}

/// Feeds PCM from an asset reader to the render callback, a block at a time.
private final class PCMQueue: @unchecked Sendable {
    let output: AVAssetReaderTrackOutput
    private var pending: [Float] = []
    private var offset = 0
    private var done = false
    private var gate: NoiseGate

    init(output: AVAssetReaderTrackOutput, gate: NoiseGate) { self.output = output; self.gate = gate }

    func fill(_ list: UnsafeMutableAudioBufferListPointer, frames: Int) {
        guard let dst = list[0].mData?.assumingMemoryBound(to: Float.self) else { return }
        var written = 0
        while written < frames {
            if offset >= pending.count {
                guard !done, refill() else {
                    for i in written..<frames { dst[i] = 0 }
                    return
                }
            }
            let n = min(frames - written, pending.count - offset)
            pending.withUnsafeBufferPointer { src in
                for i in 0..<n { dst[written + i] = src[offset + i] }
            }
            offset += n
            written += n
        }
    }

    private func refill() -> Bool {
        guard let sb = output.copyNextSampleBuffer() else { done = true; return false }
        var samples: [Float] = []
        try? sb.withAudioBufferList { abl, _ in
            guard let b = abl.first, let data = b.mData else { return }
            let n = Int(b.mDataByteSize) / MemoryLayout<Float>.size
            samples = Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: Float.self), count: n))
        }
        gate.process(&samples)
        pending = samples
        offset = 0
        return true
    }
}
