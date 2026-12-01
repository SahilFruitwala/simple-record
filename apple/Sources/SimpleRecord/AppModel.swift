import AppKit
import CoreGraphics
import Observation
import SimpleRecordEngine
import SimpleRecordKit
import SwiftUI

/// The recording side of the app: settings, sources, the live preview and
/// recording. Finished recordings open in the editor (`EditorModel`).
@MainActor
@Observable
final class AppModel {
    let session = LiveSession()

    var settings: RecorderSettings {
        didSet {
            guard settings != oldValue else { return }
            if settings.microphoneID != oldValue.microphoneID {
                settings.microphoneName = microphones.first { $0.id == settings.microphoneID }?.name
            }
            save()
            if settings.hotkeys != oldValue.hotkeys { hotkeys?.register(settings.hotkeys) }
            if settings.micFilters != oldValue.micFilters { applyMic() }
            if settings.recordingControls != oldValue.recordingControls { updateControls() }
            if sourcesChanged(from: oldValue) && !status.recording {
                Task { await restartSources() }
            } else {
                if settings.camera != oldValue.camera || settings.cameraID != oldValue.cameraID
                    || settings.cameraResolution != oldValue.cameraResolution
                    || settings.look.scene != oldValue.look.scene || settings.look.arrangement != oldValue.look.arrangement {
                    try? session.updateCamera(settings)
                }
                session.show(settings, dragging: draggingCamera)
            }
        }
    }

    var status = LiveStatus()
    /// Studio mode: the sidebar edits `nextLook`; `settings.look` (live)
    /// changes only on Go Live.
    var studio = false {
        didSet { if studio != oldValue { nextLook = settings.look } }
    }
    var nextLook = Look()

    /// Takes the next look live: the scene glides to it.
    func goLive() {
        guard studio else { return }
        var next = nextLook
        // The frame can't change while recording.
        if status.recording { next.canvas = settings.look.canvas; next.canvasChosen = settings.look.canvasChosen }
        settings.look = next
        nextLook = next
    }
    /// Picks the next (or previous) scene: the layout templates, then the
    /// saved scenes; the staged one in studio mode, else the live one. The
    /// frame shape stays while recording.
    func stepScene(_ by: Int) {
        let l = studio ? nextLook : settings.look
        let templates = SceneTemplate.allCases
        let count = templates.count + settings.scenes.count
        let i: Int
        if let s = currentScene, let j = settings.scenes.firstIndex(where: { $0.id == s.id }) {
            i = templates.count + j
        } else {
            i = templates.firstIndex(of: l.scene) ?? 0
        }
        let next = (i + by + count) % count
        if next < templates.count {
            var t = l
            let (canvas, chosen) = (t.canvas, t.canvasChosen)
            t.choose(templates[next])
            if status.recording { t.canvas = canvas; t.canvasChosen = chosen }
            if studio { nextLook = t } else { settings.look = t }
        } else {
            applyScene(settings.scenes[next - templates.count].id)
        }
    }

    /// The saved scene the live look (the staged one in studio mode) is now.
    var currentScene: SavedScene? {
        let l = studio ? nextLook : settings.look
        return settings.scenes.first { !l.sceneDiffers($0.look) }
    }

    /// Switches to a saved scene (stages it in studio mode). Its frame shape
    /// comes too, unless recording.
    func applyScene(_ id: UUID) {
        guard let saved = settings.scenes.first(where: { $0.id == id }) else { return }
        var l = (studio ? nextLook : settings.look).taking(sceneOf: saved.look)
        if !status.recording {
            l.canvas = saved.look.canvas
            l.canvasChosen = saved.look.canvasChosen
        }
        if studio { nextLook = l } else { settings.look = l }
    }

    /// Saves the live look (the staged one in studio mode) as a new scene.
    func saveCurrentScene() {
        let l = studio ? nextLook : settings.look
        var n = settings.scenes.count + 1
        while settings.scenes.contains(where: { $0.name == "Scene \(n)" }) { n += 1 }
        settings.scenes.append(SavedScene(name: "Scene \(n)", look: l))
    }

