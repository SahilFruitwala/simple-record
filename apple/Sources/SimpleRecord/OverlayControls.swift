import AppKit
import SimpleRecordKit
import SwiftUI

/// A camera or display that can be added as a layer.
struct FeedChoice: Identifiable, Hashable {
    enum Kind: Hashable { case camera(String), display(UInt32) }
    var kind: Kind
    var name: String
    var id: String { "\(kind)" }
}

/// Your own layers over the scene: add text, a picture or a colour block,
/// then place, fade, round, hide, reorder or remove them.
struct OverlayControls: View {
    @Binding var overlays: [OverlayLayer]
    /// Cameras and displays to offer (only where they can be recorded).
    var feeds: [FeedChoice] = []
    @State private var selected: UUID?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if overlays.isEmpty {
                Text("Put text, a logo, a video, another camera or a web page over the scene.")
                    .font(.system(size: Theme.body))
                    .foregroundStyle(Theme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(overlays.reversed()) { layer in
                row(layer)
                if selected == layer.id {
                    OverlayEditor(layer: $overlays.item(layer))
                        .padding(.leading, 6)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
            Menu {
                Button("Text") { add(.newText()) }
                Button("Picture…") { choosePicture() }
                Button("Video…") { chooseVideo() }
                if !feeds.isEmpty {
                    Button("Web Page…") { askURL() }
                }
                if !feeds.isEmpty {
                    Menu("Camera or Display") {
                        ForEach(feeds) { f in
                            Button(f.name) {
                                switch f.kind {
                                case .camera(let id): add(.newCamera(id: id, name: f.name))
                                case .display(let id): add(.newDisplay(id: id, name: f.name))
                                }
                            }
                        }
                    }
                }
                Button("Colour Block") { add(.newColor()) }
            } label: {
                Label("Add Layer", systemImage: "plus")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: selected)
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: overlays.map(\.id))
    }

    private func row(_ layer: OverlayLayer) -> some View {
        let on = selected == layer.id
        return HStack(spacing: 8) {
            Button { selected = on ? nil : layer.id } label: {
                HStack(spacing: 8) {
                    Image(systemName: layer.symbol).frame(width: 16).foregroundStyle(.secondary)
                    Text(layer.label).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
            }
            .accessibilityLabel(layer.hidden ? "\(layer.label), hidden" : layer.label)
            .accessibilityHint(on ? "Closes its settings" : "Opens its settings")
            .accessibilityAddTraits(on ? .isSelected : [])
            Button { change(layer) { $0.hidden.toggle() } } label: {
                Image(systemName: layer.hidden ? "eye.slash" : "eye")
            }
            .help(layer.hidden ? "Show" : "Hide")
            .accessibilityLabel(layer.hidden ? "Show \(layer.label)" : "Hide \(layer.label)")
            menu(layer)
        }
        .buttonStyle(.plain)
        .font(.callout)
        .padding(.horizontal, 8)
        .frame(height: 28)
        .background(on ? Color.accentColor.opacity(0.18) : Color.white.opacity(0.04),
                    in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }

    private func menu(_ layer: OverlayLayer) -> some View {
        Menu {
            Button("Bring Forward") { move(layer, by: 1) }.disabled(layer.id == overlays.last?.id)
            Button("Send Backward") { move(layer, by: -1) }.disabled(layer.id == overlays.first?.id)
            Button("Duplicate") { duplicate(layer) }
            Divider()
            Button("Delete", role: .destructive) { overlays.removeAll { $0.id == layer.id } }
        } label: {
            Image(systemName: "ellipsis")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("More for \(layer.label)")
    }

    private func change(_ layer: OverlayLayer, _ edit: (inout OverlayLayer) -> Void) {
        guard let i = overlays.firstIndex(where: { $0.id == layer.id }) else { return }
        edit(&overlays[i])
    }

    private func duplicate(_ layer: OverlayLayer) {
        guard let i = overlays.firstIndex(where: { $0.id == layer.id }) else { return }
        var copy = overlays[i]
        copy.id = UUID()
        copy.x += 0.03; copy.y += 0.03
        overlays.insert(copy.normalized, at: i + 1)
    }

    private func add(_ layer: OverlayLayer) {
        overlays.append(layer)
        selected = layer.id
    }

    private func move(_ layer: OverlayLayer, by d: Int) {
        guard let i = overlays.firstIndex(where: { $0.id == layer.id }) else { return }
        let j = i + d
        guard overlays.indices.contains(j) else { return }
        overlays.swapAt(i, j)
    }

    private func askURL() {
        let alert = NSAlert()
        alert.messageText = "Web page layer"
        alert.informativeText = "A page to show live, like a chat or an alert box. It's recorded with the screen."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        field.placeholderString = "https://"
        alert.accessoryView = field
        alert.addButton(withTitle: "Add")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        var s = field.stringValue.trimmingCharacters(in: .whitespaces)
        guard !s.isEmpty else { return }
        if !s.contains("://") { s = "https://" + s }
        guard let url = URL(string: s), url.scheme == "https" || url.scheme == "http" else { return }
        add(.newWeb(url.absoluteString))
    }

    private func chooseVideo() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.movie]
        panel.canChooseDirectories = false
        panel.message = "Choose a video to loop as a layer (muted)"
        if panel.runModal() == .OK, let url = panel.url { add(.newVideo(url.path)) }
    }

    private func choosePicture() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url { add(.newImage(url.path)) }
    }
}

/// The settings of one overlay layer.
struct OverlayEditor: View {
    @Binding var layer: OverlayLayer

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch layer.kind {
            case .text(let s, let c):
                TextField("Text", text: Binding(get: { s }, set: { layer.kind = .text($0, color: c) }))
                    .textFieldStyle(.roundedBorder)
                colorRow(c) { layer.kind = .text(s, color: $0) }
            case .color(let c):
                colorRow(c) { layer.kind = .color($0) }
            case .image(let path), .video(let path):
                Text(URL(fileURLWithPath: path).lastPathComponent)
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            case .web(let url):
                Text(url).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                Text("Live, and recorded with the screen. Add it before you start recording.")
                    .font(.caption).foregroundStyle(.secondary)
            case .camera, .display:
                Text("Live, and recorded with the screen. Add it before you start recording.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack(spacing: 6) {
                ForEach(Anchor.allCases, id: \.self) { a in
                    Button { place(a) } label: {
                        Image(systemName: a.symbol).frame(maxWidth: .infinity, minHeight: 22)
                            .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .help(a.label)
                    .accessibilityLabel(a.label)
                }
            }
            LabeledSlider(title: "Left", value: clamped(\.x), range: 0...1, format: .percent)
            LabeledSlider(title: "Top", value: clamped(\.y), range: 0...1, format: .percent)
            LabeledSlider(title: "Width", value: clamped(\.width), range: 0.02...1, format: .percent)
            LabeledSlider(title: "Height", value: clamped(\.height), range: 0.02...1, format: .percent)
            LabeledSlider(title: "Opacity", value: clamped(\.opacity), range: 0...1, format: .percent)
            LabeledSlider(title: "Roundness", value: clamped(\.roundness), range: 0...1, format: .percent)
            LabeledSlider(title: "Shadow", value: clamped(\.shadow), range: 0...1, format: .percent)
        }
        .controlSize(.small)
    }

    private func colorRow(_ c: RGB, set: @escaping (RGB) -> Void) -> some View {
        HStack {
            Text("Colour").font(.callout)
            Spacer()
            ColorPicker("Colour", selection: Binding(get: { c }, set: set).color, supportsOpacity: false).labelsHidden()
        }
    }

    private func clamped(_ path: WritableKeyPath<OverlayLayer, Double>) -> Binding<Double> {
        Binding(get: { layer[keyPath: path] }, set: { v in
            var l = layer
            l[keyPath: path] = v
            layer = l.normalized
        })
    }

    enum Anchor: CaseIterable {
        case topLeft, topRight, center, bottomLeft, bottomRight
        var symbol: String {
            switch self {
            case .topLeft: "arrow.up.left"
            case .topRight: "arrow.up.right"
            case .center: "circle.grid.cross"
            case .bottomLeft: "arrow.down.left"
            case .bottomRight: "arrow.down.right"
            }
        }
        var label: String {
            switch self {
            case .topLeft: "Top left"
            case .topRight: "Top right"
            case .center: "Centre"
            case .bottomLeft: "Bottom left"
            case .bottomRight: "Bottom right"
            }
        }
    }

    /// Snaps the layer to a corner or the centre, with a 4% margin.
    private func place(_ a: Anchor) {
        let m = 0.04
        withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
            switch a {
            case .topLeft: layer.x = m; layer.y = m
            case .topRight: layer.x = 1 - layer.width - m; layer.y = m
            case .center: layer.x = (1 - layer.width) / 2; layer.y = (1 - layer.height) / 2
            case .bottomLeft: layer.x = m; layer.y = 1 - layer.height - m
            case .bottomRight: layer.x = 1 - layer.width - m; layer.y = 1 - layer.height - m
            }
            layer = layer.normalized
        }
    }
}
