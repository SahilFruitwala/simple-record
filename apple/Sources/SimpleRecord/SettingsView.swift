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
            if model.displays.count > 1 {
                Picker("Display", selection: $model.settings.displayID) {
                    Text("Main display").tag(UInt32?.none)
                    ForEach(model.displays) { d in
                        Text("\(d.name) (\(d.width)×\(d.height))").tag(Optional(d.id))
                    }
                }
            }
            Picker("Resolution", selection: $model.settings.longSide) {
                Text("1280 (720p)").tag(1280)
                Text("1920 (1080p)").tag(1920)
                Text("2560 (1440p)").tag(2560)
                Text("3840 (4K)").tag(3840)
                Text("5120 (5K)").tag(5120)
            }
            Picker("Frame rate", selection: $model.settings.fps) {
                ForEach([24, 30, 60, 120], id: \.self) { Text("\($0) fps").tag($0) }
            }
            Picker("Codec", selection: $model.settings.codec) {
                ForEach(VideoCodec.allCases) { Text($0.label).tag($0) }
            }
            if model.settings.codec != .prores {
                LabeledContent("Bitrate") {
                    HStack {
                        Slider(value: $model.settings.megabits, in: 4...120, step: 2)
                        Text("\(Int(model.settings.megabits)) Mb/s").monospacedDigit().frame(width: 70, alignment: .trailing)
                    }
                }
            }
            Picker("File", selection: $model.settings.container) {
                Text(".mov").tag(Container.mov)
                Text(".mp4").tag(Container.mp4)
            }
            Toggle("Show the cursor", isOn: $model.settings.showCursor)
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
            Toggle("Record system audio", isOn: $model.settings.systemAudio)
            Toggle("Record the microphone", isOn: $model.settings.microphone)
            if model.settings.microphone {
                Picker("Microphone", selection: $model.settings.microphoneID) {
                    Text("Default").tag(String?.none)
                    ForEach(model.microphones) { Text($0.name).tag(Optional($0.id)) }
                }
            }
        }
        .formStyle(.grouped)
        .disabled(model.status.recording)
    }
}