    /// The announcement being set up in the sidebar, remembered between launches.
    var announcement: Announcement = {
        guard let d = UserDefaults.standard.data(forKey: "announcement"),
              let a = try? JSONDecoder().decode(Announcement.self, from: d) else {
            var a = Announcement()
            a.title = "New video is out now"
            return a
        }
        return a
    }() {
        didSet {
            if let d = try? JSONEncoder().encode(announcement) { UserDefaults.standard.set(d, forKey: "announcement") }
        }
    }
    /// Hear the microphone while recording. Not saved: it starts off, so
    /// the app never opens into speaker feedback.
    var listening = false {
        didSet {
            guard listening != oldValue else { return }
            if listening {
                do {
                    try monitor.start()
                    if !MicMonitor.outputIsHeadphones {
                        error = "Listening through speakers can echo. Headphones are best."
                    }
                } catch {
                    self.error = "Can't listen to the microphone: \(error.localizedDescription)"
                    listening = false
                }
            } else {
                monitor.stop()
            }
        }
    }
    @ObservationIgnored private let monitor = MicMonitor()
    /// Silences the microphone in the recording and streams (not saved).
    var micMuted = false {
        didSet { if micMuted != oldValue { applyMic() } }
    }

    func applyMic() {
        session.setMicFilters(settings.micFilters, muted: micMuted)
    }

    var displays: [DisplayInfo] = []
    var windows: [WindowInfo] = []
    var showWelcome = false
    @ObservationIgnored private var hotkeys: GlobalHotkeys?
    var cameras: [DeviceInfoItem] = []
    var microphones: [DeviceInfoItem] = []
    var error: String?
    var screenAccess = CGPreflightScreenCaptureAccess()
    var sourcesRunning = false
    var draggingCamera = false
    /// Opens a project in the editor (set by the app).
    var openProject: ((URL) -> Void)?
    /// Brings the recording window back (set by the app).
    var showMainWindow: (() -> Void)?
    @ObservationIgnored private var controls: RecordingControlsPanel?
    var lastProject: URL? { recentProjects.first }
    /// Most recent first; only projects that still exist.
    private(set) var recentProjects: [URL] = []
    private var statusTimer: Timer?
    @ObservationIgnored private var diskTick = 0

