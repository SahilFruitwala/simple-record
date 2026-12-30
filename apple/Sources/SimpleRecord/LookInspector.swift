import AVFoundation
import AppKit
import UniformTypeIdentifiers
import SimpleRecordKit
import SwiftUI

/// The controls for a `Look`: scene, frame, camera, background, pointer and
/// motion. The recording window and the editor both use it, each bound to
/// its own look.
struct LookInspector: View {
    @Binding var look: Look
    var hasCamera: Bool
    var cameras: [DeviceInfoItem] = []
    @Binding var cameraID: String?
    /// The canvas can't change mid-recording.
    var lockCanvas = false
    /// Extra cameras and displays that can be layers (the recorder only).
    var feeds: [FeedChoice] = []

    /// Which parts to show (all, by default).
    var pages: Set<LookPage> = Set(LookPage.allCases)

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            if pages.contains(.scene) {
                InspectorSection("Layout") { SceneGallery(look: $look) }
                InspectorSection("Arrange freely") { ArrangementControls(look: $look) }
                InspectorSection("Switching layouts") {
                    VStack(alignment: .leading, spacing: 8) {
                        Picker("Transition", selection: $look.transition) {
                            ForEach(TransitionStyle.allCases) { Text($0.label).tag($0) }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        if look.transition != .cut {
                            HStack {
                                Slider(value: $look.transitionSeconds, in: 0.1...2, step: 0.05)
                                    .accessibilityLabel("How long a switch takes")
                                    .accessibilityValue("\(Int((look.transitionSeconds * 1000).rounded())) milliseconds")
                                Text("\(Int((look.transitionSeconds * 1000).rounded())) ms")
                                    .monospacedDigit().foregroundStyle(.secondary).frame(width: 56, alignment: .trailing)
                            }
                        }
                    }
                }
                InspectorSection("Frame shape") { CanvasPicker(look: $look).disabled(lockCanvas) }
                if look.usesScreen {
                    InspectorSection("Screen frame") { DevicePicker(device: $look.device) }
                }
            }
            if pages.contains(.camera) {
                if hasCamera && look.usesCamera {
                    InspectorSection(pages.count == 1 ? "" : "Camera") {
                        CameraControls(pip: $look.pip, hasPip: look.hasPip, usualShare: look.hasShare ? look.scene.cameraShare : nil,
                                       cameras: cameras, cameraID: $cameraID)
                    }
                } else if pages.count == 1 {
                    EmptyNote(symbol: "video.slash",
                              text: hasCamera ? "This layout doesn't show the camera. Pick one with a camera in Scene."
                                              : "Turn the camera on in the bar under the preview.")
                }
            }
            if pages.contains(.style) {
                InspectorSection("Background") { StyleControls(background: $look.background, scene: look.scene) }
                InspectorSection("Pointer") { CursorControls(cursor: $look.cursor) }
                InspectorSection("Motion") {
                    LabeledSlider(title: "Motion blur", value: $look.shutterAngle, range: 0...360, format: .degrees)
                        .controlSize(.small)
                }
            }
            if pages.contains(.layers) {
                InspectorSection(pages.count == 1 ? "" : "Layers") { OverlayControls(overlays: $look.overlays, feeds: feeds) }
            }
        }
        .animation(.spring(response: 0.45, dampingFraction: 0.85), value: look.scene)
    }
}

/// Parts of the look inspector.
enum LookPage: CaseIterable { case scene, camera, style, layers }

/// What an empty page says, and where to go instead.
struct EmptyNote: View {
    let symbol: String
    let text: String

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: symbol).font(.system(size: 22, weight: .light)).foregroundStyle(Theme.muted)
                .accessibilityHidden(true)
            Text(text).font(.system(size: Theme.body)).foregroundStyle(Theme.muted).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 40)
    }
}

struct DeviceInfoItem: Identifiable, Hashable {
    var id: String
    var name: String
}

