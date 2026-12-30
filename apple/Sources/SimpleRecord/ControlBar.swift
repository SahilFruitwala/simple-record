import SimpleRecordEngine
import SimpleRecordKit
import SwiftUI

/// Record, pause and the timer, under the preview.
struct ControlBar: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        // Three columns: sources, the record control in the middle, and what's captured.
        HStack(spacing: 14) {
            SourceChips()
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 14) {
                if model.status.recording {
                    PauseButton(paused: model.status.paused) { model.togglePause() }
                        .transition(.scale(scale: 0.6).combined(with: .opacity))
                }
                RecordButton(recording: model.status.recording) { model.toggleRecording() }
                    .keyboardShortcut("r", modifiers: [.command, .shift])
                    .disabled(model.finishing)
                time.frame(width: 104, alignment: .leading)
            }
            .fixedSize()
            CaptureTarget()
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(.bar, in: Capsule(style: .continuous))
        .overlay(Capsule(style: .continuous).strokeBorder(.white.opacity(0.06)))
        .animation(.spring(response: 0.38, dampingFraction: 0.8), value: model.status.recording)
    }

    @ViewBuilder private var time: some View {
        if model.starting {
            Text("Starting…").foregroundStyle(Theme.muted)
        } else if model.finishing {
            Text("Saving…").foregroundStyle(Theme.muted)
        } else {
            Timecode(seconds: model.status.elapsed, recording: model.status.recording, paused: model.status.paused)
        }
    }
}

/// A circle that morphs into a rounded stop square, with a soft breathing
/// ring while recording.
struct RecordButton: View {
    var recording: Bool
    var action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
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
                if recording && !reduceMotion {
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
        .accessibilityLabel(paused ? "Resume recording" : "Pause recording")
    }
}

/// Minutes, seconds and frames-free hundredths, monospaced, counting up
/// with a rolling digit animation.
struct Timecode: View {
    var seconds: Double
    var recording: Bool
    var paused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 7) {
            // Paused is two bars, not only another colour.
            Image(systemName: paused && recording ? "pause.fill" : "circle.fill")
                .font(.system(size: 7))
                .foregroundStyle(recording ? (paused ? Color.orange : Color.red) : Color.secondary.opacity(0.4))
                .frame(width: 7, height: 7)
                .opacity(recording && !paused ? 1 : 0.8)
                .phaseAnimator(recording && !paused && !reduceMotion ? [1.0, 0.35] : [1.0]) { v, o in
                    v.opacity(o)
                } animation: { _ in
                    .easeInOut(duration: 0.8)
                }
            Text(format(seconds))
                .font(.system(size: 17, weight: .medium, design: .monospaced))
                .contentTransition(.numericText(countsDown: false))
                .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: Int(seconds))
                .foregroundStyle(recording ? (paused ? Color.orange : Theme.tally) : Theme.muted)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(recording ? (paused ? "Paused" : "Recording") : "Not recording")
        .accessibilityValue(recording ? format(seconds) : "")
    }

    private func format(_ s: Double) -> String {
        let t = Int(s)
        let h = t / 3600, m = (t / 60) % 60, sec = t % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%02d:%02d", m, sec)
    }
}

/// Toggles for the camera, microphone and system audio, each labelled, with
/// a live level under the audio ones so you can see the input is arriving.
struct SourceChips: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        HStack(spacing: 6) {
            Chip(isOn: $model.settings.camera, symbol: "video.fill", offSymbol: "video.slash.fill",
                 title: "Camera", help: "Camera")
                .disabled(model.status.recording)
            Chip(isOn: $model.settings.microphone, symbol: "mic.fill", offSymbol: "mic.slash.fill",
                 title: "Mic", help: "Microphone", level: model.status.micLevel)
                .disabled(model.status.recording)
            if model.settings.microphone {
                ListenButton(on: $model.listening)
                    .transition(.scale(scale: 0.6).combined(with: .opacity))
            }
            Chip(isOn: $model.settings.systemAudio, symbol: "speaker.wave.2.fill", offSymbol: "speaker.slash.fill",
                 title: "System", help: "System Audio", level: model.status.systemLevel)
                .disabled(model.status.recording)
        }
        .animation(.spring(response: 0.3, dampingFraction: 0.8), value: model.settings.microphone)
    }
}

/// Hear yourself: plays the microphone back while it's on. Stays usable
/// while recording, unlike the source toggles.
struct ListenButton: View {
    @Binding var on: Bool

    var body: some View {
        Button { on.toggle() } label: {
            Image(systemName: "headphones")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(on ? Color.primary : Color.secondary)
                .frame(width: 30, height: 30)
                .background(on ? Color.accentColor.opacity(0.24) : Color.white.opacity(0.05),
                            in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(on ? Color.accentColor.opacity(0.45) : Color.white.opacity(0.06)))
        }
        .buttonStyle(.plain)
        .help(on ? "Stop listening to your microphone" : "Listen to your microphone (use headphones)")
        .accessibilityLabel("Listen to microphone")
        .accessibilityValue(on ? "On" : "Off")
    }
}

struct Chip: View {
    @Binding var on: Bool
    let onSymbol: String
    let offSymbol: String
    let title: String
    let helpText: String
    /// Set for audio sources: draws a meter along the bottom while on.
    var level: Float?
    @State private var hover = false

    init(isOn: Binding<Bool>, symbol: String, offSymbol: String, title: String, help: String, level: Float? = nil) {
        _on = isOn
        self.onSymbol = symbol
        self.offSymbol = offSymbol
        self.title = title
        self.helpText = help
        self.level = level
    }

