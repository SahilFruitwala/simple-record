import Foundation

/// The settings of the earlier SimpleRecord app, carried over once so
/// switching to this one doesn't mean setting everything up again.
///
/// It only reads: the earlier app keeps its file and works as before. Each
/// field is read by itself, so one that is missing, unknown or damaged
/// leaves its default and never loses the rest.
public struct LegacySettings: Hashable, Sendable {
    /// What this app understands of the recording settings.
    public var settings = RecorderSettings()
    /// Where it streamed to. Keys are not here: they are in the keychain.
    public var live = Live()
    /// Choices that have no equivalent here, in words for the user.
    public var notCarried: [String] = []

    /// The streaming and replay settings; nil where the file said nothing.
    public struct Live: Hashable, Sendable {
        public var url: String?
        public var extras: [StreamDestination] = []
        public var longSide: Int?
        public var kbps: Int?
        public var audioKbps: Int?
        public var keyframeSeconds: Double?
        public var replaySeconds: Double?
        public var replayOn = false
        public init() {}
    }

    /// The keychain service the earlier app keeps its stream keys under.
    public static let keychainService = "simple-record stream key"

    /// Where the earlier app keeps its settings, under `home`.
    public static func file(home: URL) -> URL {
        home.appendingPathComponent("Library/Application Support/simple-record/settings.json")
    }

    /// The keychain account of a stream address, the same in both apps:
    /// spaces and the slash at the end don't count.
    public static func account(for url: String) -> String {
        var s = url.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasSuffix("/") { s.removeLast() }
        return s
    }

    /// Reads the earlier app's settings file, or nil when it isn't one.
    /// `displays` are this Mac's displays in order (the file numbers them
    /// from 1), and `home` is the user's home folder.
    public init?(json data: Data, home: String, displays: [UInt32]) {
        guard let top = try? JSONSerialization.jsonObject(with: data) as? [String: Any], !top.isEmpty else { return nil }
        let f = Fields(top)
        readOutput(f, home: home)
        readCapture(f, displays: displays)
        readAudio(f)
        readLook(f)
        readScenes(f, displays: displays)
        readHotkeys(f)
        readLive(f)
        settings = settings.restored
    }

    // MARK: Output

    private mutating func readOutput(_ f: Fields, home: String) {
        if let dir = f.text("output_dir"), dir.hasPrefix("/") {
            // ~/Movies was only its default; this app has a folder of its own there.
            let plain = Self.account(for: dir)
            if plain != Self.account(for: home) + "/Movies" { settings.outputFolder = plain.isEmpty ? "/" : plain }
        }
        if let v = f.choice("container", Container.self) { settings.container = v }
        if let v = f.choice("codec", VideoCodec.self) { settings.codec = v }
        if let v = f.choice("quality", RecordingQuality.self) { settings.quality = v }
        if let v = f.whole("fps") { settings.fps = v }
        switch f.text("resolution") {
        case "720p": settings.longSide = 1280
        case "1080p": settings.longSide = 1920
        case "1440p": settings.longSide = 2560
        case "4k": settings.longSide = 3840
        default: break
        }
        if f.flag("hdr") == true { notCarried.append("HDR recording") }
        if f.number("bitrate_mbps") != nil { notCarried.append("The video bitrate set by hand (Quality sets it here)") }
    }

    // MARK: Capture

    private mutating func readCapture(_ f: Fields, displays: [UInt32]) {
        if let n = f.whole("display"), n > 1 {
            if n <= displays.count {
                settings.displayID = displays[n - 1]
            } else {
                notCarried.append("Display \(n), which isn't connected")
            }
        }
        let displayFound = (f.whole("display") ?? 1) <= max(displays.count, 1)
        if let app = f.text("app"), !app.isEmpty {
            settings.appBundleID = app
        } else if displayFound, let r = f.numbers("region", count: 4) {
            settings.region = CaptureRegion(x: r[0], y: r[1], width: r[2], height: r[3])
        }
        if let v = f.text("camera"), !v.isEmpty { settings.cameraID = v }
        if let v = f.choice("camera_resolution", CameraResolution.self) { settings.cameraResolution = v }
        if let v = f.flag("show_self") { settings.showSelf = v }
        if let v = f.flag("preview_low_power") { settings.lowPowerPreview = v }
        if let v = f.flag("recording_controls") { settings.recordingControls = v }
    }

