import SimpleRecordEngine
import SimpleRecordKit
import SwiftUI

/// The sidebar: scene, frame shape, camera, background, smart zoom.
struct Inspector: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                Section("Scene") { SceneGallery() }
                Section("Frame") { CanvasPicker() }
                if model.settings.scene.usesCamera {
                    Section("Camera") { CameraControls() }
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                }
                Section("Background") { BackgroundControls() }
                Section("Motion") { MotionControls() }
            }
            .padding(18)
            .animation(.spring(response: 0.45, dampingFraction: 0.85), value: model.settings.scene)
        }
        .scrollIndicators(.never)
    }

    struct Section<Content: View>: View {
        let title: String
        @ViewBuilder let content: Content

        init(_ title: String, @ViewBuilder content: () -> Content) {
            self.title = title
            self.content = content()
        }

        var body: some View {
            VStack(alignment: .leading, spacing: 10) {
                Text(title.uppercased())
                    .font(.system(size: 10.5, weight: .semibold))
                    .tracking(0.8)
                    .foregroundStyle(.secondary)
                content
            }
        }
    }
}

/// The templates as miniatures drawn from their real layouts; the selection
/// glides between them.
struct SceneGallery: View {
    @Environment(AppModel.self) private var model
    @Namespace private var selection

    var body: some View {
        let columns = [GridItem(.adaptive(minimum: 78), spacing: 8)]
        LazyVGrid(columns: columns, spacing: 8) {
            ForEach(SceneTemplate.allCases) { scene in
                let selected = model.settings.scene == scene
                Button {
                    withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) { model.choose(scene) }
                } label: {
                    VStack(spacing: 6) {
                        SceneMiniature(scene: scene, background: model.settings.background, pip: model.settings.pip)
                            .frame(height: 44)
                        Text(scene.label)
                            .font(.system(size: 10.5, weight: selected ? .semibold : .regular))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                    .padding(6)
                    .background {
                        if selected {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(Color.accentColor.opacity(0.18))
                                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(Color.accentColor.opacity(0.7), lineWidth: 1.5))
                                .matchedGeometryEffect(id: "selection", in: selection)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(scene.summary)
            }
        }
    }
}

/// A scene drawn small with SwiftUI shapes from the layout engine.
struct SceneMiniature: View {
    let scene: SceneTemplate
    let background: Background
    let pip: PipSpec

    var body: some View {
        GeometryReader { geo in
            let canvas = scene.suggestedCanvas?.aspect ?? 16.0 / 10.0
            let size = fit(canvas, geo.size)
            let frame = scene.resolve(Env(w: size.width, h: size.height, screenAspect: 16.0 / 10.0, pip: pip,
                                          background: Background(top: background.top, bottom: background.bottom,
                                                                 inset: background.inset)))
            ZStack(alignment: .topLeading) {
                LinearGradient(colors: [Color(background.top), Color(background.bottom)], startPoint: .top, endPoint: .bottom)
                ForEach(Array(frame.layers.enumerated()), id: \.offset) { _, l in
                    let r = l.rect
                    let radius = max(l.style.radius(r.w, r.h), l.style.shape == .rect ? 0 : 1.5)
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .fill(l.content == .screen ? AnyShapeStyle(Color.white.opacity(0.85).gradient)
                                                   : AnyShapeStyle(Color.accentColor.gradient))
                        .frame(width: r.w, height: r.h)
                        .offset(x: r.x, y: r.y)
                        .shadow(color: .black.opacity(l.style.shadow ? 0.3 : 0), radius: 1.5, y: 0.5)
                }
            }
            .frame(width: size.width, height: size.height)
            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
            .frame(width: geo.size.width, height: geo.size.height)
        }
    }

    private func fit(_ a: Double, _ s: CGSize) -> CGSize {
        s.width / s.height > a ? CGSize(width: s.height * a, height: s.height) : CGSize(width: s.width, height: s.width / a)
    }
}

struct CanvasPicker: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Picker("Frame", selection: Binding(get: { model.settings.canvas }, set: { c in
            withAnimation(.spring(response: 0.45, dampingFraction: 0.85)) { model.choose(c) }
        })) {
            ForEach(Canvas.allCases) { Text($0.label).tag($0) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .disabled(model.status.recording)
    }
}

struct CameraControls: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        VStack(alignment: .leading, spacing: 12) {
            if model.cameras.count > 1 {
                Picker("Camera", selection: $model.settings.cameraID) {
                    Text("Default").tag(String?.none)
                    ForEach(model.cameras) { Text($0.name).tag(Optional($0.id)) }
                }
            }
            if model.settings.scene.hasPip {
                HStack(spacing: 6) {
                    ForEach(LayerShape.picker) { shape in
                        let on = model.settings.pip.shape == shape
                        Button {
                            withAnimation(.spring(response: 0.35, dampingFraction: 0.75)) { model.settings.pip.shape = shape }
                        } label: {
                            Image(systemName: shape.symbol)
                                .font(.system(size: 14))
                                .frame(maxWidth: .infinity, minHeight: 28)
                                .background(on ? Color.accentColor.opacity(0.22) : Color.white.opacity(0.05),
                                            in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .help(shape.label)
                    }
                }
                LabeledSlider(title: "Size", value: $model.settings.pip.size, range: 0.1...0.5, format: .percent)
                if model.settings.pip.shape.usesRoundness {
                    LabeledSlider(title: "Roundness", value: $model.settings.pip.roundness, range: 0...1, format: .percent)
                }
                LabeledSlider(title: "Border", value: $model.settings.pip.border, range: 0...16, format: .pixels)
                Toggle("Shadow", isOn: $model.settings.pip.shadow)
            }
            Toggle("Mirror", isOn: $model.settings.pip.mirror)
        }
        .controlSize(.small)
    }
}

struct LabeledSlider: View {
    enum Format { case percent, pixels, degrees, times }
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
            Slider(value: $value, in: range)
        }
    }

