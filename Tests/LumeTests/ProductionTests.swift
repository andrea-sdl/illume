import XCTest
@testable import LumeKit

final class ProductionTests: XCTestCase {
    private func check(_ settings: String) throws {
        let json = #"{"clips":[{"file":"sample.mov"}],\#(settings)}"#
        try JSONDecoder().decode(Recipe.self, from: Data(json.utf8)).check()
    }

    func testTimelineRejectsIncompatibleTracking() throws {
        try check(#""mode":"sdr","layout":"reel","followSpeakers":true,"cropZoom":1.2"#)
        for settings in [
            #""mode":"sdr","layout":"reel","shots":[]"#,
            #""mode":"sdr","layout":"reel","shots":[{"time":1,"center":0.2}]"#,
            #""mode":"sdr","layout":"reel","shots":[{"time":0,"center":2}]"#,
            #""mode":"sdr","layout":"reel","shots":[{"time":0,"center":0.5}],"followSpeakers":true"#,
            #""mode":"sdr","cropZoom":1.2"#,
            #""mode":"sdr","layout":"reel","cropZoom":0.1"#,
            #""mode":"sdr","layout":"reel","followSpeakers":true,"focus":"x.json""#
        ] { XCTAssertThrowsError(try check(settings)) }
    }

    func testKeepSDRAndPQCubeDomainsSeparate() throws {
        try check(#""mode":"sdr2020","pqLUT":"transfer.cube""#)
        try check(#""mode":"pq","convertSDR":true"#)
        XCTAssertThrowsError(try check(#""mode":"sdr","pqLUT":"transfer.cube""#))
        for mode in ["copy", "sdr2020", "hlg", "pq"] {
            XCTAssertNoThrow(try check(#""mode":"\#(mode)""#), mode)
            XCTAssertThrowsError(try check(#""mode":"\#(mode)","lut":"linear.cube""#), mode)
        }
        XCTAssertThrowsError(try check(#""mode":"hlg","convertSDR":true"#))
    }

    func testPansAndHardCuts() {
        let shots = [Shot(time: 0, center: 0.2, pan: false), Shot(time: 1, center: 0.4, pan: true),
                     Shot(time: 2, center: 0.7, pan: false)]
        XCTAssertEqual(shots.center(at: 0.5) ?? 0, 0.3, accuracy: 1e-6)
        XCTAssertEqual(shots.center(at: 1.99), 0.4)
        XCTAssertEqual(shots.center(at: 2), 0.7)
    }

    func testSpeakerSwitchAndMissingFaces() throws {
        XCTAssertThrowsError(try speakerShots([[nil,nil]]))
        let rows: [[SpeakerSample?]] = (0..<30).map { tick in
            [SpeakerSample(center: 0.31, opening: tick < 15 ? 0.7 : 0),
             SpeakerSample(center: 0.72, opening: tick < 15 ? 0 : 0.7)]
        }
        let shots = try speakerShots(rows)
        XCTAssertEqual(shots.first?.center, 0.31)
        XCTAssertEqual(shots.last?.center, 0.72)
        XCTAssertEqual(shots.filter { $0.pan == false }.count, 2)
    }
}