struct InspectorSection<Content: View>: View {
    let title: String
    let content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !title.isEmpty {
                Text(title)
                    .font(.system(size: Theme.body, weight: .semibold))
                    .foregroundStyle(Theme.ink)
                    .accessibilityAddTraits(.isHeader)
            }
            content
        }
    }
}

/// The layouts as miniatures drawn from their real geometry; the selection
/// glides between them.
struct SceneGallery: View {
    @Binding var look: Look
    @Namespace private var selection

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3), spacing: 8) {
            ForEach(SceneTemplate.allCases) { scene in
                let selected = look.scene == scene && look.arrangement == nil
                Button {
                    withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) { look.choose(scene) }
                } label: {
                    VStack(spacing: 6) {
                        SceneMiniature(scene: scene, look: look, highlight: selected).frame(height: 44)
                        Text(scene.label)
                            .font(.system(size: 10.5, weight: selected ? .semibold : .regular))
                            .foregroundStyle(selected ? Color.primary : Color.secondary)
                            .multilineTextAlignment(.center)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, minHeight: 26, alignment: .top)
                    }
                    .padding(6)
                    .background {
                        if selected {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(Color.white.opacity(0.07))
                                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(Color.accentColor, lineWidth: 1.5))
                                .matchedGeometryEffect(id: "selection", in: selection)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(scene.summary)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
    }
}

/// A layout drawn small with SwiftUI shapes from the layout engine.
struct SceneMiniature: View {
    let scene: SceneTemplate
    let look: Look
    /// The chosen layout shows the camera in the accent colour.
    var highlight = false

    var body: some View {
        GeometryReader { geo in
            let size = fit(scene.suggestedCanvas?.aspect ?? 16.0 / 10.0, geo.size)
            let frame = miniFrame(size)
            ZStack(alignment: .topLeading) {
                Color.white.opacity(0.06)
                ForEach(Array(frame.layers.enumerated()), id: \.offset) { _, layer in
                    let r = layer.rect
                    RoundedRectangle(cornerRadius: max(layer.style.radius(r.w, r.h), layer.style.shape == .rect ? 0 : 1.5),
                                     style: .continuous)
                        .fill(layer.content == .screen ? AnyShapeStyle(Color.white.opacity(highlight ? 0.72 : 0.5))
                                                       : AnyShapeStyle(highlight ? Color.accentColor : Color.white.opacity(0.26)))
                        .frame(width: r.w, height: r.h)
                        .offset(x: r.x, y: r.y)
                        .shadow(color: .black.opacity(0.3 * layer.style.shadow), radius: 1.5, y: 0.5)
                }
            }
            .frame(width: size.width, height: size.height)
            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
            .frame(width: geo.size.width, height: geo.size.height)
        }
    }

    private func miniFrame(_ size: CGSize) -> Frame {
        var l = look
        l.scene = scene
        l.overlays = []
        return l.frame(w: size.width, h: size.height, screenAspect: 16.0 / 10.0, camAspect: 16.0 / 9.0, hasCamera: true)
    }

    private func fit(_ a: Double, _ s: CGSize) -> CGSize {
        s.width / s.height > a ? CGSize(width: s.height * a, height: s.height) : CGSize(width: s.width, height: s.width / a)
    }
}

struct CanvasPicker: View {
    @Binding var look: Look

