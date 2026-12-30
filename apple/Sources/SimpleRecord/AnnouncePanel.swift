import AppKit
import SimpleRecordKit
import SwiftUI

/// Put a lower third or a full-screen card over the scene, live: a title,
/// a picture or a countdown. Shown announcements are kept in the recording.
struct AnnouncePanel: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        InspectorSection("Announcements") {
            VStack(alignment: .leading, spacing: 10) {
                Picker("Style", selection: $model.announcement.style) {
                    ForEach(AnnounceStyle.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                Picker("Show", selection: $model.announcement.kind) {
                    ForEach(AnnounceKind.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                TextField(model.announcement.kind == .countdown ? "Label (Starting soon)" : "Title",
                          text: $model.announcement.title)
                    .textFieldStyle(.roundedBorder)
                if model.announcement.kind != .countdown {
                    TextField("Second line (optional)", text: $model.announcement.subtitle)
                        .textFieldStyle(.roundedBorder)
                }
                if model.announcement.kind == .image {
                    HStack {
                        Text(model.announcement.image.isEmpty ? "No picture"
                                                              : URL(fileURLWithPath: model.announcement.image).lastPathComponent)
                            .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button("Choose…") { choosePicture() }
                    }
                    .font(.callout)
                }
                HStack {
                    Text("Accent").font(.callout)
                    Spacer()
                    ColorPicker("Accent", selection: $model.announcement.accent.color, supportsOpacity: false).labelsHidden()
                }
                HStack {
                    Toggle(model.announcement.kind == .countdown ? "Count down from" : "Hide after",
                           isOn: Binding(get: { model.announcement.secs != nil },
                                         set: { model.announcement.secs = $0 ? 5 : nil }))
                        .disabled(model.announcement.kind == .countdown && model.announcement.secs != nil)
                    Spacer()
                    if let secs = model.announcement.secs {
                        Text(Announcement.clock(secs)).monospacedDigit().foregroundStyle(Theme.muted)
                        Stepper("Seconds", value: Binding(get: { secs }, set: { model.announcement.secs = max(1, $0) }),
                                in: 1...3600, step: secs >= 60 ? 30 : 1)
                            .labelsHidden()
                            .accessibilityValue(Announcement.clock(secs))
                    }
                }
                HStack {
                    Button {
                        model.session.announce(model.announcement)
                    } label: {
                        Label("Show", systemImage: "megaphone.fill").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.announcement.isBlank)
                    .keyboardShortcut("k", modifiers: [.command, .shift])
                    .help("Show the announcement (⇧⌘K)")
                    Button("Hide") { model.session.hideAnnouncement() }
                        .keyboardShortcut("k", modifiers: [.command, .option])
                        .help("Hide it (⌥⌘K)")
                }
            }
            .controlSize(.small)
        }
        .onChange(of: model.announcement.kind) { _, k in
            if k == .countdown && model.announcement.secs == nil { model.announcement.secs = 300 }
        }
    }

    private func choosePicture() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url { model.announcement.image = url.path }
    }
}