    // MARK: Audio

    private mutating func readAudio(_ f: Fields) {
        if let v = f.flag("system_audio") { settings.systemAudio = v }
        if let v = f.flag("mic_enabled") { settings.microphone = v }
        if let v = f.text("mic"), !v.isEmpty { settings.microphoneID = v }
        if let v = f.text("mic_name"), !v.isEmpty { settings.microphoneName = v }
        if let a = f.object("app_audio"), let mode = a.choice("mode", AppAudio.Mode.self) {
            settings.appAudio = AppAudio(mode: mode, bundleIDs: a.texts("apps"))
        }
        if let m = f.object("mic_filters") { settings.micFilters = Self.micFilters(m) }
        if f.object("mic_filters")?.flag("denoise") == true { notCarried.append("Noise suppression on the microphone") }
        if let t = f.text("audio_tracks"), t != "both" { notCarried.append("The choice of audio tracks (this app keeps each sound apart)") }
        if [f.number("system_gain_db"), f.number("mic_gain_db")].contains(where: { ($0 ?? 0) != 0 }) {
            notCarried.append("Recording volume (set it in the editor here)")
        }
    }

    private static func micFilters(_ f: Fields) -> MicFilterSettings {
        var m = MicFilterSettings()
        func on(_ key: String, _ path: WritableKeyPath<MicFilterSettings, Bool>) {
            if let v = f.flag(key) { m[keyPath: path] = v }
        }
        func amount(_ key: String, _ path: WritableKeyPath<MicFilterSettings, Float>) {
            if let v = f.number(key) { m[keyPath: path] = Float(v) }
        }
        on("low_cut", \.lowCut)
        amount("low_cut_hz", \.lowCutHz)
        on("gate", \.gate)
        amount("gate_db", \.gateDB)
        on("eq", \.eq)
        amount("eq_low_db", \.eqLowDB)
        amount("eq_mid_db", \.eqMidDB)
        amount("eq_high_db", \.eqHighDB)
        on("deess", \.deess)
        amount("deess_db", \.deessDB)
        on("compressor", \.compressor)
        amount("comp_threshold_db", \.compThresholdDB)
        amount("comp_ratio", \.compRatio)
        amount("comp_makeup_db", \.compMakeupDB)
        on("level", \.level)
        return m
    }

    // MARK: Look

    private mutating func readLook(_ f: Fields) {
        var look = settings.look
        if let v = f.choice("scene", SceneTemplate.self) { look.scene = v }
        if let v = f.choice("canvas", Canvas.self) { look.canvas = v }
        // `canvas_before` is set while the scene, not the user, chose the shape.
        let byScene = f.choice("canvas_before", Canvas.self) != nil
        look.canvasChosen = !byScene && look.canvas != (look.scene.suggestedCanvas ?? .source)
        if let b = f.object("background") { look.background = Self.background(b, look.background) }
        if let v = f.choice("transition", TransitionStyle.self) { look.transition = v }
        if let v = f.number("transition_ms") { look.transitionSeconds = v / 1000 }
        if let v = f.flag("cursor") { look.cursor.visible = v }
        if let v = f.flag("clicks") { look.cursor.clickRipple = v }

        if let v = f.number("pip_size") { look.pip.size = v }
        if let p = f.object("pip_place") {
            if let c = p.choice("corner", Corner.self) {
                look.pip.place = .corner(c)
            } else if let at = p.numbers("at", count: 2) {
                look.pip.place = .at(x: at[0].clamped(0, 1), y: at[1].clamped(0, 1))
            }
        }
        if let v = f.choice("pip_shape", LayerShape.self) { look.pip.shape = v }
        if let v = f.number("pip_roundness") { look.pip.roundness = v }
        if let v = f.number("pip_border") { look.pip.border = v.clamped(0, 100) }
        if let v = f.color("pip_border_color") { look.pip.borderColor = v }
        if let v = f.flag("pip_shadow") { look.pip.shadow = v ? Self.shadow : 0 }
        if let v = f.flag("mirror") { look.pip.mirror = v }
        if let e = f.object("camera_effects") { look.pip.effects = Self.effects(e) }
        settings.look = look
    }