    var body: some View {
        Picker("Frame", selection: Binding(get: { look.canvas }, set: { c in
            withAnimation(.spring(response: 0.45, dampingFraction: 0.85)) { look.choose(c) }
        })) {
            ForEach(Canvas.allCases) { Text($0.label).tag($0) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
    }
}

struct CameraControls: View {
    @Binding var pip: PipSpec
    var hasPip: Bool
    /// The camera's usual part of a layout it shares with the screen; nil in
    /// other layouts.
    var usualShare: Double?
    var cameras: [DeviceInfoItem]
    @Binding var cameraID: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if cameras.count > 1 {
                Picker("Camera", selection: $cameraID) {
                    Text("Default").tag(String?.none)
                    ForEach(cameras) { Text($0.name).tag(Optional($0.id)) }
                }
            }
            if hasPip {
                HStack(spacing: 6) {
                    ForEach(LayerShape.picker) { shape in
                        let on = pip.shape == shape
                        Button {
                            withAnimation(.spring(response: 0.35, dampingFraction: 0.75)) { pip.shape = shape }
                        } label: {
                            Image(systemName: shape.symbol)
                                .font(.system(size: 14))
                                .frame(maxWidth: .infinity, minHeight: 28)
                                .selectionWell(on)
                        }
                        .buttonStyle(.plain)
                        .help(shape.label)
                        .accessibilityLabel(shape.label)
                        .accessibilityAddTraits(on ? .isSelected : [])
                    }
                }
                PlacementPicker(place: $pip.place)
                LabeledSlider(title: "Size", value: $pip.size, range: 0.1...0.5, format: .percent)
                if pip.shape.usesRoundness {
                    LabeledSlider(title: "Roundness", value: $pip.roundness, range: 0...1, format: .percent)
                }
                LabeledSlider(title: "Border", value: $pip.border, range: 0...16, format: .pixels)
                LabeledSlider(title: "Shadow", value: $pip.shadow, range: 0...1, format: .percent)
            }
            if let usual = usualShare {
                LabeledSlider(title: "Size", value: Binding(get: { pip.share ?? usual }, set: { pip.share = $0 }),
                              range: SceneTemplate.cameraShares, format: .percent)
                if pip.share != nil {
                    Button("Usual Size") {
                        withAnimation(.spring(response: 0.45, dampingFraction: 0.85)) { pip.share = nil }
                    }
                }
            }
            Toggle("Mirror", isOn: $pip.mirror)
            CameraEffectsControls(effects: $pip.effects)
        }
        .controlSize(.small)
    }
}

/// Green screen and color correction for the camera.
struct CameraEffectsControls: View {
    @Binding var effects: CameraEffects

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle(isOn: $effects.removeBackground) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Remove background")
                    Text("Cuts you out of your room, no green screen").font(.caption).foregroundStyle(.secondary)
                    Button("Or use macOS video effects") {
                        AVCaptureDevice.showSystemUserInterface(.videoEffects)
                    }
                    .buttonStyle(.link)
                    .font(.caption)
                    .help("Portrait blur, Studio Light and background replacement from macOS, applied to the camera itself")
                }
            }
            Toggle("Green screen", isOn: $effects.chromaKey)
            if effects.chromaKey {
                HStack {
                    Picker("Key", selection: $effects.keyColor) {
                        Text("Green").tag(CameraEffects.green)
                        Text("Blue").tag(CameraEffects.blue)
                        if effects.keyColor != CameraEffects.green && effects.keyColor != CameraEffects.blue {
                            Text("Custom").tag(effects.keyColor)
                        }
                    }
                    .pickerStyle(.segmented)
                    ColorPicker("Key colour", selection: $effects.keyColor.color, supportsOpacity: false).labelsHidden()
                }
                LabeledSlider(title: "Similarity", value: $effects.similarity, range: 0...1, format: .percent)
                LabeledSlider(title: "Smoothness", value: $effects.smoothness, range: 0...0.5, format: .percent)
                LabeledSlider(title: "Spill", value: $effects.spill, range: 0...1, format: .percent)
            }
            DisclosureGroup("Color") {
                VStack(alignment: .leading, spacing: 10) {
                    LabeledSlider(title: "Brightness", value: $effects.brightness, range: -0.5...0.5, format: .signedPercent)
                    LabeledSlider(title: "Contrast", value: $effects.contrast, range: 0.5...1.5, format: .percent)
                    LabeledSlider(title: "Saturation", value: $effects.saturation, range: 0...2, format: .percent)
                    if effects.correctsColor {
                        Button("Reset") {
                            withAnimation(.smooth) { effects.brightness = 0; effects.contrast = 1; effects.saturation = 1 }
                        }
                    }
                }
                .padding(.top, 6)
            }
        }
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: effects.chromaKey)
    }
}