    init() {
        if let data = UserDefaults.standard.data(forKey: "settings.v2"),
           let s = try? JSONDecoder().decode(RecorderSettings.self, from: data) {
            settings = s.normalized
        } else {
            settings = RecorderSettings()
        }
        recentProjects = (UserDefaults.standard.stringArray(forKey: "recentProjects") ?? [])
            .map { URL(fileURLWithPath: $0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// Remembers an opened project for File > Open Recent.
    func noteRecent(_ url: URL) {
        recentProjects.removeAll { $0.standardizedFileURL == url.standardizedFileURL }
        recentProjects.insert(url, at: 0)
        recentProjects = Array(recentProjects.prefix(10))
        UserDefaults.standard.set(recentProjects.map(\.path), forKey: "recentProjects")
    }

    private func save() {
        if let data = try? JSONEncoder().encode(settings) { UserDefaults.standard.set(data, forKey: "settings.v2") }
    }

    private func sourcesChanged(from o: RecorderSettings) -> Bool {
        settings.displayID != o.displayID || settings.windowID != o.windowID || settings.region != o.region || settings.fps != o.fps || settings.systemAudio != o.systemAudio
            || settings.microphone != o.microphone || settings.microphoneID != o.microphoneID
            || settings.appBundleID != o.appBundleID || settings.showSelf != o.showSelf || settings.appAudio != o.appAudio
    }

    var previewAspect: Double {
        status.previewHeight > 0 ? Double(status.previewWidth) / Double(status.previewHeight) : 16.0 / 10.0
    }

    // MARK: Sources

    func launch() async {
        cameras = CameraCapture.cameras().map { DeviceInfoItem(id: $0.id, name: $0.name) }
        microphones = CameraCapture.microphones().map { DeviceInfoItem(id: $0.id, name: $0.name) }
        // A mic whose ID changed (some USB mics do) is found again by its name.
        if let id = settings.microphoneID, !microphones.contains(where: { $0.id == id }),
           let name = settings.microphoneName, let same = microphones.first(where: { $0.name == name }) {
            settings.microphoneID = same.id
        }
        screenAccess = CGPreflightScreenCaptureAccess()
        applyMic()
        startStatusTimer()
        hotkeys = GlobalHotkeys { [weak self] action in
            switch action {
            case .record: self?.toggleRecording()
            case .pause: if self?.status.recording == true { self?.togglePause() }
            case .saveReplay: self?.saveReplay()
            case .stream: self?.toggleStreaming()
            case .nextScene: self?.stepScene(1)
            case .previousScene: self?.stepScene(-1)
            case .studioGo: self?.goLive()
            }
        }
        hotkeys?.register(settings.hotkeys)
        showWelcome = !screenAccess || !UserDefaults.standard.bool(forKey: "welcomed")
        Log.app.info("Launched; screen recording allowed: \(self.screenAccess)")
        noteLaunch()
        listenForCommands()
        let args = CommandLine.arguments
        if args.contains("--settings") {
            NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
        }
        guard screenAccess else { return }
        await restartSources()
        if args.contains("--record") && sourcesRunning && !status.recording { start() }
    }

    /// The last run ended without quitting (a crash or a force quit).
    var crashedLastTime = false

    /// Notes this launch; finds out whether the last run crashed.
    private func noteLaunch() {
        let d = UserDefaults.standard
        let lastLaunch = d.object(forKey: "lastLaunch") as? Date
        let quitCleanly = d.object(forKey: "quitCleanly") as? Bool ?? true
        crashedLastTime = !quitCleanly || (lastLaunch.flatMap { Doctor.lastCrashReport(since: $0) } != nil)
        d.set(Date(), forKey: "lastLaunch")
        d.set(false, forKey: "quitCleanly")
    }

    /// Called as the app quits normally.
    func noteQuit() {
        UserDefaults.standard.set(true, forKey: "quitCleanly")
    }

    /// Cameras (other than the main one) and displays that can be layers.
    var feedChoices: [FeedChoice] {
        cameras.filter { $0.id != settings.cameraID }.map { FeedChoice(kind: .camera($0.id), name: $0.name) }
            + displays.map { FeedChoice(kind: .display($0.id), name: $0.name) }
    }

    /// Drag out the part of the display to record.
    func chooseRegion() {
        guard !status.recording else { return }
        RegionPicker.pick(on: settings.displayID, initial: settings.region) { [weak self] region in
            guard let self, let region else { return }
            self.settings.windowID = nil
            self.settings.region = region
        }
    }

    func refreshWindows() async {
        windows = (try? await ScreenCapture.windows()) ?? []
    }

    /// Saves a problem report (this run's log, the system and the settings)
    /// to the Desktop and shows it.
    func reportProblem() {
        crashedLastTime = false
        let settingsText = (try? JSONEncoder().encode(settings)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
        let desktop = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask)[0]
        let folder = outputFolder
        Task {
            let system = await Doctor.report(outputFolder: folder)
            do {
                let url = try Log.report(into: desktop, settings: settingsText, system: system,
                                         crash: Doctor.lastCrashReport()?.url)
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } catch {
                self.error = "Couldn't save the report: \(error.localizedDescription)"
            }
        }
    }

    func restartSources() async {
        do {
            displays = try await ScreenCapture.displays()
            try await session.startSources(settings)
            sourcesRunning = true
            error = nil
        } catch {
            sourcesRunning = false
            self.error = error.localizedDescription
        }
    }

    func requestScreenAccess() {
        if !CGRequestScreenCaptureAccess(),
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
        screenAccess = CGPreflightScreenCaptureAccess()
        if screenAccess { Task { await restartSources() } }
    }

    /// Polls the session for the timer and preview size (cheap; 10 Hz).
    private func startStatusTimer() {
        statusTimer?.invalidate()
        let t = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let s = self.session.status
                let changed = s.recording != self.status.recording
                if s != self.status { self.status = s }
                if changed { self.updateControls() }
                self.diskTick += 1
                if self.diskTick % 50 == 0 { self.checkDisk() }
            }
        }
        RunLoop.main.add(t, forMode: .common)
        statusTimer = t
    }

    // MARK: Camera bubble

    /// The camera bubble follows a drag (fractions of the frame).
    func dragCamera(to point: CGPoint) {
        draggingCamera = true
        settings.look.pip.place = .at(x: Double(point.x).clamped(0, 1), y: Double(point.y).clamped(0, 1))
    }

    /// Released near a corner, it springs there.
    func endCameraDrag() {
        draggingCamera = false
        let (w, h) = (Double(max(status.previewWidth, 1)), Double(max(status.previewHeight, 1)))
        if let c = settings.look.pip.snapCorner(w: w, h: h, camAspect: 16.0 / 9.0, radius: 0.12) {
            settings.look.pip.place = .corner(c)
        } else if let e = settings.look.pip.snapEdge(w: w, h: h, camAspect: 16.0 / 9.0, radius: 0.08) {
            settings.look.pip.place = .edge(e)
        } else {
            session.show(settings)
        }
    }

    // MARK: Recording

    var outputFolder: URL {
        if let p = settings.outputFolder { return URL(fileURLWithPath: p) }
        return FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SimpleRecord", isDirectory: true)
    }

    func toggleRecording() {
        if status.recording { stop() } else { start() }
    }

    func start() {
        guard sourcesRunning else {
            error = screenAccess ? "The screen isn't being captured yet" : "SimpleRecord needs Screen Recording permission"
            return
        }
        if let free = freeSpace, free < 2_000_000_000 {
            error = "Not enough free disk space to record (less than 2 GB)"
            return
        }
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        do {
            try FileManager.default.createDirectory(at: outputFolder, withIntermediateDirectories: true)
            _ = try session.startRecording(settings, in: outputFolder, name: "Recording \(f.string(from: Date()))")
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    func togglePause() {
        session.setPaused(!status.paused)
    }

    func stop() {
        Task { await finishRecording(open: true) }
    }

    /// Stops and finishes the files; opens the editor unless quitting.
    @discardableResult
    func finishRecording(open: Bool) async -> ProjectFiles? {
        do {
            let files = try await session.stopRecording(settings)
            noteRecent(files.folder)
            if open { openProject?(files.folder) }
            return files
        } catch {
            self.error = error.localizedDescription
            return nil
        }
    }

    /// Throws the take away and starts a new one with the same settings.
    func restartRecording() {
        guard status.recording else { return }
        Task {
            if let files = await finishRecording(open: false) { discard(files.folder) }
            start()
        }
    }

    /// Stops and moves the recording to the Trash.
    func deleteRecording() {
        guard status.recording else { return }
        Task {
            if let files = await finishRecording(open: false) { discard(files.folder) }
        }
    }

    private func discard(_ url: URL) {
        try? FileManager.default.trashItem(at: url, resultingItemURL: nil)
        recentProjects.removeAll { $0.standardizedFileURL == url.standardizedFileURL }
        UserDefaults.standard.set(recentProjects.map(\.path), forKey: "recentProjects")
    }

    /// The floating controls follow the recording (and the setting); their
    /// window is kept out of the capture.
    func updateControls() {
        if controls == nil { controls = RecordingControlsPanel(model: self) }
        guard let controls else { return }
        if status.recording && settings.recordingControls {
            controls.show()
            if let id = controls.windowID { Task { await session.screen.hideWindows([id]) } }
        } else {
            controls.hide()
        }
    }

    /// Before quitting: finish a running recording so it isn't lost, and
    /// end a stream cleanly.
    func prepareToQuit() async {
        if session.streaming { session.stopStream() }
        if status.recording { await finishRecording(open: false) }
    }

    /// Free space on the output volume, in bytes.
    private var freeSpace: Int64? {
        let v = try? outputFolder.deletingLastPathComponent()
            .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return v?.volumeAvailableCapacityForImportantUsage
    }

    /// Ends a recording cleanly before the disk fills (checked with the status).
    private func checkDisk() {
        guard status.recording, let free = freeSpace else { return }
        if free < 1_000_000_000 {
            error = "Stopped recording: less than 1 GB free on the disk"
            stop()
        }
    }

    // MARK: Streaming

    /// Where to stream (rtmp:// or rtmps://), remembered.
    var streamURL: String = UserDefaults.standard.string(forKey: "streamURL") ?? "rtmp://live.twitch.tv/app" {
        didSet { UserDefaults.standard.set(streamURL, forKey: "streamURL") }
    }
    /// The stream key, kept in the keychain for this address.
    var streamKey: String = "" {
        didSet { Keychain.set(streamKey, for: streamURL) }
    }
    var streamState: RTMPOutput.State = .stopped
    /// Live encode settings (stream and replay buffer), remembered.
    var streamKbps: Int = UserDefaults.standard.object(forKey: "streamKbps") as? Int ?? 6000 {
        didSet { UserDefaults.standard.set(streamKbps, forKey: "streamKbps"); applyLiveEncode() }
    }
    var streamLongSide: Int = UserDefaults.standard.object(forKey: "streamLongSide") as? Int ?? 1920 {
        didSet { UserDefaults.standard.set(streamLongSide, forKey: "streamLongSide"); applyLiveEncode() }
    }
    var keyframeSeconds: Double = UserDefaults.standard.object(forKey: "keyframeSeconds") as? Double ?? 2 {
        didSet { UserDefaults.standard.set(keyframeSeconds, forKey: "keyframeSeconds"); applyLiveEncode() }
    }

    /// Lower the bitrate while the network can't keep up.
    var autoBitrate: Bool = UserDefaults.standard.object(forKey: "autoBitrate") as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoBitrate, forKey: "autoBitrate"); applyLiveEncode() }
    }
    /// AAC bitrate of the stream's sound, in kbps.
    var streamAudioKbps: Int = UserDefaults.standard.object(forKey: "streamAudioKbps") as? Int ?? 160 {
        didSet { UserDefaults.standard.set(streamAudioKbps, forKey: "streamAudioKbps") }
    }
    /// More places to stream to at the same time, from the same encode.
    var extraDestinations: [StreamDestination] = {
        guard let d = UserDefaults.standard.data(forKey: "extraDestinations"),
              let v = try? JSONDecoder().decode([StreamDestination].self, from: d) else { return [] }
        return v
    }() {
        didSet {
            if let d = try? JSONEncoder().encode(extraDestinations) { UserDefaults.standard.set(d, forKey: "extraDestinations") }
        }
    }
    /// How each extra destination is doing, while streaming.
    var extraStates: [UUID: RTMPOutput.State] = [:]

