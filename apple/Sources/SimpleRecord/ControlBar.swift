import SimpleRecordKit
import SwiftUI

/// Record, pause and the timer, under the preview.
struct ControlBar: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(spacing: 18) {
            SourceChips()
            Spacer(minLength: 0)
            if model.status.recording {
                PauseButton(paused: model.status.paused) { model.togglePause() }
                    .transition(.scale(scale: 0.6).combined(with: .opacity))
            }
            RecordButton(recording: model.status.recording) { model.toggleRecording() }
                .keyboardShortcut("r", modifiers: [.command, .shift])
            Timecode(seconds: model.status.elapsed, recording: model.status.recording, paused: model.status.paused)
                .frame(width: 112, alignment: .leading)
            Spacer(minLength: 0)
            OutputBadge()
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(.bar, in: Capsule(style: .continuous))
        .overlay(Capsule(style: .continuous).strokeBorder(.white.opacity(0.06)))
        .animation(.spring(response: 0.38, dampingFraction: 0.8), value: model.status.recording)
    }
}

/// A circle that morphs into a rounded stop square, with a soft breathing
/// ring while recording.
struct RecordButton: View {
    var recording: Bool
    var action: () -> Void
    @State private var hover = false
    @State private var pressed = false

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .strokeBorder(.white.opacity(hover ? 0.9 : 0.7), lineWidth: 3)
                    .frame(width: 46, height: 46)
                RoundedRectangle(cornerRadius: recording ? 5 : 17, style: .continuous)
                    .fill(Color.red.gradient)
                    .frame(width: recording ? 18 : 34, height: recording ? 18 : 34)
                    .shadow(color: .red.opacity(recording ? 0.6 : 0.25), radius: recording ? 8 : 4)
            }
            .overlay {
                if recording {
                    Circle()
                        .stroke(Color.red.opacity(0.5), lineWidth: 2)
                        .frame(width: 46, height: 46)
                        .phaseAnimator([false, true]) { view, phase in
                            view.scaleEffect(phase ? 1.35 : 1).opacity(phase ? 0 : 0.9)
                        } animation: { phase in
                            phase ? .easeOut(duration: 1.4) : .linear(duration: 0.01)
                        }
                }
            }
            .scaleEffect(pressed ? 0.92 : (hover ? 1.04 : 1))
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { h in withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) { hover = h } }
        .simultaneousGesture(DragGesture(minimumDistance: 0)
            .onChanged { _ in withAnimation(.spring(response: 0.2, dampingFraction: 0.6)) { pressed = true } }
            .onEnded { _ in withAnimation(.spring(response: 0.35, dampingFraction: 0.55)) { pressed = false } })
        .animation(.spring(response: 0.42, dampingFraction: 0.72), value: recording)
        .help(recording ? "Stop Recording (⇧⌘R)" : "Start Recording (⇧⌘R)")
        .accessibilityLabel(recording ? "Stop recording" : "Start recording")
    }
}

struct PauseButton: View {
    var paused: Bool
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: paused ? "play.fill" : "pause.fill")
                .contentTransition(.symbolEffect(.replace.downUp))
                .font(.system(size: 15, weight: .semibold))
                .frame(width: 34, height: 34)
                .background(.white.opacity(0.08), in: Circle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut("p", modifiers: [.command, .shift])
        .help(paused ? "Resume (⇧⌘P)" : "Pause (⇧⌘P)")
    }
}

/// Minutes, seconds and frames-free hundredths, monospaced, counting up
/// with a rolling digit animation.
struct Timecode: View {
    var seconds: Double
    var recording: Bool
    var paused: Bool

    var body: some View {
        HStack(spacing: 7) {
            Circle()
                .fill(recording ? (paused ? Color.orange : Color.red) : Color.secondary.opacity(0.4))
                .frame(width: 7, height: 7)
                .opacity(recording && !paused ? 1 : 0.8)
                .phaseAnimator(recording && !paused ? [1.0, 0.35] : [1.0]) { v, o in
                    v.opacity(o)
                } animation: { _ in
                    .easeInOut(duration: 0.8)
                }
            Text(format(seconds))
                .font(.system(size: 17, weight: .medium, design: .monospaced))
                .contentTransition(.numericText(countsDown: false))
                .animation(.snappy(duration: 0.2), value: Int(seconds))
                .foregroundStyle(recording ? .primary : .secondary)
        }
    }

    private func format(_ s: Double) -> String {
        let t = Int(s)
        let h = t / 3600, m = (t / 60) % 60, sec = t % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%02d:%02d", m, sec)
    }
}

/// Toggles for the camera, microphone and system audio.
struct SourceChips: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        HStack(spacing: 6) {
            Chip(isOn: $model.settings.camera, symbol: "video.fill", offSymbol: "video.slash.fill", label: "Camera")
            Chip(isOn: $model.settings.microphone, symbol: "mic.fill", offSymbol: "mic.slash.fill", label: "Microphone")
                .overlay(alignment: .bottom) { LevelMeter(level: model.settings.microphone ? model.status.micLevel : 0) }
            Chip(isOn: $model.settings.systemAudio, symbol: "speaker.wave.2.fill", offSymbol: "speaker.slash.fill", label: "System Audio")
                .overlay(alignment: .bottom) { LevelMeter(level: model.settings.systemAudio ? model.status.systemLevel : 0) }
        }
        .disabled(model.status.recording)
    }
}

struct Chip: View {
    @Binding var on: Bool
    let onSymbol: String
    let offSymbol: String
    let label: String

    init(isOn: Binding<Bool>, symbol: String, offSymbol: String, label: String) {
        _on = isOn
        self.onSymbol = symbol
        self.offSymbol = offSymbol
        self.label = label
    }

    var body: some View {
        Button {
            withAnimation(.spring(response: 0.3, dampingFraction: 0.75)) { on.toggle() }
        } label: {
            Image(systemName: on ? onSymbol : offSymbol)
                .contentTransition(.symbolEffect(.replace))
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(on ? Color.primary : Color.secondary)
                .frame(width: 32, height: 28)
                .background(on ? Color.accentColor.opacity(0.22) : Color.white.opacity(0.05),
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
        .accessibilityValue(on ? "On" : "Off")
    }
}

struct OutputBadge: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let s = model.settings
        Text("\(s.fps) fps · \(s.look.scene.label) · \(s.look.canvas.label)")
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
            .contentTransition(.numericText())
            .animation(.snappy, value: s.look.scene)
    }
}

/// A thin level bar under a source chip: green, then yellow, red near 0 dBFS.
struct LevelMeter: View {
    let level: Float

    var body: some View {
        GeometryReader { geo in
            Capsule()
                .fill(LinearGradient(colors: [.green, .green, .yellow, .red], startPoint: .leading, endPoint: .trailing))
                .mask(alignment: .leading) {
                    Capsule().frame(width: geo.size.width * CGFloat(level))
                }
                .animation(.spring(response: 0.15, dampingFraction: 1), value: level)
        }
        .frame(height: 3)
        .padding(.horizontal, 5)
        .padding(.bottom, 2)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
