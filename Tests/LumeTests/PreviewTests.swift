import XCTest
@testable import LumeKit

final class PreviewTests: XCTestCase {
    func testLayerEdits() throws {
        let data = Data(#"{"mode":"sdr","clips":[{"file":"v.mov"}],"layers":[{"style":"badge"}]}"#.utf8)
        var working = try JSONDecoder().decode(Recipe.self, from: data)
        func apply(_ json: String) throws {
            let edit = try JSONDecoder().decode(OverlayEdit.self, from: Data(json.utf8))
            try edit.apply(to: &working)
        }
        try apply(#"{"layer":{"style":"title","start":3,"end":5}}"#)
        XCTAssertEqual(working.layers?.last?.start, 3)
        try apply(#"{"index":0,"layer":{"style":"new","enabled":false}}"#)
        XCTAssertEqual(working.layers?.first?.enabled, false)
        try apply(#"{"index":1,"remove":true}"#)
        XCTAssertEqual(working.layers?.count, 1)
        XCTAssertThrowsError(try apply(#"{"index":-1,"remove":true}"#))
        XCTAssertThrowsError(try apply(#"{"index":1,"remove":true}"#))
        XCTAssertThrowsError(try apply(#"{"index":0,"remove":true,"layer":{"style":"new"}}"#))
        XCTAssertThrowsError(try apply("{}"))
    }
}
