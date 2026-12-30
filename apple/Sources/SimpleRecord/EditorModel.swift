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

    @ObservationIgnored private var timeObserver: Any?
    /// The last undoable step, so a drag's or slider's many changes make one.
    @ObservationIgnored private var lastEdit: (name: String, at: CFTimeInterval)?
    /// Where to carry on, and how fast, once the player shows a rebuilt edit.
    @ObservationIgnored private var resume: (time: Double, rate: Float)?
    @ObservationIgnored private var exportTask: Task<Void, Never>?
    /// Counts exports: late progress of a finished one is ignored.
    @ObservationIgnored private var exportRun = 0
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
        opened()
        rebuild()
    }

    /// Follows the player; the window calls it when it appears.
    func opened() {
        guard timeObserver == nil else { return }
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 60), queue: .main) { [weak self] t in
            guard let self else { return }
            MainActor.assumeIsolated {
                // While the edit is rebuilt the player starts from nothing.
                guard self.resume == nil else { return }
                if t.seconds.isFinite { self.time = t.seconds }
                self.playing = self.player.rate != 0
            }
        }
    }

    /// Stops playback with the window: the player would be heard on.
    func closed() {
        player.pause()
        resume?.rate = 0
        playing = false
        if let o = timeObserver { player.removeTimeObserver(o) }
        timeObserver = nil
    }

    var duration: Double { project.duration }
    var previewAspect: Double {
        let s = ProjectComposition.renderSize(project, longSide: 1920)
        return s.width / max(s.height, 1)
    }

    // MARK: Edits

    /// Applies `change` as one undoable step named `name`. `continuous`
    /// changes (a drag, a slider) following each other closely are one step.
    func edit(_ name: String, continuous: Bool = false, _ change: (inout EditProject) -> Void) {
        var p = project
        change(&p)
        guard p != project else { return }
        let now = CACurrentMediaTime()
        let joins = continuous && lastEdit.map { $0.name == name && now - $0.at < 0.7 } ?? false
        set(p, name: name, undoable: !joins)
        lastEdit = continuous ? (name: name, at: now) : nil
    }

    private func set(_ p: EditProject, name: String, undoable: Bool = true) {
        let old = project
        if undoable {
            undoManager?.registerUndo(withTarget: self) { m in
                MainActor.assumeIsolated { m.set(old, name: name) }
            }
            undoManager?.setActionName(name)
        }
        lastEdit = nil
        project = p
        do {
            try files.save(p)
        } catch {
            self.error = "Couldn't save the edit: \(error.localizedDescription)"
        }
        refresh(from: old)
    }

    /// A binding to part of the project whose changes are undoable edits.
    func binding<V>(_ path: WritableKeyPath<EditProject, V>, _ name: String) -> Binding<V> {
        Binding(get: { self.project[keyPath: path] }, set: { v in self.edit(name, continuous: true) { $0[keyPath: path] = v } })
    }

    /// The look at the playhead: with scene switches, the scene showing there.
    var look: Binding<Look> {
        Binding(get: { self.project.look(at: self.sourceTime) }, set: { v in
            let s = self.sourceTime
            self.edit("Change Look", continuous: true) { $0.setLook(v, at: s) }
        })
    }

    // MARK: Playback

    /// Looks and zooms only change how frames are drawn: swap the render
    /// state and redraw. Cuts and speed change the timeline: rebuild it.
    private func refresh(from old: EditProject? = nil) {
        // A layout change glides in the preview, as it does while recording.
        let s = sourceTime
        let glide = old.flatMap { o -> EditProject? in
            let a = o.look(at: s), b = project.look(at: s)
            return a.canvas == b.canvas && (a.scene != b.scene || a.pip != b.pip || a.arrangement != b.arrangement
                || a.background != b.background) ? o : nil
        }
        box.current = ProjectRenderState(project: project, log: log, cursors: cursors, compositor: compositor,
                                         glideFrom: glide, previous: box.current)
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
    private var structure: Structure { Structure(clips: project.clips, audio: project.audio, videos: project.videoLayerPaths) }

    private func rebuild() {
        rebuildTask?.cancel()
        let files = files, box = box, size = renderSize
        compositionStructure = structure
        // A rebuild that replaces an unfinished one carries on from the same place.
        if resume == nil { resume = (time: time, rate: player.rate) }
        rebuildTask = Task {
            do {
                // 120 frames a second: as smooth as a ProMotion display.
                let comp = try await ProjectComposition.make(files: files, box: box, renderSize: size, frameRate: 120)
                guard !Task.isCancelled else { return }
                player.replaceCurrentItem(with: comp.playerItem())
                // Deleting or speeding up a clip can leave the playhead past the end.
                time = min(resume?.time ?? time, duration)
                await player.seek(to: CMTime(seconds: time, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
                guard !Task.isCancelled else { return }
                player.rate = resume?.rate ?? 0
                playing = player.rate != 0
                resume = nil
            } catch {
                guard !Task.isCancelled else { return }
                resume = nil
                compositionStructure = nil // the next edit tries again
                self.error = error.localizedDescription
            }
        }
    }

    func togglePlay() {
        if let r = resume {
            // Being rebuilt: it starts, or stays still, when that's done.
            resume?.rate = r.rate == 0 ? 1 : 0
            if r.rate != 0 { player.pause() }
            playing = r.rate == 0
            return
        }
        if player.rate != 0 { player.pause(); return }
        if time >= duration - 0.05 { seek(0) }
        player.play()
    }

    func seek(_ t: Double) {
        time = t.clamped(0, duration)
        resume?.time = time
        player.seek(to: CMTime(seconds: time, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    /// Moves the playhead `frames` frames (of the recording's rate).
    func step(_ frames: Int) {
        player.pause()
        resume?.rate = 0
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
        let length = project.recording.duration
        // At the very end there'd be nothing left to zoom.
        let s = max(0, min(sourceTime, length - 1))
        let c = box.current.motion.cursor?.position.value(at: s) ?? .center
        let seg = ZoomSegment(start: s, end: min(s + 3, length), level: project.look.zoomLevel,
                              focus: [Focus(t: 0, x: c.x, y: c.y)])
        edit("Add Zoom") { $0.zooms.append(seg); $0.zooms.sort { $0.start < $1.start } }
        selectedZoom = seg.id
    }

    func removeZoom(_ id: ZoomSegment.ID) {
        edit("Remove Zoom") { $0.zooms.removeAll { $0.id == id } }
        if selectedZoom == id { selectedZoom = nil }
    }

    func updateZoom(_ id: ZoomSegment.ID, name: String = "Change Zoom", _ change: (inout ZoomSegment) -> Void) {
        edit(name, continuous: true) { p in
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
        guard enhancing == nil else { return }
        enhancing = 0
        let files = files
        Task {
            do {
                try await MicEnhancer.enhance(files: files, micTrack: track) { p in
                    Task { @MainActor in if self.enhancing != nil { self.enhancing = p } }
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
                       set: { v in self.edit("Change Blur", continuous: true) { p in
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
        guard transcribing == nil else { return }
        transcribing = 0
        let files = files
        Task {
            do {
                let lines = try await Transcriber.captions(files: files, micTrack: track) { p in
                    Task { @MainActor in if self.transcribing != nil { self.transcribing = p } }
                }
                if lines.isEmpty {
                    self.error = "No speech found in the microphone"
                } else {
                    edit("Make Captions") { $0.captions = lines; $0.captionStyle.show = true }
                }
            } catch {
                self.error = "Couldn't make captions: \(error.localizedDescription)"
            }
            transcribing = nil
        }
    }

    /// Captions as an .srt file next to the exports.
    func exportSRT() {
        let url = files.exportURL(ext: "srt")
        do {
            try project.subRip().write(to: url, atomically: true, encoding: .utf8)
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

    func cancelExport() { exportTask?.cancel() }

    /// Runs an export, showing its progress and then the file.
    private func run(to url: URL, _ job: @escaping (@escaping @Sendable (Double) -> Void) async throws -> Void) {
        guard exportTask == nil else { return }
        // Playing would compete for the encoder and the graphics processor.
        player.pause()
        resume?.rate = 0
        exportProgress = 0
        exported = nil
        exportRun += 1
        let run = exportRun
        Log.export.info("Exporting \(url.lastPathComponent, privacy: .public)")
        exportTask = Task {
            do {
                try await job { p in
                    Task { @MainActor in
                        if self.exportRun == run, self.exportTask != nil { self.exportProgress = p }
                    }
                }
                exported = url
            } catch {
                // A cancelled export can end with an error of its own.
                if !Task.isCancelled, !(error is CancellationError) {
                    Log.export.error("Export failed: \(error.localizedDescription, privacy: .public)")
                    self.error = "Export failed: \(error.localizedDescription)"
                }
            }
            exportTask = nil
            exportProgress = nil
        }
    }
}
