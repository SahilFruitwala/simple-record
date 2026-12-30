import Foundation

public enum VideoCodec: String, Codable, CaseIterable, Identifiable, Sendable {
    case hevc, h264, prores

    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .hevc: "HEVC"
        case .h264: "H.264"
        case .prores: "ProRes 422"
        }
    }
}

public enum Container: String, Codable, CaseIterable, Identifiable, Sendable {
    case mov, mp4
    public var id: String { rawValue }
}

/// How the pointer is drawn: it's recorded as positions and images and
/// drawn again, smoothed, at any size.
public struct CursorStyle: Codable, Hashable, Sendable {
    public var visible = true
    /// Size relative to the real pointer (0.5-3).
    public var size = 1.5
    /// 0 follows the recording exactly, 1 glides (spring response 0.02-0.3 s).
    public var smoothing = 0.6
    /// A ring spreads from each click.
    public var clickRipple = true
    /// Fade the pointer out when it hasn't moved for a while.
    public var hideWhenIdle = true

    public init() {}

    enum CodingKeys: String, CodingKey {
        case visible, size, smoothing, clickRipple, hideWhenIdle
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = CursorStyle()
        visible = c.decode(.visible, or: d.visible)
        size = c.decode(.size, or: d.size)
        smoothing = c.decode(.smoothing, or: d.smoothing)
        clickRipple = c.decode(.clickRipple, or: d.clickRipple)
        hideWhenIdle = c.decode(.hideWhenIdle, or: d.hideWhenIdle)
    }

    public var spring: SpringParams {
        SpringParams(response: 0.02 + 0.28 * smoothing.clamped(0, 1), dampingFraction: 1)
    }
}

/// An item of a saved list, or nil when it can't be read.
private struct Readable<Item: Decodable>: Decodable {
    let item: Item?
    init(from decoder: Decoder) throws { item = try? Item(from: decoder) }
}

extension KeyedDecodingContainer {
    /// The list for `key` without the items that can't be read: one bad
    /// scene must not take the others with it.
    func decodeList<Item: Decodable>(_ key: Key) -> [Item] {
        let all: [Readable<Item>] = decode(key, or: [])
        return all.compactMap(\.item)
    }
}

/// How a recording looks: the scene, its frame and style, the pointer and
/// the motion. The recorder starts each project with the user's look, and
/// the project keeps its own.
public struct Look: Codable, Hashable, Sendable {
    public var scene: SceneTemplate = .screenCam
    public var canvas: Canvas = .source
    /// The user picked the canvas (don't switch it with the scene).
    public var canvasChosen = false
    public var pip = PipSpec()
    public var background: Background = .default
    public var cursor = CursorStyle()
    /// Magnification of new zooms.
    public var zoomLevel = SmartZoom.defaultLevel
    /// Shutter angle for motion blur in degrees (0 turns it off, 180 is film).
    public var shutterAngle = 180.0
    /// Pictures, text and colour drawn over the scene, bottom first.
    public var overlays: [OverlayLayer] = []
    /// Chrome around the screen.
    public var device: DeviceFrame = .none
    /// How a layout switch looks, and how long it takes.
    public var transition: TransitionStyle = .move
    public var transitionSeconds = 0.5
    /// The screen and camera placed freely instead of by `scene`.
    public var arrangement: Arrangement?

    public init() {}

    enum CodingKeys: String, CodingKey {
        case scene, canvas, canvasChosen, pip, background, cursor, zoomLevel, shutterAngle, overlays, device
        case transition, transitionSeconds, arrangement
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Look()
        scene = c.decode(.scene, or: d.scene)
        canvas = c.decode(.canvas, or: d.canvas)
        canvasChosen = c.decode(.canvasChosen, or: d.canvasChosen)
        pip = c.decode(.pip, or: d.pip)
        background = c.decode(.background, or: d.background)
        cursor = c.decode(.cursor, or: d.cursor)
        zoomLevel = c.decode(.zoomLevel, or: d.zoomLevel)
        shutterAngle = c.decode(.shutterAngle, or: d.shutterAngle)
        overlays = c.decodeList(.overlays)
        device = c.decode(.device, or: .none)
        transition = c.decode(.transition, or: .move)
        transitionSeconds = c.decode(.transitionSeconds, or: 0.5)
        arrangement = c.decode(.arrangement, or: nil)
    }