    /// Shadows were on or off; on looks like this strength.
    private static let shadow = 0.6

    private static func background(_ f: Fields, _ base: Background) -> Background {
        var b = base
        if let v = f.color("top") { b.top = v }
        if let v = f.color("bottom") { b.bottom = v }
        if let v = f.number("inset") { b.inset = v }
        if let v = f.text("image"), !v.isEmpty { b.imagePath = v }
        if let v = f.number("blur") { b.blur = v }
        return b
    }

    private static func effects(_ f: Fields) -> CameraEffects {
        var e = CameraEffects()
        if let v = f.number("brightness") { e.brightness = v }
        if let v = f.number("contrast") { e.contrast = v }
        if let v = f.number("saturation") { e.saturation = v }
        if let k = f.object("chroma_key") {
            e.chromaKey = true
            if let v = k.color("color") { e.keyColor = v }
            if let v = k.number("similarity") { e.similarity = v }
            if let v = k.number("smoothness") { e.smoothness = v }
            if let v = k.number("spill") { e.spill = v }
        }
        return e.normalized
    }

    // MARK: Scenes

    private mutating func readScenes(_ f: Fields, displays: [UInt32]) {
        // The active scene is an index into the file's list, so a scene that
        // can't be read keeps its place until it has been looked up.
        var all: [SavedScene?] = []
        for item in f.list("custom_scenes") {
            if let o = item as? [String: Any] {
                all.append(scene(Fields(o), displays: displays))
            } else {
                all.append(nil)
            }
        }
        settings.scenes = all.compactMap { $0 }
        if all.contains(where: { $0 == nil }) { notCarried.append("A scene that couldn't be read") }
        if let i = f.whole("custom_scene"), all.indices.contains(i), let active = all[i] {
            settings.look = settings.look.taking(sceneOf: active.look)
        }
    }

    /// One of the user's own scenes. Its layers become the arrangement (the
    /// screen and the camera) and overlays (everything else), which this app
    /// always draws above them.
    private mutating func scene(_ f: Fields, displays: [UInt32]) -> SavedScene {
        let name = f.text("name") ?? "Scene"
        var look = settings.look
        look.arrangement = nil
        look.overlays = []
        look.device = .none
        if let b = f.object("background") { look.background = Self.background(b, look.background) }

        let layers = f.list("layers").compactMap { ($0 as? [String: Any]).map(Fields.init) }
        let screenAt = layers.firstIndex { $0.raw["content"] as? String == "screen" }
        var arrangement = Arrangement()
        var sawScreen = false, sawCamera = false
        for (i, layer) in layers.enumerated() {
            guard let box = layer.numbers("rect", count: 4) else { continue }
            let rect = Rect(x: box[0], y: box[1], w: box[2], h: box[3])
            let visible = layer.flag("visible") ?? true
            switch layer.raw["content"] as? String {
            case "screen":
                guard !sawScreen else { notCarried.append("A second screen layer in “\(name)”"); continue }
                sawScreen = true
                guard visible else { continue }
                arrangement.screen = rect
                arrangement.screenFills = layer.text("fit") == "cover"
                Self.styleScreen(layer.object("style"), rect, &look)
            case "camera":
                guard !sawCamera else { notCarried.append("A second camera layer in “\(name)”"); continue }
                sawCamera = true
                guard visible else { continue }
                arrangement.camera = rect
                arrangement.cameraOnTop = screenAt.map { i > $0 } ?? true
                Self.styleCamera(layer, &look)
            default:
                let below = screenAt.map { i < $0 } ?? false
                addOverlay(layer, rect, visible: visible, below: below, scene: name, displays: displays, to: &look)
            }
        }
        look.arrangement = arrangement.normalized
        return SavedScene(name: name, look: look.normalized)
    }

