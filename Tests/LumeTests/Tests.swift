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

    func testCubeAcceptsEveryLayout() throws {
        let row = "0.25 0.5 1\n"
        let expected = try Cube("LUT_3D_SIZE 2\n" + String(repeating: row, count: 8)).data
        XCTAssertEqual(expected.withUnsafeBytes { Array($0.bindMemory(to: Float.self).prefix(4)) }, [0.25, 0.5, 1, 1])
        let rows = ["0.25 0.5 1\r\n", "0.25 0.5 1\r", "\t2.5e-1\t5E-01  1.000000 \t\r\n", "+0.25 .5 1. # note\n", "0x1p-2 0.5 1\n\n",
                    "0.25\u{a0}0.5\u{2003}1\u{2028}", "0.25 0.5 1 # caf\u{e9}\n", "0.25000000000000000000 0.5 1e0\n"]
        let header = "TITLE \"Caf\u{e9}\"\r\n# comment\r\n\r\n\tLUT_3D_SIZE 2 \r\nDOMAIN_MIN 0.0 0.0 0.0\r\nDOMAIN_MAX 1.0 1.0 1.0\r\n"
        for row in rows {
            let cube = header + String(repeating: row, count: 7)
            XCTAssertEqual(try Cube(cube + row).data, expected, row.debugDescription)
            XCTAssertEqual(try Cube(cube + "0.25 0.5 1").data, expected, "No final newline")
        }
    }

    func testCubeErrors() {
        let start = "LUT_3D_SIZE 2\n", row = "0 1 0\n"
        let rows = String(repeating: row, count: 7)
        let cases = ["": "Incomplete LUT", start + rows: "Incomplete LUT", row + start: "Invalid LUT row",
                     start + rows + row + row: "Invalid LUT row", start + "0 1\n": "Invalid LUT row",
                     start + "0 1 0 1\n": "Invalid LUT row", start + "0 1\n0\n": "Invalid LUT row",
                     start + "0 nan 0\n": "Invalid LUT value", start + "0 1e39 0\n": "Invalid LUT value",
                     start + "0 1,5 0\n": "Invalid LUT value", start + "0 1e 0\n": "Invalid LUT value",
                     "\u{feff}" + start: "Invalid LUT row", "LUT_3D_SIZE 66\n": "Invalid LUT size",
                     start + start: "Invalid LUT size", "DOMAIN_MAX 2 2 2\n": "Unsupported LUT domain"]
        for (cube, message) in cases {
            XCTAssertThrowsError(try Cube(cube), cube.debugDescription) { XCTAssertEqual("\($0)", message, cube.debugDescription) }
        }
    }

    func testPlainCubeRowsMatchFloat() throws {
        // Halfway between two floats, next to it, and beyond what exact arithmetic can promise.
        var numbers = ["0", "-0.0", "1", "0.1", "+0.3", "16777217", "16777219", "0.50000002980232", "0.500000089406967",
                       "0.500000029802322387695312", "0.12345678901234567", "1e22", "1e-22", "1e-40", "3.4028235e38", "9007199254740993"]
        for index in 0..<2000 {
            let value = Double(index * 7919 % 2000) / 1999
            let row = [String(format: "%.6f", value), String(format: "%.10f", value), String(format: "%.6e", value / 1000)]
            var text = row.joined(separator: " ") + "\r\n"
            let color = text.withUTF8 { bytes in
                var reader = CubeRow(bytes: bytes)
                return reader.color()
            }
            XCTAssertNotNil(color, "Reads \(text) without the slow rules")
            numbers += row
        }
        for number in numbers {
            let cube = try Cube("LUT_3D_SIZE 2\n" + String(repeating: "\(number) 0 0\n", count: 8))
            let first = cube.data.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
            XCTAssertEqual(first, try XCTUnwrap(Float(number)).bitPattern, number)
        }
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