    /// Values in range.
    public var normalized: Look {
        var l = self
        l.shutterAngle = l.shutterAngle.clamped(0, 360)
        l.overlays = l.overlays.map(\.normalized)
        l.zoomLevel = l.zoomLevel.clamped(SmartZoom.levels.lowerBound, SmartZoom.levels.upperBound)
        l.pip.size = l.pip.size.clamped(0.08, 0.6)
        l.pip.share = l.pip.share?.clamped(SceneTemplate.cameraShares.lowerBound, SceneTemplate.cameraShares.upperBound)
        l.pip.roundness = l.pip.roundness.clamped(0, 1)
        l.pip.shadow = l.pip.shadow.clamped(0, 1)
        l.background.inset = l.background.inset.clamped(0, 0.25)
        l.background.corner = l.background.corner.clamped(0, 0.1)
        l.background.shadow = l.background.shadow.clamped(0, 1)
        l.background.blur = l.background.blur.clamped(0, 0.1)
        l.cursor.size = l.cursor.size.clamped(0.5, 3)
        l.cursor.smoothing = l.cursor.smoothing.clamped(0, 1)
        l.transitionSeconds = l.transitionSeconds.clamped(0.1, 2)
        l.arrangement = l.arrangement?.normalized
        return l
    }

    /// The shutter as a share of a frame.
    public var shutterFraction: Double { shutterAngle / 360 }

    /// Picks a scene, switching the canvas to the one it suggests unless the
    /// user chose one.
    public mutating func choose(_ s: SceneTemplate) {
        scene = s
        arrangement = nil
        if !canvasChosen { canvas = s.suggestedCanvas ?? .source }
    }

    public mutating func choose(_ c: Canvas) {
        canvas = c
        canvasChosen = c != (scene.suggestedCanvas ?? .source)
    }

    /// The scene resolved for a `w`x`h` frame.
    public func frame(w: Double, h: Double, screenAspect: Double, camAspect: Double, hasCamera: Bool) -> Frame {
        let env = Env(w: w, h: h, screenAspect: screenAspect, camAspect: camAspect, pip: pip, background: background)
        let base = arrangement.map { $0.resolve(env, hasCamera: hasCamera) } ?? (hasCamera ? scene : .screen).resolve(env)
        return base.wrapping(screenIn: device, w: w, h: h).adding(overlays, w: w, h: h)
    }

    /// Whether the scene shows the camera (in its layout or arrangement).
    public var usesCamera: Bool { arrangement.map { $0.camera != nil } ?? scene.usesCamera }
    /// Whether the scene shows the screen.
    public var usesScreen: Bool { arrangement.map { $0.screen != nil } ?? scene.usesScreenLayer }
    /// Whether the camera is a bubble placed by `pip` (not arranged).
    public var hasPip: Bool { arrangement == nil && scene.hasPip }
    /// Whether `pip.share` sizes the camera.
    public var hasShare: Bool { arrangement == nil && scene.hasShare }

    /// Whether `o` places the screen and camera differently (a new layout,
    /// as opposed to the same one restyled).
    public func layoutDiffers(_ o: Look) -> Bool {
        scene != o.scene || arrangement != o.arrangement
    }

    /// The parts of a look a scene switch changes: layout, camera, style
    /// and layers. Frame shape, pointer and zoom settings stay `self`'s.
    public func taking(sceneOf o: Look) -> Look {
        var l = self
        l.scene = o.scene
        l.arrangement = o.arrangement
        l.pip = o.pip
        l.background = o.background
        l.overlays = o.overlays
        l.device = o.device
        return l
    }

    /// Whether switching from `self` to `o` changes what `taking` takes.
    public func sceneDiffers(_ o: Look) -> Bool {
        taking(sceneOf: o) != self
    }
}

/// The screen and camera placed freely: each a box given as fractions of the
/// frame (0-1), or hidden.
public struct Arrangement: Codable, Hashable, Sendable {
    public var screen: Rect?
    public var camera: Rect?
    /// The camera is drawn over the screen (else under it).
    public var cameraOnTop = true
    /// The screen's box is cropped to fill (else the whole screen fits inside).
    public var screenFills = false

