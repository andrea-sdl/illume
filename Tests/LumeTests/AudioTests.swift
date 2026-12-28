import AVFoundation
import XCTest
@testable import LumeKit

final class AudioTests: XCTestCase {
    func testFadeAndKeyframesMultiply() throws {
        let mix = AudioSettings(volume: 0.2, fadeIn: 1, fadeOut: 1,
            keyframes: [.init(time: 1, volume: 0.8), .init(time: 3, volume: 0.4)], ducking: nil)
        try mix.check(duration: 4)
        XCTAssertEqual(mix.gain(at: 0, duration: 4), 0)
        XCTAssertEqual(mix.gain(at: 0.5, duration: 4), 0.25, accuracy: 1e-6)
        XCTAssertEqual(mix.gain(at: 2, duration: 4), 0.6, accuracy: 1e-6)
        XCTAssertEqual(mix.gain(at: 3.5, duration: 4), 0.2, accuracy: 1e-6)
        XCTAssertEqual(mix.gain(at: 4, duration: 4), 0)
    }

    func testDuckingBridgesBriefPausesAndReleases() throws {
        let levels = AudioLevels(db: [-80,-80,-80,-20,-80,-20,-80,-80,-80,-80])
        let ranges = levels.activeRanges(threshold: -42, hold: 0.04)
        let duck = Ducking(thresholdDB: -42, floor: 0.2, attack: 0.04, hold: 0.04, release: 0.08)
        XCTAssertEqual(ranges.count, 1)
        XCTAssertEqual(duck.gain(at: 0, ranges: ranges), 1)
        XCTAssertEqual(duck.gain(at: 0.04, ranges: ranges), 0.6, accuracy: 1e-6)
        XCTAssertEqual(duck.gain(at: 0.09, ranges: ranges), 0.2)
        XCTAssertEqual(duck.gain(at: 0.2, ranges: ranges), 0.6, accuracy: 1e-6)
        XCTAssertEqual(duck.gain(at: 0.3, ranges: ranges), 1)
        XCTAssertEqual(duck.gain(at: 0.1, ranges: []), 1)
    }

    func testOffsetLevelsMatchFullActiveRangesAndDB() {
        let offset = 150
        let tail = [-120.0, -80, -20, -80, -20, -120, -120, -10]
        let compact = AudioLevels(db: tail, offset: offset)
        let full = AudioLevels(db: [Double](repeating: AudioLevels.silenceDB, count: offset) + tail)
        XCTAssertEqual(compact.levels.count, tail.count)
        XCTAssertEqual(compact.db, full.db)
        for threshold in [-120.0, -42.0, -15.0, 0.0] {
            for hold in [0.0, 0.04, 0.1] {
                let got = compact.activeRanges(threshold: threshold, hold: hold)
                let expected = full.activeRanges(threshold: threshold, hold: hold)
                XCTAssertEqual(got.count, expected.count, "threshold \(threshold) hold \(hold)")
                for (a, b) in zip(got, expected) {
                    XCTAssertEqual(a.lowerBound, b.lowerBound, accuracy: 1e-12)
                    XCTAssertEqual(a.upperBound, b.upperBound, accuracy: 1e-12)
                }
            }
        }
    }

