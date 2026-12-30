@preconcurrency import AVFoundation
import AppKit
import SimpleRecordEngine
import SimpleRecordKit
import SwiftUI

/// The editor window: the edit playing (drawn by the same compositor as the
/// export), a timeline of clips and zooms, and the inspector.
struct EditorView: View {
    @State var model: EditorModel
    @Environment(\.undoManager) private var undoManager
    @Environment(AppModel.self) private var app

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 12) {
                EditorHeader(model: model, settings: app.settings)
                PlayerStage(player: model.player, aspect: model.previewAspect)
                TransportBar(model: model)
                EditTimeline(model: model)
                    .frame(height: 112)
            }
            .padding(18)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.stage.ignoresSafeArea())

            EditorInspector(model: model)
                .frame(width: Theme.inspectorWidth)
                .background(.ultraThinMaterial)
                .overlay(alignment: .leading) { Rectangle().fill(Theme.hairline).frame(width: 1).ignoresSafeArea() }
        }
        .overlay(alignment: .top) {
            if let e = model.error {
                ErrorBanner(message: e) { model.error = nil }.padding(.top, 10)
            }
        }
        .navigationTitle(model.project.name)
        .onAppear { model.undoManager = undoManager; model.opened() }
        .onDisappear { model.closed() }
        .onChange(of: undoManager) { _, m in model.undoManager = m }
        .preferredColorScheme(.dark)
        .focusable()
        .focusEffectDisabled()
        .onKeyPress(.space) { model.togglePlay(); return .handled }
        .onKeyPress(.leftArrow) { model.step(-1); return .handled }
        .onKeyPress(.rightArrow) { model.step(1); return .handled }
        .onDeleteCommand { model.deleteSelection() }
        .onAppear { app.noteRecent(model.files.folder) }
    }
}

/// The player in its frame's shape.
struct PlayerStage: View {
    let player: AVPlayer
    let aspect: Double

    var body: some View {
        GeometryReader { geo in
            let a = max(aspect, 0.1)
            let size = geo.size.width / max(geo.size.height, 1) > a
                ? CGSize(width: geo.size.height * a, height: geo.size.height)
                : CGSize(width: geo.size.width, height: geo.size.width / a)
            PlayerLayerView(player: player)
                .frame(width: size.width, height: size.height)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .shadow(color: .black.opacity(0.35), radius: 24, y: 10)
                .frame(width: geo.size.width, height: geo.size.height)
                .animation(.spring(response: 0.5, dampingFraction: 0.86), value: aspect)
        }
    }
}

struct PlayerLayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        let layer = AVPlayerLayer(player: player)
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = .black
        v.layer = layer
        v.wantsLayer = true
        return v
    }

    func updateNSView(_ v: NSView, context: Context) {}
}

/// The project's name, where it's saved (every change is), and Export.
struct EditorHeader: View {
    let model: EditorModel
    let settings: RecorderSettings

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(model.project.name).font(.headline).lineLimit(1)
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([model.files.folder])
                } label: {
                    Label("Saved automatically in \(model.files.folder.deletingLastPathComponent().lastPathComponent)",
                          systemImage: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Every change is saved to \(model.files.folder.path). Click to show it in Finder.")
            }
            Spacer()
            if let p = model.exportProgress {
                ProgressView(value: p).frame(width: 120)
                Text("Exporting \(Int(p * 100))%").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    .contentTransition(.numericText())
                Button("Cancel") { model.cancelExport() }.buttonStyle(.bordered)
            } else {
                if let url = model.exported {
                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    } label: {
                        Label("Show \(url.pathExtension.uppercased()) in Finder", systemImage: "folder")
                    }
                    .buttonStyle(.bordered)
                    .transition(.scale.combined(with: .opacity))
                }
                Menu {
                    Button("Video (\(settings.codec.label), \(settings.longSide) px)") { exportVideo() }
                    Button("GIF") { model.exportGIF() }
                    if !model.project.captions.isEmpty {
                        Button("Captions (.srt)") { model.exportSRT() }
                    }
                    Divider()
                    SettingsLink { Text("Export Settings…") }
                } label: {
                    Label("Export", systemImage: "square.and.arrow.up")
                } primaryAction: {
                    exportVideo()
                }
                .menuStyle(.button)
                .buttonStyle(.borderedProminent)
                .fixedSize()
                .help("Export the video (⌘E). The arrow has GIF and captions.")
            }
        }
        .controlSize(.regular)
        // Clear of the window's traffic lights.
        .padding(.leading, 64)
        .padding(.trailing, 4)
        .animation(.spring(response: 0.4, dampingFraction: 0.8), value: model.exportProgress == nil)
        .animation(.spring(response: 0.4, dampingFraction: 0.8), value: model.exported)
    }

    private func exportVideo() {
        model.export(.init(longSide: settings.longSide, fps: settings.fps, codec: settings.codec,
                           container: settings.container))
    }
}

