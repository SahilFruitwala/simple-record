import AppKit
import SimpleRecordEngine
import SimpleRecordKit
import SwiftUI

struct SettingsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        TabView {
            Tab("Recording", systemImage: "record.circle") { RecordingSettings() }
            Tab("Audio", systemImage: "waveform") { AudioSettings() }
            Tab("Shortcuts", systemImage: "keyboard") { ShortcutSettings() }
        }
        .frame(width: 480)
        .scenePadding()
    }
}

struct RecordingSettings: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Form {
            Picker("Record", selection: $model.settings.windowID) {
                Text("The whole display").tag(UInt32?.none)
                if !model.windows.isEmpty {
                    Divider()
                    ForEach(model.windows) { w in Text(w.label).lineLimit(1).tag(Optional(w.id)) }
                }
            }
            .task { await model.refreshWindows() }
            if model.settings.windowID == nil {
                LabeledContent("Area") {
                    HStack {
                        Text(model.settings.region?.label ?? "Whole display").foregroundStyle(.secondary)
                        Button("Choose…") { model.chooseRegion() }
                        if model.settings.region != nil {
                            Button("Reset") { model.settings.region = nil }
                        }
                    }
                }
                .disabled(model.status.recording)
            }
            if model.displays.count > 1 && model.settings.windowID == nil {
                Picker("Display", selection: $model.settings.displayID) {
                    Text("Main display").tag(UInt32?.none)
                    ForEach(model.displays) { d in
                        Text("\(d.name) (\(d.width)×\(d.height))").tag(Optional(d.id))
                    }
                }
            }
            Picker("Export size", selection: $model.settings.longSide) {
                Text("1280 (720p)").tag(1280)
                Text("1920 (1080p)").tag(1920)
                Text("2560 (1440p)").tag(2560)
                Text("3840 (4K)").tag(3840)
                Text("5120 (5K)").tag(5120)
            }
            Picker("Frame rate", selection: $model.settings.fps) {
                ForEach([24, 25, 30, 50, 60, 120], id: \.self) { Text("\($0) fps").tag($0) }
            }
            Picker(selection: $model.settings.quality) {
                ForEach(RecordingQuality.allCases) { Text($0.label).tag($0) }
            } label: {
                Text("Quality")
                Text(model.settings.quality.summary)
            }
            Picker("Export codec", selection: $model.settings.codec) {
                ForEach(VideoCodec.allCases) { Text($0.label).tag($0) }
            }
            Picker("File", selection: $model.settings.container) {
                Text(".mov").tag(Container.mov)
                Text(".mp4").tag(Container.mp4)
            }
            Picker("Camera size", selection: $model.settings.cameraResolution) {
                ForEach(CameraResolution.allCases) { Text($0.label).tag($0) }
            }
            Toggle(isOn: $model.settings.showSelf) {
                Text("Show SimpleRecord in recordings")
                Text("Leaves this app's own windows in a display capture, for demos.")
            }
            Toggle("Low-power preview (half the rate and resolution)", isOn: $model.settings.lowPowerPreview)
            Toggle(isOn: $model.settings.recordingControls) {
                Text("Floating controls while recording")
                Text("A small bar with stop, mute, pause, restart and delete. It is never in the recording or a stream.")
            }
            LabeledContent("Save to") {
                HStack {
                    Text(model.outputFolder.path(percentEncoded: false)).lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(.secondary)
                    Button("Choose…") { chooseFolder() }
                }
            }
        }
        .formStyle(.grouped)
        .disabled(model.status.recording)
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = model.outputFolder
        if panel.runModal() == .OK, let url = panel.url {
            model.settings.outputFolder = url.path
        }
    }
}

struct AudioSettings: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Form {
            Section {
                Toggle("Record system audio", isOn: $model.settings.systemAudio)
                Toggle("Record the microphone", isOn: $model.settings.microphone)
                if model.settings.microphone {
                    Picker("Microphone", selection: $model.settings.microphoneID) {
                        Text("Default").tag(String?.none)
                        ForEach(model.microphones) { Text($0.name).tag(Optional($0.id)) }
                    }
                }
            }
            .disabled(model.status.recording)
            if model.settings.systemAudio {
                AppAudioSection(appAudio: $model.settings.appAudio)
                    .disabled(model.status.recording)
            }
            if model.settings.microphone {
                MicFilterSections(filters: $model.settings.micFilters, muted: $model.micMuted)
            }
        }
        .formStyle(.grouped)
        .frame(minHeight: 420)
    }
}

/// The microphone filters, in the order they run (sections of a Form).
/// They apply at once, recording or not, to the file, the meters and streams.
struct MicFilterSections: View {
    @Binding var filters: MicFilterSettings
    @Binding var muted: Bool

