import AppKit
import SimpleRecordEngine
import SimpleRecordKit
import SwiftUI

/// After a smart-zoom recording: the zooms found from the clicks on a
/// timeline (drag to move one, right-click to remove it), and the export.
struct ZoomEditor: View {
    let recording: RecordingResult
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    @State private var segments: [ZoomSegment] = []
    @State private var log: EventLog?
    @State private var level = SmartZoom.defaultLevel
    @State private var progress: Double?
    @State private var exported: URL?
    @State private var failure: String?
    @State private var exportTask: Task<Void, Never>?

    private var dir: URL? { recording.project }
    private var duration: Double { max(log?.duration ?? recording.duration, 0.1) }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Smart Zoom").font(.title2.weight(.semibold))
                    Text("\(segments.count) zoom\(segments.count == 1 ? "" : "s") found from your clicks")
                        .foregroundStyle(.secondary)
                        .contentTransition(.numericText())
                }
                Spacer()
                Text(recording.url.lastPathComponent).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }

            ZoomTimeline(segments: $segments, duration: duration, clicks: log.map { SmartZoom.clicks($0.frames, fps: $0.fps) } ?? [])
                .frame(height: 74)

            HStack(spacing: 14) {
                Text("Zoom").font(.callout)
                Slider(value: $level, in: SmartZoom.levels) { editing in
                    if !editing { applyLevel() }
                }
                .frame(width: 180)
                Text(String(format: "%.2g×", level)).monospacedDigit().foregroundStyle(.secondary)
                Spacer()
                Button("Find Again") { findAgain() }
                    .disabled(log == nil || progress != nil)
            }
            .controlSize(.small)

            if let failure {
                Label(failure, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
            }

            HStack {
                if let progress {
                    ProgressView(value: progress)
                        .progressViewStyle(.linear)
                        .frame(maxWidth: .infinity)
                    Text("\(Int(progress * 100))%").monospacedDigit().frame(width: 44, alignment: .trailing)
                        .contentTransition(.numericText())
                } else if let exported {
                    Label("Saved \(exported.lastPathComponent)", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .transition(.scale.combined(with: .opacity))
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([exported]) }
                }
                Spacer()
                Button(progress == nil ? "Done" : "Cancel") {
                    exportTask?.cancel()
                    if progress == nil { dismiss() }
                }
                .keyboardShortcut(.cancelAction)
                Button("Export Zoomed Video") { export() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(progress != nil || segments.isEmpty)
            }
            .animation(.spring(response: 0.4, dampingFraction: 0.8), value: progress == nil)
            .animation(.spring(response: 0.4, dampingFraction: 0.8), value: exported)
        }
        .padding(24)
        .frame(width: 640)
        .task { load() }
    }

    private func load() {
        guard let dir else { return }
        level = model.settings.zoomLevel
        log = try? Project.loadEvents(dir)
        if let log { segments = Project.loadZooms(dir, log: log, level: level) }
    }

    private func findAgain() {
        guard let log else { return }
        withAnimation(.spring(response: 0.5, dampingFraction: 0.8)) {
            segments = SmartZoom.segments(for: log, level: level)
        }
    }

    private func applyLevel() {
        withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) {
            for i in segments.indices { segments[i].level = level }
        }
    }

    private func export() {
        guard let dir else { return }
        try? Project.saveZooms(segments, in: dir)
        failure = nil
        exported = nil
        progress = 0
        let segs = segments
        let rec = recording.url
        let out = Project.zoomedURL(for: rec)
        exportTask = Task {
            do {
                try await ZoomExporter().export(recording: rec, segments: segs, to: out) { p in
                    Task { @MainActor in progress = p }
                }
                exported = out
            } catch is CancellationError {
            } catch {
                failure = error.localizedDescription
            }
            progress = nil
        }
    }
}

/// The recording as a bar, each zoom a capsule on it, each click a tick.
struct ZoomTimeline: View {
    @Binding var segments: [ZoomSegment]
    let duration: Double
    let clicks: [(Double, Double, Double)]
    @State private var dragging: UUID?
    @State private var dragStart: Double = 0

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let pps = w / duration
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.white.opacity(0.05))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(.white.opacity(0.08)))

                // Seconds.
                Canvas { ctx, size in
                    let step = duration > 120 ? 30.0 : duration > 30 ? 5.0 : 1.0
                    var t = 0.0
                    while t <= duration {
                        let x = t * pps
                        ctx.fill(Path(CGRect(x: x, y: size.height - 8, width: 1, height: 8)), with: .color(.white.opacity(0.15)))
                        t += step
                    }
                    for c in clicks {
                        let x = c.0 * pps
                        ctx.fill(Path(ellipseIn: CGRect(x: x - 2, y: size.height - 16, width: 4, height: 4)),
                                 with: .color(.white.opacity(0.55)))
                    }
                }

                ForEach($segments) { $seg in
                    let x = seg.start * pps
                    let sw = max(seg.duration * pps, 8)
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(LinearGradient(colors: [Color.accentColor.opacity(0.95), Color.accentColor.opacity(0.65)],
                                             startPoint: .top, endPoint: .bottom))
                        .overlay(alignment: .leading) {
                            Label(String(format: "%.2g×", seg.level), systemImage: "plus.magnifyingglass")
                                .font(.caption2.weight(.semibold))
                                .labelStyle(.titleAndIcon)
                                .padding(.leading, 6)
                                .opacity(sw > 54 ? 1 : 0)
                        }
                        .frame(width: sw, height: 34)
                        .scaleEffect(dragging == seg.id ? 1.04 : 1)
                        .shadow(color: .black.opacity(dragging == seg.id ? 0.4 : 0.15), radius: dragging == seg.id ? 8 : 2, y: 2)
                        .offset(x: x, y: 10)
                        .gesture(DragGesture()
                            .onChanged { v in
                                if dragging != seg.id {
                                    dragging = seg.id
                                    dragStart = seg.start
                                }
                                let d = seg.duration
                                let start = (dragStart + v.translation.width / pps).clamped(0, max(0, duration - d))
                                let shift = start - seg.start
                                seg.start = start
                                seg.end = start + d
                                for i in seg.focus.indices where seg.focus[i].t > 0 { seg.focus[i].t += shift }
                            }
                            .onEnded { _ in
                                withAnimation(.spring(response: 0.35, dampingFraction: 0.7)) { dragging = nil }
                            })
                        .contextMenu {
                            Button("Remove Zoom", role: .destructive) {
                                withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) {
                                    segments.removeAll { $0.id == seg.id }
                                }
                            }
                        }
                        .transition(.scale(scale: 0.6).combined(with: .opacity))
                        .animation(.spring(response: 0.3, dampingFraction: 0.75), value: dragging)
                }
            }
        }
    }
}
