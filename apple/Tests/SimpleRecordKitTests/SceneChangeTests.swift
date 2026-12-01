import XCTest
@testable import SimpleRecordKit

final class SceneChangeTests: XCTestCase {
    private func project() -> EditProject {
        let info = RecordingInfo(fps: 60, duration: 10, screenWidth: 1920, screenHeight: 1080,
                                 cameraWidth: 1280, cameraHeight: 720)
        var look = Look()
        look.scene = .screenCam
        var p = EditProject(name: "t", recording: info, look: look)
        p.sceneChanges = [SceneChange(time: 4, scene: .cam, pip: look.pip)]
        return p
    }

    func testLookFollowsSwitches() {
        let p = project()
        XCTAssertEqual(p.look(at: 3.9).scene, .screenCam)
        XCTAssertEqual(p.look(at: 4).scene, .cam)
        XCTAssertEqual(p.look(at: 9).scene, .cam)
    }

    func testSwitchGlidesThenSettles() {
        let p = project()
        let before = p.frame(at: 3.9, width: 1920, height: 1080)
        let mid = p.frame(at: 4 + sceneTransition / 2, width: 1920, height: 1080)
        let after = p.frame(at: 4 + sceneTransition, width: 1920, height: 1080)
        let target = p.look(at: 5).frame(w: 1920, h: 1080, screenAspect: 16.0 / 9, camAspect: 16.0 / 9, hasCamera: true)
        XCTAssertEqual(after, target)
        XCTAssertNotEqual(mid, before)
        XCTAssertNotEqual(mid, after)
    }

    func testOldProjectsDecodeWithoutSwitches() throws {
        var p = project()
        p.sceneChanges = []
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(p)) as! [String: Any]
        json.removeValue(forKey: "sceneChanges")
        let back = try JSONDecoder().decode(EditProject.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(back.sceneChanges, [])
    }
}

final class CaptureRegionTests: XCTestCase {
    func testClampsInsideDisplay() {
        let r = CaptureRegion(x: -20, y: 100, width: 300, height: 5000).clamped(toWidth: 1512, height: 982)
        XCTAssertEqual(r, CaptureRegion(x: 0, y: 100, width: 280, height: 882))
    }

    func testRejectsTinyRegions() {
        XCTAssertNil(CaptureRegion(x: 10, y: 10, width: 20, height: 400).clamped(toWidth: 1512, height: 982))
    }
}

final class OverlayTests: XCTestCase {
    func testOverlaysDrawOnTopInOrder() {
        var look = Look()
        look.scene = .screen
        var hidden = OverlayLayer.newColor()
        hidden.hidden = true
        look.overlays = [.newText(), hidden, .newImage("/tmp/logo.png")]
        let f = look.frame(w: 1920, h: 1080, screenAspect: 16.0 / 9, camAspect: 16.0 / 9, hasCamera: false)
        XCTAssertEqual(f.layers.first?.content, .screen)
        XCTAssertEqual(f.layers.count, 3)
        XCTAssertEqual(f.layers.last?.content, .image(path: "/tmp/logo.png"))
        XCTAssertEqual(f.layers[1].rect.y, 0.82 * 1080, accuracy: 0.001)
    }

    func testNormalizedKeepsLayerReachable() {
        var l = OverlayLayer.newText()
        l.x = 5; l.width = 9; l.opacity = -1
        let n = l.normalized
        XCTAssertEqual(n.width, 1)
        XCTAssertLessThanOrEqual(n.x, 0.98)
        XCTAssertEqual(n.opacity, 0)
    }
}

final class CameraCropTests: XCTestCase {
    func testCameraCropIgnoresPointerFocus() {
        let cam = Placed(key: "camera", content: .camera, rect: Rect(x: 0, y: 0, w: 200, h: 200), fit: .cover)
        let a = cam.visibleSource(cam.rect, sourceAspect: 16.0 / 9, focus: Point(0.05, 0.5))
        let b = cam.visibleSource(cam.rect, sourceAspect: 16.0 / 9, focus: Point(0.95, 0.5))
        XCTAssertEqual(a, b)
        XCTAssertEqual(a.x + a.w / 2, 0.5, accuracy: 1e-9)
    }
}

