import XCTest
import SwiftUI
@testable import illume

final class FeedbackTests: XCTestCase {
    @MainActor func testFeedbackRoundTrip() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = Session()
        let recipe = root.appendingPathComponent("reel.json")
        session.movie = recipe
        session.point = 3.5
        session.anchor = 2
        session.draft = "Keep this pause."
        session.save()
        session.point = 1.25
        session.draft = "Hide the title."
        session.save()
        let path = recipe.appendingPathExtension("notes.json")
        let bytes = try Data(contentsOf: path)
        let saved = try JSONDecoder().decode(ReviewFile.self, from: bytes)
        XCTAssertEqual(saved.movie, "reel.json")
        XCTAssertEqual(saved.notes.map(\.time), [1.25, 2])
        XCTAssertNil(saved.notes[0].end)
        XCTAssertEqual(saved.notes[1].end, 3.5)
        session.begin(saved.notes[0])
        session.draft = "Keep the captions."
        session.save()
        XCTAssertEqual(session.notes.count, 2)
        XCTAssertEqual(session.notes[0].id, saved.notes[0].id)
        XCTAssertEqual(session.notes[0].text, "Keep the captions.")
        try bytes.write(to: path)
        session.begin(session.notes[0])
        session.draft = "Do not overwrite."
        session.save()
        XCTAssertEqual(try Data(contentsOf: path), bytes)
        XCTAssertNotNil(session.point)
    }

    @MainActor func testRepliesFollowTheSavedRevision() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = Session()
        session.movie = root.appendingPathComponent("draft.json")
        XCTAssertEqual(session.agentStatus, "Agent idle")
        XCTAssertNil(try session.pendingNote())
        XCTAssertEqual(session.agentStatus, "Agent listening")
        session.point = 1
        let video = CGRect(x: 0, y: 50, width: 800, height: 450)
        var stroke = NoteStroke()
        stroke.append(CGPoint(x: 400, y: 275), in: video)
        stroke.append(CGPoint(x: 200, y: 140), in: video)
        session.strokes = [stroke]
        session.draft = "Hide title"
        session.save()
        let first = try XCTUnwrap(try session.pendingNote())
        XCTAssertEqual(session.agentStatus, "Agent reviewing")
        XCTAssertEqual(first.strokes, [stroke])
        XCTAssertTrue(session.strokes.isEmpty)
        session.begin(first)
        XCTAssertEqual(session.strokes, [stroke])
        XCTAssertThrowsError(try session.receiveReply(token: first.token, text: "Late"))
        session.draft = "Keep title"
        session.save()
        XCTAssertThrowsError(try session.receiveReply(token: first.token, text: "Stale"))
        let edited = try XCTUnwrap(try session.pendingNote())
        session.agentStopped = true
        XCTAssertEqual(session.agentStatus, "Agent paused")
        XCTAssertThrowsError(try session.pendingNote())
        XCTAssertThrowsError(try session.receiveReply(token: edited.token, text: "Blocked"))
        session.agentStopped = false
        try session.receiveReply(token: edited.token, text: "Done")
        XCTAssertNil(try session.pendingNote())
        XCTAssertEqual(session.notes.first?.reply, "Done")
    }

    @MainActor func testWaitingAgentRedrawsTheWindowOnlyOnce() throws {
        let session = Session()
        var changes = 0
        let observation = session.objectWillChange.sink { changes += 1 }
        defer { observation.cancel() }
        XCTAssertNil(try session.pendingNote())
        XCTAssertEqual(session.agentStatus, "Agent listening")
        XCTAssertGreaterThan(changes, 0)
        changes = 0
        for _ in 1...5 { XCTAssertNil(try session.pendingNote()) }
        XCTAssertEqual(changes, 0)
        XCTAssertEqual(session.agentStatus, "Agent listening")
        session.workingToken = UUID()
        XCTAssertEqual(session.agentStatus, "Agent reviewing")
        XCTAssertNil(try session.pendingNote())
        XCTAssertEqual(session.agentStatus, "Agent listening")
    }

    func testFreehandResizesWithPictureAndIgnoresLetterbox() throws {
        let video = CGRect(x: 0, y: 50, width: 800, height: 450)
        var stroke = NoteStroke()
        stroke.append(.zero, in: video)
        XCTAssertTrue(stroke.points.isEmpty)
        stroke.append(CGPoint(x: 400, y: 275), in: video)
        stroke.append(CGPoint(x: 400, y: 275), in: video)
        stroke.append(CGPoint(x: 300, y: 275), in: video)
        stroke.append(CGPoint(x: 200, y: 10), in: video)
        let data = try JSONEncoder().encode(stroke)
        let decoded = try JSONDecoder().decode(NoteStroke.self, from: data)
        XCTAssertEqual(decoded.points.count, 3)
        var path = Path()
        decoded.draw(in: CGRect(x: 80, y: 0, width: 1600, height: 900), path: &path)
        XCTAssertEqual(path.currentPoint, CGPoint(x: 480, y: 0))
        XCTAssertEqual(path.boundingRect, CGRect(x: 480, y: 0, width: 400, height: 450))
    }
}
