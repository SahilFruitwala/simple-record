import XCTest
@testable import SimpleRecordKit

/// Two clips: 0-4 s as recorded, then 6-10 s at twice the speed. 6 s long.
private func cutProject() -> EditProject {
    let info = RecordingInfo(fps: 60, duration: 10, screenWidth: 1920, screenHeight: 1080)
    var p = EditProject(name: "t", recording: info, look: Look())
    p.clips = [Clip(start: 0, end: 4), Clip(start: 6, end: 10, speed: 2)]
    return p
}

final class TimeMappingTests: XCTestCase {
    func testSpansReachAcrossCuts() throws {
        let p = cutProject()
        XCTAssertEqual(p.duration, 6, accuracy: 1e-9)
        // Starts in one clip, ends in the next.
        var span = try XCTUnwrap(p.outputSpan(from: 3, to: 7))
        XCTAssertEqual(span.start, 3, accuracy: 1e-9)
        XCTAssertEqual(span.end, 4.5, accuracy: 1e-9)
        // Starts in the cut.
        span = try XCTUnwrap(p.outputSpan(from: 5, to: 8))
        XCTAssertEqual(span.start, 4, accuracy: 1e-9)
        XCTAssertEqual(span.end, 5, accuracy: 1e-9)
        // Ends in the cut.
        span = try XCTUnwrap(p.outputSpan(from: 1, to: 5))
        XCTAssertEqual(span.end, 4, accuracy: 1e-9)
        XCTAssertNil(p.outputSpan(from: 4.5, to: 5.5), "all of it was cut")
    }

    func testDragsFollowSpeedAndCuts() {
        let p = cutProject()
        XCTAssertEqual(p.recordingTime(1, movedBy: 1), 2, accuracy: 1e-9)
        XCTAssertEqual(p.recordingTime(7, movedBy: 1), 9, accuracy: 1e-9, "twice the speed")
        XCTAssertEqual(p.recordingTime(3, movedBy: 2), 8, accuracy: 1e-9, "over the cut")
        XCTAssertEqual(p.recordingTime(5, movedBy: 1), 8, accuracy: 1e-9, "from inside the cut")
        XCTAssertEqual(p.recordingTime(9, movedBy: 99), 10, accuracy: 1e-9)
        XCTAssertEqual(p.recordingTime(5, movedBy: 0), 5)
    }

    func testEdgesOfTheEdit() {
        let p = cutProject()
        XCTAssertEqual(p.sourceTime(at: -1), 0, accuracy: 1e-9)
        XCTAssertEqual(p.sourceTime(at: 4), 6, accuracy: 1e-9, "the next clip's first frame")
        XCTAssertEqual(p.sourceTime(at: 99), 10, accuracy: 1e-9)
    }

    func testSplitsAndTrimsKeepClipsApart() {
        var p = cutProject()
        p.split(at: 0.07)
        XCTAssertEqual(p.clips.count, 2, "too short a piece to split off")
        p.clips = [Clip(start: 0, end: 5), Clip(start: 5, end: 5.05)]
        p.trim(p.clips[1].id, start: 3)
        XCTAssertEqual(p.clips[1].start, 5, accuracy: 1e-9, "a short clip can't run into its neighbour")
        p.clips = [Clip(start: 0, end: 0.05), Clip(start: 0.05, end: 5)]
        p.trim(p.clips[0].id, start: -1)
        XCTAssertEqual(p.clips[0].start, 0, accuracy: 1e-9)
        p.trim(p.clips[0].id, end: 3)
        XCTAssertEqual(p.clips[0].end, 0.05, accuracy: 1e-9)
    }

    func testSubtitlesAreTimedInTheEdit() {
        var p = cutProject()
        p.captions = [Caption(start: 6, end: 8, text: "Four"), Caption(start: 1, end: 2, text: "One"),
                      Caption(start: 3.5, end: 5, text: "Two"), Caption(start: 4.5, end: 5.5, text: "Cut"),
                      Caption(start: 9, end: 9.5, text: "  ")]
        XCTAssertEqual(p.subRip(), """
        1
        00:00:01,000 --> 00:00:02,000
        One

        2
        00:00:03,500 --> 00:00:04,000
        Two

        3
        00:00:04,000 --> 00:00:05,000
        Four


        """)
    }

    func testRecognitionThatStartsAfreshKeepsEarlierWords() {
        let one = [TimedWord("Hello", start: 0, end: 0.4), TimedWord("there", start: 0.5, end: 0.9)]
        let two = [TimedWord("After", start: 3, end: 3.3)]
        XCTAssertEqual(TimedWord.merging(one, with: two), one + two)
        XCTAssertEqual(TimedWord.merging(one + two, with: one + two), one + two, "a full result replaces them")
        XCTAssertEqual(TimedWord.merging(one, with: []), one)
    }