    func applyLiveEncode() {
        session.setLiveEncode(bitrate: min(max(streamKbps, 500), 50_000) * 1000, longSide: streamLongSide,
                              keyframeSeconds: keyframeSeconds, autoBitrate: autoBitrate)
    }

    func loadStreamKey() { streamKey = Keychain.get(streamURL) ?? "" }

    func toggleStreaming() {
        if session.streaming {
            stopStreaming()
            return
        }
        guard !streamKey.isEmpty || streamURL.lowercased().hasPrefix("srt://") else { error = "Add your stream key first"; return }
        let extras = extraDestinations.filter(\.enabled)
        var targets: [(url: String, key: String)] = [(streamURL, streamKey)]
        for d in extras {
            let key = Keychain.get(d.url) ?? ""
            guard !key.isEmpty || d.isSRT else {
                error = "Save a stream key for every destination first (\(d.label))"
                return
            }
            targets.append((d.url, key))
        }
        applyLiveEncode()
        do {
            streamState = .connecting
            extraStates = Dictionary(uniqueKeysWithValues: extras.map { ($0.id, RTMPOutput.State.connecting) })
            let ids = extras.map(\.id)
            try session.startStream(to: targets, audioBitrate: streamAudioKbps.clamped(64, 320) * 1000) { [weak self] i, state in
                Task { @MainActor in self?.destination(i, ids: ids, became: state, labels: [self?.streamURL ?? ""] + extras.map(\.label)) }
            }
        } catch {
            streamState = .stopped
            extraStates = [:]
            self.error = error.localizedDescription
        }
    }

