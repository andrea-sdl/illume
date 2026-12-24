import XCTest
@testable import LumeKit

final class FieldsTests: XCTestCase {
    private func recipe(_ json: String) throws -> Recipe { try decodeChecked(Data(json.utf8), from: "cut.json") }
    private func failure(_ json: String) -> String {
        do {
            try recipe(json).check()
            return "accepted"
        } catch { return String(describing: error) }
    }

    func testNamesEveryUnknownField() {
        XCTAssertEqual(failure(#"{"mode":"sdr","clips":[{"file":"a.mov","strat":1}],"layers":[{"style":"a","keyframes":[{"time":0,"rotate":3}]}],"sylez":"x"}"#), """
        cut.json:
        Unknown field clips[0].strat. Did you mean start?
        Unknown field layers[0].keyframes[0].rotate. Use one of: time, x, y, scale, opacity, easing.
        Unknown field sylez. Did you mean styles?
        """)
        XCTAssertEqual(failure(#"{"mode":"sdr","clips":[{"file":"a.mov"}],"audio":{"ducking":{"hodl":1}}}"#),
                       "cut.json:\nUnknown field audio.ducking.hodl. Did you mean hold?")
    }

    func testExplainsBadValues() {
        XCTAssertTrue(failure(#"{"mode":"sdr","clips":[{"file":"a.mov","start":"1"}]}"#).hasPrefix("cut.json: Invalid value in clips[0].start."))
        XCTAssertEqual(failure(#"{"mode":"sdr"}"#), "cut.json: Missing field clips")
        XCTAssertTrue(failure(#"{"mode":"sdr","clips":[}"#).hasPrefix("cut.json is not valid JSON."))
    }

    func testAMovieIsNotARecipe() {
        XCTAssertThrowsError(try loadRecipe(URL(fileURLWithPath: "/final.mp4"))) {
            XCTAssertTrue(String(describing: $0).hasPrefix("final.mp4 is not a recipe"))
        }
    }

    func testStylesAreChecked() throws {
        let root = FileManager.default.temporaryDirectory
        let name = UUID().uuidString + ".json"
        defer { try? FileManager.default.removeItem(at: root.appendingPathComponent(name)) }
        try Data(#"{"title":{"kind":"text","colour":"FFFFFF"}}"#.utf8).write(to: root.appendingPathComponent(name))
        let cut = try recipe(#"{"mode":"sdr","clips":[{"file":"a.mov"}],"styles":"\#(name)"}"#)
        XCTAssertThrowsError(try loadStyles(cut, root: root)) {
            XCTAssertEqual(String(describing: $0), "\(name):\nUnknown field title.colour. Did you mean color?")
        }
    }

    func testClipRules() {
        func clips(_ clips: String, mode: String = "sdr", more: String = #""layout":"landscape""#) -> String {
            failure(#"{"mode":"\#(mode)","clips":[\#(clips)],\#(more)}"#)
        }
        XCTAssertEqual(clips(#"{"duration":2},{"file":"a.PNG","duration":1,"fit":"contain"},{"file":"b.mov","speed":2,"hold":1}"#), "accepted")
        XCTAssertTrue(clips("").contains(#"{"duration": 5}"#))
        for bad in [#"{}"#, #"{"file":"a.png"}"#, #"{"file":"a.png","duration":1,"speed":2}"#, #"{"file":"a.mov","duration":1}"#,
                    #"{"duration":1,"zooms":[]}"#, #"{"file":"a.mov","speed":0}"#, #"{"file":"a.mov","hold":-1}"#] {
            XCTAssertNotEqual(clips(bad), "accepted", bad)
        }
        XCTAssertNotEqual(clips(#"{"duration":1}"#, more: #""fps":30"#), "accepted", "A background needs a frame size")
        XCTAssertNotEqual(clips(#"{"duration":1}"#, mode: "pq"), "accepted")
        XCTAssertNotEqual(clips(#"{"file":"a.mov","speed":2}"#, mode: "copy", more: #""fps":null"#), "accepted")
        XCTAssertNotEqual(clips(#"{"file":"a.mov"}"#, mode: "copy", more: #""audioTracks":[{"file":"a.wav"}]"#), "accepted")
    }

    func testZoomKeepsTheShapeAndStaysInside() throws {
        func zooms(_ json: String) throws -> [Zoom] { try JSONDecoder().decode([Zoom].self, from: Data(json.utf8)) }
        let picture = CGSize(width: 1000, height: 500), start = CGRect(origin: .zero, size: picture)
        let list = try zooms(#"[{"time":1,"left":0.9,"top":0,"width":0.1,"height":0.2,"move":1},{"time":3,"move":0}]"#)
        XCTAssertEqual(list.view(at: 0.5, from: start, picture: picture), start)
        XCTAssertEqual(list.view(at: 2, from: start, picture: picture), CGRect(x: 800, y: 400, width: 200, height: 100))
        XCTAssertEqual(list.view(at: 1.5, from: start, picture: picture).width, 600, accuracy: 0.001)
        XCTAssertEqual(list.view(at: 3, from: start, picture: picture), start)
        XCTAssertNoThrow(try Zoom.check(list, duration: 4))
        for bad in [#"[{"time":1,"left":0.5}]"#, #"[{"time":1,"left":0.9,"top":0,"width":0.2,"height":0.2}]"#, #"[{"time":9}]"#,
                    #"[{"time":1,"move":2},{"time":2}]"#] {
            XCTAssertThrowsError(try Zoom.check(try zooms(bad), duration: 4), bad)
        }
    }
}