final class EdgePinTests: XCTestCase {
    func testPinnedToEdgesIsCentredAndFlush() {
        var pip = PipSpec()
        pip.place = .edge(.top)
        let top = pip.rect(w: 1920, h: 1080, camAspect: 16.0 / 9)
        XCTAssertEqual(top.y, 0)
        XCTAssertEqual(top.midX, 960, accuracy: 1)
        pip.place = .edge(.bottom)
        let bottom = pip.rect(w: 1920, h: 1080, camAspect: 16.0 / 9)
        XCTAssertEqual(bottom.y + bottom.h, 1080, accuracy: 0.5)
    }

    func testSnapsToEdgeOnlyOnLandscape() {
        var pip = PipSpec()
        pip.place = .at(x: 0.5, y: 0.9)
        XCTAssertEqual(pip.snapEdge(w: 1920, h: 1080, camAspect: 16.0 / 9, radius: 0.08), .bottom)
        XCTAssertNil(pip.snapEdge(w: 1080, h: 1920, camAspect: 16.0 / 9, radius: 0.08))
    }
}

final class NoiseGateTests: XCTestCase {
    func testQuietsSilenceButPassesVoice() {
        var gate = NoiseGate(sampleRate: 48000)
        var hiss = (0..<48000).map { i in Float(i % 2 == 0 ? 0.001 : -0.001) }
        gate.process(&hiss)
        XCTAssertLessThan(abs(hiss.last!), 0.0002, "room tone pulled down about 24 dB")
        var voice = (0..<4800).map { i in Float(sin(Double(i) * 0.05) * 0.3) }
        gate.process(&voice)
        let peak = voice.suffix(2400).map(abs).max()!
        XCTAssertGreaterThan(peak, 0.28, "speech passes at full level")
    }
}

final class ExtrasTests: XCTestCase {
    func testCaptionLinesBreakAtPausesAndSentences() {
        let words = [TimedWord("Hello", start: 0, end: 0.3), TimedWord("there.", start: 0.35, end: 0.7),
                     TimedWord("This", start: 0.8, end: 1.0), TimedWord("is", start: 1.05, end: 1.2),
                     TimedWord("after", start: 3.0, end: 3.3), TimedWord("a", start: 3.35, end: 3.4),
                     TimedWord("pause", start: 3.45, end: 3.8)]
        let lines = Caption.lines(from: words)
        XCTAssertEqual(lines.map(\.text), ["Hello there.", "This is", "after a pause"])
        XCTAssertLessThanOrEqual(lines[0].end, lines[1].start)
    }

    func testCaptionAppearsInFrameOnlyWhileShown() {
        let info = RecordingInfo(fps: 60, duration: 10, screenWidth: 1920, screenHeight: 1080)
        var p = EditProject(name: "t", recording: info, look: Look())
        p.captions = [Caption(start: 1, end: 2, text: "Hi")]
        XCTAssertEqual(p.caption(at: 1.5)?.text, "Hi")
        XCTAssertNil(p.caption(at: 2.5))
        p.captionStyle.show = false
        XCTAssertNil(p.caption(at: 1.5))
    }

    func testBlurRegionStaysOnScreen() {
        var b = BlurRegion(start: 2, end: 1, x: 0.9, y: -1, width: 0.3, height: 0.2)
        b = b.normalized
        XCTAssertEqual(b.x + b.width, 1, accuracy: 1e-9)
        XCTAssertEqual(b.y, 0)
        XCTAssertGreaterThan(b.end, b.start)
    }

    func testOldCameraEffectsDecode() throws {
        let json = #"{"chromaKey":true,"keyColor":{"r":0,"g":0,"b":255}}"#.data(using: .utf8)!
        let e = try JSONDecoder().decode(CameraEffects.self, from: json)
        XCTAssertTrue(e.chromaKey)
        XCTAssertFalse(e.removeBackground)
    }
}