struct TransportBar: View {
    let model: EditorModel

    var body: some View {
        HStack(spacing: 14) {
            Button { model.togglePlay() } label: {
                Image(systemName: model.playing ? "pause.fill" : "play.fill")
                    .contentTransition(.symbolEffect(.replace.downUp))
                    .font(.system(size: 16, weight: .semibold))
                    .frame(width: 36, height: 36)
                    .background(.white.opacity(0.08), in: Circle())
            }
            .buttonStyle(.plain)
            .help("Play / Pause (Space)")

            Text("\(clock(model.time)) / \(clock(model.duration))")
                .font(.system(size: 13, weight: .medium, design: .monospaced))
                .foregroundStyle(.secondary)
                .contentTransition(.numericText())

            Spacer()
            Button("Split", systemImage: "scissors") { model.split() }
                .keyboardShortcut("b", modifiers: .command)
                .help("Split the clip at the playhead (⌘B)")
            Button("Add Zoom", systemImage: "plus.magnifyingglass") { model.addZoom() }
                .keyboardShortcut("z", modifiers: [.command, .shift])
            Button("Find Zooms", systemImage: "wand.and.stars") { model.findZooms() }
                .disabled(model.log == nil)
                .help("Zoom in on every click again")
        }
        .labelStyle(.titleAndIcon)
        .buttonStyle(.bordered)
        .controlSize(.small)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.bar, in: Capsule(style: .continuous))
    }
}

func clock(_ s: Double) -> String {
    let t = max(0, s)
    let m = Int(t) / 60, sec = Int(t) % 60, cs = Int((t - t.rounded(.down)) * 10)
    return String(format: "%d:%02d.%d", m, sec, cs)
}

/// Clips on one row and zooms on another, over the edited time; drag the
/// playhead to scrub, drag a zoom to move it or its edges to resize it.
struct EditTimeline: View {
    let model: EditorModel

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let pps = w / max(model.duration, 0.1)
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.white.opacity(0.04))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.white.opacity(0.07)))

                // Clips.
                ForEach(clipSpans(), id: \.clip.id) { span in
                    ClipBar(model: model, clip: span.clip, selected: model.selectedClip == span.clip.id, pps: pps)
                        .frame(width: max(4, span.duration * pps - 3), height: 38)
                        .offset(x: span.start * pps + 1.5, y: 10)
                        .onTapGesture { withAnimation(.snappy) { model.selectedClip = span.clip.id; model.selectedZoom = nil } }
                        .contextMenu {
                            Button("Delete Clip", role: .destructive) { model.removeClip(span.clip.id) }
                                .disabled(model.project.clips.count < 2)
                        }
                }

                // Zooms, placed where their recording time lands in the edit.
                ForEach(model.project.zooms) { z in
                    if let span = model.project.outputSpan(from: z.start, to: z.end) {
                        ZoomBar(model: model, zoom: z, pps: pps)
                            .frame(width: max(10, (span.end - span.start) * pps), height: 30)
                            .offset(x: span.start * pps, y: 56)
                            .transition(.scale(scale: 0.7).combined(with: .opacity))
                    }
                }

                Playhead()
                    .frame(height: geo.size.height)
                    .offset(x: model.time * pps - 1)
                    .allowsHitTesting(false)
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { v in
                model.seek(Double(v.location.x) / pps)
            })
            .environment(\.timelineScale, pps)
            .animation(.spring(response: 0.4, dampingFraction: 0.85), value: model.project.zooms)
            .animation(.spring(response: 0.4, dampingFraction: 0.85), value: model.project.clips)
        }
    }

    private struct Span { var clip: Clip; var start: Double; var duration: Double }

    private func clipSpans() -> [Span] {
        var at = 0.0
        return model.project.clips.map { c in
            defer { at += c.duration }
            return Span(clip: c, start: at, duration: c.duration)
        }
    }
}

