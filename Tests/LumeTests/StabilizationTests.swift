import XCTest
@testable import LumeKit

final class StabilizationTests: XCTestCase {
    let source = CGSize(width: 3840, height: 2160)

    func testUsesDisplayedFrameAtVariableTimestamps() throws {
        let path = Stabilization(width: 3840, height: 2160, frames: [
            .init(time: 0, x: 2, y: 0, angle: 0),
            .init(time: 0.035, x: 3, y: 0, angle: 0),
            .init(time: 0.067, x: 4, y: 0, angle: 0)
        ])
        try path.check(size: source, duration: 0.1)
        XCTAssertEqual(path.correction(at: 1.0/30).x, 2)
        XCTAssertEqual(path.correction(at: 0.035).x, 3)
        XCTAssertEqual(path.correction(at: 0.099).x, 4)
        XCTAssertThrowsError(try path.check(size: source, duration: 5))
        XCTAssertThrowsError(try path.check(size: CGSize(width: 2160, height: 3840), duration: 0.1))
    }

    func testCropStaysInsideSourceAtExtremeMotion() {
        let input = CGRect(origin: .zero, size: source)
        for direction in [-1.0, 1.0] {
            let frame = Stabilization.Correction(time: 0, x: 500*direction, y: -300*direction, angle: direction * .pi/120)
            let path = Stabilization(width: 3840, height: 2160, frames: [frame])
            for canvas in [CGSize(width: 1920, height: 1080), CGSize(width: 1080, height: 1920)] {
                for focus in [0.0, 0.5, 1.0] {
                    let transform = path.transform(at: 0, canvas: canvas, focus: focus)
                    let crop = CGRect(origin: .zero, size: canvas).applying(transform.inverted())
                    XCTAssertTrue(input.contains(crop))
                }
            }
        }
    }

    func testPositiveCameraCorrectionMovesImageRightAndDown() {
        let frame = Stabilization.Correction(time: 0, x: 40, y: 20, angle: 0)
        let path = Stabilization(width: 3840, height: 2160, frames: [frame])
        let transform = path.transform(at: 0, canvas: source, focus: 0.5)
        let center = CGPoint(x: 1920, y: 1080).applying(transform)
        XCTAssertEqual(center.x, 1964, accuracy: 0.1)
        XCTAssertEqual(center.y, 1058, accuracy: 0.1)
    }

    func testRejectsUnorderedMotionAndUnsupportedEdits() throws {
        let frame = Stabilization.Correction(time: 0, x: 0, y: 0, angle: 0)
        let path = Stabilization(width: 3840, height: 2160, frames: [frame, frame])
        XCTAssertThrowsError(try path.check(size: source, duration: 0.05))
        func check(_ mode: String, _ clip: String, _ more: String = "") throws {
            let json = #"{"mode":"\#(mode)","clips":[\#(clip)]\#(more)}"#
            try JSONDecoder().decode(Recipe.self, from: Data(json.utf8)).check()
        }
        for (mode, clip) in [("copy", #"{"file":"a"}"#), ("audio", #"{"file":"a"}"#), ("sdr", #"{"file":"a","start":2}"#)] {
            XCTAssertNoThrow(try check(mode, clip), mode)
            XCTAssertThrowsError(try check(mode, clip, #","stabilization":"m.json""#), mode)
        }
    }
}