final class AnnounceTests: XCTestCase {
    func testSlidesInHoldsAndSlidesOut() {
        let at = { (t: Double) in Announcement.progress(start: 10, hideAt: nil, secs: 2, t: t) }
        XCTAssertEqual(at(9), 0)
        XCTAssertEqual(at(10 + announceAnimation / 2)!, 0.5, accuracy: 1e-9)
        XCTAssertEqual(at(11), 1)
        XCTAssertNil(at(12 + announceAnimation))
    }

    func testStaysUntilHidden() {
        XCTAssertEqual(Announcement.progress(start: 0, hideAt: nil, secs: nil, t: 3600), 1)
        XCTAssertNil(Announcement.progress(start: 0, hideAt: 5, secs: nil, t: 5 + announceAnimation))
        XCTAssertNil(Announcement.progress(start: 0, hideAt: 9, secs: 2, t: 2 + announceAnimation))
    }

    func testClockAndLayers() {
        XCTAssertEqual(Announcement.clock(4.2), "0:05")
        XCTAssertEqual(Announcement.clock(720), "12:00")
        var a = Announcement()
        a.title = "New video is out now"
        a.subtitle = "Link below"
        for style in AnnounceStyle.allCases {
            a.style = style
            let layers = a.layers(w: 1920, h: 1080, p: 1, remaining: nil)
            XCTAssertEqual(layers.filter { if case .text = $0.content { true } else { false } }.count, 2)
            for l in layers {
                XCTAssertGreaterThanOrEqual(l.rect.x, -0.5)
                XCTAssertLessThanOrEqual(l.rect.x + l.rect.w, 1920.5)
            }
        }
        XCTAssertTrue(a.layers(w: 1920, h: 1080, p: 0, remaining: nil).isEmpty)
    }

    func testRecordedAnnouncementPlaysInEdit() {
        let info = RecordingInfo(fps: 60, duration: 10, screenWidth: 1920, screenHeight: 1080)
        var p = EditProject(name: "t", recording: info, look: Look())
        var a = Announcement()
        a.title = "Hi"
        p.announcements = [ShownAnnouncement(announcement: a, start: 2, hideAt: 4)]
        XCTAssertFalse(p.announcements[0].layers(at: 3, w: 1920, h: 1080).isEmpty)
        XCTAssertTrue(p.announcements[0].layers(at: 6, w: 1920, h: 1080).isEmpty)
    }
}

final class VideoLayerTests: XCTestCase {
    func testVideoPathsAreUniqueAndSkipHidden() {
        var hidden = OverlayLayer.newVideo("/b.mov")
        hidden.hidden = true
        let paths = OverlayLayer.videoPaths([.newVideo("/a.mov"), .newText(), .newVideo("/a.mov"), hidden])
        XCTAssertEqual(paths, ["/a.mov"])
    }

    func testVideoLayerIsPlacedAsVideoContent() {
        var look = Look()
        look.scene = .screen
        look.overlays = [.newVideo("/a.mov")]
        let f = look.frame(w: 1920, h: 1080, screenAspect: 16.0 / 9, camAspect: 16.0 / 9, hasCamera: false)
        XCTAssertEqual(f.layers.last?.content, .video(path: "/a.mov"))
        XCTAssertEqual(f.layers.last?.fit, .contain)
    }
}

final class FeedAndCutoutTests: XCTestCase {
    func testFeedLayersUseKeys() {
        let layers: [OverlayLayer] = [.newCamera(id: "abc", name: "Desk Cam"), .newDisplay(id: 7, name: "LG"),
                                      .newCamera(id: "abc", name: "Desk Cam")]
        XCTAssertEqual(OverlayLayer.feedKeys(layers), ["camera:abc", "display:7"])
        var look = Look()
        look.scene = .screen
        look.overlays = layers
        let f = look.frame(w: 1920, h: 1080, screenAspect: 16.0 / 9, camAspect: 16.0 / 9, hasCamera: false)
        XCTAssertTrue(f.layers.contains { $0.content == .feed("display:7") })
    }