    func testGIFDelaysAddUp() {
        XCTAssertEqual((0..<3).map { GIFTiming.delay($0, fps: 15) }, [7, 6, 7])
        for fps in [1, 10, 12, 15, 20, 24, 25, 30, 50] {
            let delays = (0..<(10 * fps)).map { GIFTiming.delay($0, fps: fps) }
            XCTAssertEqual(delays.reduce(0, +), 1000, "\(fps) fps lasts 10 s")
            XCTAssertGreaterThanOrEqual(delays.min()!, 2, "\(fps) fps")
        }
    }
}

final class TolerantDecodingTests: XCTestCase {
    private func json(_ p: EditProject) throws -> [String: Any] {
        try JSONSerialization.jsonObject(with: JSONEncoder().encode(p)) as! [String: Any]
    }

    private func decode(_ json: [String: Any]) throws -> EditProject {
        try JSONDecoder().decode(EditProject.self, from: JSONSerialization.data(withJSONObject: json))
    }

    func testUntilHiddenSurvivesSaving() throws {
        var a = Announcement()
        a.title = "Back soon"
        a.secs = nil
        var p = cutProject()
        p.announcements = [ShownAnnouncement(announcement: a, start: 1, hideAt: 20)]
        let q = try decode(json(p))
        XCTAssertNil(q.announcements[0].announcement.secs)
        XCTAssertFalse(q.announcements[0].layers(at: 15, w: 1920, h: 1080).isEmpty, "still up until it's hidden")
    }

    func testMissingKeysTakeDefaults() throws {
        var p = cutProject()
        p.look.background = Background(top: RGB(1, 2, 3), bottom: RGB(4, 5, 6))
        p.look.overlays = [.newText()]
        p.audio.micVolume = 0.5
        p.audio.music = MusicTrack(path: "/a.mp3")
        p.captionStyle.size = 0.08
        p.blurRegions = [BlurRegion(start: 1, end: 2)]
        var j = try json(p)
        func dropping(_ v: Any?, _ keys: String...) -> [String: Any] {
            var d = v as! [String: Any]
            for k in keys { XCTAssertNotNil(d.removeValue(forKey: k), k) }
            return d
        }
        var look = dropping(j["look"])
        look["background"] = dropping(look["background"], "corner", "shadow", "blur", "inset")
        look["overlays"] = [dropping((look["overlays"] as! [Any])[0], "hidden", "shadow", "roundness")]
        j["look"] = look
        var audio = dropping(j["audio"], "enhanceMic")
        audio["music"] = dropping(audio["music"], "fadeOut")
        j["audio"] = audio
        j["captionStyle"] = dropping(j["captionStyle"], "band")
        j["blurRegions"] = [dropping((j["blurRegions"] as! [Any])[0], "strength")]
        j["clips"] = (j["clips"] as! [Any]).map { dropping($0, "speed", "id") }
        let q = try decode(j)
        XCTAssertEqual(q.look.background, p.look.background)
        XCTAssertEqual(q.look.overlays, p.look.overlays)
        XCTAssertEqual(q.audio, p.audio)
        XCTAssertEqual(q.captionStyle, p.captionStyle)
        XCTAssertEqual(q.blurRegions, p.blurRegions)
        XCTAssertEqual(q.clips.map(\.end), [4, 10])
        XCTAssertEqual(q.clips.map(\.speed), [1, 1])
    }

    func testOneBadEntryDoesntLoseTheRest() throws {
        var p = cutProject()
        p.captions = [Caption(start: 1, end: 2, text: "A"), Caption(start: 3, end: 4, text: "B")]
        var j = try json(p)
        let bad: [String: Any] = ["text": "no times"]
        j["captions"] = [bad] + (j["captions"] as! [[String: Any]])
        XCTAssertEqual(try decode(j).captions.map(\.text), ["A", "B"])
    }

    func testClipsAreMadePlayable() throws {
        var p = cutProject()
        p.clips = [Clip(start: 5, end: 99, speed: 100), Clip(start: -1, end: 6), Clip(start: 3, end: 3)]
        let q = try decode(json(p))
        XCTAssertEqual(q.clips.map(\.start), [0, 6])
        XCTAssertEqual(q.clips.map(\.end), [6, 10])
        XCTAssertEqual(q.clips.map(\.speed), [1, 16])
        p.clips = []
        XCTAssertEqual(try decode(json(p)).duration, 10, accuracy: 1e-9)
    }
}