    var body: some View {
        Group {
            Section {
                Toggle("Mute the microphone", isOn: $muted)
                HStack {
                    Button("Clean Up") { filters = .clean }
                        .help("Low cut, noise gate and compressor: a good start for most mics")
                    Button("Off") { filters = MicFilterSettings() }
                    Spacer()
                }
            } header: {
                Text("Microphone filters")
            } footer: {
                Text("Applied as you record and stream. The editor's Enhance adds voice isolation.")
            }
            Section {
                Toggle("Low cut", isOn: $filters.lowCut)
                    .help("Removes rumble and desk knocks")
                if filters.lowCut {
                    slider("Below", $filters.lowCutHz, 40...300, unit: "Hz",
                           help: "80 Hz suits most voices; up to 120 Hz for a deep voice close to the mic")
                }
                Toggle("Noise gate", isOn: $filters.gate)
                    .help("Silences the mic between words")
                if filters.gate {
                    slider("Opens at", $filters.gateDB, -80...(-10), unit: "dB",
                           help: "The mic is muted while it is quieter than this")
                }
                Toggle("Voice EQ", isOn: $filters.eq)
                    .help("Shapes the tone of the voice: warmth, presence and air")
                if filters.eq {
                    slider("Warmth (150 Hz)", $filters.eqLowDB, -12...12, unit: "dB")
                    slider("Presence (3.5 kHz)", $filters.eqMidDB, -12...12, unit: "dB")
                    slider("Air (10 kHz)", $filters.eqHighDB, -12...12, unit: "dB")
                }
                Toggle("De-esser", isOn: $filters.deess)
                    .help("Turns down sharp \"s\" sounds")
                if filters.deess {
                    slider("Threshold", $filters.deessDB, -60...(-5), unit: "dB",
                           help: "Sibilance louder than this is turned down; lower is stronger")
                }
                Toggle("Compressor", isOn: $filters.compressor)
                    .help("Evens out loud and quiet speech")
                if filters.compressor {
                    slider("Threshold", $filters.compThresholdDB, -60...0, unit: "dB",
                           help: "Speech louder than this is turned down")
                    slider("Ratio", $filters.compRatio, 1...20, unit: ": 1",
                           help: "How much: at 3 : 1, 3 dB over the threshold comes out as 1 dB")
                    slider("Makeup gain", $filters.compMakeupDB, 0...24, unit: "dB",
                           help: "Turns everything back up after compressing")
                }
                Toggle("Auto level", isOn: $filters.level)
                    .help("Keeps your voice at a steady loudness, with a limiter so it never clips")
            }
        }
    }

    private func slider(_ title: String, _ value: Binding<Float>, _ range: ClosedRange<Float>, unit: String,
                        help: String? = nil) -> some View {
        LabeledContent(title) {
            HStack {
                Slider(value: value, in: range)
                    .accessibilityLabel(title)
                    .accessibilityValue("\(Int(value.wrappedValue.rounded())) \(unit)")
                Text("\(value.wrappedValue, specifier: "%.0f") \(unit)")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(width: 64, alignment: .trailing)
                    .accessibilityHidden(true)
            }
        }
        .help(help ?? "")
    }
}

struct ShortcutSettings: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Form {
            LabeledContent("Start / stop recording") { HotkeyField(action: "starting and stopping a recording", hotkey: $model.settings.hotkeys.record) }
            LabeledContent("Pause / resume") { HotkeyField(action: "pausing", hotkey: $model.settings.hotkeys.pause) }
            LabeledContent("Save replay") { HotkeyField(action: "saving a replay", hotkey: $model.settings.hotkeys.saveReplay) }
            LabeledContent("Go live / stop stream") { HotkeyField(action: "streaming", hotkey: $model.settings.hotkeys.stream) }
            LabeledContent("Next layout") { HotkeyField(action: "the next layout", hotkey: $model.settings.hotkeys.nextScene) }
            LabeledContent("Previous layout") { HotkeyField(action: "the previous layout", hotkey: $model.settings.hotkeys.previousScene) }
            LabeledContent("Go Live (studio mode)") { HotkeyField(action: "going live in studio mode", hotkey: $model.settings.hotkeys.studioGo) }
            if model.settings.hotkeys.hasConflict {
                Label("Two actions have the same shortcut", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.yellow)
            }
            if !model.takenShortcuts.isEmpty {
                Label("\(model.takenShortcuts.joined(separator: ", ")) can't be used: another app has it", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.yellow)
            }
            Text("These work while another app is in front (Save replay only while the replay buffer is on). In the editor: Space plays, ⌘B splits, Delete removes the selection, the arrows step a frame.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .formStyle(.grouped)
    }
}

struct RunningApp: Identifiable, Hashable {
    var id: String
    var name: String
}

/// Which apps system audio hears: every app, only some, or all but some.
struct AppAudioSection: View {
    @Binding var appAudio: AppAudio
    @State private var running: [RunningApp] = []

    var body: some View {
        Section {
            Picker("Apps", selection: $appAudio.mode) {
                ForEach(AppAudio.Mode.allCases) { Text($0.label).tag($0) }
            }
            if appAudio.mode != .all {
                ForEach(choices) { app in
                    Toggle(app.name, isOn: Binding(
                        get: { appAudio.bundleIDs.contains(app.id) },
                        set: { on in
                            appAudio.bundleIDs.removeAll { $0 == app.id }
                            if on { appAudio.bundleIDs.append(app.id) }
                        }))
                }
                if choices.isEmpty {
                    Text("Open the apps you want, then come back.").foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("System audio")
        } footer: {
            if appAudio.mode != .all {
                Text("An app's helpers (a browser's tabs) count as the app. Apps opened after recording starts follow the next recording.")
            }
        }
        .onAppear(perform: refresh)
    }

    /// Running apps, plus chosen ones that aren't running now.
    private var choices: [RunningApp] {
        let missing = appAudio.bundleIDs.filter { id in !running.contains { $0.id == id } }.map { RunningApp(id: $0, name: $0) }
        return running + missing
    }

    private func refresh() {
        let me = Bundle.main.bundleIdentifier
        running = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.bundleIdentifier != nil && $0.bundleIdentifier != me }
            .map { RunningApp(id: $0.bundleIdentifier!, name: $0.localizedName ?? $0.bundleIdentifier!) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }
}