    public init(screen: Rect? = nil, camera: Rect? = nil, cameraOnTop: Bool = true) {
        self.screen = screen; self.camera = camera; self.cameraOnTop = cameraOnTop
    }

    /// Where `template` puts the screen and camera, to start arranging from.
    public static func from(_ template: SceneTemplate, _ env: Env) -> Arrangement {
        let f = template.resolve(env)
        func frac(_ r: Rect?) -> Rect? {
            r.map { Rect(x: $0.x / env.w, y: $0.y / env.h, w: $0.w / env.w, h: $0.h / env.h) }
        }
        let si = f.layers.firstIndex { $0.content == .screen }, ci = f.layers.firstIndex { $0.content == .camera }
        var a = Arrangement(screen: frac(si.map { f.layers[$0].rect }), camera: frac(ci.map { f.layers[$0].rect }))
        if let si, let ci { a.cameraOnTop = ci > si }
        a.screenFills = si.map { f.layers[$0].fit == .cover } ?? false
        return a
    }

    /// Boxes kept inside the frame and big enough to see.
    public var normalized: Arrangement {
        func fix(_ r: Rect?) -> Rect? {
            guard let r else { return nil }
            let w = r.w.clamped(0.05, 1), h = r.h.clamped(0.05, 1)
            return Rect(x: r.x.clamped(0, 1 - w), y: r.y.clamped(0, 1 - h), w: w, h: h)
        }
        var a = self
        a.screen = fix(screen)
        a.camera = fix(camera)
        return a
    }

    public func resolve(_ env: Env, hasCamera: Bool) -> Frame {
        let (w, h) = (env.w, env.h)
        let mn = min(w, h)
        let radius = (mn * env.background.corner.clamped(0, 0.1)).rounded()
        let shadow = env.background.shadow.clamped(0, 1)
        func px(_ r: Rect) -> Rect {
            Rect(x: (r.x * w).rounded(), y: (r.y * h).rounded(), w: (r.w * w).rounded(), h: (r.h * h).rounded())
        }
        var layers: [Placed] = []
        if let s = screen {
            let box = px(s)
            let r = screenFills ? box : contain(max(env.screenAspect, 0.01), box)
            let full = r.w >= w - 1 && r.h >= h - 1
            layers.append(Placed(key: "screen", content: .screen, rect: r, fit: screenFills ? .cover : .contain,
                                 style: full ? Style() : .rounded(radius, r.w, r.h, shadow: shadow)))
        }
        if hasCamera, let c = camera {
            let pip = env.pip
            let style = pip.effects.removeBackground ? Style() : pip.style
            let cam = Placed(key: "camera", content: .camera, rect: px(c), fit: .cover, style: style, mirror: pip.mirror,
                             effects: pip.effects.isIdentity ? nil : pip.effects.normalized)
            if cameraOnTop { layers.append(cam) } else { layers.insert(cam, at: 0) }
        }
        return Frame(background: env.background, layers: layers)
    }
}

/// A look saved under a name, to switch to while recording or streaming.
public struct SavedScene: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var look: Look

    public init(id: UUID = UUID(), name: String, look: Look) {
        self.id = id
        self.name = name
        self.look = look
    }

    enum CodingKeys: String, CodingKey { case id, name, look }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.decode(.id, or: UUID())
        name = c.decode(.name, or: "Scene")
        look = try c.decode(Look.self, forKey: .look)
    }
}

/// How the scene changes on a layout switch.
public enum TransitionStyle: String, Codable, CaseIterable, Identifiable, Sendable {
    /// Instant.
    case cut
    /// Cross-dissolve from the old layout to the new one.
    case fade
    /// Layers glide to their new places; others fade in or out.
    case move
    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .cut: "Cut"
        case .fade: "Fade"
        case .move: "Move"
        }
    }
}

/// The camera's capture size.
public enum CameraResolution: String, Codable, CaseIterable, Identifiable, Sendable {
    case auto, p720 = "720p", p1080 = "1080p", p4k = "4k"
    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .auto: "Automatic"
        case .p720: "720p"
        case .p1080: "1080p"
        case .p4k: "4K"
        }
    }
}

/// What and how to capture, saved between launches.
public struct RecorderSettings: Codable, Hashable, Sendable {
    /// The look new recordings start with.
    public var look = Look()

