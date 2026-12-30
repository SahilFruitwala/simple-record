import XCTest
@testable import SimpleRecordKit

/// Settings carried over from the earlier app.
final class LegacySettingsTests: XCTestCase {
    private func read(_ json: String, displays: [UInt32] = [7, 42]) throws -> LegacySettings {
        try XCTUnwrap(LegacySettings(json: Data(json.utf8), home: "/Users/me", displays: displays))
    }

    func testNotASettingsFile() {
        XCTAssertNil(LegacySettings(json: Data("not json".utf8), home: "/Users/me", displays: []))
        XCTAssertNil(LegacySettings(json: Data("[1, 2]".utf8), home: "/Users/me", displays: []))
        XCTAssertNil(LegacySettings(json: Data("{}".utf8), home: "/Users/me", displays: []))
    }

    func testCaptureAndOutput() throws {
        let l = try read("""
        {"output_dir": "/Volumes/Work/Takes/", "container": "mp4", "codec": "prores", "resolution": "4k", "fps": 30,
         "quality": "max", "display": 2, "region": [10, 20, 800, 600], "camera": "cam-1", "camera_resolution": "720p",
         "mic": "mic-1", "mic_name": "Desk mic", "mic_enabled": false, "system_audio": false,
         "app_audio": {"mode": "only", "apps": ["com.apple.Safari"]}, "show_self": true,
         "preview_low_power": true, "recording_controls": false}
        """)
        let s = l.settings
        XCTAssertEqual(s.outputFolder, "/Volumes/Work/Takes")
        XCTAssertEqual(s.container, .mp4)
        XCTAssertEqual(s.codec, .prores)
        XCTAssertEqual(s.longSide, 3840)
        XCTAssertEqual(s.fps, 30)
        XCTAssertEqual(s.quality, .max)
        XCTAssertEqual(s.displayID, 42, "displays are numbered from 1")
        XCTAssertEqual(s.region, CaptureRegion(x: 10, y: 20, width: 800, height: 600))
        XCTAssertEqual(s.cameraID, "cam-1")
        XCTAssertEqual(s.cameraResolution, .p720)
        XCTAssertEqual(s.microphoneID, "mic-1")
        XCTAssertEqual(s.microphoneName, "Desk mic")
        XCTAssertFalse(s.microphone)
        XCTAssertFalse(s.systemAudio)
        XCTAssertEqual(s.appAudio, AppAudio(mode: .only, bundleIDs: ["com.apple.Safari"]))
        XCTAssertTrue(s.showSelf)
        XCTAssertTrue(s.lowPowerPreview)
        XCTAssertFalse(s.recordingControls)
        XCTAssertEqual(l.notCarried, [])
    }