    func testCutOutCameraHasNoFrameOrShadow() {
        var look = Look()
        look.scene = .screenCam
        look.pip.effects.removeBackground = true
        let f = look.frame(w: 1920, h: 1080, screenAspect: 16.0 / 9, camAspect: 16.0 / 9, hasCamera: true)
        let cam = f.layers.first { $0.content == .camera }!
        XCTAssertEqual(cam.style.shadow, 0)
        XCTAssertEqual(cam.style.shape, .rect)
    }
}

final class WebLayerTests: XCTestCase {
    func testWebLayerIsAFeed() {
        let l = OverlayLayer.newWeb("https://example.com/chat")
        XCTAssertEqual(l.feedKey, "web:https://example.com/chat")
        XCTAssertEqual(l.label, "example.com")
    }
}

final class ReplayRingTests: XCTestCase {
    func testKeepsSecondsFromAKeyframe() {
        var ring = ReplayRing<Int, Int>(seconds: 4)
        ring.add(video: -1, RingTiming(pts: -0.5, key: false, size: 10)) // before any keyframe: dropped
        for i in 0..<300 {
            let t = Double(i) / 30
            ring.add(video: i, RingTiming(pts: t, key: i % 60 == 0, size: 100))
            ring.add(audio: i, RingTiming(pts: t, size: 10))
        }
        XCTAssertTrue(ring.video.first!.0.key)
        XCTAssertGreaterThanOrEqual(ring.span, 4)
        XCTAssertLessThan(ring.span, 6.1)
        XCTAssertGreaterThanOrEqual(ring.audio.first!.0.pts, ring.video.first!.0.pts - 0.05)
        XCTAssertEqual(ring.bytes, ring.video.count * 100 + ring.audio.count * 10)
    }
}

final class RTMPTests: XCTestCase {
    func testAMFRoundTrip() {
        let values: [AMF] = [.string("connect"), .number(1), .object([("app", .string("live")), ("n", .number(2.5)),
                             ("list", .array([.string("avc1")]))]), .null, .bool(true), .ecma([("a", .undefined)])]
        XCTAssertEqual(AMF.all(AMF.command(values)), values)
    }

    func testURLs() {
        let u = RTMPURL("rtmp://live.twitch.tv/app")!
        XCTAssertEqual(u.host, "live.twitch.tv")
        XCTAssertEqual(u.port, 1935)
        XCTAssertEqual(u.app, "app")
        XCTAssertEqual(u.tcURL, "rtmp://live.twitch.tv/app")
        let s = RTMPURL("rtmps://a.rtmp.youtube.com:443/live2/")!
        XCTAssertTrue(s.tls)
        XCTAssertEqual(s.app, "live2")
        XCTAssertNil(RTMPURL("http://x"))
        XCTAssertNil(RTMPURL("rtmp:///app"))
    }

    func testChunkingRoundTrips() {
        let payload = (0..<10_000).map { UInt8($0 % 251) }
        let bytes = RTMPChunk.message(csid: 6, type: 9, streamID: 1, ts: 0x1234567, payload: payload, chunkSize: 128)
        var r = RTMPChunkReader()
        let msgs = r.feed(Array(bytes[..<500])) + r.feed(Array(bytes[500...]))
        XCTAssertEqual(msgs, [RTMPMessage(type: 9, streamID: 1, payload: payload)])
    }

    func testFLVBodies() {
        XCTAssertEqual(FLV.video(key: true, data: [9]), [0x17, 1, 0, 0, 0, 9])
        XCTAssertEqual(FLV.audioHeader(), [0xAF, 0, 0x11, 0x90])
    }
}

final class TSTests: XCTestCase {
    func testCRCOfKnownPAT() {
        XCTAssertEqual(TS.crc32([0x00, 0xB0, 0x0D, 0x00, 0x01, 0xC1, 0x00, 0x00, 0x00, 0x01, 0xF0, 0x00]), 0x2AB104B2)
    }

