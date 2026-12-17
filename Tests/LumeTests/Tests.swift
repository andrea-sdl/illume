import XCTest
@testable import LumeKit

final class Tests: XCTestCase {
    func testCuts() throws {
        XCTAssertEqual(try Clip(file:"a",start:2,end:nil).bounds(6),2..<6)
        for (a,b) in [(-1.0,2.0),(2,2),(4,3),(0,7)] {
            XCTAssertThrowsError(try Clip(file:"a",start:a,end:b).bounds(6))
        }
    }
    func testFade() throws {
        let l = try JSONDecoder().decode(Layer.self,from:Data(#"{"style":"x","start":1,"end":5,"fade":1}"#.utf8))
        XCTAssertEqual([0,1,1.5,2,4.5,5].map { l.alpha($0,8) }, [0,0,0.5,1,0.5,0])
    }
    func testCube() throws {
        let cube = "LUT_3D_SIZE 2\n" + String(repeating:"0 1 0\n",count:8)
        XCTAssertEqual(try Cube(cube).data.count,128)
        XCTAssertThrowsError(try Cube(cube+"1 1 1"))
        XCTAssertThrowsError(try Cube("LUT_3D_SIZE 2\n0 1 0"))
    }
    func testRecipes() throws {
        let root = URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let styles: [String:Look] = try load(root.appendingPathComponent("styles.json"))
        for mode in ["sdr","copy","audio","hlg","pq"] {
            let r: Recipe = try load(root.appendingPathComponent(mode+".json"))
            try r.check()
            for l in r.layers ?? [] { XCTAssertNotNil(styles[l.style]) }
        }
        let invalid = try JSONDecoder().decode(Recipe.self,from:Data(#"{"mode":"copy","clips":[{"file":"a"}],"lut":"x"}"#.utf8))
        XCTAssertThrowsError(try invalid.check())
    }
}