    var body: some View {
        Button {
            withAnimation(.spring(response: 0.3, dampingFraction: 0.75)) { on.toggle() }
        } label: {
            Image(systemName: on ? onSymbol : offSymbol)
                .contentTransition(.symbolEffect(.replace))
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(on ? Theme.ink : Theme.muted)
                .frame(width: 38, height: 32)
                .background {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(on ? Color.accentColor.opacity(0.24) : (hover ? Theme.wellHover : Theme.well))
                }
                .overlay(alignment: .bottom) {
                    if let level, on { LevelMeter(level: level) }
                }
            .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help("\(helpText): \(on ? "on" : "off")")
        .accessibilityLabel(helpText)
        .accessibilityValue(spokenValue)
    }

    /// On or off, and for sound whether any is arriving.
    private var spokenValue: String {
        guard on else { return "Off" }
        guard let level else { return "On" }
        return level > 0.02 ? "On, level \(Int((min(max(level, 0), 1) * 10).rounded()) * 10) percent" : "On, silent"
    }
}

/// What to record, and a menu to change it: a display, an area of it, or
/// one window.
struct CaptureTarget: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let s = model.settings
        Menu {
            Section("Display") {
                if model.displays.count > 1 {
                    ForEach(model.displays) { d in
                        Button { pick(display: d.id) } label: {
                            Label(d.name, systemImage: s.windowID == nil && s.region == nil && s.appBundleID == nil && s.displayID == d.id ? "checkmark" : "display")
                        }
                    }
                } else {
                    Button { pick(display: nil) } label: {
                        Label("Whole display", systemImage: s.windowID == nil && s.region == nil && s.appBundleID == nil ? "checkmark" : "display")
                    }
                }
                Button { model.chooseRegion() } label: {
                    Label(s.region.map { "Area \($0.label)…" } ?? "Choose an area…",
                          systemImage: s.windowID == nil && s.region != nil ? "checkmark" : "rectangle.dashed")
                }
            }
            Section("App") {
                ForEach(apps, id: \.bundleID) { a in
                    Button { pick(app: a.bundleID) } label: {
                        Label(a.app, systemImage: s.windowID == nil && s.appBundleID == a.bundleID ? "checkmark" : "app")
                    }
                }
            }
            Section("Window") {
                if model.windows.isEmpty {
                    Text("No windows found")
                } else {
                    ForEach(model.windows) { w in
                        Button { pick(window: w.id) } label: {
                            Label(w.label, systemImage: s.windowID == w.id ? "checkmark" : "macwindow")
                        }
                    }
                }
            }
        } label: {
            Label(label(s), systemImage: s.windowID != nil ? "macwindow" : s.region != nil ? "rectangle.dashed" : "display")
                .font(.system(size: Theme.caption, weight: .medium))
                .foregroundStyle(Theme.ink)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 170)
        }
        .menuStyle(.button)
        .buttonStyle(.bordered)
        .controlSize(.regular)
        .fixedSize()
        .disabled(model.status.recording)
        .help("What to record: a display, an area or a window")
        .accessibilityLabel("What to record")
        .accessibilityValue(label(s))
        .task { await model.refreshWindows() }
        // Windows come and go: list them fresh when the pointer reaches the menu.
        .onHover { if $0 { Task { await model.refreshWindows() } } }
    }

    private func label(_ s: RecorderSettings) -> String {
        if let id = s.windowID {
            return model.windows.first { $0.id == id }?.app ?? "One window"
        }
        if let b = s.appBundleID { return model.windows.first { $0.bundleID == b }?.app ?? "One app" }
        if let r = s.region { return "Area \(r.label)" }
        if model.displays.count > 1, let d = model.displays.first(where: { $0.id == s.displayID }) { return d.name }
        return "Whole display"
    }

    /// One entry per app that has windows.
    private var apps: [WindowInfo] {
        var seen = Set<String>()
        return model.windows.filter { !$0.bundleID.isEmpty && seen.insert($0.bundleID).inserted }
    }

    private func pick(app: String) {
        model.settings.windowID = nil
        model.settings.region = nil
        model.settings.appBundleID = app
    }

    private func pick(display: UInt32?) {
        model.settings.appBundleID = nil
        model.settings.windowID = nil
        model.settings.region = nil
        model.settings.displayID = display
    }

    private func pick(window: UInt32) {
        model.settings.region = nil
        model.settings.appBundleID = nil
        model.settings.windowID = window
    }
}

/// A level bar along the bottom of a source chip, on a faint track so it is
/// visible even when silent: green, then yellow, red near 0 dBFS.
struct LevelMeter: View {
    let level: Float

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.10))
                Capsule()
                    .fill(LinearGradient(colors: [.green, .green, .yellow, .red], startPoint: .leading, endPoint: .trailing))
                    .mask(alignment: .leading) {
                        Capsule().frame(width: geo.size.width * CGFloat(min(max(level, 0), 1)))
                    }
                    .animation(.spring(response: 0.15, dampingFraction: 1), value: level)
            }
        }
        .frame(height: 2.5)
        .padding(.horizontal, 7)
        .padding(.bottom, 3)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

extension Timecode {
    /// "m:ss", or "h:mm:ss" from an hour (the menu bar's timer).
    static func short(_ seconds: Double) -> String {
        let s = max(0, Int(seconds))
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
            : String(format: "%d:%02d", s / 60, s % 60)
    }
}
