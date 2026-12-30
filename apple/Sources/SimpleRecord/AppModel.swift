import AppKit
@preconcurrency import AVFoundation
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
            if settings.hotkeys != oldValue.hotkeys { applyHotkeys() }
            if settings.micFilters != oldValue.micFilters { applyMic() }
            if settings.recordingControls != oldValue.recordingControls { updateControls() }
            if settings.fps != oldValue.fps { applyLiveEncode() }
            if sourcesChanged(from: oldValue) {
                if !isBusyRecording {
                    Task { await restartSources() }
                    return
                }
                // A running recording keeps its sources; they change after it.
                sourcesStale = true
            }
            if settings.camera != oldValue.camera || settings.cameraID != oldValue.cameraID
                || settings.cameraResolution != oldValue.cameraResolution
                || settings.look.scene != oldValue.look.scene || settings.look.arrangement != oldValue.look.arrangement {
                updateCamera()
            }
            session.show(settings, dragging: draggingCamera)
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
    /// Shortcuts that macOS refused, usually because another app has them.
    private(set) var takenShortcuts: [String] = []
    /// A shortcut is being typed in Settings: none may fire meanwhile.
    @ObservationIgnored var typingShortcut = false {
        didSet { if typingShortcut != oldValue { applyHotkeys() } }
    }
    var cameras: [DeviceInfoItem] = []
    var microphones: [DeviceInfoItem] = []
    /// Shown at the top of the window: what went wrong, or what the user
    /// should know.
    var error: String? {
        didSet { if let error, error != oldValue { announce(error) } }
    }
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
    @ObservationIgnored private var tick = 0
    @ObservationIgnored private var launched = false
    @ObservationIgnored private var events: SystemEvents?

    /// A start is waiting for the screen and camera to be ready.
    private(set) var starting = false
    @ObservationIgnored private var startCancelled = false
    /// The files of a stopped recording are being finished.
    private(set) var finishing = false
    @ObservationIgnored private var finishTask: Task<ProjectFiles?, Never>?
    /// Where the running recording is saved.
    @ObservationIgnored private var recordingFolder: URL?
    /// The recording's problem the user was last told about.
    @ObservationIgnored private var toldProblem: String?
    /// Paused by switching users, not by the user.
    @ObservationIgnored private var pausedBySwitch = false

    /// The recording window, to capture only while it's open (or something is live).
    @ObservationIgnored weak var mainWindow: NSWindow?
    @ObservationIgnored private var windowSeen = false
    @ObservationIgnored private var hiddenTicks = 0
    @ObservationIgnored private var windowOpen = true
    @ObservationIgnored private var sourcesTask: Task<Void, Never>?
    @ObservationIgnored private var restartAgain = false
    /// The settings changed while the sources couldn't.
    @ObservationIgnored private var sourcesStale = false
    @ObservationIgnored private var sourcesError: String?
    @ObservationIgnored private var lastRescue = Date.distantPast
    @ObservationIgnored private var lostCamera: String?
    @ObservationIgnored private var displayLayout: [CGRect] = []
    @ObservationIgnored private var awake: (activity: NSObjectProtocol, options: ProcessInfo.ActivityOptions)?

    /// What was brought over from the earlier app, to tell the user until
    /// they close the message: on the first run macOS wants a restart for
    /// Screen Recording, before anyone has read it.
    var imported: ImportedSettings? {
        didSet { UserDefaults.standard.set(imported?.notCarried, forKey: Self.importedKey) }
    }
    private static let importedKey = "importedNotCarried"

    init() {
        let defaults = UserDefaults.standard
        var start = RecorderSettings()
        var legacy: LegacySettings?
        if let data = defaults.data(forKey: "settings.v2") {
            if let s = try? JSONDecoder().decode(RecorderSettings.self, from: data) {
                start = s.restored
            } else {
                // The next save would replace it: keep what's there to look into.
                defaults.set(data, forKey: "settings.v2.unreadable")
            }
        } else if !defaults.bool(forKey: "importedEarlierSettings") {
            legacy = Self.earlierSettings()
            if let legacy { start = legacy.settings }
        }
        settings = start
        recentProjects = (UserDefaults.standard.stringArray(forKey: "recentProjects") ?? [])
            .map { URL(fileURLWithPath: $0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
        if let legacy {
            adopt(legacy)
        } else if let left = defaults.stringArray(forKey: Self.importedKey) {
            imported = ImportedSettings(notCarried: left)
        }
    }

    /// The settings of the earlier SimpleRecord app, if it was used on this
    /// Mac. Only read: that app keeps working with its own.
    private static func earlierSettings() -> LegacySettings? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        guard let data = try? Data(contentsOf: LegacySettings.file(home: home)) else { return nil }
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        CGGetActiveDisplayList(16, &ids, &count)
        return LegacySettings(json: data, home: home.path, displays: Array(ids.prefix(Int(count))))
    }

    /// Takes over what came with the earlier app's settings: streaming and
    /// the replay buffer. Anything already chosen here stays.
    private func adopt(_ legacy: LegacySettings) {
        let defaults = UserDefaults.standard
        func isNew(_ key: String) -> Bool { defaults.object(forKey: key) == nil }
        let live = legacy.live
        if let v = live.url, isNew("streamURL") { streamURL = v }
        if !live.extras.isEmpty, isNew("extraDestinations") { extraDestinations = live.extras }
        if let v = live.longSide, isNew("streamLongSide") { streamLongSide = v }
        if let v = live.kbps, isNew("streamKbps") { streamKbps = v }
        if let v = live.audioKbps, isNew("streamAudioKbps") { streamAudioKbps = v }
        if let v = live.keyframeSeconds, isNew("keyframeSeconds") { keyframeSeconds = v }
        if let v = live.replaySeconds, isNew("replaySeconds") { replaySeconds = v }
        if live.replayOn, isNew("replayOn") { defaults.set(true, forKey: "replayOn") }
        save()
        defaults.set(true, forKey: "importedEarlierSettings")
        imported = ImportedSettings(notCarried: legacy.notCarried)
        Log.app.info("Took over the earlier app's settings; \(legacy.notCarried.count) had no equivalent")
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

    /// Sets the app up, once: the window asks again each time it's opened.
    func launch() async {
        guard !launched else { return }
        launched = true
        refreshDevices()
        // A mic whose ID changed (some USB mics do) is found again.
        if let id = settings.microphoneID, !microphones.contains(where: { $0.id == id }),
           let same = CameraCapture.microphone(id: id, name: settings.microphoneName) {
            settings.microphoneID = same
        }
        screenAccess = CGPreflightScreenCaptureAccess()
        displayLayout = Self.currentDisplayLayout()
        applyMic()
        watchSources()
        startStatusTimer()
        hotkeys = GlobalHotkeys { [weak self] action in
            switch action {
            case .record: self?.toggleRecording()
            case .pause: self?.togglePause()
            case .saveReplay: self?.saveReplay()
            case .stream: self?.toggleStreaming()
            case .nextScene: self?.stepScene(1)
            case .previousScene: self?.stepScene(-1)
            case .studioGo: self?.goLive()
            }
        }
        applyHotkeys()
        showWelcome = !screenAccess || !UserDefaults.standard.bool(forKey: "welcomed")
        Log.app.info("Launched; screen recording allowed: \(self.screenAccess)")
        noteLaunch()
        Task { await findUnfinished() }
        listenForCommands()
        let args = CommandLine.arguments
        if args.contains("--settings") {
            NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
        }
        if UserDefaults.standard.bool(forKey: "replayOn") { replayOn = true }
        guard screenAccess else { return }
        await restartSources()
        if args.contains("--record") { _ = await startWhenReady() }
    }

    /// Registers the shortcuts; the replay's only while there is one to
    /// save, so ⇧⌘S keeps working in other apps.
    private func applyHotkeys() {
        guard let hotkeys else { return }
        var keys = settings.hotkeys
        if !replayOn { keys.saveReplay = nil }
        takenShortcuts = hotkeys.register(typingShortcut ? nil : keys)
    }

    /// Reads `message` out for VoiceOver: a banner at the top of a window
    /// goes unnoticed otherwise.
    private func announce(_ message: String) {
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [
            .announcement: message, .priority: NSAccessibilityPriorityLevel.high.rawValue,
        ])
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

    // MARK: Recordings that were cut off

    /// Recordings a crash or power loss cut off, to offer recovering.
    private(set) var unfinished: [ProjectFiles] = []
    private(set) var recovering = false
    private static let leftKey = "unfinishedLeft"

    /// Looks in the output folder, without those the user left as they are.
    private func findUnfinished() async {
        let folder = outputFolder
        let found = await Task.detached { ProjectFiles.unfinished(in: folder) }.value
        let left = Set(UserDefaults.standard.stringArray(forKey: Self.leftKey) ?? [])
        unfinished = found.filter { !left.contains($0.folder.path) }
    }

    /// Makes projects of the recordings that were cut off and opens the
    /// newest one.
    func recoverUnfinished() {
        guard !recovering else { return }
        recovering = true
        Task {
            var newest: ProjectFiles?
            var failed: [ProjectFiles] = []
            var why = ""
            for files in unfinished {
                do {
                    _ = try await RecordingRecovery.recover(files)
                    noteRecent(files.folder)
                    newest = files
                } catch {
                    failed.append(files)
                    why = error.localizedDescription
                }
            }
            leave(failed)
            unfinished = []
            recovering = false
            if let first = failed.first {
                let what = failed.count == 1 ? "“\(first.folder.lastPathComponent)”" : "\(failed.count) recordings"
                error = "Couldn't recover \(what): \(why)"
            }
            if let newest { openProject?(newest.folder) }
        }
    }

    /// Not now: the files stay, and opening one still recovers it.
    func leaveUnfinished() {
        leave(unfinished)
        unfinished = []
    }

    private func leave(_ files: [ProjectFiles]) {
        guard !files.isEmpty else { return }
        let old = (UserDefaults.standard.stringArray(forKey: Self.leftKey) ?? [])
            .filter { FileManager.default.fileExists(atPath: $0) }
        UserDefaults.standard.set(old + files.map(\.folder.path), forKey: Self.leftKey)
    }

    /// Called as the app quits normally.
    func noteQuit() {
        // Only once: after a restart, the next run has already noted its launch.
        guard !quitNoted else { return }
        quitNoted = true
        UserDefaults.standard.set(true, forKey: "quitCleanly")
    }
    @ObservationIgnored private var quitNoted = false

    /// Opens the app again and quits this one (macOS applies Screen
    /// Recording permission after a restart).
    func relaunch() {
        noteQuit()
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: config) { _, _ in
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
    }

    /// Cameras (other than the main one) and displays that can be layers.
    var feedChoices: [FeedChoice] {
        cameras.filter { $0.id != settings.cameraID }.map { FeedChoice(kind: .camera($0.id), name: $0.name) }
            + displays.map { FeedChoice(kind: .display($0.id), name: $0.name) }
    }

    /// Drag out the part of the display to record.
    func chooseRegion() {
        guard !isBusyRecording else { return }
        RegionPicker.pick(on: settings.displayID, initial: settings.region) { [weak self] region in
            guard let self, let region else { return }
            self.settings.windowID = nil
            self.settings.appBundleID = nil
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
        let settingsText = (try? JSONEncoder().encode(settings.withoutPrivateDetails)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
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

    /// Captures what the settings ask for, or stops capturing when nothing
    /// needs it. One change at a time: calls while one runs are folded into
    /// one more at the end, and all return once it's done.
    func restartSources() async {
        restartAgain = true
        if let sourcesTask {
            await sourcesTask.value
            return
        }
        let task = Task { @MainActor in
            while restartAgain {
                restartAgain = false
                await applySources()
            }
            sourcesTask = nil
        }
        sourcesTask = task
        await task.value
    }

    /// Whether anything shows or sends the picture.
    private var sourcesNeeded: Bool { windowOpen || starting || replayOn || session.streaming }

    /// Recording, or finishing one: the sources must stay as they are (the
    /// project is written with their sizes).
    var isBusyRecording: Bool { session.status.recording || finishing }

    private func applySources() async {
        guard !isBusyRecording else { sourcesStale = true; return }
        sourcesStale = false
        guard sourcesNeeded else {
            sourcesRunning = false
            await session.stopSources()
            return
        }
        screenAccess = CGPreflightScreenCaptureAccess()
        // Asking ScreenCaptureKit without permission would prompt each time.
        guard screenAccess else { sourcesRunning = false; return }
        do {
            displays = try await ScreenCapture.displays()
            let asked = settings
            try await session.startSources(asked)
            sourcesRunning = true
            // It ends by showing the look it was asked for, which may have
            // been changed while the screen started.
            if settings.look != asked.look || settings.camera != asked.camera {
                try session.updateCamera(settings)
                session.show(settings, animate: false)
            }
            if let old = sourcesError, error == old { error = nil }
            sourcesError = nil
        } catch is CancellationError {
            sourcesRunning = session.screen.isRunning
        } catch {
            // The screen starts before the camera: without a camera there is
            // still a screen to show and record.
            sourcesRunning = session.screen.isRunning
            if sourcesRunning { session.show(settings, animate: false) }
            sourcesError = error.localizedDescription
            self.error = error.localizedDescription
        }
    }

    /// Starts, switches or stops the camera for the settings.
    private func updateCamera() {
        if finishing { sourcesStale = true; return }
        // Nothing is captured while the window is closed: the camera's light
        // must not come on for a scene switch.
        guard sourcesRunning else { return }
        // Another camera has another size, which the recording's file can't take.
        if lostCamera != nil && session.status.recording { return }
        do { try session.updateCamera(settings) } catch { self.error = error.localizedDescription }
    }

    private func refreshDevices() {
        cameras = CameraCapture.cameras().map { DeviceInfoItem(id: $0.id, name: $0.name) }
        microphones = CameraCapture.microphones().map { DeviceInfoItem(id: $0.id, name: $0.name) }
    }

    func requestScreenAccess() {
        if !CGRequestScreenCaptureAccess(),
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
        screenAccess = CGPreflightScreenCaptureAccess()
        if screenAccess { Task { await restartSources() } }
    }

    // MARK: What happens meanwhile

    /// Hears from the sources when they stop by themselves, and from macOS
    /// about sleep, displays, devices and users.
    private func watchSources() {
        session.screen.onStop = { [weak self] error in
            let why = ScreenCapture.stopReason(error)
            let byUser = (error as NSError?)?.code == -3817
            Task { @MainActor in await self?.screenStopped(why, byUser: byUser) }
        }
        session.screen.onAppAudioStop = { [weak self] _ in
            Task { @MainActor in self?.appAudioStopped() }
        }
        session.camera.onFailure = { [weak self] why in
            Task { @MainActor in self?.cameraStopped(why) }
        }
        events = SystemEvents { [weak self] event in self?.handle(event) }
    }

    /// The screen's capture ended by itself. A recording is finished with
    /// what it has: it would only repeat its last picture.
    private func screenStopped(_ why: String, byUser: Bool) async {
        guard !session.screen.isRunning else { return }
        sourcesRunning = false
        Log.app.error("Screen capture ended: \(why, privacy: .public)")
        if isBusyRecording {
            await finishRecording(open: true, because: why)
        } else {
            error = why
        }
        screenAccess = CGPreflightScreenCaptureAccess()
        // Asked to stop, or not allowed: starting again needs the user.
        guard !byUser, screenAccess, sourcesNeeded else { return }
        // Once, not over and over when it keeps stopping.
        guard Date().timeIntervalSince(lastRescue) > 10 else { return }
        lastRescue = Date()
        await restartSources()
    }

    private func appAudioStopped() {
        if isBusyRecording {
            error = "The apps' sound stopped. The recording goes on without it."
        } else {
            Task { await restartSources() }
        }
    }

    private func cameraStopped(_ why: String) {
        guard settings.camera, settings.look.usesCamera else { return }
        error = session.status.recording ? "The camera stopped (\(why)). The recording goes on without it." : why
    }

    private func handle(_ event: SystemEvents.Event) {
        switch event {
        case .sleep: saveBeforeSleep()
        case .wake: Task { await restartSources() }
        case .switchedOut:
            guard session.status.recording, !session.status.paused else { return }
            session.setPaused(true)
            pausedBySwitch = true
        case .switchedIn:
            guard pausedBySwitch else { return }
            pausedBySwitch = false
            guard session.status.recording else { return }
            session.setPaused(false)
            error = "The recording was paused while another user was using this Mac."
        case .displaysChanged: displaysChanged()
        case .deviceConnected(let id): deviceConnected(id)
        case .deviceGone(let id): deviceGone(id)
        case .becameActive: accessMayHaveChanged()
        }
    }

    /// Finishes a recording while macOS waits for this to return (up to 30
    /// seconds): encoders and files don't reliably survive sleep.
    private func saveBeforeSleep() {
        guard session.status.recording || finishing else { return }
        Task { await finishRecording(open: true, because: "The Mac went to sleep") }
        let limit = Date().addingTimeInterval(15)
        repeat {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
        } while (session.status.recording || finishing) && Date() < limit
    }

    private static func currentDisplayLayout() -> [CGRect] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        CGGetActiveDisplayList(16, &ids, &count)
        return ids.prefix(Int(count)).map { CGDisplayBounds($0) }
    }

    private func displaysChanged() {
        // Also sent for the Dock and the menu bar, which change nothing here.
        let layout = Self.currentDisplayLayout()
        guard layout != displayLayout else { return }
        displayLayout = layout
        if session.status.recording {
            sourcesStale = true
            let recorded = session.screen.display?.id
            if settings.windowID == nil, let recorded, CGDisplayIsActive(recorded) == 0 {
                Task { await finishRecording(open: true, because: "The display was disconnected") }
            }
            return
        }
        Task {
            // Displays come and go in steps; wait for the last.
            try? await Task.sleep(for: .milliseconds(500))
            await restartSources()
        }
    }

    private func deviceConnected(_ id: String) {
        refreshDevices()
        if session.status.recording {
            // The recording's own camera again: go on with it.
            if id == lostCamera { lostCamera = nil; updateCamera() }
            return
        }
        lostCamera = nil
        if id == settings.microphoneID || id == settings.cameraID || (settings.camera && !session.camera.isRunning) {
            Task { await restartSources() }
        }
    }

    private func deviceGone(_ id: String) {
        let camera = id == session.camera.deviceID
        let name = (cameras + microphones).first { $0.id == id }?.name ?? (camera ? "The camera" : "The microphone")
        refreshDevices()
        if camera {
            session.camera.stop()
            if session.status.recording {
                lostCamera = id
                error = "\(name) was disconnected. The recording goes on without it."
            } else {
                error = "\(name) was disconnected."
                updateCamera()
            }
        } else if settings.microphone, id == settings.microphoneID {
            if session.status.recording {
                error = "\(name) was disconnected. The recording goes on without it."
                sourcesStale = true
            } else {
                error = "\(name) was disconnected. Using the default microphone."
                Task { await restartSources() }
            }
        }
    }

    /// Permissions change in System Settings; coming back is when to look.
    private func accessMayHaveChanged() {
        let allowed = CGPreflightScreenCaptureAccess()
        let changed = allowed != screenAccess
        screenAccess = allowed
        let cameraMissing = settings.camera && settings.look.usesCamera && !session.camera.isRunning
            && AVCaptureDevice.authorizationStatus(for: .video) == .authorized
        if allowed, !isBusyRecording, changed || (sourcesRunning && cameraMissing) { Task { await restartSources() } }
    }

    /// Follows the window and what's live: capture runs only while someone
    /// sees or uses it.
    private func checkWindow() {
        // A closed window may also be gone.
        if mainWindow != nil { windowSeen = true }
        if mainWindow?.isVisible ?? !windowSeen {
            hiddenTicks = 0
            if !windowOpen { windowOpen = true }
        } else if windowOpen {
            hiddenTicks += 1
            if hiddenTicks > 10 { windowOpen = false }
        }
        guard !isBusyRecording, sourcesTask == nil, screenAccess else { return }
        let captures = session.screen.isRunning || session.camera.isRunning
        if !sourcesNeeded && captures || sourcesNeeded && wasNeeded == false {
            Task { await restartSources() }
        }
        wasNeeded = sourcesNeeded
    }
    @ObservationIgnored private var wasNeeded = true

    /// The recorded window moves (the pointer follows) and can be closed.
    private func checkRecordedWindow() {
        guard settings.windowID != nil, sourcesRunning, sourcesTask == nil, !finishing else { return }
        guard !session.screen.followWindow() else { return }
        sourcesRunning = false
        if session.status.recording {
            Task { await finishRecording(open: true, because: "The recorded window was closed") }
        } else {
            error = "The chosen window was closed. Choose another one, or the whole display."
            Task { if !isBusyRecording { await session.stopSources() } }
        }
    }

    /// Keeps the Mac awake and the app at full speed while something runs
    /// that sleep or App Nap would spoil.
    private func stayAwake() {
        var wanted: ProcessInfo.ActivityOptions?
        if starting || isBusyRecording || session.streaming {
            // The display too: a sleeping one sends no pictures.
            wanted = [.userInitiated, .latencyCritical, .idleDisplaySleepDisabled]
        } else if replayOn || savingReplay {
            wanted = [.userInitiatedAllowingIdleSystemSleep, .latencyCritical]
        }
        guard wanted != awake?.options else { return }
        if let awake { ProcessInfo.processInfo.endActivity(awake.activity) }
        awake = nil
        if let wanted {
            let activity = ProcessInfo.processInfo.beginActivity(options: wanted, reason: "Recording or streaming the screen")
            awake = (activity: activity, options: wanted)
        }
    }

    /// Polls the session for the timer and preview size (cheap; 10 Hz).
    private func startStatusTimer() {
        statusTimer?.invalidate()
        let t = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.refreshStatus()
                self.checkRecording()
                self.stayAwake()
                self.checkWindow()
                self.tick += 1
                if self.tick % 2 == 0 { self.checkRecordedWindow() }
                if self.tick % 50 == 0 { self.checkDisk() }
            }
        }
        RunLoop.main.add(t, forMode: .common)
        statusTimer = t
    }

    private func refreshStatus() {
        let s = session.status
        let changed = s.recording != status.recording
        if s != status { status = s }
        if changed { updateControls() }
    }

    /// Tells what goes wrong while recording, and ends the recording when
    /// its screen can't be saved any more.
    private func checkRecording() {
        guard session.status.recording, !finishing, let problem = session.recordingProblem else { return }
        if session.recordingFailed {
            toldProblem = problem
            Task { await finishRecording(open: true, because: problem) }
        } else if problem != toldProblem {
            toldProblem = problem
            error = Self.sentence(problem) + " The recording goes on."
        }
    }

    /// `s` ending in one full stop, as macOS's own messages do.
    private static func sentence(_ s: String) -> String { s.hasSuffix(".") ? s : s + "." }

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
        if starting || session.status.recording { stop() } else { start() }
    }

    /// Starts recording: at once when the sources are ready, else as soon as
    /// they are (the window was closed, the camera is warming up).
    func start() {
        if sourcesReady {
            begin()
        } else {
            Task { _ = await startWhenReady() }
        }
    }

    /// Whether a recording can start now with everything it should have.
    private var sourcesReady: Bool {
        sourcesRunning && sourcesTask == nil && session.screen.isRunning && !waitingForCamera
    }

    /// The camera is on but hasn't sent a picture: a recording started now
    /// would leave it out.
    private var waitingForCamera: Bool {
        settings.camera && settings.look.usesCamera && session.camera.isRunning && !session.camera.hasFrame
    }

    /// Gets the sources ready and starts recording; false when it couldn't
    /// (`error` says why) or was stopped first.
    func startWhenReady() async -> Bool {
        guard !starting, !isBusyRecording, canRecord() else { return false }
        starting = true
        startCancelled = false
        stayAwake()
        defer { starting = false }
        if let sourcesTask { await sourcesTask.value }
        if !sourcesRunning || !session.screen.isRunning { await restartSources() }
        guard sourcesRunning else {
            if error == nil { error = "The screen can't be captured right now" }
            return false
        }
        // A camera takes a second or two to wake up.
        let limit = Date().addingTimeInterval(4)
        while waitingForCamera, !startCancelled, Date() < limit {
            try? await Task.sleep(for: .milliseconds(50))
        }
        if let sourcesTask { await sourcesTask.value }
        guard !startCancelled, sourcesRunning else { return false }
        let noCamera = waitingForCamera
        begin()
        if noCamera, session.status.recording {
            error = "The camera isn't sending a picture, so this recording doesn't have it."
        }
        return session.status.recording
    }

    /// Permission and disk space; says what's missing.
    private func canRecord() -> Bool {
        screenAccess = CGPreflightScreenCaptureAccess()
        guard screenAccess else {
            error = "SimpleRecord needs Screen Recording permission"
            return false
        }
        if let free = freeSpace, free < 2_000_000_000 {
            error = "Not enough free disk space to record (less than 2 GB)"
            return false
        }
        return true
    }

    private func begin() {
        guard !isBusyRecording, canRecord() else { return }
        do {
            let folder = try readyOutputFolder()
            let files = try session.startRecording(settings, in: folder, name: "Recording \(Self.fileTime())")
            recordingFolder = files.folder
            pausedBySwitch = false
            lostCamera = nil
            toldProblem = nil
            error = nil
            // Better said now than found out in the editor.
            if settings.microphone && micMuted {
                error = "The microphone is muted."
            } else if settings.microphone && !CameraCapture.microphoneAllowed {
                error = "There's no microphone to record, or SimpleRecord isn't allowed to use it."
            }
        } catch {
            self.error = error.localizedDescription
        }
        refreshStatus()
        stayAwake()
    }

    /// For file names: sorts by time, in any language.
    private static func fileTime() -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        return f.string(from: Date())
    }

    /// The output folder, made if it's missing. Throws in words for the user
    /// when nothing can be saved there.
    private func readyOutputFolder() throws -> URL {
        let folder = outputFolder
        let parts = folder.standardizedFileURL.pathComponents
        if parts.count > 2, parts[1] == "Volumes", !FileManager.default.fileExists(atPath: "/Volumes/\(parts[2])") {
            throw EngineError("The disk “\(parts[2])” isn't connected. Connect it, or choose another folder in Settings.")
        }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            throw EngineError("Can't use the folder “\(folder.lastPathComponent)”: \(error.localizedDescription)")
        }
        guard FileManager.default.isWritableFile(atPath: folder.path) else {
            throw EngineError("SimpleRecord can't save in “\(folder.lastPathComponent)”. Choose another folder in Settings.")
        }
        return folder
    }

    func togglePause() {
        guard session.status.recording else { return }
        pausedBySwitch = false
        session.setPaused(!session.status.paused)
    }

    func stop() {
        if starting {
            startCancelled = true
        } else if session.status.recording {
            Task { await finishRecording(open: true) }
        }
    }

    /// Stops and finishes the files; opens the editor unless quitting.
    /// `because` tells the user why it wasn't their doing. A second call
    /// while the files are being finished waits for the first.
    @discardableResult
    func finishRecording(open: Bool, because why: String? = nil) async -> ProjectFiles? {
        if let finishTask { return await finishTask.value }
        guard session.status.recording else { return nil }
        finishing = true
        let task = Task { @MainActor in await finishFiles(open: open, because: why) }
        finishTask = task
        return await task.value
    }

    private func finishFiles(open: Bool, because why: String?) async -> ProjectFiles? {
        var files: ProjectFiles?
        do {
            let done = try await session.stopRecording(settings)
            noteRecent(done.folder)
            files = done
            if let why {
                error = Self.sentence(why) + " The recording was saved up to there."
            } else if let problem = session.recordingProblem, problem != toldProblem {
                error = problem // found out while finishing the files
            }
        } catch {
            let place = recordingFolder.map { " What was recorded may still be in “\($0.lastPathComponent)”." } ?? ""
            self.error = (why.map { "\($0). " } ?? "") + "Couldn't finish the recording: \(error.localizedDescription).\(place)"
            Log.record.error("Couldn't finish: \(error.localizedDescription, privacy: .public)")
        }
        recordingFolder = nil
        pausedBySwitch = false
        finishing = false
        finishTask = nil
        refreshStatus()
        if open, let files { openProject?(files.folder) }
        // What had to wait for the recording to end.
        if sourcesStale { Task { await restartSources() } }
        return files
    }

    /// Throws the take away and starts a new one with the same settings.
    func restartRecording() {
        guard session.status.recording else { return }
        Task {
            // Not finished: it stays, and the message about it too.
            guard let files = await finishRecording(open: false) else { return }
            discard(files.folder)
            start()
        }
    }

    /// Stops and moves the recording to the Trash.
    func deleteRecording() {
        guard session.status.recording else { return }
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

    /// Whether quitting now would lose something.
    var mustFinishBeforeQuitting: Bool {
        starting || isBusyRecording || session.streaming || savingReplay
    }

    /// Before quitting: finish a running recording so it isn't lost, save
    /// the replay being saved, and end a stream cleanly.
    func prepareToQuit() async {
        startCancelled = true
        if session.streaming {
            stopStreaming()
            // The servers are told in the background: give that a moment, or
            // they keep the stream open waiting for us.
            try? await Task.sleep(for: .milliseconds(500))
        }
        while starting { try? await Task.sleep(for: .milliseconds(50)) }
        if isBusyRecording, await finishRecording(open: false) == nil {
            let alert = NSAlert()
            alert.messageText = "The recording couldn't be finished"
            alert.informativeText = error ?? "Look for it in \(outputFolder.path)."
            alert.addButton(withTitle: "Quit")
            alert.runModal()
        }
        while savingReplay { try? await Task.sleep(for: .milliseconds(50)) }
    }

    /// Free space on the output volume, in bytes.
    private var freeSpace: Int64? {
        // The folder may not exist yet: ask the nearest one that does.
        var folder = outputFolder
        while !FileManager.default.fileExists(atPath: folder.path), folder.pathComponents.count > 1 {
            folder.deleteLastPathComponent()
        }
        let v = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        // Zero on disks that aren't APFS, however much is free.
        if let n = v?.volumeAvailableCapacityForImportantUsage, n > 0 { return n }
        return v?.volumeAvailableCapacity.map(Int64.init)
    }

    /// Ends a recording cleanly before the disk fills (checked with the status).
    private func checkDisk() {
        guard session.status.recording, let free = freeSpace, free < 1_000_000_000 else { return }
        Task { await finishRecording(open: true, because: "Less than 1 GB is free on the disk") }
    }

    // MARK: Streaming

    /// Where to stream (rtmp:// or rtmps://), remembered.
    var streamURL: String = UserDefaults.standard.string(forKey: "streamURL") ?? "rtmp://live.twitch.tv/app" {
        didSet { UserDefaults.standard.set(streamURL, forKey: "streamURL") }
    }
    /// The stream key, kept in the keychain for this address. Read with
    /// `loadStreamKey`; only `setStreamKey` writes it.
    private(set) var streamKey: String = ""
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
    var streamAudioKbps: Int = UserDefaults.standard.object(forKey: "streamAudioKbps") as? Int ?? 192 {
        didSet { UserDefaults.standard.set(streamAudioKbps, forKey: "streamAudioKbps") }
    }
    /// More places to stream to at the same time, from the same encode.
    var extraDestinations: [StreamDestination] = {
        guard let d = UserDefaults.standard.data(forKey: "extraDestinations") else { return [] }
        return StreamDestination.list(from: d)
    }() {
        didSet {
            if let d = try? JSONEncoder().encode(extraDestinations) { UserDefaults.standard.set(d, forKey: "extraDestinations") }
        }
    }
    /// How each extra destination is doing, while streaming.
    var extraStates: [UUID: RTMPOutput.State] = [:]

    func applyLiveEncode() {
        session.setLiveEncode(bitrate: min(max(streamKbps, 500), 50_000) * 1000, longSide: streamLongSide,
                              keyframeSeconds: keyframeSeconds, autoBitrate: autoBitrate, fps: min(settings.fps, 60))
    }

    func loadStreamKey() { streamKey = Keychain.get(streamURL) ?? "" }

    /// The user typed a key (or emptied the field).
    func setStreamKey(_ key: String) {
        guard key != streamKey else { return }
        streamKey = key
        saveKey(key, for: streamURL)
    }

    /// Keeps `key` for `url`, or removes it when it's empty.
    func saveKey(_ key: String, for url: String) {
        if !Keychain.set(key, for: url) { error = "Couldn't save the stream key in your keychain" }
    }

    /// Copies the key the earlier app keeps for `url`. macOS asks the user
    /// first, so call it only when they asked for it. Nil when they said no.
    func useEarlierKey(for url: String) async -> String? {
        guard let key = await Task.detached(operation: { Keychain.earlierKey(for: url) }).value, !key.isEmpty else { return nil }
        saveKey(key, for: url)
        return key
    }

    func toggleStreaming() {
        if session.streaming {
            stopStreaming()
            return
        }
        // By shortcut or command, before the Live page has read it.
        if streamKey.isEmpty { loadStreamKey() }
        guard !streamKey.isEmpty || streamURL.lowercased().hasPrefix("srt://") else { error = "Add your stream key first"; return }
        var seen: Set<String> = [LegacySettings.account(for: streamURL)]
        let extras = extraDestinations.filter { $0.enabled && seen.insert(LegacySettings.account(for: $0.url)).inserted }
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
            UserDefaults.standard.set(replayOn, forKey: "replayOn")
            applyHotkeys()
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
    var replaySeconds: Double = UserDefaults.standard.object(forKey: "replaySeconds") as? Double ?? 60 {
        didSet {
            UserDefaults.standard.set(replaySeconds, forKey: "replaySeconds")
            session.replay.seconds = replaySeconds
        }
    }
    var savingReplay = false

    /// Saves the replay buffer as an MP4 in the output folder and shows it.
    func saveReplay() {
        guard replayOn, !savingReplay else { return }
        let url: URL
        do {
            url = try readyOutputFolder().appendingPathComponent("Replay \(Self.fileTime()).mp4")
        } catch {
            self.error = "Couldn't save the replay: \(error.localizedDescription)"
            return
        }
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

/// The earlier app's settings were taken over at this launch.
struct ImportedSettings {
    /// Choices without an equivalent here, in words.
    var notCarried: [String]
}

extension RecorderSettings {
    /// For a problem report: no addresses (they can hold tokens), words the
    /// user wrote, or folders.
    var withoutPrivateDetails: RecorderSettings {
        func clean(_ look: Look) -> Look {
            var l = look
            if l.background.imagePath != nil { l.background.imagePath = "(picture)" }
            l.overlays = l.overlays.map { layer in
                var o = layer
                switch o.kind {
                case .image: o.kind = .image(path: "(picture)")
                case .video: o.kind = .video(path: "(video)")
                case .web: o.kind = .web(url: "(address)")
                case .text(_, let color): o.kind = .text("(text)", color: color)
                case .camera, .display, .color: break
                }
                return o
            }
            return l
        }
        var s = self
        s.look = clean(look)
        s.scenes = scenes.enumerated().map { i, scene in
            SavedScene(id: scene.id, name: "Scene \(i + 1)", look: clean(scene.look))
        }
        if outputFolder != nil { s.outputFolder = "(folder)" }
        return s
    }
}
