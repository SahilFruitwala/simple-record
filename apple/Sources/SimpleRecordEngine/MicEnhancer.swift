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
        let source = PCMQueue(output: output, rate: rate, gate: NoiseGate(sampleRate: rate))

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

        // What the units hold back comes out late: render that much more and
        // drop the start, so the voice stays on the lips.
        let late = nodes.map(\.auAudioUnit.latency).reduce(0, +)
        let skip = Int((late * rate).rounded())
        try await WholeFile.write(to: files.enhancedMic) { part in
            // The file is finished when it's released, so before it's moved.
            try autoreleasepool {
                try render(engine, seconds: duration, skip: skip, to: part, progress: progress)
            }
            if reader.status == .failed { throw reader.error ?? EngineError("Can't read the microphone") }
        }
        progress(1)
    }

    /// Writes `seconds` of what the chain makes, without its first `skip` frames.
    private static func render(_ engine: AVAudioEngine, seconds: Double, skip: Int, to url: URL,
                               progress: (Double) -> Void) throws {
        let format = engine.manualRenderingFormat
        let out = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: format.sampleRate,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 160_000,
        ], commonFormat: .pcmFormatFloat32, interleaved: false)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: engine.manualRenderingMaximumFrameCount) else {
            throw EngineError("No audio buffer")
        }
        let total = AVAudioFramePosition(seconds * format.sampleRate) + AVAudioFramePosition(skip)
        var skipping = skip
        var reported = 0.0
        var waits = 0
        while engine.manualRenderingSampleTime < total {
            try Task.checkCancellation()
            let n = min(AVAudioFrameCount(total - engine.manualRenderingSampleTime), buffer.frameCapacity)
            switch try engine.renderOffline(n, to: buffer) {
            case .success:
                waits = 0
            case .cannotDoInCurrentContext where waits < 1000:
                // Busy just now: ask again.
                waits += 1
                Thread.sleep(forTimeInterval: 0.001)
                continue
            default:
                throw EngineError("Couldn't process the microphone")
            }
            var frames = Int(buffer.frameLength)
            if skipping > 0, let samples = buffer.floatChannelData?[0] {
                let drop = min(skipping, frames)
                skipping -= drop
                frames -= drop
                memmove(samples, samples + drop, frames * MemoryLayout<Float>.size)
                buffer.frameLength = AVAudioFrameCount(frames)
            }
            if frames > 0 { try out.write(from: buffer) }
            let done = Double(engine.manualRenderingSampleTime) / Double(max(total, 1))
            if done - reported >= 0.005 {
                reported = done
                progress(done)
            }
        }
    }
}

/// Feeds PCM from an asset reader to the render callback, a block at a time,
/// each sample at its own time: a microphone that started late or dropped out
/// has silence there, not everything after it moved up.
private final class PCMQueue: @unchecked Sendable {
    let output: AVAssetReaderTrackOutput
    private var pending: [Float] = []
    private var offset = 0
    private var done = false
    private var gate: NoiseGate
    private let rate: Double
    /// Samples handed out or waiting, since the recording's start.
    private var position = 0
    /// Samples of silence before `pending`.
    private var silence = 0

    init(output: AVAssetReaderTrackOutput, rate: Double, gate: NoiseGate) {
        self.output = output; self.rate = rate; self.gate = gate
    }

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
            if silence > 0 {
                let n = min(frames - written, silence)
                for i in 0..<n { dst[written + i] = 0 }
                silence -= n
                written += n
                continue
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
        while let sb = output.copyNextSampleBuffer() {
            var samples: [Float] = []
            try? sb.withAudioBufferList { abl, _ in
                guard let b = abl.first, let data = b.mData else { return }
                let n = Int(b.mDataByteSize) / MemoryLayout<Float>.size
                samples = Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: Float.self), count: n))
            }
            let start = sb.presentationTimeStamp.seconds
            if start.isFinite {
                // Under 10 ms is rounding, not a gap.
                let gap = Int((start * rate).rounded()) - position
                if gap > Int(rate / 100) {
                    silence = gap
                    position += gap
                } else if gap < -Int(rate / 100) {
                    samples.removeFirst(min(-gap, samples.count))
                }
            }
            guard !samples.isEmpty else { continue }
            position += samples.count
            gate.process(&samples)
            pending = samples
            offset = 0
            return true
        }
        done = true
        return false
    }
}
