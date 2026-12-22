import XCTest
@testable import LumeKit

final class ConvertTests: XCTestCase {
    func testFitsLandscapeAndUprightMovies() {
        XCTAssertEqual(fittedSize(CGSize(width: 3840, height: 2160), shortSide: 1080), CGSize(width: 1920, height: 1080))
        XCTAssertEqual(fittedSize(CGSize(width: 1080, height: 1920), shortSide: 720), CGSize(width: 720, height: 1280))
        XCTAssertEqual(fittedSize(CGSize(width: 3840, height: 1600), shortSide: 1080), CGSize(width: 1920, height: 800))
        XCTAssertEqual(fittedSize(CGSize(width: 1440, height: 1080), shortSide: 720), CGSize(width: 960, height: 720))
    }

    func testKeepsSmallMoviesAndEvenSides() {
        XCTAssertEqual(fittedSize(CGSize(width: 640, height: 360), shortSide: 720), CGSize(width: 640, height: 360))
        let size = fittedSize(CGSize(width: 1919, height: 1003), shortSide: 720)
        XCTAssertEqual(Int(size.width) % 2, 0)
        XCTAssertEqual(Int(size.height) % 2, 0)
    }
}