    private var label: String {
        switch format {
        case .percent: "\(Int((value * 100).rounded()))%"
        case .pixels: "\(Int(value.rounded())) px"
        case .degrees: "\(Int(value.rounded()))°"
        case .times: String(format: "%.2g×", value)
        }
    }
}

struct BackgroundControls: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        VStack(alignment: .leading, spacing: 12) {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 30), spacing: 8)], spacing: 8) {
                ForEach(Background.presets.indices, id: \.self) { i in
                    let (name, bg) = Background.presets[i]
                    let on = model.settings.background.sameLook(bg)
                    Button {
                        withAnimation(.smooth) {
                            model.settings.background.top = bg.top
                            model.settings.background.bottom = bg.bottom
                            model.settings.background.imagePath = nil
                        }
                    } label: {
                        Circle()
                            .fill(LinearGradient(colors: [Color(bg.top), Color(bg.bottom)], startPoint: .top, endPoint: .bottom))
                            .frame(width: 26, height: 26)
                            .overlay(Circle().strokeBorder(.white.opacity(on ? 0.95 : 0.15), lineWidth: on ? 2 : 1))
                            .scaleEffect(on ? 1.1 : 1)
                    }
                    .buttonStyle(.plain)
                    .help(name)
                }
            }
            if model.settings.scene == .screen || model.settings.scene == .screenCam {
                LabeledSlider(title: "Spacing", value: $model.settings.background.inset, range: 0...0.15, format: .percent)
            }
        }
        .controlSize(.small)
    }
}

struct MotionControls: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        VStack(alignment: .leading, spacing: 12) {
            Toggle(isOn: $model.settings.smartZoom) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Smart zoom")
                    Text("Zoom in where you click, after recording").font(.caption).foregroundStyle(.secondary)
                }
            }
            .disabled(model.status.recording)
            if model.settings.smartZoom {
                LabeledSlider(title: "Zoom", value: $model.settings.zoomLevel, range: SmartZoom.levels, format: .times)
            }
            LabeledSlider(title: "Motion blur", value: $model.settings.shutterAngle, range: 0...360, format: .degrees)
        }
        .controlSize(.small)
    }
}

extension Color {
    init(_ c: RGB) {
        self.init(.sRGB, red: Double(c.r) / 255, green: Double(c.g) / 255, blue: Double(c.b) / 255)
    }
}