extension Binding where Value == RGB {
    /// The color as a SwiftUI color, for `ColorPicker`.
    var color: Binding<Color> {
        Binding<Color>(get: { Color(wrappedValue) }, set: { c in
            guard let n = NSColor(c).usingColorSpace(.sRGB) else { return }
            wrappedValue = RGB(UInt8((n.redComponent * 255).rounded().clamped(0, 255)),
                               UInt8((n.greenComponent * 255).rounded().clamped(0, 255)),
                               UInt8((n.blueComponent * 255).rounded().clamped(0, 255)))
        })
    }
}

struct StyleControls: View {
    @Binding var background: Background
    var scene: SceneTemplate

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: Background.presets.count), spacing: 8) {
                ForEach(Background.presets.indices, id: \.self) { i in
                    let (name, preset) = Background.presets[i]
                    let on = background.top == preset.top && background.bottom == preset.bottom && background.imagePath == nil
                    Button {
                        withAnimation(.smooth) {
                            background.top = preset.top
                            background.bottom = preset.bottom
                            background.imagePath = nil
                        }
                    } label: {
                        Circle()
                            .fill(LinearGradient(colors: [Color(preset.top), Color(preset.bottom)], startPoint: .top, endPoint: .bottom))
                            .frame(width: 24, height: 24)
                            .overlay(Circle().strokeBorder(.white.opacity(on ? 0.95 : 0.15), lineWidth: on ? 2 : 1))
                            .scaleEffect(on ? 1.1 : 1)
                    }
                    .buttonStyle(.plain)
                    .help(name)
                    .accessibilityLabel(name)
                    .accessibilityAddTraits(on ? .isSelected : [])
                }
            }
            BackgroundImagePicker(background: $background)
            if scene == .screen || scene == .screenCam {
                LabeledSlider(title: "Padding", value: $background.inset, range: 0...0.15, format: .percent)
            }
            LabeledSlider(title: "Corners", value: $background.corner, range: 0...0.06, format: .percent)
            LabeledSlider(title: "Shadow", value: $background.shadow, range: 0...1, format: .percent)
        }
        .controlSize(.small)
    }
}

/// A picture behind the frame: one of yours or this Mac's wallpaper,
/// optionally blurred so the screen stands out.
struct BackgroundImagePicker: View {
    @Binding var background: Background

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Button("Image…", systemImage: "photo") { choose() }
                Button("Wallpaper", systemImage: "menubar.dock.rectangle") { wallpaper() }
                if background.imagePath != nil {
                    Spacer()
                    Button("Remove", systemImage: "xmark.circle.fill") {
                        withAnimation(.smooth) { background.imagePath = nil }
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("Use the gradient")
                }
            }
            .buttonStyle(.bordered)
            if let path = background.imagePath {
                Text(URL(fileURLWithPath: path).lastPathComponent)
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                LabeledSlider(title: "Blur", value: $background.blur, range: 0...0.1, format: .percent)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: background.imagePath)
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url {
            withAnimation(.smooth) { background.imagePath = url.path }
        }
    }

    private func wallpaper() {
        guard let screen = NSScreen.main, let url = NSWorkspace.shared.desktopImageURL(for: screen) else { return }
        withAnimation(.smooth) {
            background.imagePath = url.path
            if background.blur == 0 { background.blur = 0.03 }
        }
    }
}

