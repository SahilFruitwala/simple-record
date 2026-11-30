@preconcurrency import AVFoundation
import Observation
import SimpleRecordEngine
import SimpleRecordKit
import SwiftUI

/// One open project: the edit, its playback and its export. Every change goes
/// through `edit(_:_:)`, which registers undo, saves, and refreshes the
/// player.
@MainActor
@Observable
final class EditorModel {
    let files: ProjectFiles
    private(set) var project: EditProject
    let log: EventLog?
    let player = AVPlayer()
    private let compositor: Compositor
    private let cursors: CursorTextures?
    private let box: ProjectRenderBox
    var undoManager: UndoManager?

    var time: Double = 0
    var playing = false
    var selectedZoom: ZoomSegment.ID?
    var selectedClip: Clip.ID?
    var exportProgress: Double?
    var exported: URL?
    var error: String?

    private var timeObserver: Any?
    private var rebuildTask: Task<Void, Never>?
    private var compositionStructure: [Clip] = []

    init(files: ProjectFiles) throws {
        self.files = files
        let project = try files.load()
        let log = try? files.loadEvents()
        let cursors = log.map { CursorTextures(files: files, log: $0) }
        let compositor = Compositor()
        self.project = project
        self.log = log
        self.cursors = cursors
        self.compositor = compositor
        box = ProjectRenderBox(ProjectRenderState(project: project, log: log, cursors: cursors, compositor: compositor))
        player.actionAtItemEnd = .pause
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 60), queue: .main) { [weak self] t in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.time = t.seconds
                self.playing = self.player.rate != 0
            }
        }
        rebuild()
    }

    var duration: Double { project.duration }
    var previewAspect: Double {
        let s = ProjectComposition.renderSize(project, longSide: 1920)
        return s.width / max(s.height, 1)
    }

    // MARK: Edits

    /// Applies `change` as one undoable step named `name`.
    func edit(_ name: String, _ change: (inout EditProject) -> Void) {
        var p = project
        change(&p)
        guard p != project else { return }
        set(p, name: name)
    }

    private func set(_ p: EditProject, name: String) {
        let old = project
        undoManager?.registerUndo(withTarget: self) { m in
            MainActor.assumeIsolated { m.set(old, name: name) }
        }
        undoManager?.setActionName(name)
        project = p
        try? files.save(p)
        refresh()
    }

    /// A binding to part of the project whose changes are undoable edits.
    func binding<V>(_ path: WritableKeyPath<EditProject, V>, _ name: String) -> Binding<V> {
        Binding(get: { self.project[keyPath: path] }, set: { v in self.edit(name) { $0[keyPath: path] = v } })
    }

    // MARK: Playback

    /// Looks and zooms only change how frames are drawn: swap the render
    /// state and redraw. Cuts and speed change the timeline: rebuild it.
    private func refresh() {
        box.current = ProjectRenderState(project: project, log: log, cursors: cursors, compositor: compositor)
        if project.clips != compositionStructure || player.currentItem == nil
            || player.currentItem?.videoComposition?.renderSize != renderSize {
            rebuild()
        } else if let item = player.currentItem, let v = item.videoComposition?.mutableCopy() as? AVVideoComposition {
            item.videoComposition = v // redraws the current frame
        }
    }

    private var renderSize: CGSize { ProjectComposition.renderSize(project, longSide: 1920) }

    private func rebuild() {
        rebuildTask?.cancel()
        let files = files, box = box, size = renderSize
        compositionStructure = project.clips
        let keep = player.currentTime()
        let rate = player.rate
        rebuildTask = Task {
            do {
                // 120 frames a second: as smooth as a ProMotion display.
                let comp = try await ProjectComposition.make(files: files, box: box, renderSize: size, frameRate: 120)
                guard !Task.isCancelled else { return }
                player.replaceCurrentItem(with: comp.playerItem())
                await player.seek(to: keep, toleranceBefore: .zero, toleranceAfter: .zero)
                player.rate = rate
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    func togglePlay() {
        if player.rate != 0 { player.pause(); return }
        if time >= duration - 0.05 { seek(0) }
        player.play()
    }

    func seek(_ t: Double) {
        time = t.clamped(0, duration)
        player.seek(to: CMTime(seconds: time, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    /// Moves the playhead `frames` frames (of the recording's rate).
    func step(_ frames: Int) {
        player.pause()
        seek(time + Double(frames) / Double(max(project.recording.fps, 1)))
    }

    /// Deletes the selected zoom or clip.
    func deleteSelection() {
        if let z = selectedZoom { removeZoom(z) } else if let c = selectedClip { removeClip(c) }
    }

    /// Recording time now, for placing zooms.
    var sourceTime: Double { project.sourceTime(at: time) }

    // MARK: Zooms

    func addZoom() {
        let s = sourceTime
        let c = log.map { CursorTrack(log: $0, style: project.look.cursor).position.value(at: s) } ?? .center
        let seg = ZoomSegment(start: s, end: min(s + 3, project.recording.duration), level: project.look.zoomLevel,
                              focus: [Focus(t: 0, x: c.x, y: c.y)])
        edit("Add Zoom") { $0.zooms.append(seg); $0.zooms.sort { $0.start < $1.start } }
        selectedZoom = seg.id
    }

    func removeZoom(_ id: ZoomSegment.ID) {
        edit("Remove Zoom") { $0.zooms.removeAll { $0.id == id } }
        if selectedZoom == id { selectedZoom = nil }
    }

    func updateZoom(_ id: ZoomSegment.ID, name: String = "Change Zoom", _ change: (inout ZoomSegment) -> Void) {
        edit(name) { p in
            guard let i = p.zooms.firstIndex(where: { $0.id == id }) else { return }
            change(&p.zooms[i])
        }
    }

    func findZooms() {
        guard let log else { return }
        edit("Find Zooms") { $0.autoZoom(log) }
    }

    // MARK: Clips

    func split() { edit("Split") { $0.split(at: time) } }

    func removeClip(_ id: Clip.ID) {
        edit("Delete Clip") { $0.removeClip(id) }
        if selectedClip == id { selectedClip = nil }
    }

    // MARK: Export

    func export(_ options: ProjectExporter.Options) {
        let url = files.exportURL(ext: options.codec == .prores || options.container == .mov ? "mov" : "mp4")
        exportProgress = 0
        exported = nil
        let files = files, box = box
        Task {
            do {
                try await ProjectExporter.export(files: files, box: box, options: options, to: url) { p in
                    Task { @MainActor in self.exportProgress = p }
                }
                exported = url
            } catch {
                self.error = error.localizedDescription
            }
            exportProgress = nil
        }
    }
}