    public var fps = 60
    /// Longest side of exports in pixels.
    public var longSide = 2560
    public var codec: VideoCodec = .hevc
    public var container: Container = .mov

    public var systemAudio = true
    public var microphone = true
    public var microphoneID: String?
    /// Filters on the microphone as it's recorded (and streamed). New
    /// installs start with even speech and no rumble; a saved choice stays.
    public var micFilters: MicFilterSettings = {
        var f = MicFilterSettings()
        f.lowCut = true
        f.level = true
        return f
    }()
    /// Which apps system audio records.
    public var appAudio = AppAudio()
    /// Show the floating recording controls while recording.
    public var recordingControls = true
    /// How many bits the recording spends (the raw screen and camera files).
    public var quality: RecordingQuality = .high
    /// Scenes saved by name, to switch between.
    public var scenes: [SavedScene] = []
    /// The microphone's name, to find it again if its ID changes (some USB mics).
    public var microphoneName: String?
    public var camera = true
    public var cameraID: String?
    public var cameraResolution: CameraResolution = .auto
    /// Record every window of this app (bundle ID) on the display, and nothing else.
    public var appBundleID: String?
    /// Leave SimpleRecord's own windows in display captures (for demos).
    public var showSelf = false
    /// The display to record (CGDirectDisplayID), or nil for the main one.
    public var displayID: UInt32?
    /// Record one window (CGWindowID) instead of a display.
    public var windowID: UInt32?
    /// Record only this part of the display, in points from its top left.
    /// Ignored when recording a window.
    public var region: CaptureRegion?

    public var outputFolder: String?
    /// Draw the preview at half the rate and resolution.
    public var lowPowerPreview = false
    /// New installs can save a replay from anywhere (⇧⌘S, only taken while
    /// the replay buffer is on).
    public var hotkeys: Hotkeys = {
        var h = Hotkeys()
        h.saveReplay = Hotkeys.defaultSaveReplay
        return h
    }()

    public init() {}

    enum CodingKeys: String, CodingKey {
        case look, fps, longSide, codec, container, systemAudio, microphone, microphoneID, micFilters, appAudio, recordingControls, quality, scenes, camera, cameraID
        case displayID, windowID, region, outputFolder, lowPowerPreview, hotkeys
        case microphoneName, cameraResolution, appBundleID, showSelf
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = RecorderSettings()
        look = c.decode(.look, or: d.look)
        fps = c.decode(.fps, or: d.fps)
        longSide = c.decode(.longSide, or: d.longSide)
        codec = c.decode(.codec, or: d.codec)
        container = c.decode(.container, or: d.container)
        systemAudio = c.decode(.systemAudio, or: d.systemAudio)
        microphone = c.decode(.microphone, or: d.microphone)
        microphoneID = c.decode(.microphoneID, or: nil)
        // Missing from an older file: it had no filters, so it keeps none.
        micFilters = c.decode(.micFilters, or: MicFilterSettings())
        appAudio = c.decode(.appAudio, or: d.appAudio)
        recordingControls = c.decode(.recordingControls, or: d.recordingControls)
        quality = c.decode(.quality, or: d.quality)
        scenes = c.decodeList(.scenes)
        camera = c.decode(.camera, or: d.camera)
        cameraID = c.decode(.cameraID, or: nil)
        displayID = c.decode(.displayID, or: nil)
        windowID = c.decode(.windowID, or: nil)
        region = c.decode(.region, or: nil)
        outputFolder = c.decode(.outputFolder, or: nil)
        lowPowerPreview = c.decode(.lowPowerPreview, or: d.lowPowerPreview)
        hotkeys = c.decode(.hotkeys, or: Hotkeys())
        microphoneName = c.decode(.microphoneName, or: nil)
        cameraResolution = c.decode(.cameraResolution, or: .auto)
        appBundleID = c.decode(.appBundleID, or: nil)
        showSelf = c.decode(.showSelf, or: false)
    }

    public var normalized: RecorderSettings {
        var s = self
        s.fps = [24, 25, 30, 50, 60, 120].min { abs($0 - self.fps) < abs($1 - self.fps) } ?? 60
        s.longSide = s.longSide.clamped(640, 7680)
        s.look = s.look.normalized
        s.micFilters = s.micFilters.normalized
        s.scenes = s.scenes.map { SavedScene(id: $0.id, name: $0.name, look: $0.look.normalized) }
        if let r = s.region, !(r.width >= CaptureRegion.minimumSide && r.height >= CaptureRegion.minimumSide) { s.region = nil }
        if s.outputFolder?.isEmpty == true { s.outputFolder = nil }
        if s.appBundleID?.isEmpty == true { s.appBundleID = nil }
        return s
    }