    /// The screen's corners and shadow are the background's here: a radius
    /// as a share of the frame's shorter side.
    private static func styleScreen(_ style: Fields?, _ rect: Rect, _ look: inout Look) {
        let round = style?.choice("shape", LayerShape.self) ?? .rect
        let amount = round == .rect ? 0 : (style?.number("roundness") ?? 0).clamped(0, 1)
        let aspect = look.canvas.aspect ?? 16.0 / 9.0
        let (w, h) = aspect >= 1 ? (aspect, 1.0) : (1.0, 1 / aspect)
        look.background.corner = (amount * min(rect.w * w, rect.h * h) / 2).clamped(0, 0.1)
        look.background.shadow = style?.flag("shadow") == true ? shadow : 0
    }

    private static func styleCamera(_ layer: Fields, _ look: inout Look) {
        let style = layer.object("style")
        look.pip.shape = style?.choice("shape", LayerShape.self) ?? .rect
        look.pip.roundness = (style?.number("roundness") ?? 0).clamped(0, 1)
        look.pip.border = (style?.number("border") ?? 0).clamped(0, 100)
        look.pip.borderColor = style?.color("border_color") ?? .white
        look.pip.shadow = style?.flag("shadow") == true ? shadow : 0
        if let v = layer.flag("mirror") { look.pip.mirror = v }
        // A layer without effects of its own shows the camera's.
        if let e = layer.object("effects") {
            let own = effects(e)
            if !own.isIdentity { look.pip.effects = own }
        }
    }

    private mutating func addOverlay(_ layer: Fields, _ rect: Rect, visible: Bool, below: Bool, scene: String,
                                     displays: [UInt32], to look: inout Look) {
        guard let content = layer.object("content") else {
            notCarried.append("A layer in “\(scene)” that couldn't be read")
            return
        }
        let full = rect.w >= 0.99 && rect.h >= 0.99
        if below && full && visible {
            // Behind everything and as big as the frame: that's the background.
            if let c = content.color("color") {
                look.background.top = c
                look.background.bottom = c
                look.background.imagePath = nil
                return
            }
            if let path = content.text("image") {
                look.background.imagePath = path
                look.background.blur = 0
                return
            }
        }
        let made = overlays(content, rect, scene: scene, displays: displays)
        guard !made.isEmpty else { return }
        let style = layer.object("style")
        for var o in made {
            o.hidden = !visible
            if let shape = style?.choice("shape", LayerShape.self), shape != .rect {
                o.roundness = shape == .circle || shape == .pill ? 1 : (style?.number("roundness") ?? 0).clamped(0, 1)
            }
            o.shadow = style?.flag("shadow") == true ? Self.shadow : 0
            // Drawn above the screen it was behind, it would cover it.
            if below && visible { o.hidden = true }
            look.overlays.append(o)
        }
        if below && visible { notCarried.append("“\(made[made.count - 1].label)” behind the screen in “\(scene)” (kept, but hidden)") }
    }

