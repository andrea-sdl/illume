import XCTest
@testable import LumeKit

final class MediaTests: XCTestCase {
    func testMain10TransferAndIdempotence() throws {
        // VideoToolbox VUI at a non-byte-aligned offset inside the SPS.
        var signal: [UInt8] = [0x54,0xd4,0x24,0x04,0x24,0x02]
        let range = signal.indices
        try Rec2020.updateSignal(&signal, in: range)
        XCTAssertEqual(signal, [0x54,0xd4,0x24,0x38,0x24,0x02])
        try Rec2020.updateSignal(&signal, in: range)
        XCTAssertEqual(signal, [0x54,0xd4,0x24,0x38,0x24,0x02])
        var ambiguous = signal + signal
        XCTAssertThrowsError(try Rec2020.updateSignal(&ambiguous, in: 0..<12))
    }

    func testRejectUnknownOrTruncatedHEVC() {
        var config = [UInt8](repeating: 0, count: 32)
        config[0] = 1
        config[17] = 250
        config[18] = 250
        config[22] = 1
        config[23] = 33
        config[25] = 1
        config[26] = 255
        for size in 0...32 {
            XCTAssertThrowsError(try Rec2020.updateConfig(&config, in: 0..<size))
        }
    }

    func testScopeRejectsEscapingAssetsAndExistingOutput() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = folder.appendingPathComponent("media")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: folder) }
        let outside = folder.appendingPathComponent("private.mov")
        let link = root.appendingPathComponent("movie.mov")
        try Data().write(to: outside)
        try fm.createSymbolicLink(at: link, withDestinationURL: outside)
        let scope = try MediaScope(paths: [root.path])
        XCTAssertThrowsError(try scope.validate(link))
        XCTAssertThrowsError(try scope.validate(outside))
        XCTAssertThrowsError(try scope.validate(link, output: true))
        let file = root.appendingPathComponent("new.mov")
        try scope.validate(file, output: true)
        try Data().write(to: file)
        try scope.validate(file)
        XCTAssertThrowsError(try scope.validate(file, output: true))
        for field in ["styles","stabilization","focus","lut","pqLUT"] {
            let data = #"{"mode":"sdr","clips":[{"file":"new.mov"}],"\#(field)":"movie.mov"}"#
            let recipe = try JSONDecoder().decode(Recipe.self, from: Data(data.utf8))
            XCTAssertThrowsError(try scope.validate(recipe, at: root))
        }
    }
}
