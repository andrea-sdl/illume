import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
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

    private func mix(_ settings: AudioSettings, sidechain: [AudioLevels] = [], start: Double = 0, duration: Double) throws -> AVAudioMixInputParameters {
        let composition = AVMutableComposition()
        let track = try XCTUnwrap(composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid))
        return MixInput(track: track, settings: settings, start: start, duration: duration).parameters(sidechain: sidechain)
    }

    /// Reference volume at timeline time `time` using the direct analytical formulas.
    private func expectedVolume(_ settings: AudioSettings, sidechain: [AudioLevels], start: Double, duration: Double, at time: Double) -> Double {
        let local = max(0, min(duration, time - start))
        let base = settings.gain(at: local, duration: duration)
        guard let duck = settings.ducking else { return base }
        let ranges = sidechain.flatMap { $0.activeRanges(threshold: duck.thresholdDB, hold: duck.hold) }.filter {
            $0.upperBound + duck.release > start && $0.lowerBound - duck.attack < start + duration
        }.sorted { $0.lowerBound < $1.lowerBound }
        return base * duck.gain(at: time, ranges: ranges)
    }

    private func assertMixParity(_ settings: AudioSettings, sidechain: [AudioLevels] = [],
                                 start: Double = 0, duration: Double, step: Double = 0.001,
                                 accuracy: Double = 1e-4, file: StaticString = #filePath, line: UInt = #line) throws {
        let params = try mix(settings, sidechain: sidechain, start: start, duration: duration)
        let count = Int((duration / step).rounded(.down))
        for i in 0..<count {
            let local = Double(i) * step
            let timeline = start + local
            let actual = volume(params, at: timeline)
            let expected = expectedVolume(settings, sidechain: sidechain, start: start, duration: duration, at: timeline)
            XCTAssertEqual(actual, expected, accuracy: accuracy,
                           "Mismatch at local=\(local) (timeline=\(timeline))", file: file, line: line)
        }
        if duration > 1e-5 {
            let nearEnd = duration - 1e-5
            let timeline = start + nearEnd
            let actual = volume(params, at: timeline)
            let expected = expectedVolume(settings, sidechain: sidechain, start: start, duration: duration, at: timeline)
            XCTAssertEqual(actual, expected, accuracy: accuracy,
                           "Mismatch near end local=\(nearEnd) (timeline=\(timeline))", file: file, line: line)
        }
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
                try assertMixParity(settings, start: start, duration: 4, step: 0.001, accuracy: 1e-5)
            }
        }
    }

    func testKeyframesOnlyAndDensePauseKeyframesExactParity() throws {
        // Dense planPauses-style keyframes: rapid duck-and-restore ramps plus flat holds.
        var keys = [VolumeKey(time: 0, volume: 0.9)]
        for i in 0..<25 {
            let base = Double(i) * 0.2 + 0.05
            keys.append(.init(time: base, volume: 0.9))
            keys.append(.init(time: base + 0.02, volume: 0.05))
            keys.append(.init(time: base + 0.10, volume: 0.05))
            keys.append(.init(time: base + 0.13, volume: 0.9))
        }
        keys.append(.init(time: 5.5, volume: 0.3))
        let settings = AudioSettings(volume: 0.5, fadeIn: nil, fadeOut: nil, keyframes: keys, ducking: nil)
        try settings.check(duration: 5.5)
        try assertMixParity(settings, start: 0.35, duration: 5.5, step: 0.001, accuracy: 1e-5)
    }

    func testDuckingCrossoverAndMultipleSidechainsExactParity() throws {
        // Two sidechain tracks with overlapping, nested, touching, and closely spaced active regions
        // so release and attack ramps collide and form V-shaped peaks at t_cross.
        var db1 = [Double](repeating: -80, count: 250) // 5.0s at 20ms step
        var db2 = [Double](repeating: -80, count: 250)
        // Overlapping & touching across two tracks around [0.4..0.7]
        for i in 20..<30 { db1[i] = -18 }
        for i in 25..<35 { db2[i] = -22 }
        // Closely spaced bursts so release (0.35s) overlaps next attack (0.15s) -> exact V-peak at t_cross
        for i in 45..<50 { db1[i] = -15 }   // 0.90..<1.00 (+hold 0.04 -> 1.04)
        for i in 62..<68 { db2[i] = -20 }   // 1.24..<1.36 (+hold 0.04 -> 1.40): gap 0.20 < 0.35+0.15
        for i in 75..<78 { db1[i] = -12 }   // 1.50..<1.56 (+hold 0.04 -> 1.60): gap 0.10 < 0.50
        // Well-separated burst
        for i in 140..<160 { db1[i] = -16 } // 2.80..<3.20
        // Bursts outside [start, start + duration]
        for i in 0..<4 { db1[i] = -10 }     // 0.00..<0.08
        for i in 230..<245 { db2[i] = -10 } // 4.60..<4.90

        let sidechain = [AudioLevels(db: db1), AudioLevels(db: db2)]
        let duck = Ducking(thresholdDB: -40, floor: 0.15, attack: 0.15, hold: 0.04, release: 0.35)
        let settings = AudioSettings(volume: 0.85, fadeIn: nil, fadeOut: nil, keyframes: nil, ducking: duck)
        try settings.check(duration: 3.0)

        // Clip starts at 0.5s and lasts 3.0s (covers [0.5, 3.5], slicing out outer ranges and starting mid-range).
        try assertMixParity(settings, sidechain: sidechain, start: 0.5, duration: 3.0, step: 0.001, accuracy: 1e-5)

        // Verify the exact V-peak crossover between 1.04 and 1.24:
        // t_cross = (1.04 * 0.15 + 1.24 * 0.35) / 0.50 = 1.18
        let params = try mix(settings, sidechain: sidechain, start: 0.5, duration: 3.0)
        let expectedPeak = expectedVolume(settings, sidechain: sidechain, start: 0.5, duration: 3.0, at: 1.18)
        XCTAssertEqual(volume(params, at: 1.18), expectedPeak, accuracy: 1e-5)
    }

    func testOverlappingFadesKeyframesAndDuckingParity() throws {
        // Two-way quadratic overlaps (fadeIn + ducking, keyframes + ducking) stay strictly within 1e-4.
        var db = [Double](repeating: -80, count: 250)
        for i in 10..<25 { db[i] = -15 }   // 0.20..<0.50 (overlaps fadeIn)
        for i in 35..<50 { db[i] = -15 }   // 0.70..<1.00 (overlaps fadeIn + crossover)
        for i in 90..<120 { db[i] = -18 }  // 1.80..<2.40 (overlaps keyframes)
        for i in 160..<185 { db[i] = -14 } // 3.20..<3.70 (overlaps fadeOut)
        let sidechain = [AudioLevels(db: db)]
        let duck = Ducking(thresholdDB: -36, floor: 0.2, attack: 0.2, hold: 0.02, release: 0.35)
        let twoWay = AudioSettings(
            volume: 0.9,
            fadeIn: 1.2,
            fadeOut: 1.2,
            keyframes: [
                .init(time: 1.5, volume: 0.9),
                .init(time: 2.5, volume: 0.4),
                .init(time: 2.8, volume: 0.9)
            ],
            ducking: duck
        )
        try twoWay.check(duration: 4.0)
        try assertMixParity(twoWay, sidechain: sidechain, start: 0.0, duration: 4.0, step: 0.001, accuracy: 1e-4)

        // All 3 factors (fades + keyframes + ducking) ramping simultaneously (cubic product regions).
        let threeWay = AudioSettings(
            volume: 0.3,
            fadeIn: 1.5,
            fadeOut: 1.5,
            keyframes: [
                .init(time: 0.8, volume: 0.9),
                .init(time: 1.6, volume: 0.4),
                .init(time: 2.5, volume: 0.9),
                .init(time: 3.5, volume: 0.3),
                .init(time: 4.0, volume: 0.7)
            ],
            ducking: duck
        )
        try threeWay.check(duration: 4.0)
        try assertMixParity(threeWay, sidechain: sidechain, start: 0.0, duration: 4.0, step: 0.001, accuracy: 2e-4)
        try assertMixParity(threeWay, sidechain: sidechain, start: 0.25, duration: 4.0, step: 0.001, accuracy: 2e-4)
    }

    func testEdgeCasesZeroTinyFullFadeAndOutOfBoundsRanges() throws {
        // Zero-duration clip
        let zeroSettings = AudioSettings(volume: 0.6, fadeIn: 0, fadeOut: 0, keyframes: [.init(time: 0, volume: 0.4)], ducking: nil)
        try zeroSettings.check(duration: 0)
        let zeroParams = try mix(zeroSettings, start: 1.0, duration: 0)
        XCTAssertEqual(volume(zeroParams, at: 1.0), 0.4, accuracy: 1e-5)

        // Tiny clip (1 ms) with fadeIn + fadeOut == duration
        let tinySettings = AudioSettings(volume: 0.9, fadeIn: 0.0005, fadeOut: 0.0005, keyframes: nil, ducking: nil)
        try tinySettings.check(duration: 0.001)
        try assertMixParity(tinySettings, start: 0.2, duration: 0.001, step: 0.0001, accuracy: 1e-5)

        // fadeIn + fadeOut == duration with keyframes at t == 0 and t == duration + ducking
        var db = [Double](repeating: -80, count: 300)
        for i in 0..<5 { db[i] = -10 }     // Before start
        for i in 80..<95 { db[i] = -15 }   // Inside clip [1.0, 3.0]
        for i in 220..<240 { db[i] = -10 } // After start + duration
        let duck = Ducking(thresholdDB: -40, floor: 0.25, attack: 0.2, hold: 0.02, release: 0.25)
        let fullFade = AudioSettings(
            volume: 0.5,
            fadeIn: 1.0,
            fadeOut: 1.0,
            keyframes: [.init(time: 0, volume: 0.4), .init(time: 1.0, volume: 1.0), .init(time: 2.0, volume: 0.6)],
            ducking: duck
        )
        try fullFade.check(duration: 2.0)
        try assertMixParity(fullFade, sidechain: [AudioLevels(db: db)], start: 1.0, duration: 2.0, step: 0.001, accuracy: 2e-4)

        // Ranges strictly outside [start, start + duration] -> constant base gain
        let outsideOnly = AudioSettings(volume: 0.75, fadeIn: nil, fadeOut: nil, keyframes: nil, ducking: duck)
        try assertMixParity(outsideOnly, sidechain: [AudioLevels(db: db)], start: 3.5, duration: 0.5, step: 0.01, accuracy: 1e-5)
    }

    func testMakeAudioMixSharesSidechainAcrossMultipleDuckedOverlays() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let wavURL = folder.appendingPathComponent("voice.wav")
        // 2-second 48 kHz mono 16-bit PCM WAV with a loud burst during [0.5s, 1.0s]
        let sampleRate = 48000
        let totalSamples = sampleRate * 2
        var pcm = [Int16](repeating: 0, count: totalSamples)
        for i in (sampleRate / 2)..<sampleRate {
            pcm[i] = Int16(16000.0 * sin(2.0 * .pi * 440.0 * Double(i) / Double(sampleRate)))
        }
        var wav = Data()
        func appendLE<T: FixedWidthInteger>(_ v: T) {
            var le = v.littleEndian
            wav.append(Data(bytes: &le, count: MemoryLayout<T>.size))
        }
        let dataBytes = UInt32(totalSamples * 2)
        wav.append(contentsOf: "RIFF".utf8); appendLE(UInt32(36) + dataBytes)
        wav.append(contentsOf: "WAVEfmt ".utf8); appendLE(UInt32(16))
        appendLE(UInt16(1)); appendLE(UInt16(1))
        appendLE(UInt32(sampleRate)); appendLE(UInt32(sampleRate * 2))
        appendLE(UInt16(2)); appendLE(UInt16(16))
        wav.append(contentsOf: "data".utf8); appendLE(dataBytes)
        pcm.withUnsafeBytes { wav.append(contentsOf: $0) }
        try wav.write(to: wavURL)

        let source = AVURLAsset(url: wavURL)
        let loadedTracks = try await source.loadTracks(withMediaType: .audio)
        let sourceTrack = try XCTUnwrap(loadedTracks.first)
        let composition = AVMutableComposition()
        let full = CMTimeRange(start: .zero, duration: CMTime(value: 2, timescale: 1))
        let main = try XCTUnwrap(composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid))
        let overlay1 = try XCTUnwrap(composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid))
        let overlay2 = try XCTUnwrap(composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid))
        try main.insertTimeRange(full, of: sourceTrack, at: .zero)
        try overlay1.insertTimeRange(full, of: sourceTrack, at: .zero)
        try overlay2.insertTimeRange(full, of: sourceTrack, at: .zero)

        let duck1 = Ducking(thresholdDB: -36, floor: 0.2, attack: 0.1, hold: 0.04, release: 0.2)
        let duck2 = Ducking(thresholdDB: -36, floor: 0.4, attack: 0.15, hold: 0.04, release: 0.25)
        let inputs = [
            MixInput(track: overlay1, settings: AudioSettings(volume: 0.8, fadeIn: nil, fadeOut: nil, keyframes: nil, ducking: duck1), start: 0, duration: 2),
            MixInput(track: overlay2, settings: AudioSettings(volume: 0.6, fadeIn: nil, fadeOut: nil, keyframes: nil, ducking: duck2), start: 0.2, duration: 1.8)
        ]
        let audioMix = try XCTUnwrap(try makeAudioMix(composition, main: main, settings: nil, overlays: inputs, duration: 2))
        XCTAssertEqual(audioMix.inputParameters.count, 2)
        // During the burst at 0.75s, both overlays are ducked to volume * floor.
        XCTAssertEqual(volume(audioMix.inputParameters[0], at: 0.75), 0.8 * 0.2, accuracy: 1e-4)
        XCTAssertEqual(volume(audioMix.inputParameters[1], at: 0.75), 0.6 * 0.4, accuracy: 1e-4)
        // At the end of each overlay's release ramp (1.04 + release), volume is restored to base volume.
        XCTAssertEqual(volume(audioMix.inputParameters[0], at: 1.239), 0.8, accuracy: 5e-3)
        XCTAssertEqual(volume(audioMix.inputParameters[1], at: 1.289), 0.6, accuracy: 5e-3)
    }

    func testLongVolumeChangesStayFast() throws {
        let keys = AudioSettings(volume: 0, fadeIn: nil, fadeOut: nil, keyframes: [.init(time: 200, volume: 1)], ducking: nil)
        let start = clock()
        let mix = try mix(keys, duration: 200)
        // Exact single ramp finishes immediately.
        XCTAssertLessThan(Double(clock() - start) / Double(CLOCKS_PER_SEC), 1)
        XCTAssertEqual(volume(mix, at: 150), 0.75, accuracy: 1e-4)
    }

    func testOneHourDenseDuckingAndKeyframesBuildsInMilliseconds() throws {
        let duration = 3600.0
        // 3,000 speech ranges across 1 hour (one every 1.2s, active for 0.4s)
        var db = [Double](repeating: -80, count: Int(duration / AudioLevels.step))
        for i in 0..<3000 {
            let startBin = i * 60 + 5
            for bin in startBin..<(startBin + 20) where bin < db.count {
                db[bin] = -18
            }
        }
        let sidechain = [AudioLevels(db: db)]
        let duck = Ducking(thresholdDB: -40, floor: 0.2, attack: 0.08, hold: 0.04, release: 0.25)

        // 6,000 keyframes across 1 hour
        var keyframes = [VolumeKey]()
        keyframes.reserveCapacity(6000)
        for i in 0..<6000 {
            let time = Double(i + 1) * (duration / 6000.0)
            let vol = (i % 2 == 0) ? 0.9 : 0.3
            keyframes.append(.init(time: time, volume: vol))
        }

        let duckOnly = AudioSettings(volume: 0.8, fadeIn: 1.0, fadeOut: 1.0, keyframes: nil, ducking: duck)
        let keysOnly = AudioSettings(volume: 0.8, fadeIn: 1.0, fadeOut: 1.0, keyframes: keyframes, ducking: nil)

        let t0 = ContinuousClock.now
        let duckMix = try mix(duckOnly, sidechain: sidechain, duration: duration)
        let duckElapsed = ContinuousClock.now - t0

        let t1 = ContinuousClock.now
        let keysMix = try mix(keysOnly, duration: duration)
        let keysElapsed = ContinuousClock.now - t1

        XCTAssertLessThan(duckElapsed, .milliseconds(500), "1-hr 3,000-range ducking took \(duckElapsed)")
        XCTAssertLessThan(keysElapsed, .milliseconds(500), "1-hr 6,000-keyframe mix took \(keysElapsed)")

        // Spot-check accuracy across the 1-hour timeline.
        for sampleTime in [0.05, 0.5, 1.1, 600.25, 1800.6, 3599.5] {
            XCTAssertEqual(volume(duckMix, at: sampleTime),
                           expectedVolume(duckOnly, sidechain: sidechain, start: 0, duration: duration, at: sampleTime),
                           accuracy: 1e-4)
            XCTAssertEqual(volume(keysMix, at: sampleTime),
                           expectedVolume(keysOnly, sidechain: [], start: 0, duration: duration, at: sampleTime),
                           accuracy: 1e-4)
        }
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
