import SimpleRecordKit
import SwiftUI

/// Studio mode: change the layout, camera, style and layers in "Next"
/// while "Live" (what's recorded) stays as it is, then take it live with
/// one glide.
struct StudioPanel: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        VStack(alignment: .leading, spacing: 10) {
            Toggle(isOn: $model.studio) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Studio mode").font(.callout.weight(.medium))
                    Text("Set up the next look without changing what's recorded")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .toggleStyle(.switch)
            .controlSize(.small)
            if model.studio {
                HStack(spacing: 10) {
                    card("Live", model.settings.look, live: true)
                    Image(systemName: "arrow.left").foregroundStyle(.secondary).accessibilityHidden(true)
                    card("Next", model.nextLook, live: false)
                }
                HStack {
                    Button {
                        model.goLive()
                    } label: {
                        Label("Go Live", systemImage: "play.rectangle.fill").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.nextLook == model.settings.look)
                    .keyboardShortcut("g", modifiers: [.command, .shift])
                    .help("Glide to the next look (⇧⌘G)")
                    Button("Reset") { model.nextLook = model.settings.look }
                        .disabled(model.nextLook == model.settings.look)
                        .help("Make Next the same as Live again")
                }
                .controlSize(.small)
            }
        }
        .padding(12)
        .background(model.studio ? Color.accentColor.opacity(0.08) : Color.white.opacity(0.03),
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: model.studio)
    }

    private func card(_ title: String, _ look: Look, live: Bool) -> some View {
        VStack(spacing: 4) {
            SceneMiniature(scene: look.scene, look: look)
                .frame(height: 50)
                .overlay(alignment: .topLeading) {
                    if live && model.status.recording {
                        Circle().fill(.red).frame(width: 6, height: 6).padding(4)
                    }
                }
            Text(title).font(.caption2.weight(.semibold)).foregroundStyle(live ? Color.red.opacity(0.9) : .secondary)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title): \(look.scene.label)")
        .accessibilityValue(live && model.status.recording ? "Recording" : "")
    }
}