    func testPacketsAreWellFormed() {
        var m = TS.Muxer()
        var out: [UInt8] = []
        for (size, key) in [(10, true), (183, false), (184, false), (5000, false), (1, true)] {
            m.video(pts: 90_000, key: key, (0..<size).map { UInt8($0 & 0xff) }, &out)
        }
        m.audio(pts: 90_000, [UInt8](repeating: 0, count: 300), &out)
        XCTAssertEqual(out.count % TS.packet, 0)
        var cc: [UInt16: UInt8] = [:]
        for i in stride(from: 0, to: out.count, by: TS.packet) {
            let p = out[i..<(i + TS.packet)]
            XCTAssertEqual(p[i], 0x47)
            let pid = UInt16(p[i + 1] & 0x1F) << 8 | UInt16(p[i + 2])
            let c = p[i + 3] & 0x0F
            if let prev = cc[pid] { XCTAssertEqual(c, (prev + 1) & 0x0F) }
            cc[pid] = c
            if p[i + 3] & 0x20 != 0 { XCTAssertLessThanOrEqual(Int(p[i + 4]), 183) }
        }
    }

    func testPESTimestampsAndAnnexB() {
        let t: UInt64 = 0x1_2345_6789
        let b = TS.pesTimestamp(2, t).map(UInt64.init)
        let back = ((b[0] >> 1) & 7) << 30 | b[1] << 22 | (b[2] >> 1) << 15 | b[3] << 7 | b[4] >> 1
        XCTAssertEqual(back, t)
        let a = TS.annexB([0, 0, 0, 2, 0x65, 0xAA, 0, 0, 0, 1, 0x06], key: true, paramSets: [[0x67, 1], [0x68, 2]])
        XCTAssertEqual(a, [0, 0, 0, 1, 0x09, 0xF0, 0, 0, 0, 1, 0x67, 1, 0, 0, 0, 1, 0x68, 2, 0, 0, 0, 1, 0x65, 0xAA, 0, 0, 0, 1, 0x06])
        let h = TS.adts(100)
        XCTAssertEqual(Int(h[3] & 3) << 11 | Int(h[4]) << 3 | Int(h[5] >> 5), 107)
    }
}

final class SRTTests: XCTestCase {
    func testURLs() throws {
        let u = try SRTURL.parse("srt://example.com:9000?streamid=publish/live&latency=120").get()
        XCTAssertEqual(u.host, "example.com")
        XCTAssertEqual(u.port, 9000)
        XCTAssertEqual(u.streamID, "publish/live")
        XCTAssertEqual(u.latencyMs, 120)
        XCTAssertEqual(try SRTURL.parse("srt://[::1]:1234", key: "k").get().streamID, "k")
        XCTAssertEqual(SRTURL.parse("srt://host"), .failure(.noPort))
        if case .success = SRTURL.parse("srt://h:1?passphrase=short") { XCTFail() }
    }

    func testSequenceNumbersWrap() {
        XCTAssertEqual(SRT.seqDiff(5, 3), 2)
        XCTAssertEqual(SRT.seqDiff(1, SRT.seqMask), 2)
        XCTAssertEqual(SRT.seqDiff(SRT.seqMask, 1), -2)
    }

    func testStreamIDWordOrderAndHandshake() {
        XCTAssertEqual(SRT.sidBytes("abcde"), [0x64, 0x63, 0x62, 0x61, 0, 0, 0, 0x65])
        let h = SRTHandshake(version: 5, enc: 2, ext: 7, isn: 123, kind: SRT.hsConclusion, socket: 9, cookie: 77,
                             exts: [.init(SRT.extSID, SRT.sidBytes("x"))])
        XCTAssertEqual(SRTHandshake.decode(h.encode()), h)
    }
}

