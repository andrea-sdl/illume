import XCTest
@testable import LumeKit

final class Tests: XCTestCase {
    func testFocusInterpolationAndEdges() throws {
        let path = try FocusPath([0.25, 0.75])
        XCTAssertEqual(path.center(at: -1), 0.25)
        XCTAssertEqual(path.center(at: 0.1), 0.5)
        XCTAssertEqual(path.center(at: 2), 0.75)
        XCTAssertThrowsError(try FocusPath([]))
        XCTAssertThrowsError(try FocusPath([1.01]))
    }

    func testReelLayoutRequiresRendering() throws {
        for mode in ["copy", "audio", "sdr"] {
            let json = #"{"mode":"\#(mode)","layout":"reel","clips":[{"file":"a"}]}"#
            let project = try JSONDecoder().decode(Recipe.self, from: Data(json.utf8))
            if mode == "sdr" {
                try project.check()
                XCTAssertEqual(project.outputSize(CGSize(width: 3840, height: 2160)),
                               CGSize(width: 1080, height: 1920))
            } else {
                XCTAssertThrowsError(try project.check())
            }
        }
    }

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
    func testIntroStartsVisibleAndOnlyFadesAtEnd() throws {
        let json = #"{"style":"title","end":3.5,"fadeOut":0.9}"#
        let title = try JSONDecoder().decode(Layer.self, from: Data(json.utf8))
        XCTAssertEqual(title.alpha(0, 10), 1)
        XCTAssertEqual(title.alpha(2.6, 10), 1, accuracy: 0.0001)
        XCTAssertEqual(title.alpha(3.05, 10), 0.5, accuracy: 0.0001)
        XCTAssertEqual(title.alpha(3.5, 10), 0)
    }

    func testRejectsLUTOnHDR() throws {
        for mode in ["hlg", "pq"] {
            let json = #"{"mode":"\#(mode)","clips":[{"file":"a"}],"lut":"warm.cube"}"#
            let recipe = try JSONDecoder().decode(Recipe.self, from: Data(json.utf8))
            XCTAssertThrowsError(try recipe.check())
        }
    }

    func testCube() throws {
        let cube = "LUT_3D_SIZE 2\n" + String(repeating:"0 1 0\n",count:8)
        XCTAssertEqual(try Cube(cube).data.count,128)
        XCTAssertThrowsError(try Cube(cube+"1 1 1"))
        XCTAssertThrowsError(try Cube("LUT_3D_SIZE 2\n0 1 0"))
    }
    func testRecipes() throws {
        let root = URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let styles: [String:Look] = try LumeKit.load(root.appendingPathComponent("styles.json"))
        for mode in ["sdr","copy","audio","hlg","pq"] {
            let r: Recipe = try LumeKit.load(root.appendingPathComponent(mode+".json"))
            try r.check()
            for l in r.layers ?? [] { XCTAssertNoThrow(try l.look(in: styles)) }
        }
        let invalid = try JSONDecoder().decode(Recipe.self,from:Data(#"{"mode":"copy","clips":[{"file":"a"}],"lut":"x"}"#.utf8))
        XCTAssertThrowsError(try invalid.check())
    }
}