struct ClipBar: View {
    let model: EditorModel
    let clip: Clip
    let selected: Bool
    let pps: Double

    var body: some View {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(LinearGradient(colors: [Color(white: 0.32), Color(white: 0.22)], startPoint: .top, endPoint: .bottom))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(selected ? Color.accentColor : .white.opacity(0.08), lineWidth: selected ? 2 : 1))
            .overlay(alignment: .leading) {
                if abs(clip.speed - 1) > 0.001 {
                    Label(String(format: "%.3g×", clip.speed), systemImage: "speedometer")
                        .font(.caption2.weight(.semibold))
                        .padding(.leading, 8)
                }
            }
            .overlay(alignment: .leading) { TrimHandle(edge: .leading) { d, from in
                model.edit("Trim", continuous: true) { $0.trim(clip.id, start: from + d * clip.speed) }
            } origin: { clip.start } }
            .overlay(alignment: .trailing) { TrimHandle(edge: .trailing) { d, from in
                model.edit("Trim", continuous: true) { $0.trim(clip.id, end: from + d * clip.speed) }
            } origin: { clip.end } }
    }
}

/// A drag handle on a timeline bar's edge. Reports the drag in seconds of
/// the edit and the value the edge had when the drag began.
struct TrimHandle: View {
    let edge: HorizontalEdge
    let onDrag: (Double, Double) -> Void
    let origin: () -> Double
    @State private var start: Double?
    @State private var hover = false
    @Environment(\.timelineScale) private var pps

    init(edge: HorizontalEdge, onDrag: @escaping (Double, Double) -> Void, origin: @escaping () -> Double) {
        self.edge = edge
        self.onDrag = onDrag
        self.origin = origin
    }

    var body: some View {
        Capsule()
            .fill(.white.opacity(hover || start != nil ? 0.85 : 0))
            .frame(width: 4)
            .padding(.vertical, 7)
            .padding(.horizontal, 3)
            .contentShape(Rectangle())
            .onHover { inside in
                withAnimation(.snappy) { hover = inside }
                if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
            }
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .global).onChanged { v in
                if start == nil { start = origin() }
                onDrag(Double(v.translation.width) / max(pps, 1e-6), start!)
            }.onEnded { _ in start = nil })
    }
}

private struct TimelineScaleKey: EnvironmentKey {
    static let defaultValue = 1.0
}

extension EnvironmentValues {
    /// Points per second of the timeline, for handles that drag in time.
    var timelineScale: Double {
        get { self[TimelineScaleKey.self] }
        set { self[TimelineScaleKey.self] = newValue }
    }
}

struct ZoomBar: View {
    let model: EditorModel
    let zoom: ZoomSegment
    let pps: Double
    @State private var drag: (start: Double, end: Double)?