    private mutating func overlays(_ content: Fields, _ r: Rect, scene: String, displays: [UInt32]) -> [OverlayLayer] {
        func layer(_ kind: OverlayLayer.Kind) -> OverlayLayer {
            OverlayLayer(kind: kind, x: r.x, y: r.y, width: r.w, height: r.h)
        }
        if let path = content.text("image") { return [layer(.image(path: path))] }
        if let c = content.color("color") { return [layer(.color(c))] }
        if let m = content.object("media"), let path = m.text("path") { return [layer(.video(path: path))] }
        if let b = content.object("browser"), let url = b.text("url") { return [layer(.web(url: url))] }
        if let w = content.object("webcam"), let id = w.text("id") {
            return [layer(.camera(id: id, name: w.text("name") ?? "Camera"))]
        }
        if let t = content.object("text"), let words = t.text("text") {
            var text = layer(.text(words, color: t.color("color") ?? .white))
            guard let fill = t.numbers("background", count: 4), fill[3] > 0 else { return [text] }
            // The box behind the words is a colour layer of its own here.
            var box = layer(.color(RGB(fill[0].byte, fill[1].byte, fill[2].byte)))
            box.opacity = (fill[3] / 255).clamped(0, 1)
            let pad = 0.18 * r.h
            text.y += pad
            text.height = max(0.02, r.h - 2 * pad)
            return [box, text]
        }
        if let n = content.whole("display") {
            guard n >= 1, n <= displays.count else {
                notCarried.append("Display \(n) in “\(scene)”, which isn't connected")
                return []
            }
            return [layer(.display(id: displays[n - 1], name: "Display \(n)"))]
        }
        notCarried.append("A layer in “\(scene)” that couldn't be read")
        return []
    }

    // MARK: Shortcuts

    private mutating func readHotkeys(_ f: Fields) {
        guard let keys = f.object("hotkeys") else { return }
        // Missing means the default; null means the user took it away.
        func read(_ name: String, _ path: WritableKeyPath<Hotkeys, Hotkey?>) {
            guard let value = keys.raw[name] else { return }
            if value is NSNull {
                settings.hotkeys[keyPath: path] = nil
                return
            }
            guard let combo = keys.object(name), let code = combo.whole("key"), let key = UInt16(exactly: code),
                  let mods = combo.whole("mods") else { return }
            let hotkey = Hotkey(keyCode: key, command: mods & 0x100 != 0, shift: mods & 0x200 != 0,
                                option: mods & 0x800 != 0, control: mods & 0x1000 != 0)
            if hotkey.isUsable { settings.hotkeys[keyPath: path] = hotkey }
        }
        read("record", \.record)
        read("pause", \.pause)
        read("save-replay", \.saveReplay)
        read("stream", \.stream)
        read("next-scene", \.nextScene)
        read("prev-scene", \.previousScene)
        read("transition", \.studioGo)
        // This app's own default for Pause gives way to a choice made there.
        if settings.hotkeys.hasConflict, keys.raw["pause"] == nil { settings.hotkeys.pause = nil }
    }

    // MARK: Streaming

    private mutating func readLive(_ f: Fields) {
        if let v = f.flag("replay_enabled") { live.replayOn = v }
        if let v = f.number("replay_secs") { live.replaySeconds = Self.nearest(v, [15, 30, 60, 120, 300]) }

        let main = Self.address(f.text("stream_dest"), f.text("stream_custom_url"))
        if let main {
            if Self.canStream(to: main) { live.url = main } else if !main.isEmpty { notCarried.append(Self.unsupported(main)) }
        }
        var seen: Set<String> = [Self.account(for: live.url ?? "")]
        var ownEncode = false
        for item in f.list("stream_extra") {
            guard let d = (item as? [String: Any]).map(Fields.init),
                  let url = Self.address(d.text("dest"), d.text("custom_url")), !url.isEmpty else { continue }
            guard Self.canStream(to: url) else { notCarried.append(Self.unsupported(url)); continue }
            guard seen.insert(Self.account(for: url)).inserted else { continue }
            live.extras.append(StreamDestination(url: url, enabled: d.flag("enabled") ?? true))
            if d.flag("own_encode") == true { ownEncode = true }
        }
        if ownEncode { notCarried.append("A separate size and bitrate for one destination (all get the same picture here)") }

        switch f.text("live_resolution") {
        case "720p": live.longSide = 1280
        case "1080p": live.longSide = 1920
        case "1440p": live.longSide = 2560
        case "4k":
            live.longSide = 2560
            notCarried.append("Streaming in 4K (set to 1440p)")
        default: break
        }
        let enabled = [live.url].compactMap { $0 } + live.extras.filter(\.enabled).map(\.url)
        let twitch = enabled.contains { $0.lowercased().contains("twitch.tv") }
        if f.flag("stream_bitrate_auto") ?? true {
            // It picked the service's recommendation for the size, at 30 fps.
            if let side = live.longSide {
                let kbps = side <= 1280 ? 5000 : side <= 1920 ? 10_000 : 16_000
                live.kbps = twitch ? min(kbps, 6000) : kbps
            }
        } else if let v = f.whole("stream_bitrate_kbps") {
            live.kbps = v.clamped(500, 50_000)
        }
        if twitch, let side = live.longSide, side > 1920 { live.longSide = 1920 }
        if let v = f.number("keyframe_secs") { live.keyframeSeconds = Self.nearest(v, [1, 2, 4]) }
        if let v = f.number("stream_audio_kbps") {
            // 160 was its old default, which it raises to 192 as it opens.
            live.audioKbps = v == 160 ? 192 : Int(Self.nearest(v, [96, 128, 160, 192, 256, 320]))
        }
        if f.text("stream_codec") == "hevc" { notCarried.append("Streaming in HEVC (streams are H.264 here)") }
        if f.flag("stream_cbr") == false { notCarried.append("A variable stream bitrate") }
    }