    /// The settings as a new launch starts with them: valid, and without
    /// the window, whose number means another window (or none) by then.
    public var restored: RecorderSettings {
        var s = normalized
        s.windowID = nil
        return s
    }
}

/// A global keyboard shortcut: a key (macOS virtual key code) and modifiers.
public struct Hotkey: Codable, Hashable, Sendable {
    public var keyCode: UInt16
    public var command = false
    public var shift = false
    public var option = false
    public var control = false

    public init(keyCode: UInt16, command: Bool = false, shift: Bool = false, option: Bool = false, control: Bool = false) {
        self.keyCode = keyCode; self.command = command; self.shift = shift; self.option = option; self.control = control
    }

    /// Shortcuts need at least one of ⌘, ⌥ or ⌃ (or a function key), or
    /// they'd steal typing.
    public var isUsable: Bool { command || option || control || Self.functionKeys.contains(keyCode) }

    /// As macOS shows it, e.g. "⇧⌘R".
    public var label: String {
        (control ? "⌃" : "") + (option ? "⌥" : "") + (shift ? "⇧" : "") + (command ? "⌘" : "") + Self.keyName(keyCode)
    }

    static let functionKeys: Set<UInt16> = [
        122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111, 105, 107, 113, 106, 64, 79, 80, 90,
    ]

    /// ANSI key names by virtual key code.
    public static func keyName(_ code: UInt16) -> String {
        let names: [UInt16: String] = [
            0: "A", 11: "B", 8: "C", 2: "D", 14: "E", 3: "F", 5: "G", 4: "H", 34: "I", 38: "J", 40: "K", 37: "L",
            46: "M", 45: "N", 31: "O", 35: "P", 12: "Q", 15: "R", 1: "S", 17: "T", 32: "U", 9: "V", 13: "W", 7: "X",
            16: "Y", 6: "Z", 29: "0", 18: "1", 19: "2", 20: "3", 21: "4", 23: "5", 22: "6", 26: "7", 28: "8", 25: "9",
            122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6", 98: "F7", 100: "F8", 101: "F9",
            109: "F10", 103: "F11", 111: "F12", 49: "Space", 36: "↩", 53: "⎋", 51: "⌫", 48: "⇥",
            123: "←", 124: "→", 125: "↓", 126: "↑", 27: "-", 24: "=", 33: "[", 30: "]", 41: ";", 39: "'",
            43: ",", 47: ".", 44: "/", 42: "\\", 50: "`",
            105: "F13", 107: "F14", 113: "F15", 106: "F16", 64: "F17", 79: "F18", 80: "F19", 90: "F20",
            117: "⌦", 115: "↖", 119: "↘", 116: "⇞", 121: "⇟",
        ]
        return names[code] ?? "Key \(code)"
    }
}

/// The global shortcuts, which work while another app is in front.
public struct Hotkeys: Codable, Hashable, Sendable {
    public var record: Hotkey? = Hotkey(keyCode: 15, command: true, shift: true)   // ⇧⌘R
    public var pause: Hotkey? = Hotkey(keyCode: 35, command: true, shift: true)    // ⇧⌘P
    public var saveReplay: Hotkey?
    public var stream: Hotkey?
    public var nextScene: Hotkey?
    public var previousScene: Hotkey?
    /// Studio mode: the staged scene goes live.
    public var studioGo: Hotkey?
    public init() {}

    static let defaultSaveReplay = Hotkey(keyCode: 1, command: true, shift: true)   // ⇧⌘S

    /// Every shortcut by action, in the order Settings lists them.
    public var all: [Hotkey?] { [record, pause, saveReplay, stream, nextScene, previousScene, studioGo] }

    /// Two actions on one shortcut.
    public var hasConflict: Bool {
        let set = all.compactMap { $0 }
        return Set(set).count != set.count
    }
}