    var body: some View {
        let selected = model.selectedZoom == zoom.id
        RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(LinearGradient(colors: [Color.accentColor.opacity(0.95), Color.accentColor.opacity(0.6)],
                                 startPoint: .top, endPoint: .bottom))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(.white.opacity(selected ? 0.9 : 0), lineWidth: 1.5))
            .overlay(alignment: .leading) {
                Label(String(format: "%.2g×", zoom.level), systemImage: zoom.followsCursor ? "cursorarrow.motionlines" : "plus.magnifyingglass")
                    .font(.caption2.weight(.semibold))
                    .padding(.leading, 7)
                    .lineLimit(1)
            }
            .overlay(alignment: .leading) { TrimHandle(edge: .leading) { d, from in
                model.updateZoom(zoom.id, name: "Resize Zoom") { z in
                    z.start = model.project.recordingTime(from, movedBy: d).clamped(0, max(0, z.end - 0.3))
                }
            } origin: { zoom.start } }
            .overlay(alignment: .trailing) { TrimHandle(edge: .trailing) { d, from in
                model.updateZoom(zoom.id, name: "Resize Zoom") { z in
                    z.end = model.project.recordingTime(from, movedBy: d)
                        .clamped(z.start + 0.3, max(z.start + 0.3, model.project.recording.duration))
                }
            } origin: { zoom.end } }
            .scaleEffect(drag != nil ? 1.03 : 1)
            .shadow(color: .black.opacity(drag != nil ? 0.4 : 0.15), radius: drag != nil ? 8 : 2, y: 2)
            .onTapGesture { withAnimation(.snappy) { model.selectedZoom = zoom.id; model.selectedClip = nil } }
            .gesture(move)
            .contextMenu {
                Button("Remove Zoom", role: .destructive) { model.removeZoom(zoom.id) }
            }
            .animation(.spring(response: 0.3, dampingFraction: 0.75), value: drag == nil)
    }

    private var move: some Gesture {
        DragGesture(minimumDistance: 3).onChanged { v in
            if drag == nil { drag = (zoom.start, zoom.end) }
            let d = Double(v.translation.width) / pps
            let len = drag!.end - drag!.start
            let start = model.project.recordingTime(drag!.start, movedBy: d).clamped(0, max(0, model.project.recording.duration - len))
            model.updateZoom(zoom.id, name: "Move Zoom") { z in
                let shift = start - z.start
                z.start = start
                z.end = start + len
                for i in z.focus.indices where z.focus[i].t > 0 { z.focus[i].t += shift }
            }
        }.onEnded { _ in drag = nil }
    }
}

struct Playhead: View {
    var body: some View {
        VStack(spacing: 0) {
            Circle().fill(Color.red).frame(width: 9, height: 9)
            Rectangle().fill(Color.red).frame(width: 2)
        }
        .offset(x: -3.5)
    }
}

/// Settings of the selected zoom or clip.
struct SelectionInspector: View {
    let model: EditorModel

    var body: some View {
        if let id = model.selectedZoom, let z = model.project.zooms.first(where: { $0.id == id }) {
            InspectorSection("Zoom") {
                LabeledSlider(title: "Zoom", value: Binding(get: { z.level }, set: { v in
                    model.updateZoom(id, name: "Zoom Level") { $0.level = v }
                }), range: SmartZoom.levels, format: .times)
                Toggle("Follow the pointer", isOn: Binding(get: { z.followsCursor }, set: { v in
                    model.updateZoom(id, name: "Follow Pointer") { $0.followsCursor = v }
                }))
                HStack {
                    Button("Apply Level to All") { model.edit("Zoom Levels") { $0.setZoomLevel(z.level) } }
                    Spacer()
                    Button("Remove", role: .destructive) { model.removeZoom(id) }
                }
            }
            .controlSize(.small)
            .transition(.opacity.combined(with: .move(edge: .top)))
        } else if let id = model.selectedClip, let c = model.project.clips.first(where: { $0.id == id }) {
            InspectorSection("Clip") {
                Picker("Speed", selection: Binding(get: { c.speed }, set: { v in
                    model.edit("Clip Speed") { $0.setSpeed(v, for: id) }
                })) {
                    ForEach([0.5, 1, 1.5, 2, 4, 8, 16], id: \.self) { Text(String(format: "%.3g×", $0)).tag($0) }
                }
                HStack {
                    Text("\(clock(c.duration)) long").foregroundStyle(.secondary)
                    Spacer()
                    Button("Delete", role: .destructive) { model.removeClip(id) }
                        .disabled(model.project.clips.count < 2)
                }
            }
            .controlSize(.small)
        }
    }
}

struct ExportPanel: View {
    let model: EditorModel
    let settings: RecorderSettings