final class DeviceFrameTests: XCTestCase {
    func testFramesWrapTheScreenInside() {
        for device in DeviceFrame.allCases where device != .none {
            var look = Look()
            look.scene = .screen
            look.background.inset = 0.06
            let plain = look.frame(w: 1920, h: 1080, screenAspect: 16.0 / 10, camAspect: 16.0 / 9, hasCamera: false)
            look.device = device
            let f = look.frame(w: 1920, h: 1080, screenAspect: 16.0 / 10, camAspect: 16.0 / 9, hasCamera: false)
            let before = plain.screenLayer!.rect, after = f.screenLayer!.rect
            XCTAssertGreaterThan(f.layers.count, plain.layers.count, "\(device)")
            XCTAssertGreaterThanOrEqual(after.y, before.y - 0.5, "\(device)")
            XCTAssertLessThanOrEqual(after.y + after.h, before.y + before.h + 0.5, "\(device)")
            // Chrome sits behind the screen, buttons above it.
            let si = f.layers.firstIndex { $0.content == .screen }!
            XCTAssertTrue(f.layers[..<si].allSatisfy { $0.key.hasPrefix("device-") || $0.key == "screen" })
        }
    }
}

final class MicFilterTests: XCTestCase {
    func testLowCutRemovesRumbleAndCompressorEvensLevel() {
        var f = MicFilters(sampleRate: 48000)
        // 30 Hz rumble at a voice-like level: mostly removed.
        var rumble = (0..<48000).map { Float(sin(Double($0) * 2 * .pi * 30 / 48000) * 0.3) }
        f.process(&rumble)
        XCTAssertLessThan(rumble.suffix(4800).map(abs).max()!, 0.15)
        // A loud and a quiet 1 kHz tone end up closer together.
        var a = MicFilters(sampleRate: 48000), b = MicFilters(sampleRate: 48000)
        var loud = (0..<9600).map { Float(sin(Double($0) * 2 * .pi * 1000 / 48000) * 0.8) }
        var quiet = (0..<9600).map { Float(sin(Double($0) * 2 * .pi * 1000 / 48000) * 0.1) }
        a.process(&loud); b.process(&quiet)
        let ratioIn: Float = 8
        let ratioOut = loud.suffix(4800).map(abs).max()! / quiet.suffix(4800).map(abs).max()!
        XCTAssertLessThan(ratioOut, ratioIn / 2)
        XCTAssertLessThanOrEqual(loud.suffix(4800).map(abs).max()!, 1)
    }

    private func tone(_ hz: Double, _ amp: Double, _ n: Int = 24000) -> [Float] {
        (0..<n).map { Float(sin(Double($0) * 2 * .pi * hz / 48000) * amp) }
    }
    private func peak(_ s: [Float]) -> Float { s.suffix(4800).map(abs).max()! }

    func testEQBoostsPresence() {
        var s = MicFilterSettings()
        s.eq = true
        s.eqMidDB = 6
        var f = MicFilters(sampleRate: 48000, settings: s)
        var x = tone(3500, 0.1)
        f.process(&x)
        XCTAssertEqual(Double(peak(x)), 0.2, accuracy: 0.02) // +6 dB at the band's centre
        var low = tone(100, 0.1)
        var g = MicFilters(sampleRate: 48000, settings: s)
        g.process(&low)
        XCTAssertEqual(Double(peak(low)), 0.1, accuracy: 0.01) // far from it: unchanged
    }

    func testDeEsserTurnsDownOnlyLoudSibilance() {
        var s = MicFilterSettings()
        s.deess = true
        s.deessDB = -30
        var a = MicFilters(sampleRate: 48000, settings: s)
        var hiss = tone(6500, 0.5)
        a.process(&hiss)
        XCTAssertLessThan(peak(hiss), 0.25)
        var b = MicFilters(sampleRate: 48000, settings: s)
        var voice = tone(300, 0.5)
        b.process(&voice)
        XCTAssertGreaterThan(peak(voice), 0.45)
    }