    /// The address of a destination: a service by name, or the user's own.
    /// These are the addresses its keys are saved under.
    private static func address(_ dest: String?, _ custom: String?) -> String? {
        switch dest {
        case nil: nil
        case "youtube": "rtmps://a.rtmps.youtube.com:443/live2"
        case "twitch": "rtmps://live.twitch.tv:443/app"
        default: (custom ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    private static func canStream(to url: String) -> Bool {
        let u = url.lowercased()
        return ["rtmp://", "rtmps://", "srt://"].contains { u.hasPrefix($0) }
    }

    private static func unsupported(_ url: String) -> String {
        "Streaming to \(URL(string: url)?.host ?? "an address") (only RTMP and SRT work here)"
    }

    private static func nearest(_ v: Double, _ choices: [Double]) -> Double {
        choices.min { abs($0 - v) < abs($1 - v) } ?? v
    }
}

/// A JSON object read one field at a time: a field of the wrong type reads
/// as missing.
private struct Fields {
    let raw: [String: Any]
    init(_ raw: [String: Any]) { self.raw = raw }

    func text(_ key: String) -> String? { raw[key] as? String }
    func object(_ key: String) -> Fields? { (raw[key] as? [String: Any]).map(Fields.init) }
    func list(_ key: String) -> [Any] { raw[key] as? [Any] ?? [] }
    func texts(_ key: String) -> [String] { list(key).compactMap { $0 as? String } }

    /// JSON's true and false only: 1 is a number.
    func flag(_ key: String) -> Bool? {
        guard let n = raw[key] as? NSNumber, Self.isFlag(n) else { return nil }
        return n.boolValue
    }

    func number(_ key: String) -> Double? { Self.double(raw[key]) }

    /// A number without a fraction, small enough to be a setting.
    func whole(_ key: String) -> Int? {
        guard let v = number(key), v.rounded() == v, abs(v) < 1_000_000_000 else { return nil }
        return Int(v)
    }

    /// Exactly `count` numbers.
    func numbers(_ key: String, count: Int) -> [Double]? {
        let items = list(key)
        let v = items.compactMap { Self.double($0) }
        return v.count == count && items.count == count ? v : nil
    }

    func color(_ key: String) -> RGB? {
        numbers(key, count: 3).map { RGB($0[0].byte, $0[1].byte, $0[2].byte) }
    }

    func choice<T: RawRepresentable>(_ key: String, _ type: T.Type) -> T? where T.RawValue == String {
        text(key).flatMap(T.init(rawValue:))
    }

    private static func double(_ v: Any?) -> Double? {
        guard let n = v as? NSNumber, !isFlag(n), n.doubleValue.isFinite else { return nil }
        return n.doubleValue
    }

    private static func isFlag(_ n: NSNumber) -> Bool { CFGetTypeID(n) == CFBooleanGetTypeID() }
}

private extension Double {
    /// As a colour component.
    var byte: UInt8 { UInt8(clamped(0, 255).rounded()) }
}
