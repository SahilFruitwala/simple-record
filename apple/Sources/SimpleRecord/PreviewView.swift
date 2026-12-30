import AppKit
import Metal
import QuartzCore
import SimpleRecordEngine
import SimpleRecordKit
import SwiftUI

/// The live preview: the engine draws exactly what gets recorded into a
/// `CAMetalLayer`, at the preview's size in pixels, once per display refresh
/// (120 Hz on ProMotion), so moves and zooms look as smooth here as in the
/// file.
struct PreviewView: NSViewRepresentable {
    let session: LiveSession
    var lowPower = false

    func makeNSView(context: Context) -> MetalPreviewView {
        MetalPreviewView(session: session)
    }

    func updateNSView(_ view: MetalPreviewView, context: Context) {
        view.lowPower = lowPower
    }
}

final class MetalPreviewView: NSView {
    let session: LiveSession
    private let metalLayer = CAMetalLayer()
    private var link: CADisplayLink?
    private var tick = 0
    /// Half the rate and resolution.
    var lowPower = false {
        didSet { if lowPower != oldValue { updateDrawableSize() } }
    }

    init(session: LiveSession) {
        self.session = session
        super.init(frame: .zero)
        metalLayer.device = session.metal.device
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.framebufferOnly = true
        metalLayer.isOpaque = true
        metalLayer.maximumDrawableCount = 3
        metalLayer.displaySyncEnabled = true
        metalLayer.presentsWithTransaction = false
        layer = metalLayer
        wantsLayer = true
        layerContentsRedrawPolicy = .never
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        link?.invalidate()
        link = nil
        guard window != nil else { return }
        let l = displayLink(target: self, selector: #selector(step))
        l.add(to: .main, forMode: .common)
        link = l
        updateDrawableSize()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateDrawableSize()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateDrawableSize()
    }

    private func updateDrawableSize() {
        let scale = lowPower ? 1 : window?.backingScaleFactor ?? 2
        metalLayer.contentsScale = scale
        let w = max(1, (bounds.width * scale).rounded()), h = max(1, (bounds.height * scale).rounded())
        metalLayer.drawableSize = CGSize(width: w, height: h)
    }

    @objc private func step(_ link: CADisplayLink) {
        guard let window, window.occlusionState.contains(.visible), bounds.width > 1 else { return }
        tick &+= 1
        if lowPower && tick % 2 == 1 { return }
        session.renderPreview(into: metalLayer)
    }

    deinit {
        link?.invalidate()
    }
}

/// The preview in its frame's shape, with the camera bubble draggable.
struct PreviewStage: View {
    @Environment(AppModel.self) private var model
    @State private var hovering = false

    var body: some View {
        GeometryReader { geo in
            let aspect = model.previewAspect
            let size = fitted(aspect: aspect, in: geo.size)
            ZStack {
                PreviewView(session: model.session, lowPower: model.settings.lowPowerPreview)
                    .frame(width: size.width, height: size.height)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(model.status.recording ? Color.red.opacity(0.85) : Color.white.opacity(0.08),
                                          lineWidth: model.status.recording ? 2 : 1)
                            .animation(.smooth(duration: 0.35), value: model.status.recording)
                    }
                    .shadow(color: .black.opacity(0.35), radius: 24, y: 10)
                    .gesture(cameraDrag(size: size))
                    .accessibilityElement()
                    .accessibilityLabel("Preview of the recording")
                    .accessibilityValue(spokenScene)
                    .accessibilityActions { cameraMoves }
                    .animation(.spring(response: 0.5, dampingFraction: 0.86), value: aspect)

                if !model.screenAccess {
                    PermissionCard()
                        .transition(.scale(scale: 0.96).combined(with: .opacity))
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
    }

    private var spokenScene: String {
        model.sourcesRunning ? model.settings.look.scene.label : "No picture"
    }

    /// Dragging the camera, for VoiceOver.
    @ViewBuilder private var cameraMoves: some View {
        if model.settings.look.hasPip && model.settings.camera {
            ForEach(PlacementPicker.options.indices, id: \.self) { i in
                Button("Move the camera: \(PlacementPicker.options[i].2)") {
                    model.settings.look.pip.place = PlacementPicker.options[i].0
                }
            }
        }
    }

    private func fitted(aspect: Double, in s: CGSize) -> CGSize {
        let a = max(aspect, 0.1)
        if s.width / max(s.height, 1) > a {
            return CGSize(width: s.height * a, height: s.height)
        }
        return CGSize(width: s.width, height: s.width / a)
    }

    /// Dragging inside the camera bubble moves it; released near a corner it
    /// springs into that corner.
    private func cameraDrag(size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 2)
            .onChanged { v in
                guard model.settings.look.hasPip, model.settings.camera else { return }
                if !model.draggingCamera {
                    guard hitsCamera(v.startLocation, size: size) else { return }
                }
                let w = Double(max(model.status.previewWidth, 1)), h = Double(max(model.status.previewHeight, 1))
                let r = model.settings.look.pip.rect(w: w, h: h, camAspect: 16.0 / 9.0)
                // Keep the grab point under the pointer.
                let sx = Double(v.startLocation.x / size.width), sy = Double(v.startLocation.y / size.height)
                if !model.draggingCamera {
                    grabOffset = CGPoint(x: r.midX / w - sx, y: r.midY / h - sy)
                }
                let p = CGPoint(x: Double(v.location.x / size.width) + Double(grabOffset.x),
                                y: Double(v.location.y / size.height) + Double(grabOffset.y))
                model.dragCamera(to: p)
            }
            .onEnded { _ in
                if model.draggingCamera { model.endCameraDrag() }
            }
    }

    @State private var grabOffset = CGPoint.zero

    private func hitsCamera(_ p: CGPoint, size: CGSize) -> Bool {
        let w = Double(max(model.status.previewWidth, 1)), h = Double(max(model.status.previewHeight, 1))
        let r = model.settings.look.pip.rect(w: w, h: h, camAspect: 16.0 / 9.0)
        return r.contains(Double(p.x / size.width) * w, Double(p.y / size.height) * h)
    }
}

struct PermissionCard: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "rectangle.dashed.badge.record")
                .font(.system(size: 40, weight: .light))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text("Allow Screen Recording")
                .font(.title3.weight(.semibold))
            Text("SimpleRecord needs permission to see your screen. macOS applies it after a restart of the app.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 320)
            Text("Already switched on in System Settings? That switch belongs to an older build. Select SimpleRecord there, remove it with the − button, then allow it again and restart.")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 320)
            HStack {
                Button("Open System Settings") { model.requestScreenAccess() }
                    .buttonStyle(.borderedProminent)
                Button("Restart") { model.relaunch() }
            }
        }
        .padding(28)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
}