    func testAutoLevelRaisesQuietSpeechAndNeverClips() {
        var s = MicFilterSettings()
        s.level = true
        var f = MicFilters(sampleRate: 48000, settings: s)
        var quiet = tone(440, 0.03, 48000 * 8)
        f.process(&quiet)
        XCTAssertGreaterThan(peak(quiet), 0.03 * 4) // more than 12 dB up after 8 s
        var g = MicFilters(sampleRate: 48000, settings: s)
        var hot = tone(440, 1.5, 48000)
        g.process(&hot)
        XCTAssertLessThanOrEqual(hot.map(abs).max()!, Leveler.ceiling + 0.001)
        XCTAssertEqual(f.latency, 0.005, accuracy: 0.0001)
    }

    func testMuteSilencesAndStereoIsLinked() {
        var f = MicFilters(sampleRate: 48000, settings: MicFilterSettings())
        f.muted = true
        var l = tone(440, 0.5, 1000), r = tone(440, 0.5, 1000)
        l.withUnsafeMutableBufferPointer { lp in r.withUnsafeMutableBufferPointer { rp in f.process(lp, rp) } }
        XCTAssertEqual(l.map(abs).max()!, 0)
        XCTAssertEqual(r.map(abs).max()!, 0)
        // A loud left channel turns the quiet right one down too (one gain).
        var c = MicFilterSettings()
        c.compressor = true
        c.compMakeupDB = 0
        var g = MicFilters(sampleRate: 48000, settings: c)
        var left = tone(440, 0.9), right = tone(440, 0.05)
        left.withUnsafeMutableBufferPointer { lp in right.withUnsafeMutableBufferPointer { rp in g.process(lp, rp) } }
        XCTAssertLessThan(peak(right), 0.05 * 0.5)
    }

    func testSettingsRoundTripAndClamp() throws {
        var s = MicFilterSettings.clean
        s.eqHighDB = 40
        let back = try JSONDecoder().decode(MicFilterSettings.self, from: JSONEncoder().encode(s))
        XCTAssertEqual(back, s)
        XCTAssertEqual(s.normalized.eqHighDB, 12)
        XCTAssertEqual(try JSONDecoder().decode(MicFilterSettings.self, from: Data("{}".utf8)), MicFilterSettings())
    }
}

final class AppAudioTests: XCTestCase {
    func testHelpersCountAsTheirApp() {
        let only = AppAudio(mode: .only, bundleIDs: ["com.google.Chrome"])
        XCTAssertTrue(only.hears("com.google.Chrome"))
        XCTAssertTrue(only.hears("com.google.Chrome.helper"))
        XCTAssertFalse(only.hears("com.google.ChromeCanary"))
        XCTAssertFalse(only.hears("com.apple.Music"))
        let except = AppAudio(mode: .except, bundleIDs: ["com.apple.Music"])
        XCTAssertFalse(except.hears("com.apple.Music"))
        XCTAssertTrue(except.hears("com.google.Chrome"))
        XCTAssertTrue(AppAudio(mode: .except).isAll)
        XCTAssertFalse(AppAudio(mode: .only).isAll)
    }
}

final class QualityTests: XCTestCase {
    func testQualityScalesTheScreenBitrate() {
        let high = RecordingQuality.high.screenMegabits(width: 2560, height: 1600, fps: 60)
        XCTAssertEqual(high, 32.768, accuracy: 0.01)
        XCTAssertEqual(RecordingQuality.max.screenMegabits(width: 2560, height: 1600, fps: 60), high * 2, accuracy: 0.01)
        XCTAssertLessThan(RecordingQuality.standard.screenMegabits(width: 2560, height: 1600, fps: 60), high)
        XCTAssertEqual(RecordingQuality.max.screenMegabits(width: 7680, height: 4320, fps: 120), 240)
        XCTAssertEqual(RecordingQuality.standard.screenMegabits(width: 640, height: 480, fps: 30), 12)
    }