    func testDefaultFolderIsNotCarried() throws {
        XCTAssertNil(try read(#"{"output_dir": "/Users/me/Movies"}"#).settings.outputFolder)
        XCTAssertNil(try read(#"{"output_dir": "/Users/me/Movies/"}"#).settings.outputFolder)
        XCTAssertNil(try read(#"{"output_dir": ""}"#).settings.outputFolder)
    }

    /// A region belongs to its display: on another one it would record the wrong place.
    func testMissingDisplayDropsItsRegion() throws {
        let l = try read(#"{"display": 3, "region": [0, 0, 500, 500]}"#)
        XCTAssertNil(l.settings.displayID)
        XCTAssertNil(l.settings.region)
        XCTAssertEqual(l.notCarried.count, 1)
    }

    func testAppBeatsRegion() throws {
        let s = try read(#"{"app": "com.apple.Keynote", "region": [0, 0, 500, 500]}"#).settings
        XCTAssertEqual(s.appBundleID, "com.apple.Keynote")
        XCTAssertNil(s.region)
    }

    /// Every field malformed: each leaves its default, and a good one beside them is kept.
    func testMalformedFieldsLeaveDefaults() throws {
        let l = try read("""
        {"output_dir": 5, "container": "avi", "codec": 1, "resolution": [], "fps": "sixty", "quality": "ultra",
         "display": true, "region": [1, 2, "x", 4], "app": 3, "camera": null, "camera_resolution": "8k",
         "mic_filters": "on", "app_audio": {"mode": "sometimes"}, "scene": "hexagon", "canvas": 9,
         "background": [], "pip_place": {"at": [1]}, "pip_border_color": [1, 2], "pip_size": "big",
         "camera_effects": 1, "custom_scenes": {}, "custom_scene": 4, "hotkeys": [], "stream_dest": 1,
         "stream_extra": [1, null, {}], "replay_secs": "x", "transition_ms": null, "unknown": {"a": 1},
         "show_self": true}
        """)
        var expected = RecorderSettings()
        expected.showSelf = true
        XCTAssertEqual(l.settings, expected)
        XCTAssertEqual(l.live, LegacySettings.Live())
    }

    func testMicFilters() throws {
        let l = try read("""
        {"mic_filters": {"low_cut": true, "low_cut_hz": 120, "denoise": true, "gate": true, "gate_db": -40,
          "eq": true, "eq_low_db": 1, "eq_mid_db": 2, "eq_high_db": 3, "deess": true, "deess_db": -25,
          "compressor": true, "comp_threshold_db": -18, "comp_ratio": 4, "comp_makeup_db": 5, "level": true}}
        """)
        var m = MicFilterSettings()
        m.lowCut = true; m.lowCutHz = 120
        m.gate = true; m.gateDB = -40
        m.eq = true; m.eqLowDB = 1; m.eqMidDB = 2; m.eqHighDB = 3
        m.deess = true; m.deessDB = -25
        m.compressor = true; m.compThresholdDB = -18; m.compRatio = 4; m.compMakeupDB = 5
        m.level = true
        XCTAssertEqual(l.settings.micFilters, m)
        XCTAssertEqual(l.notCarried, ["Noise suppression on the microphone"])
    }

    func testLook() throws {
        let look = try read("""
        {"scene": "presenter", "canvas": "1:1", "canvas_before": null, "cursor": false, "clicks": true,
         "transition": "fade", "transition_ms": 900,
         "background": {"top": [1, 2, 3], "bottom": [4, 5, 6], "inset": 0.1, "image": "/a.png", "blur": 0.02},
         "pip_size": 0.3, "pip_place": {"corner": "top-left"}, "pip_shape": "circle", "pip_roundness": 0.5,
         "pip_border": 4, "pip_border_color": [9, 8, 7], "pip_shadow": false, "mirror": false,
         "camera_effects": {"brightness": 0.1, "contrast": 1.2, "saturation": 0.5,
           "chroma_key": {"color": [0, 0, 255], "similarity": 0.3, "smoothness": 0.2, "spill": 0.4}}}
        """).settings.look
        XCTAssertEqual(look.scene, .presenter)
        XCTAssertEqual(look.canvas, .square)
        XCTAssertTrue(look.canvasChosen)
        XCTAssertFalse(look.cursor.visible)
        XCTAssertTrue(look.cursor.clickRipple)
        XCTAssertEqual(look.transition, .fade)
        XCTAssertEqual(look.transitionSeconds, 0.9, accuracy: 1e-9)
        XCTAssertEqual(look.background, Background(top: RGB(1, 2, 3), bottom: RGB(4, 5, 6), inset: 0.1, imagePath: "/a.png", blur: 0.02))
        XCTAssertEqual(look.pip.size, 0.3)
        XCTAssertEqual(look.pip.place, .corner(.topLeft))
        XCTAssertEqual(look.pip.shape, .circle)
        XCTAssertEqual(look.pip.border, 4)
        XCTAssertEqual(look.pip.borderColor, RGB(9, 8, 7))
        XCTAssertEqual(look.pip.shadow, 0)
        XCTAssertFalse(look.pip.mirror)
        XCTAssertTrue(look.pip.effects.chromaKey)
        XCTAssertEqual(look.pip.effects.keyColor, RGB(0, 0, 255))
        XCTAssertEqual(look.pip.effects.spill, 0.4)
        XCTAssertEqual(look.pip.effects.contrast, 1.2)
    }

    /// A shape the Vertical scene picked for itself still goes away with it.
    func testCanvasChosenByTheScene() throws {
        var look = try read(#"{"scene": "vertical", "canvas": "9:16", "canvas_before": "source"}"#).settings.look
        XCTAssertFalse(look.canvasChosen)
        look.choose(SceneTemplate.screen)
        XCTAssertEqual(look.canvas, .source)
        XCTAssertEqual(try read(#"{"pip_place": {"at": [0.2, 0.7]}}"#).settings.look.pip.place, .at(x: 0.2, y: 0.7))
    }

    private let sceneJSON = """
    {"custom_scenes": ["broken", {"name": "Talk", "background": {"top": [1, 1, 1], "bottom": [2, 2, 2]}, "layers": [
      {"content": {"image": "/logo.png"}, "rect": [0.8, 0.1, 0.1, 0.1]},
      {"content": "screen", "rect": [0.1, 0.1, 0.6, 0.6], "fit": "cover", "style": {"shape": "rounded", "roundness": 0.1, "shadow": true}},
      {"content": "camera", "rect": [0.7, 0.6, 0.25, 0.3], "mirror": false, "style": {"shape": "circle", "border": 3, "border_color": [5, 5, 5]}},
      {"content": {"text": {"text": "Hi", "color": [255, 0, 0], "background": [10, 20, 30, 51]}}, "rect": [0, 0.8, 0.5, 0.1]},
      {"content": {"media": {"path": "/loop.mp4", "looped": true}}, "rect": [0, 0, 0.2, 0.2], "visible": false},
      {"content": {"webcam": {"id": "c2", "name": "Side"}}, "rect": [0, 0, 0.2, 0.2]},
      {"content": {"browser": {"url": "https://example.com"}}, "rect": [0, 0, 0.2, 0.2]},
      {"content": {"display": 2}, "rect": [0, 0, 0.2, 0.2]},
      {"content": {"display": 5}, "rect": [0, 0, 0.2, 0.2]}
    ]}], "custom_scene": 1}
    """

    func testCustomScene() throws {
        let l = try read(sceneJSON)
        XCTAssertEqual(l.settings.scenes.map(\.name), ["Talk"])
        let look = try XCTUnwrap(l.settings.scenes.first).look
        let a = try XCTUnwrap(look.arrangement)
        XCTAssertEqual(a.screen, Rect(x: 0.1, y: 0.1, w: 0.6, h: 0.6))
        XCTAssertEqual(a.camera, Rect(x: 0.7, y: 0.6, w: 0.25, h: 0.3))
        XCTAssertTrue(a.cameraOnTop)
        XCTAssertTrue(a.screenFills)
        XCTAssertEqual(look.background.top, RGB(1, 1, 1))
        XCTAssertEqual(look.background.shadow, 0.6)
        XCTAssertEqual(look.background.corner, 0.03, accuracy: 1e-9)
        XCTAssertEqual(look.pip.shape, .circle)
        XCTAssertEqual(look.pip.border, 3)
        XCTAssertEqual(look.pip.shadow, 0)
        XCTAssertFalse(look.pip.mirror)
        XCTAssertEqual(look.overlays.map(\.kind), [
            .image(path: "/logo.png"), .color(RGB(10, 20, 30)), .text("Hi", color: RGB(255, 0, 0)),
            .video(path: "/loop.mp4"), .camera(id: "c2", name: "Side"), .web(url: "https://example.com"),
            .display(id: 42, name: "Display 2"),
        ])
        XCTAssertEqual(look.overlays.map(\.hidden), [true, false, false, true, false, false, false],
                       "what was behind the screen must not cover it, and hidden stays hidden")
        XCTAssertEqual(look.overlays[1].opacity, 0.2, accuracy: 1e-9)
        // The active scene is found by its place in the file, past the broken one.
        XCTAssertFalse(l.settings.look.sceneDiffers(look))
        XCTAssertEqual(l.notCarried.count, 3, "the broken scene, the layer behind the screen, the missing display")
    }

    /// A picture as big as the frame behind everything is the background.
    func testFullFrameLayerBehindTheScreenIsTheBackground() throws {
        let look = try XCTUnwrap(try read("""
        {"custom_scenes": [{"name": "A", "layers": [
          {"content": {"image": "/wall.jpg"}, "rect": [0, 0, 1, 1]},
          {"content": "camera", "rect": [0, 0, 0.5, 0.5]},
          {"content": "screen", "rect": [0.1, 0.1, 0.8, 0.8]}]}]}
        """).settings.scenes.first).look
        XCTAssertEqual(look.background.imagePath, "/wall.jpg")
        XCTAssertEqual(look.overlays, [])
        XCTAssertEqual(look.arrangement?.cameraOnTop, false)
    }

    func testHotkeys() throws {
        // ⌃⌥F for recording, none for the replay, ⌘F13 for the stream.
        let k = try read("""
        {"hotkeys": {"record": {"key": 3, "mods": 6144}, "save-replay": null, "stream": {"key": 105, "mods": 256},
         "next-scene": {"key": 7, "mods": 512}, "prev-scene": {"key": -1, "mods": 256}, "transition": {"key": 5, "mods": 768}}}
        """).settings.hotkeys
        XCTAssertEqual(k.record, Hotkey(keyCode: 3, option: true, control: true))
        XCTAssertNil(k.saveReplay)
        XCTAssertEqual(k.stream?.label, "⌘F13")
        XCTAssertNil(k.nextScene, "shift alone would steal typing")
        XCTAssertNil(k.previousScene)
        XCTAssertEqual(k.studioGo, Hotkey(keyCode: 5, command: true, shift: true))
        XCTAssertEqual(k.pause, Hotkeys().pause)
        // The file leaves out shortcuts still at their default.
        XCTAssertEqual(try read(#"{"hotkeys": {}}"#).settings.hotkeys.saveReplay?.label, "⇧⌘S")
    }

    /// ⇧⌘P is Pause by default here only: a shortcut chosen there keeps it.
    func testChosenShortcutBeatsTheNewDefault() throws {
        let k = try read(#"{"hotkeys": {"stream": {"key": 35, "mods": 768}}}"#).settings.hotkeys
        XCTAssertEqual(k.stream?.label, "⇧⌘P")
        XCTAssertNil(k.pause)
        XCTAssertFalse(k.hasConflict)
    }

    func testStreaming() throws {
        let l = try read("""
        {"stream_dest": "youtube", "stream_extra": [
          {"dest": "twitch", "enabled": true, "own_encode": true},
          {"dest": "custom", "custom_url": " srt://host:9000 ", "enabled": false},
          {"dest": "custom", "custom_url": "https://whip.example.com/x"},
          {"dest": "youtube"}],
         "live_resolution": "1440p", "stream_bitrate_auto": true, "stream_bitrate_kbps": 9000, "keyframe_secs": 3.6,
         "stream_audio_kbps": 160, "stream_codec": "hevc", "stream_cbr": false, "replay_enabled": true, "replay_secs": 45}
        """)
        XCTAssertEqual(l.live.url, "rtmps://a.rtmps.youtube.com:443/live2")
        XCTAssertEqual(l.live.extras.map(\.url), ["rtmps://live.twitch.tv:443/app", "srt://host:9000"])
        XCTAssertEqual(l.live.extras.map(\.enabled), [true, false])
        XCTAssertEqual(l.live.kbps, 6000, "Twitch takes no more")
        XCTAssertEqual(l.live.longSide, 1920, "Twitch takes no more")
        XCTAssertEqual(l.live.keyframeSeconds, 4)
        XCTAssertEqual(l.live.audioKbps, 192)
        XCTAssertTrue(l.live.replayOn)
        XCTAssertEqual(l.live.replaySeconds, 30)
        XCTAssertEqual(l.notCarried.count, 4)
        XCTAssertTrue(l.notCarried.contains { $0.contains("whip.example.com") })
        XCTAssertFalse(l.notCarried.contains { $0.contains("/x") }, "an address can hold a token: name the host only")
    }

    func testBitrateByHand() throws {
        let l = try read(#"{"stream_dest": "custom", "stream_custom_url": "rtmp://me/live", "stream_bitrate_auto": false, "stream_bitrate_kbps": 9000, "live_resolution": "1080p"}"#)
        XCTAssertEqual(l.live.url, "rtmp://me/live")
        XCTAssertEqual(l.live.kbps, 9000)
    }

    func testKeychainAccount() {
        XCTAssertEqual(LegacySettings.account(for: " rtmp://live.twitch.tv/app/ "), "rtmp://live.twitch.tv/app")
    }

    // MARK: This app's own settings

    /// One unreadable scene used to lose every scene, and the next save made that permanent.
    func testOneBadSceneKeepsTheOthers() throws {
        var s = RecorderSettings()
        s.scenes = [SavedScene(name: "A", look: Look()), SavedScene(name: "B", look: Look())]
        s.look.overlays = [.newText(), .newColor()]
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(s)) as? [String: Any])
        var scenes = try XCTUnwrap(json["scenes"] as? [Any])
        scenes[0] = ["name": "broken", "look": 3] as [String: Any]
        json["scenes"] = scenes
        var look = try XCTUnwrap(json["look"] as? [String: Any])
        var overlays = try XCTUnwrap(look["overlays"] as? [Any])
        overlays[0] = "broken"
        look["overlays"] = overlays
        json["look"] = look
        let back = try JSONDecoder().decode(RecorderSettings.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(back.scenes, [s.scenes[1]])
        XCTAssertEqual(back.look.overlays, [s.look.overlays[1]])
    }

    func testRestoredSettings() {
        var s = RecorderSettings()
        s.windowID = 99
        s.region = CaptureRegion(x: 0, y: 0, width: 4, height: 900)
        s.outputFolder = ""
        s.fps = 1000
        let r = s.restored
        XCTAssertNil(r.windowID, "window numbers mean nothing after a relaunch")
        XCTAssertNil(r.region)
        XCTAssertNil(r.outputFolder)
        XCTAssertEqual(r.fps, 120)
    }

    func testDestinationListSkipsBadItems() {
        let json = #"[{"url": "rtmp://a"}, {"enabled": true}, 4, {"url": "srt://b:1", "enabled": false}]"#
        let list = StreamDestination.list(from: Data(json.utf8))
        XCTAssertEqual(list.map(\.url), ["rtmp://a", "srt://b:1"])
        XCTAssertEqual(list.map(\.enabled), [true, false])
    }
}
