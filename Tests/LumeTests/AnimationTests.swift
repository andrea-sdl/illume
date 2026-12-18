import XCTest
@testable import LumeKit

final class AnimationTests: XCTestCase {
    private func animation(_ json: String, duration: Double = 3) throws -> Animation {
        let keys = try JSONDecoder().decode([Keyframe].self, from: Data(json.utf8))
        return try Animation(keys, duration: duration)
    }

    func testSlideZoomAndHold() throws {
        let track = try animation(#"[{"time":0,"x":-0.4,"scale":0.5},{"time":2,"x":0,"scale":1.5}]"#)
        let middle = track.pose(at: 1)
        XCTAssertEqual(middle.x, -0.2, accuracy: 1e-8)
        XCTAssertEqual(middle.scale, 1)
        XCTAssertEqual(track.pose(at: 3).scale, 1.5)
        let canvas = CGSize(width: 1000, height: 500)
        let rect = CGRect(x: 100, y: 120, width: 200, height: 100)
        let moved = rect.applying(track.pose(at: 0).transform(in: canvas, around: rect))
        XCTAssertEqual(moved.midX, -200)
        XCTAssertEqual(moved.midY, rect.midY)
        XCTAssertEqual(moved.width, 100)
    }

    func testIdentityStartAndSmoothDestination() throws {
        let track = try animation(#"[{"time":1,"y":0.2,"opacity":0,"easing":"smooth"},{"time":2,"scale":2}]"#)
        XCTAssertEqual(track.pose(at: 0).opacity, 1)
        XCTAssertEqual(track.pose(at: 0.25).opacity, 0.84375)
        XCTAssertEqual(track.pose(at: 1.5).y, 0.2)
        XCTAssertEqual(track.pose(at: 1.5).opacity, 0)
        XCTAssertEqual(track.pose(at: 1.5).scale, 1.5)
    }

    func testInvalidKeyframes() {
        for invalid in ["[]", #"[{"time":-1}]"#, #"[{"time":4}]"#,
                        #"[{"time":0,"scale":0}]"#, #"[{"time":0,"opacity":1.2}]"#,
                        #"[{"time":1},{"time":1}]"#, #"[{"time":2},{"time":1}]"#] {
            XCTAssertThrowsError(try animation(invalid), invalid)
        }
    }

    func testVideoOffsetAndTimelineAreIndependent() throws {
        let json = #"{"style":"pip","start":10,"end":13,"sourceStart":2.5}"#
        let layer = try JSONDecoder().decode(Layer.self, from: Data(json.utf8))
        XCTAssertEqual(try layer.videoRange(duration: 20, available: 5.5), 2.5..<5.5)
        XCTAssertThrowsError(try layer.videoRange(duration: 20, available: 5.4))
        XCTAssertEqual(layer.alpha(10, 20), 1)
        XCTAssertEqual(layer.alpha(13, 20), 0)
    }
}