    var body: some View {
        InspectorSection("Export") {
            VStack(alignment: .leading, spacing: 10) {
                if let p = model.exportProgress {
                    ProgressView(value: p)
                    Text("Exporting… \(Int(p * 100))%").font(.caption).foregroundStyle(.secondary)
                        .contentTransition(.numericText())
                } else {
                    Button {
                        model.export(.init(longSide: settings.longSide, fps: settings.fps, codec: settings.codec,
                                           container: settings.container))
                    } label: {
                        Label("Export Video", systemImage: "square.and.arrow.up").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .keyboardShortcut("e", modifiers: .command)
                    Button { model.exportGIF() } label: {
                        Label("Export GIF", systemImage: "photo.stack").frame(maxWidth: .infinity)
                    }
                    Text("\(settings.longSide) px · \(settings.fps) fps · \(settings.codec.label) — change in Settings")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let url = model.exported {
                    Button("Show \(url.lastPathComponent) in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    }
                    .buttonStyle(.link)
                    .transition(.scale.combined(with: .opacity))
                }
            }
            .animation(.spring(response: 0.4, dampingFraction: 0.8), value: model.exportProgress == nil)
        }
    }
}

/// The edit's sound: volumes and the cleaned-up microphone.
struct AudioPanel: View {
    let model: EditorModel

    var body: some View {
        let rec = model.project.recording
        do {
            InspectorSection("") {
                VStack(alignment: .leading, spacing: 12) {
                    if rec.micTrack != nil {
                        LabeledSlider(title: "Microphone", value: model.binding(\.audio.micVolume, "Microphone Volume"),
                                      range: 0...2, format: .percent)
                        if let p = model.enhancing {
                            ProgressView("Cleaning up the microphone…", value: p).font(.caption)
                        } else {
                            Toggle(isOn: Binding(get: { model.project.audio.enhanceMic }, set: { model.setEnhanceMic($0) })) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Enhance microphone")
                                    Text(MicEnhancer.hasVoiceIsolation ? "Removes hiss, keyboard and room noise, and quiets the gaps between phrases"
                                                                       : "Low cut, noise gate and gentle compression")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    if rec.systemAudioTrack != nil {
                        LabeledSlider(title: "System audio", value: model.binding(\.audio.systemVolume, "System Volume"),
                                      range: 0...2, format: .percent)
                    }
                    MusicControls(model: model)
                }
                .controlSize(.small)
            }
        }
    }
}

/// The editor's inspector pages.
enum EditorTab: String, CaseIterable, Identifiable {
    case selection, look, sound, captions, blur
    var id: String { rawValue }
    var name: String {
        switch self {
        case .selection: "Selection"
        case .look: "Look"
        case .sound: "Sound"
        case .captions: "Captions"
        case .blur: "Blur"
        }
    }
    var symbol: String {
        switch self {
        case .selection: "cursorarrow.rays"
        case .look: "paintpalette"
        case .sound: "waveform"
        case .captions: "captions.bubble"
        case .blur: "eye.slash"
        }
    }
}

/// The editor's inspector: what's selected on the timeline, the look,
/// sound, captions and blur, behind icon tabs. Export lives in the header.
struct EditorInspector: View {
    let model: EditorModel
    @State private var tab: EditorTab = .look

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                InspectorTabBar(selection: $tab, symbol: \.symbol, name: \.name)
                Text(tab.name)
                    .font(.system(size: Theme.title, weight: .semibold))
                    .foregroundStyle(Theme.ink)
            }
            .padding(.horizontal, 18)
            .padding(.top, 14)
            .padding(.bottom, 12)
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    switch tab {
                    case .selection:
                        if model.selectedZoom == nil && model.selectedClip == nil {
                            EmptyNote(symbol: "cursorarrow.click", text: "Click a clip or a zoom on the timeline to change it.")
                        } else {
                            SelectionInspector(model: model)
                        }
                    case .look:
                        LookInspector(look: model.look, hasCamera: model.project.recording.hasCamera,
                                      cameraID: .constant(nil))
                    case .sound: AudioPanel(model: model)
                    case .captions:
                        if model.project.recording.micTrack == nil {
                            EmptyNote(symbol: "mic.slash", text: "Captions come from the microphone, and this recording has none.")
                        } else {
                            CaptionsPanel(model: model)
                        }
                    case .blur: BlurPanel(model: model)
                    }
                }
                .padding(.horizontal, 18)
                .padding(.bottom, 24)
                .id(tab)
            }
        }
        // Picking something on the timeline shows its settings.
        .onChange(of: model.selectedZoom) { _, z in if z != nil { tab = .selection } }
        .onChange(of: model.selectedClip) { _, c in if c != nil { tab = .selection } }
    }
}