    private func stopStreaming() {
        session.stopStream()
        streamState = .stopped
        extraStates = [:]
    }

    /// One destination's state; a failed one is reported, and the stream
    /// ends once none is left.
    private func destination(_ i: Int, ids: [UUID], became state: RTMPOutput.State, labels: [String]) {
        guard session.streaming else { return }
        if i == 0 { streamState = state } else if i - 1 < ids.count { extraStates[ids[i - 1]] = state }
        if case .failed(let why) = state {
            error = ids.isEmpty ? "Stream stopped: \(why)" : "Stream to \(i < labels.count ? labels[i] : "a destination") stopped: \(why)"
            let all = [streamState] + ids.map { extraStates[$0] ?? .stopped }
            if all.allSatisfy({ if case .failed = $0 { true } else { $0 == .stopped } }) { stopStreaming() }
        }
    }

    // MARK: Replay buffer

    /// Keep the last `replaySeconds` of what you see, ready to save.
    var replayOn = false {
        didSet {
            guard replayOn != oldValue else { return }
            session.replayEnabled = replayOn
            if replayOn {
                applyLiveEncode()
                session.replay.seconds = replaySeconds
                session.startLive()
            } else if !session.streaming {
                session.stopLive()
            }
        }
    }
    var replaySeconds: Double = UserDefaults.standard.object(forKey: "replaySeconds") as? Double ?? 30 {
        didSet {
            UserDefaults.standard.set(replaySeconds, forKey: "replaySeconds")
            session.replay.seconds = replaySeconds
        }
    }
    var savingReplay = false

    /// Saves the replay buffer as an MP4 in the output folder and shows it.
    func saveReplay() {
        guard replayOn, !savingReplay else { return }
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let url = outputFolder.appendingPathComponent("Replay \(f.string(from: Date())).mp4")
        try? FileManager.default.createDirectory(at: outputFolder, withIntermediateDirectories: true)
        savingReplay = true
        Task {
            do {
                try await session.replay.save(to: url)
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } catch {
                self.error = "Couldn't save the replay: \(error.localizedDescription)"
            }
            savingReplay = false
        }
    }

    func revealLastProject() {
        if let url = lastProject { NSWorkspace.shared.activateFileViewerSelecting([url]) }
    }
}
