import XCTest
@testable import SimpleRecordKit

final class UnfinishedRecordingTests: XCTestCase {
    private var folder = URL(fileURLWithPath: "/")

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("unfinished-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    private func package(_ name: String) throws -> ProjectFiles {
        let files = ProjectFiles.new(in: folder, name: name)
        try files.create()
        return files
    }

    func testOnlyACutOffRecordingIsUnfinished() throws {
        let complete = try package("a"), running = try package("b"), cut = try package("c")
        let marker = try RecordingMarker.create(running)
        try RecordingMarker.create(cut).release()
        XCTAssertEqual(complete.state, .complete)
        XCTAssertEqual(running.state, .recording)
        XCTAssertEqual(cut.state, .unfinished)
        XCTAssertEqual(ProjectFiles.unfinished(in: folder).map(\.folder.lastPathComponent), ["c.simplerecord"])
        XCTAssertThrowsError(try RecordingMarker.claim(running))
        marker.remove()
        XCTAssertEqual(running.state, .complete)
    }

    func testRecoveringHoldsTheMarkerToo() throws {
        let cut = try package("c")
        try RecordingMarker.create(cut).release()
        let claim = try RecordingMarker.claim(cut)
        XCTAssertEqual(cut.state, .recording)
        XCTAssertThrowsError(try RecordingMarker.claim(cut))
        claim.remove()
        XCTAssertEqual(cut.state, .complete)
        XCTAssertThrowsError(try RecordingMarker.claim(cut))
    }

    func testThePointerLogSurvivesATornLastLine() throws {
        let files = try package("log")
        let image = CursorImage(file: "0.png", width: 10, height: 10, hotX: 0, hotY: 0)
        func part(_ from: Int, _ images: [CursorImage]) -> EventLog {
            EventLog(fps: 60, width: 100, height: 50, pointsWide: 50,
                     frames: (from..<from + 3).map { CursorSample(t: Double($0) / 60, x: 0.5, y: 0.5) }, cursors: images)
        }
        try files.append(part(0, []))
        try files.append(part(3, [image]))
        let whole = try Data(contentsOf: files.partialEvents)
        try files.append(part(6, [image]))
        let torn = try Data(contentsOf: files.partialEvents).prefix(whole.count + 40)
        try Data(torn).write(to: files.partialEvents)
        let log = try files.loadPartialEvents()
        XCTAssertEqual(log.frames.map { Int(($0.t * 60).rounded()) }, Array(0..<6))
        XCTAssertEqual(log.cursors, [image])
        XCTAssertEqual(log.fps, 60)
    }

    func testRecoveredLengthKeepsCutsAlreadyMade() {
        var p = EditProject(name: "x", recording: RecordingInfo(fps: 60, duration: 10, screenWidth: 100, screenHeight: 50),
                            look: Look())
        var cut = p
        p.recoverLength(12)
        XCTAssertEqual(p.recording.duration, 12)
        XCTAssertEqual(p.clips.map(\.end), [12])
        cut.split(at: 4)
        cut.recoverLength(7)
        XCTAssertEqual(cut.clips.map(\.start), [0, 4])
        XCTAssertEqual(cut.clips.map(\.end), [4, 7])
    }
}
