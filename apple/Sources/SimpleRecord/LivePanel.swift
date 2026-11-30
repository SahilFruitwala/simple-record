import SwiftUI

/// Live outputs: the replay buffer (and, next, streaming).
struct LivePanel: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        InspectorSection("Live") {
            VStack(alignment: .leading, spacing: 10) {
                Toggle(isOn: $model.replayOn) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Replay buffer")
                        Text("Keeps the last moments of what you see, even when not recording")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .toggleStyle(.switch)
                Picker("Keep", selection: $model.replaySeconds) {
                    Text("15 s").tag(15.0)
                    Text("30 s").tag(30.0)
                    Text("1 min").tag(60.0)
                    Text("2 min").tag(120.0)
                    Text("5 min").tag(300.0)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                Button {
                    model.saveReplay()
                } label: {
                    Label(model.savingReplay ? "Saving…" : "Save Replay", systemImage: "arrow.counterclockwise.circle.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!model.replayOn || model.savingReplay)
                .help("Save the last \(Int(model.replaySeconds)) seconds as an MP4 (⇧⌘S)")
            }
            .controlSize(.small)
        }
    }
}