struct CursorControls: View {
    @Binding var cursor: CursorStyle

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle("Show pointer", isOn: $cursor.visible)
            if cursor.visible {
                LabeledSlider(title: "Size", value: $cursor.size, range: 0.5...3, format: .times)
                LabeledSlider(title: "Smoothing", value: $cursor.smoothing, range: 0...1, format: .percent)
                Toggle("Click ripples", isOn: $cursor.clickRipple)
                Toggle("Hide when idle", isOn: $cursor.hideWhenIdle)
            }
        }
        .controlSize(.small)
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: cursor.visible)
    }
}

struct LabeledSlider: View {
    enum Format { case percent, signedPercent, pixels, degrees, times, seconds }
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let format: Format

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(title)
                Spacer()
                Text(label).monospacedDigit().foregroundStyle(.secondary)
                    .contentTransition(.numericText())
            }
            .font(.callout)
            .accessibilityHidden(true)
            Slider(value: $value, in: range)
                .accessibilityLabel(title)
                .accessibilityValue(label)
        }
    }

    private var label: String {
        switch format {
        case .percent: "\(Int((value * 100).rounded()))%"
        case .signedPercent: String(format: "%+d%%", Int((value * 100).rounded()))
        case .pixels: "\(Int(value.rounded())) px"
        case .degrees: "\(Int(value.rounded()))°"
        case .times: String(format: "%.2g×", value)
        case .seconds: String(format: "%.1f s", value)
        }
    }
}

extension Color {
    init(_ c: RGB) {
        self.init(.sRGB, red: Double(c.r) / 255, green: Double(c.g) / 255, blue: Double(c.b) / 255)
    }
}

/// Where the camera bubble sits: a corner, or pinned centred to the top or
/// bottom edge. Dragging it in the preview does the same.
struct PlacementPicker: View {
    @Binding var place: Place

    static let options: [(Place, String, String)] = [
        (.corner(.topLeft), "arrow.up.left", "Top left"),
        (.edge(.top), "arrow.up.to.line", "Pinned to the top edge"),
        (.corner(.topRight), "arrow.up.right", "Top right"),
        (.corner(.bottomLeft), "arrow.down.left", "Bottom left"),
        (.edge(.bottom), "arrow.down.to.line", "Pinned to the bottom edge"),
        (.corner(.bottomRight), "arrow.down.right", "Bottom right"),
    ]

    var body: some View {
        HStack(spacing: 6) {
            ForEach(Self.options.indices, id: \.self) { i in
                let (p, symbol, label) = Self.options[i]
                let on = place == p
                Button {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { place = p }
                } label: {
                    Image(systemName: symbol)
                        .font(.system(size: 12, weight: .medium))
                        .frame(maxWidth: .infinity, minHeight: 24)
                        .selectionWell(on)
                }
                .buttonStyle(.plain)
                .help(label)
                .accessibilityLabel(label)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
    }
}

/// Window, browser or laptop chrome around the screen.
struct DevicePicker: View {
    @Binding var device: DeviceFrame

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                ForEach(DeviceFrame.allCases) { d in
                    let on = device == d
                    Button {
                        withAnimation(.spring(response: 0.4, dampingFraction: 0.85)) { device = d }
                    } label: {
                        VStack(spacing: 3) {
                            Image(systemName: d.symbol).font(.system(size: 13))
                            Text(d.label).font(.system(size: 9.5))
                        }
                        .frame(maxWidth: .infinity, minHeight: 38)
                        .selectionWell(on)
                    }
                    .buttonStyle(.plain)
                    .help(d.label)
                    .accessibilityLabel(d.label)
                    .accessibilityAddTraits(on ? .isSelected : [])
                }
            }
        }
    }
}

extension View {
    /// The one look for a chosen option among several: a lifted well with
    /// an accent outline (layout tiles use the same).
    func selectionWell(_ on: Bool, radius: CGFloat = 7) -> some View {
        background(on ? Color.white.opacity(0.1) : Theme.well, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay {
                if on { RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(Color.accentColor, lineWidth: 1.5) }
            }
    }
}
