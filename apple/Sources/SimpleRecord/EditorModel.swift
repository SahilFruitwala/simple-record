@preconcurrency import AVFoundation
import AppKit
import QuartzCore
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
    @ObservationIgnored private var glideTask: Task<Void, Never>?
    private var rebuildTask: Task<Void, Never>?
    /// What the composition is built from: clips and sound (looks and zooms
    /// only change how frames are drawn).
    private struct Structure: Equatable { var clips: [Clip]; var audio: AudioEdit; var videos: [String] }
    private var compositionStructure: Structure?
    /// Progress of making the cleaned-up microphone.
    var enhancing: Double?
    /// Captions being made (0-1).
    var transcribing: Double?
    var selectedBlur: BlurRegion.ID?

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
        refresh(from: old)
    }

    /// A binding to part of the project whose changes are undoable edits.
    func binding<V>(_ path: WritableKeyPath<EditProject, V>, _ name: String) -> Binding<V> {
        Binding(get: { self.project[keyPath: path] }, set: { v in self.edit(name) { $0[keyPath: path] = v } })
    }

    // MARK: Playback

    /// Looks and zooms only change how frames are drawn: swap the render
    /// state and redraw. Cuts and speed change the timeline: rebuild it.
    private func refresh(from old: EditProject? = nil) {
        // A layout change glides in the preview, as it does while recording.
        let glide = old.flatMap { o -> EditProject? in
            o.look.canvas == project.look.canvas && (o.look.scene != project.look.scene || o.look.pip != project.look.pip
                || o.look.arrangement != project.look.arrangement
                || o.look.background != project.look.background) ? o : nil
        }
        box.current = ProjectRenderState(project: project, log: log, cursors: cursors, compositor: compositor,
                                         glideFrom: glide)
        if glide != nil { animateRedraws() }
        if structure != compositionStructure || player.currentItem == nil
            || player.currentItem?.videoComposition?.renderSize != renderSize {
            rebuild()
        } else if let item = player.currentItem, let v = item.videoComposition?.mutableCopy() as? AVVideoComposition {
            item.videoComposition = v // redraws the current frame
        }
    }

    /// Redraws the paused frame through a glide (playing redraws anyway).
    private func animateRedraws() {
        glideTask?.cancel()
        glideTask = Task {
            let end = CACurrentMediaTime() + sceneTransition + 0.05
            while CACurrentMediaTime() < end, !Task.isCancelled {
                if player.rate == 0, let item = player.currentItem,
                   let v = item.videoComposition?.mutableCopy() as? AVVideoComposition {
                    item.videoComposition = v
                }
                try? await Task.sleep(nanoseconds: 16_000_000)
            }
        }
    }

    private var renderSize: CGSize { ProjectComposition.renderSize(project, longSide: 1920) }
    private var structure: Structure { Structure(clips: project.clips, audio: project.audio, videos: OverlayLayer.videoPaths(project.look.overlays)) }

    private func rebuild() {
        rebuildTask?.cancel()
        let files = files, box = box, size = renderSize
        compositionStructure = structure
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

    // MARK: Sound

    /// Turns the cleaned-up microphone on, making it first if needed.
    func setEnhanceMic(_ on: Bool) {
        guard on, !FileManager.default.fileExists(atPath: files.enhancedMic.path) else {
            edit(on ? "Enhance Microphone" : "Original Microphone") { $0.audio.enhanceMic = on }
            return
        }
        guard let track = project.recording.micTrack else { error = "This recording has no microphone"; return }
        enhancing = 0
        let files = files
        Task {
            do {
                try await MicEnhancer.enhance(files: files, micTrack: track) { p in
                    Task { @MainActor in self.enhancing = p }
                }
                edit("Enhance Microphone") { $0.audio.enhanceMic = true }
            } catch {
                self.error = "Couldn't enhance the microphone: \(error.localizedDescription)"
            }
            enhancing = nil
        }
    }

    // MARK: Music

    func chooseMusic() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio]
        panel.canChooseDirectories = false
        panel.message = "Choose music to play under the recording"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        edit("Add Music") { p in
            var m = MusicTrack(path: url.path)
            if let old = p.audio.music { m.volume = old.volume; m.loop = old.loop; m.fadeOut = old.fadeOut }
            p.audio.music = m
        }
    }

    // MARK: Blur regions

    /// A blur for three seconds from the playhead, selected for editing.
    func addBlur() {
        let s = project.sourceTime(at: time)
        let b = BlurRegion(start: s, end: min(project.recording.duration, s + 3))
        edit("Add Blur") { $0.blurRegions.append(b.normalized) }
        selectedBlur = b.id
    }

    func blurBinding(_ id: BlurRegion.ID) -> Binding<BlurRegion>? {
        guard project.blurRegions.contains(where: { $0.id == id }) else { return nil }
        return Binding(get: { self.project.blurRegions.first { $0.id == id } ?? BlurRegion(start: 0, end: 1) },
                       set: { v in self.edit("Change Blur") { p in
                           if let i = p.blurRegions.firstIndex(where: { $0.id == id }) { p.blurRegions[i] = v.normalized }
                       } })
    }

    func removeBlur(_ id: BlurRegion.ID) {
        edit("Delete Blur") { $0.blurRegions.removeAll { $0.id == id } }
        if selectedBlur == id { selectedBlur = nil }
    }

    /// Recording time at the playhead, for "start/end here".
    var sourceTimeAtPlayhead: Double { project.sourceTime(at: time) }

    // MARK: Captions

    /// Recognises speech in the microphone, on this Mac, and makes captions.
    func makeCaptions() {
        guard let track = project.recording.micTrack else { error = "This recording has no microphone"; return }
        transcribing = 0
        let files = files
        Task {
            do {
                let lines = try await Transcriber.captions(files: files, micTrack: track) { p in
                    Task { @MainActor in self.transcribing = p }
                }
                if lines.isEmpty { self.error = "No speech found in the microphone" }
                edit("Make Captions") { $0.captions = lines; $0.captionStyle.show = true }
            } catch {
                self.error = "Couldn't make captions: \(error.localizedDescription)"
            }
            transcribing = nil
        }
    }

    /// Captions as an .srt file next to the exports.
    func exportSRT() {
        let url = files.exportURL(ext: "srt")
        func stamp(_ s: Double) -> String {
            let ms = Int((s * 1000).rounded())
            return String(format: "%02d:%02d:%02d,%03d", ms / 3_600_000, ms / 60_000 % 60, ms / 1000 % 60, ms % 1000)
        }
        var out = ""
        var n = 0
        for c in project.captions {
            // Only lines whose time survived the cuts, in output time.
            guard let a = project.outputTime(at: c.start) else { continue }
            let b = project.outputTime(at: c.end) ?? a + (c.end - c.start)
            n += 1
            out += "\(n)\n\(stamp(a)) --> \(stamp(max(b, a + 0.3)))\n\(c.text)\n\n"
        }
        do {
            try out.write(to: url, atomically: true, encoding: .utf8)
            exported = url
        } catch {
            self.error = error.localizedDescription
        }
    }

    // MARK: Export

    func export(_ options: ProjectExporter.Options) {
        let url = files.exportURL(ext: options.codec == .prores || options.container == .mov ? "mov" : "mp4")
        let files = files, box = box
        run(to: url) { progress in
            try await ProjectExporter.export(files: files, box: box, options: options, to: url, progress: progress)
        }
    }

    func exportGIF() {
        let url = files.exportURL(ext: "gif")
        let files = files, box = box
        run(to: url) { progress in
            try await GIFExporter.export(files: files, box: box, to: url, progress: progress)
        }
    }

    /// Runs an export, showing its progress and then the file.
    private func run(to url: URL, _ job: @escaping (@escaping @Sendable (Double) -> Void) async throws -> Void) {
        exportProgress = 0
        exported = nil
        Log.export.info("Exporting \(url.lastPathComponent, privacy: .public)")
        Task {
            do {
                try await job { p in Task { @MainActor in self.exportProgress = p } }
                exported = url
            } catch is CancellationError {
            } catch {
                Log.export.error("Export failed: \(error.localizedDescription, privacy: .public)")
                self.error = error.localizedDescription
            }
            exportProgress = nil
        }
    }
}