    private func mix(_ settings: AudioSettings, start: Double = 0, duration: Double) throws -> AVAudioMixInputParameters {
        let composition = AVMutableComposition()
        let track = try XCTUnwrap(composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid))
        return try MixInput(track: track, settings: settings, start: start, duration: duration).parameters(sidechain: [])
    }

    /// The volume that plays at a time, read back from the mix.
    private func volume(_ mix: AVAudioMixInputParameters, at time: Double) -> Double {
        var from: Float = -1, to: Float = -1
        var range = CMTimeRange.zero
        guard mix.getVolumeRamp(for: CMTime(seconds: time, preferredTimescale: 60000),
                                startVolume: &from, endVolume: &to, timeRange: &range) else { return -1 }
        guard range.duration > .zero else { return Double(to) }
        // Between two ramps, AVFoundation answers with the next one.
        let progress = min(1, max(0, (time - range.start.seconds) / range.duration.seconds))
        return Double(from) + Double(to - from) * progress
    }

    func testMixPlaysTheAuthoredVolume() throws {
        let fades = AudioSettings(volume: 0.8, fadeIn: 1, fadeOut: 2, keyframes: nil, ducking: nil)
        let keys = AudioSettings(volume: nil, fadeIn: nil, fadeOut: nil, keyframes: [
            .init(time: 0, volume: 0.2), .init(time: 0.5, volume: 1), .init(time: 0.505, volume: 0.1),
            .init(time: 2, volume: 0.1), .init(time: 3, volume: 0.6), .init(time: 4, volume: 0)
        ], ducking: nil)
        for settings in [fades, keys] {
            for start in [0, 1.5] {
                let mix = try mix(settings, start: start, duration: 4)
                for time in stride(from: 0.0025, to: 4, by: 0.005) {
                    XCTAssertEqual(volume(mix, at: start + time), settings.gain(at: time, duration: 4), accuracy: 1e-4,
                                   "\(time) seconds after \(start)")
                }
            }
        }
    }

    func testLongVolumeChangesStayFast() throws {
        let keys = AudioSettings(volume: 0, fadeIn: nil, fadeOut: nil, keyframes: [.init(time: 200, volume: 1)], ducking: nil)
        let start = clock()
        let mix = try mix(keys, duration: 200)
        // 20,000 ramps take a few hundredths of a second, or half a minute in playing order.
        XCTAssertLessThan(Double(clock() - start) / Double(CLOCKS_PER_SEC), 5)
        XCTAssertEqual(volume(mix, at: 150), 0.75, accuracy: 1e-4)
    }

    func testInvalidAudioAutomation() {
        let duplicate = VolumeKey(time: 0.2, volume: 0.8)
        let invalid = AudioSettings(volume: 1, fadeIn: nil, fadeOut: nil, keyframes: [duplicate,duplicate], ducking: nil)
        XCTAssertThrowsError(try invalid.check(duration: 4))
        let fades = AudioSettings(volume: 1, fadeIn: 2, fadeOut: 3, keyframes: nil, ducking: nil)
        XCTAssertThrowsError(try fades.check(duration: 4))
        let bad = Ducking(thresholdDB: -36, floor: 0.1, attack: 0, hold: 0.1, release: 1)
        XCTAssertThrowsError(try bad.check())
    }

    func testPausePlanKeepsEndsAndMapsTimeAcrossTwoEdits() throws {
        var levels = [Double](repeating: -18, count: 500)
        for range in [0..<55,100..<160,180..<205,250..<310,440..<500] {
            for i in range { levels[i] = -70 }
        }
        let cuts = try AudioLevels(db: levels).pauses(duration: 10, fps: 30, threshold: -50, minimum: 1, retain: 0.6)
        XCTAssertEqual(cuts.count, 2)
        XCTAssertEqual(cuts.first?.cutStart, 2.3)
        XCTAssertEqual(cuts.first?.cutEnd, 2.9)
        XCTAssertEqual(try XCTUnwrap(cuts.last).outputTime, 4.7, accuracy: 1e-6)
    }

    func testFrameMatchingUsesMeanBrightnessChange() {
        XCTAssertEqual(CutMatcher.difference([0,255], [0,255]), 0)
        XCTAssertEqual(CutMatcher.difference([0,255], [255,255]), 0.5)
        XCTAssertEqual(CutMatcher.difference([], [255]), 1)
    }

    /// Every cut has one shift where both sides look the same, except the last.
    /// The movie holds one frame for half a second, as screen recordings do.
    func testCutsMoveToTheMatchingFrames() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        defer { try? FileManager.default.removeItem(at: url) }
        let shifts = [2, -2, 0, 1, -1]
        var levels = [UInt8](repeating: 0, count: 260)
        var candidates = [Pause]()
        for cut in 0...shifts.count {
            let start = 20 + cut*40
            let end = start + 10
            for offset in -2...2 {
                levels[start + offset - 1] = UInt8(60 + 10*offset)
                levels[end + offset] = UInt8(200 + 10*offset)
            }
            if cut < shifts.count { levels[end + shifts[cut]] = levels[start + shifts[cut] - 1] }
            candidates.append(Pause(start: 0, end: 0, cutStart: Double(start)/30, cutEnd: Double(end)/30, outputTime: 0))
        }
        let held = 111..<126 // The third cut ends on frame 110.
        try await grayMovie(url, levels: levels, without: held)

        let edits = try await CutMatcher(asset: AVURLAsset(url: url), fps: 30).matched(candidates, retain: 0.66)

        XCTAssertEqual(edits.count, shifts.count)
        for (cut, edit) in edits.enumerated() {
            let start = 20 + cut*40 + shifts[cut]
            XCTAssertEqual(edit.cutStart, Double(start)/30)
            XCTAssertEqual(edit.cutEnd, Double(start + 10)/30)
            XCTAssertEqual(edit.outputTime, Double(start - cut*10)/30, accuracy: 1e-9)
        }
    }

    private func grayMovie(_ url: URL, levels: [UInt8], without missing: Range<Int>) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 320, AVVideoHeightKey: 180
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: 320, kCVPixelBufferHeightKey as String: 180
        ])
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for (frame, level) in levels.enumerated() where !missing.contains(frame) {
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 1_000_000) }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, try XCTUnwrap(adaptor.pixelBufferPool), &buffer)
            let pixels = try XCTUnwrap(buffer)
            CVPixelBufferLockBaseAddress(pixels, [])
            memset(CVPixelBufferGetBaseAddress(pixels), Int32(level), CVPixelBufferGetDataSize(pixels))
            CVPixelBufferUnlockBaseAddress(pixels, [])
            XCTAssertTrue(adaptor.append(pixels, withPresentationTime: CMTime(value: Int64(frame), timescale: 30)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
    }

    func testIsolationRejectsInvalidStrengthAndExistingOutput() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let input = folder.appendingPathComponent("input.wav")
        let existing = folder.appendingPathComponent("existing.wav")
        try Data("keep".utf8).write(to: existing)
        func failure(_ output: String, _ strength: Double) async -> String? {
            do {
                try await isolateVoice(input, to: folder.appendingPathComponent(output), strength: strength)
                return nil
            } catch { return String(describing: error) }
        }
        for strength in [-1, 101, Double.nan] {
            let message = await failure("new.wav", strength)
            XCTAssertEqual(message, "Expected a strength from 0 to 100")
        }
        for output in ["existing.wav", "new.mp3"] {
            let message = await failure(output, 100)
            XCTAssertEqual(message, "Expected new WAV file")
        }
        XCTAssertEqual(try Data(contentsOf: existing), Data("keep".utf8))
    }

    func testMutedByDefaultAndCopyRequiresUnchangedAudio() throws {
        let decoder = JSONDecoder()
        let overlay = try decoder.decode(Layer.self, from: Data(#"{"style":"video"}"#.utf8))
        XCTAssertNil(overlay.audio)
        let source = #"{"mode":"copy","clips":[{"file":"v.mov"}],"audio":{"volume":0.5}}"#
        let recipe = try decoder.decode(Recipe.self, from: Data(source.utf8))
        XCTAssertThrowsError(try recipe.check())
    }
}