    func testOldSettingsDecodeWithDefaults() throws {
        let s = try JSONDecoder().decode(RecorderSettings.self, from: Data("{\"fps\": 30}".utf8))
        XCTAssertEqual(s.quality, .high)
        XCTAssertTrue(s.recordingControls)
        XCTAssertEqual(s.appAudio, AppAudio())
        XCTAssertEqual(s.micFilters, MicFilterSettings())
    }
}

final class ArrangementTests: XCTestCase {
    func testStartsWhereTheTemplatePutsThings() {
        let env = Env(w: 1920, h: 1080, screenAspect: 16.0 / 10.0)
        let a = Arrangement.from(.sideBySide, env)
        var look = Look()
        look.scene = .sideBySide
        let t = look.frame(w: 1920, h: 1080, screenAspect: 1.6, camAspect: 16.0 / 9.0, hasCamera: true)
        look.arrangement = a
        let f = look.frame(w: 1920, h: 1080, screenAspect: 1.6, camAspect: 16.0 / 9.0, hasCamera: true)
        XCTAssertEqual(f.layers.map(\.key), t.layers.map(\.key))
        for (x, y) in zip(f.layers, t.layers) {
            XCTAssertEqual(x.rect.x, y.rect.x, accuracy: 2)
            XCTAssertEqual(x.rect.w, y.rect.w, accuracy: 2)
        }
    }

    func testFreeBoxesHideOrderAndStayInside() {
        var look = Look()
        look.arrangement = Arrangement(screen: Rect(x: 0, y: 0, w: 1, h: 1), camera: Rect(x: 0.9, y: 0.9, w: 0.5, h: 0.5)).normalized
        var f = look.frame(w: 1000, h: 1000, screenAspect: 1, camAspect: 1, hasCamera: true)
        XCTAssertEqual(f.layers.map(\.key), ["screen", "camera"])
        XCTAssertLessThanOrEqual(f.layers[1].rect.maxX, 1000.5)
        look.arrangement?.cameraOnTop = false
        f = look.frame(w: 1000, h: 1000, screenAspect: 1, camAspect: 1, hasCamera: true)
        XCTAssertEqual(f.layers.map(\.key), ["camera", "screen"])
        look.arrangement?.screen = nil
        XCTAssertFalse(look.usesScreen)
        XCTAssertEqual(look.frame(w: 1000, h: 1000, screenAspect: 1, camAspect: 1, hasCamera: false).layers.count, 0)
        look.choose(.screenCam)
        XCTAssertNil(look.arrangement)
    }

    func testSceneSwitchCarriesTheWholeScene() {
        var rec = RecordingInfo(fps: 60, duration: 10, screenWidth: 1920, screenHeight: 1080, cameraWidth: 1280, cameraHeight: 720)
        rec.micTrack = nil
        var p = EditProject(name: "t", recording: rec, look: Look())
        var other = Look()
        other.scene = .split
        other.background = Background.presets[3].1
        other.arrangement = Arrangement(screen: Rect(x: 0, y: 0, w: 0.5, h: 0.5))
        other.zoomLevel = 3
        p.sceneChanges = [SceneChange(time: 5, scene: .split, pip: other.pip, look: other)]
        XCTAssertNil(p.look(at: 4).arrangement)
        let after = p.look(at: 6)
        XCTAssertEqual(after.arrangement, other.arrangement)
        XCTAssertEqual(after.background, other.background)
        XCTAssertEqual(after.zoomLevel, Look().zoomLevel) // not a scene setting
    }

    func testSavedScenesRoundTrip() throws {
        var s = RecorderSettings()
        var l = Look()
        l.arrangement = Arrangement(camera: Rect(x: 0.1, y: 0.1, w: 0.3, h: 0.3))
        s.scenes = [SavedScene(name: "Talk", look: l)]
        let back = try JSONDecoder().decode(RecorderSettings.self, from: JSONEncoder().encode(s))
        XCTAssertEqual(back.scenes, s.scenes)
        XCTAssertFalse(back.scenes[0].look.sceneDiffers(l))
    }
}