/// A rectangle of a display, in points from its top left.
public struct CaptureRegion: Codable, Hashable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x; self.y = y; self.width = width; self.height = height
    }

    /// Smallest region worth recording, in points.
    public static let minimumSide = 64.0

    /// Inside a display of `w`x`h` points, at least `minimumSide` a side,
    /// or nil when it can't be.
    public func clamped(toWidth w: Double, height h: Double) -> CaptureRegion? {
        let x0 = max(0, x), y0 = max(0, y)
        let x1 = min(w, x + width), y1 = min(h, y + height)
        guard x1 - x0 >= Self.minimumSide, y1 - y0 >= Self.minimumSide else { return nil }
        return CaptureRegion(x: x0.rounded(), y: y0.rounded(), width: (x1 - x0).rounded(), height: (y1 - y0).rounded())
    }

    public var label: String { "\(Int(width))×\(Int(height)) pt" }
}

/// Which apps' sound "system audio" records: every app, only some, or all
/// but some. Apps are named by bundle ID; an app's helpers
/// (`com.google.Chrome.helper` for `com.google.Chrome`), which often play a
/// browser's sound, count as the app.
public struct AppAudio: Codable, Hashable, Sendable {
    public enum Mode: String, Codable, CaseIterable, Identifiable, Sendable {
        case all, only, except
        public var id: String { rawValue }
        public var label: String {
            switch self {
            case .all: "Every app"
            case .only: "Only these apps"
            case .except: "Every app except these"
            }
        }
    }

    public var mode: Mode = .all
    public var bundleIDs: [String] = []

    public init(mode: Mode = .all, bundleIDs: [String] = []) {
        self.mode = mode
        self.bundleIDs = bundleIDs
    }

    /// Whether every app is heard (no filter needed).
    public var isAll: Bool { mode == .all || (mode == .except && bundleIDs.isEmpty) }

    /// Whether `bundleID` is one of the named apps or one of their helpers.
    public func names(_ bundleID: String) -> Bool {
        bundleIDs.contains { bundleID == $0 || bundleID.hasPrefix($0 + ".") }
    }

    /// Whether an app with `bundleID` is heard.
    public func hears(_ bundleID: String) -> Bool {
        switch mode {
        case .all: true
        case .only: names(bundleID)
        case .except: !names(bundleID)
        }
    }
}

/// Another place to stream to, besides the main one. Its key is in the
/// keychain under its address.
public struct StreamDestination: Codable, Hashable, Identifiable, Sendable {
    public var id = UUID()
    public var url: String
    public var enabled = true

    public init(url: String = "rtmp://", enabled: Bool = true) {
        self.url = url
        self.enabled = enabled
    }

    enum CodingKeys: String, CodingKey { case id, url, enabled }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = c.decode(.id, or: UUID())
        url = try c.decode(String.self, forKey: .url)
        enabled = c.decode(.enabled, or: true)
    }

    /// A saved list, without the items that can't be read.
    public static func list(from data: Data) -> [StreamDestination] {
        let all = try? JSONDecoder().decode([Readable<StreamDestination>].self, from: data)
        return (all ?? []).compactMap(\.item)
    }

    public var isSRT: Bool { url.lowercased().hasPrefix("srt://") }

    /// The service's host, for messages.
    public var label: String { URL(string: url)?.host ?? url }
}

/// How many bits a recording spends. The screen is recorded at its native
/// resolution, so these keep fine text sharp when zoomed in later.
public enum RecordingQuality: String, Codable, CaseIterable, Identifiable, Sendable {
    case standard, high, max
    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .standard: "Standard"
        case .high: "High"
        case .max: "Max"
        }
    }
    public var summary: String {
        switch self {
        case .standard: "Smaller files; fine for talking and slow screens"
        case .high: "Sharp text and smooth motion"
        case .max: "Keeps fast motion and fine text sharpest, at about twice the size of High"
        }
    }
    /// Bitrate relative to High.
    public var factor: Double {
        switch self {
        case .standard: 0.6
        case .high: 1
        case .max: 2
        }
    }

    /// The screen file's bitrate in megabits per second for a `width` x
    /// `height` picture at `fps`.
    public func screenMegabits(width: Int, height: Int, fps: Int) -> Double {
        let high = Double(width * height) / 1_000_000 * Double(fps) / 60 * 8
        return (high * factor).clamped(12, 240)
    }
}
