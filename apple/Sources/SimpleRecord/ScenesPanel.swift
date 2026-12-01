import AppKit
import SimpleRecordKit
import SwiftUI
import UniformTypeIdentifiers

/// Places the screen and camera anywhere: each a box (position and size as
/// shares of the frame), shown or hidden, in either order.
struct ArrangementControls: View {
    @Binding var look: Look

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle(isOn: Binding(get: { look.arrangement != nil }, set: { on in
                withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) {
                    look.arrangement = on ? Arrangement.from(look.scene, env) : nil
                }
            })) {
                Text("Place the screen and camera yourself, starting from the layout above")
                    .font(.system(size: Theme.body)).foregroundStyle(Theme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .toggleStyle(.switch)
            if look.arrangement != nil {
                box("Screen", \.screen)
                Toggle("Crop the screen to fill its box", isOn: arranged(\.screenFills, false))
                box("Camera", \.camera)
                Toggle("Camera over the screen", isOn: arranged(\.cameraOnTop, true))
            }
        }
        .controlSize(.small)
    }

    /// A frame of the chosen shape, to place boxes in.
    private var env: Env {
        let aspect = look.canvas.aspect ?? 16.0 / 10.0
        return Env(w: 1920, h: (1920 / aspect).rounded(), screenAspect: 16.0 / 10.0, pip: look.pip, background: look.background)
    }

    private func arranged<V>(_ path: WritableKeyPath<Arrangement, V>, _ fallback: V) -> Binding<V> {
        Binding(get: { look.arrangement?[keyPath: path] ?? fallback },
                set: { v in look.arrangement?[keyPath: path] = v })
    }

    @ViewBuilder private func box(_ name: String, _ path: WritableKeyPath<Arrangement, Rect?>) -> some View {
        let r = look.arrangement?[keyPath: path]
        VStack(alignment: .leading, spacing: 4) {
            Toggle(name, isOn: Binding(get: { r != nil }, set: { on in
                look.arrangement?[keyPath: path] = on ? Rect(x: 0.6, y: 0.6, w: 0.35, h: 0.35) : nil
            }))
            .font(.system(size: Theme.body, weight: .medium))
            if r != nil {
                slider("Left", path, \.x)
                slider("Top", path, \.y)
                slider("Width", path, \.w)
                slider("Height", path, \.h)
            }
        }
    }

    private func slider(_ title: String, _ box: WritableKeyPath<Arrangement, Rect?>, _ side: WritableKeyPath<Rect, Double>)
        -> some View {
        let value = Binding<Double>(
            get: { look.arrangement?[keyPath: box]?[keyPath: side] ?? 0 },
            set: { v in
                guard var a = look.arrangement, var r = a[keyPath: box] else { return }
                r[keyPath: side] = v
                a[keyPath: box] = r
                look.arrangement = a.normalized
            })
        return LabeledSlider(title: title, value: value, range: 0...1, format: .percent)
    }
}

/// Scenes saved by name: click one to switch to it (staged in studio mode),
/// save the current one, and rename, update, reorder, share or delete them.
struct ScenesPanel: View {
    @Environment(AppModel.self) private var model
    @State private var renaming: UUID?
    @State private var name = ""

    var body: some View {
        InspectorSection("Saved scenes") {
            VStack(alignment: .leading, spacing: 6) {
                if model.settings.scenes.isEmpty {
                    Text("Save the layout, camera, style and layers as a scene, then switch scenes live (or with Next and Previous Layout shortcuts).")
                        .font(.system(size: Theme.body)).foregroundStyle(Theme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                ForEach(Array(model.settings.scenes.enumerated()), id: \.element.id) { i, scene in
                    row(scene, index: i)
                }
                HStack {
                    Button("Save Current", systemImage: "plus") { model.saveCurrentScene() }
                    Spacer()
                    Menu {
                        Button("Import…") { importScenes() }
                        Button("Export All…") { export(model.settings.scenes, name: "SimpleRecord Scenes") }
                            .disabled(model.settings.scenes.isEmpty)
                    } label: { Image(systemName: "ellipsis.circle") }
                        .menuStyle(.borderlessButton).fixedSize()
                }
                .controlSize(.small)
            }
        }
    }

    @ViewBuilder private func row(_ scene: SavedScene, index i: Int) -> some View {
        let current = model.currentScene?.id == scene.id
        HStack(spacing: 8) {
            Circle().fill(current ? Theme.tally : Color.clear)
                .overlay(Circle().strokeBorder(Theme.muted.opacity(current ? 0 : 0.5)))
                .frame(width: 8, height: 8)
            if renaming == scene.id {
                TextField("Name", text: $name)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit {
                        model.settings.scenes[i].name = name.isEmpty ? scene.name : name
                        renaming = nil
                    }
            } else {
                Text(scene.name).lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .font(.system(size: Theme.body))
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(current ? Theme.wellHover : Theme.well, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .contentShape(Rectangle())
        .onTapGesture { model.applyScene(scene.id) }
        .help(model.studio ? "Stage this scene in Next" : "Switch to this scene")
        .contextMenu {
            Button("Rename") { name = scene.name; renaming = scene.id }
            Button("Update to the Current Look") { model.settings.scenes[i].look = model.studio ? model.nextLook : model.settings.look }
            Button("Duplicate") {
                var copy = scene
                copy.id = UUID()
                copy.name = scene.name + " copy"
                model.settings.scenes.insert(copy, at: i + 1)
            }
            Divider()
            Button("Move Up") { model.settings.scenes.swapAt(i, i - 1) }.disabled(i == 0)
            Button("Move Down") { model.settings.scenes.swapAt(i, i + 1) }.disabled(i == model.settings.scenes.count - 1)
            Divider()
            Button("Export…") { export([scene], name: scene.name) }
            Button("Delete", role: .destructive) { model.settings.scenes.remove(at: i) }
        }
    }

    private func export(_ scenes: [SavedScene], name: String) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = name + ".json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            try e.encode(scenes).write(to: url, options: .atomic)
        } catch {
            model.error = "Couldn't export: \(error.localizedDescription)"
        }
    }

    private func importScenes() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            guard let data = try? Data(contentsOf: url) else { continue }
            let found = (try? JSONDecoder().decode([SavedScene].self, from: data))
                ?? (try? JSONDecoder().decode(SavedScene.self, from: data)).map { [$0] }
            guard let found else {
                model.error = "\(url.lastPathComponent) isn't a SimpleRecord scene file"
                continue
            }
            model.settings.scenes += found.map { var s = $0; s.id = UUID(); s.look = s.look.normalized; return s }
        }
    }
}
