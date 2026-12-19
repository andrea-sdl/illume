import XCTest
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
}
