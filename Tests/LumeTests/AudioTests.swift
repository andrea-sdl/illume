import AppKit
import AVFoundation
import CoreAudio
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import Metal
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
        var rawRanges = [Range<Double>]()
        for level in sidechain {
            rawRanges.append(contentsOf: level.activeRanges(threshold: duck.thresholdDB, hold: duck.hold))
        }
        let filtered = rawRanges.filter { range in
            range.upperBound + duck.release > start && range.lowerBound - duck.attack < start + duration
        }
        let ranges = filtered.sorted { $0.lowerBound < $1.lowerBound }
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
        let audioMix = try XCTUnwrap(try makeAudioMix(composition, main: [main], settings: nil, overlays: inputs, duration: 2))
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

    // MARK: - LoudnessMeter vDSP Parity Tests

    /// Local scalar reference matching the original BS.1770 meter formula, generalized to `channels`.
    private struct ScalarLoudnessReference {
        private struct Filter {
            let b0, b1, b2, a1, a2: Double
            var x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0

            mutating func next(_ x: Double) -> Double {
                let y = b0 * x + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
                (x2, x1, y2, y1) = (x1, x, y1, y)
                return y
            }
        }
        private static let shelf = Filter(b0: 1.53512485958697, b1: -2.69169618940638, b2: 1.19839281085285,
                                          a1: -1.69065929318241, a2: 0.73248077421585)
        private static let highPass = Filter(b0: 1, b1: -2, b2: 1, a1: -1.99004745483398, a2: 0.99007225036621)
        private static let taps = 12
        private static let stepFrames = 4800
        private static let phases: [[Double]] = (0..<4).map { phase in
            let weights = (0..<taps).map { tap -> Double in
                let x = Double(tap - taps / 2 + 1) - Double(phase) / 4
                if x == 0 { return 1 }
                return sin(.pi * x) / (.pi * x) * (0.5 + 0.5 * cos(.pi * x / Double(taps / 2 + 1)))
            }
            let total = weights.reduce(0, +)
            return weights.map { $0 / total }
        }

        let channels: Int
        private var filters: [(Filter, Filter)]
        private var recent: [[Double]]
        private var position = 0
        private var peak = 0.0
        private var energy = 0.0
        private var steps = [Double]()
        private var frames = 0

        init(channels: Int = 2) {
            self.channels = channels
            self.filters = Array(repeating: (Self.shelf, Self.highPass), count: channels)
            self.recent = [[Double]](repeating: [Double](repeating: 0, count: 2 * Self.taps), count: channels)
        }

        mutating func add(_ samples: [Float]) {
            for frame in 0..<(samples.count / channels) {
                for channel in 0..<channels {
                    let value = Double(samples[frame * channels + channel])
                    let weighted = filters[channel].1.next(filters[channel].0.next(value))
                    energy += weighted * weighted
                    recent[channel][position] = value
                    recent[channel][position + Self.taps] = value
                    let oldest = (position + 1) % Self.taps
                    for phase in 0..<4 {
                        var sum = 0.0
                        for tap in 0..<Self.taps { sum += Self.phases[phase][tap] * recent[channel][oldest + tap] }
                        peak = max(peak, abs(sum))
                    }
                }
                position = (position + 1) % Self.taps
                frames += 1
                if frames % Self.stepFrames == 0 {
                    steps.append(energy)
                    energy = 0
                }
            }
        }

        func rawMeasurements() -> (integratedLUFS: Double?, truePeakDB: Double?, seconds: Double) {
            var blocks = [Double]()
            if steps.count >= 4 {
                blocks = (0...(steps.count - 4)).map { steps[$0..<($0 + 4)].reduce(0, +) / Double(4 * Self.stepFrames) }
            }
            func level(_ power: Double) -> Double { -0.691 + 10 * log10(max(1e-12, power)) }
            func mean(_ values: [Double]) -> Double? { values.isEmpty ? nil : values.reduce(0, +) / Double(values.count) }
            let audible = blocks.filter { level($0) > -70 }
            let integrated = mean(audible).flatMap { average in mean(audible.filter { level($0) > level(average) - 10 }) }
            return (integrated.map(level), peak > 0 ? 20 * log10(peak) : nil, Double(frames) / 48000)
        }
    }

    private func assertParity(samples: [Float], channels: Int, chunkSizes: [Int],
                              label: String, file: StaticString = #filePath, line: UInt = #line) {
        var ref = ScalarLoudnessReference(channels: channels)
        ref.add(samples)
        let expected = ref.rawMeasurements()

        var meter = LoudnessMeter(channels: channels)
        let totalFrames = samples.count / channels
        var cursor = 0
        var chunkIdx = 0
        while cursor < totalFrames {
            let chunkFrames = min(chunkSizes[chunkIdx % chunkSizes.count], totalFrames - cursor)
            let start = cursor * channels
            let end = (cursor + chunkFrames) * channels
            meter.add(Array(samples[start..<end]))
            cursor += chunkFrames
            chunkIdx += 1
        }
        let actual = meter.rawMeasurements()

        XCTAssertEqual(actual.seconds, expected.seconds, accuracy: 1e-12, "\(label) seconds", file: file, line: line)
        if let expLUFS = expected.integratedLUFS {
            XCTAssertNotNil(actual.integratedLUFS, "\(label) integratedLUFS", file: file, line: line)
            if let actLUFS = actual.integratedLUFS {
                XCTAssertEqual(actLUFS, expLUFS, accuracy: 1e-9, "\(label) integratedLUFS", file: file, line: line)
            }
        } else {
            XCTAssertNil(actual.integratedLUFS, "\(label) integratedLUFS nil", file: file, line: line)
        }
        if let expTP = expected.truePeakDB {
            XCTAssertNotNil(actual.truePeakDB, "\(label) truePeakDB", file: file, line: line)
            if let actTP = actual.truePeakDB {
                XCTAssertEqual(actTP, expTP, accuracy: 1e-9, "\(label) truePeakDB", file: file, line: line)
            }
        } else {
            XCTAssertNil(actual.truePeakDB, "\(label) truePeakDB nil", file: file, line: line)
        }
    }

    func testLoudnessMeterParityAcrossSignalsAndChunkBoundaries() {
        let rate = 48000.0
        let frames = 48000 // 1.0 s (10 steps = 7 overlapping 400 ms blocks)
        let oddChunks = [7, 13, 1, 1024, 5000, 4799, 4800, 4801, 19]

        // 1. Steady 997 Hz stereo tone with asymmetric channels
        var steady = [Float](repeating: 0, count: frames * 2)
        for i in 0..<frames {
            let t = Double(i) / rate
            steady[i * 2] = Float(0.25 * sin(2 * .pi * 997 * t))
            steady[i * 2 + 1] = Float(0.15 * cos(2 * .pi * 440 * t))
        }
        assertParity(samples: steady, channels: 2, chunkSizes: [frames], label: "steady-single")
        assertParity(samples: steady, channels: 2, chunkSizes: oddChunks, label: "steady-odd-chunks")

        // 2. Pure silence
        let silence = [Float](repeating: 0, count: frames * 2)
        assertParity(samples: silence, channels: 2, chunkSizes: [7, 13, 1024, 5000], label: "silence")

        // 3. Impulses (early, mid, and within the final 6 samples of the stream)
        var impulses = [Float](repeating: 0, count: frames * 2)
        impulses[0] = 0.5
        impulses[100 * 2 + 1] = -0.8
        impulses[24000 * 2] = 0.9
        impulses[(frames - 2) * 2 + 1] = 0.95
        assertParity(samples: impulses, channels: 2, chunkSizes: [7, 13, 1024, 5000], label: "impulses")

        // 4. Inter-sample true peaks (> 0 dBTP): fs/4 = 12 kHz square-like phase (+a, +a, -a, -a)
        // Raw sample max is 0.95 (-0.45 dBFS), while 4x oversampled peak is > 1.0 (> +2 dBTP).
        var interSample = [Float](repeating: 0, count: frames * 2)
        // Early moderate peak so L1-norm skip is exercised on quiet section, followed by >0 dBTP burst.
        interSample[50 * 2] = 0.4
        for i in 12000..<14000 {
            let sign: Float = ((i / 2) % 2 == 0) ? 1.0 : -1.0
            interSample[i * 2] = 0.95 * sign
            interSample[i * 2 + 1] = 0.2 * Float(sin(2 * .pi * 1000 * Double(i) / rate))
        }
        var tpMeter = LoudnessMeter(channels: 2)
        tpMeter.add(interSample)
        let tpRaw = tpMeter.rawMeasurements()
        XCTAssertGreaterThan(tpRaw.truePeakDB ?? -100, 0.0, "Expected inter-sample true peak above 0 dBTP")
        assertParity(samples: interSample, channels: 2, chunkSizes: oddChunks, label: "inter-sample-tp")

        // 5. Empty and partial-frame inputs match no-op behavior
        var emptyMeter = LoudnessMeter(channels: 2)
        emptyMeter.add([])
        emptyMeter.add([0.5])
        XCTAssertNil(emptyMeter.result().integratedLUFS)
        XCTAssertNil(emptyMeter.result().truePeakDB)
        XCTAssertEqual(emptyMeter.result().seconds, 0)
    }

    func testLoudnessMeterParityAcrossChannelCountsAndPlanarBuffers() throws {
        let rate = 48000.0
        let frames = 28800 // 0.6 s (6 steps)
        let chunkSizes = [7, 13, 1024, 5000]

        for channels in [1, 2, 6] {
            var samples = [Float](repeating: 0, count: frames * channels)
            for i in 0..<frames {
                let t = Double(i) / rate
                for ch in 0..<channels {
                    let freq = 200.0 + Double(ch) * 337.0
                    let amp = 0.1 + 0.08 * Double(ch)
                    // Mix in a brief fs/4 inter-sample burst on the last channel
                    let burst: Double = (ch == channels - 1 && i >= 10000 && i < 10200)
                        ? (((i / 2) % 2 == 0) ? 0.92 : -0.92) : 0.0
                    samples[i * channels + ch] = Float(max(-0.99, min(0.99, amp * sin(2 * .pi * freq * t) + burst)))
                }
            }
            assertParity(samples: samples, channels: channels, chunkSizes: chunkSizes, label: "ch-\(channels)")

            // Also verify planar (non-interleaved) AudioBufferList ingestion against scalar reference.
            var ref = ScalarLoudnessReference(channels: channels)
            ref.add(samples)
            let expected = ref.rawMeasurements()

            var planarMeter = LoudnessMeter(channels: channels)
            let abl = AudioBufferList.allocate(maximumBuffers: channels)
            defer { free(abl.unsafeMutablePointer) }
            var cursor = 0
            var idx = 0
            while cursor < frames {
                let n = min(chunkSizes[idx % chunkSizes.count], frames - cursor)
                var planar = [Float](repeating: 0, count: channels * n)
                for ch in 0..<channels {
                    for i in 0..<n { planar[ch * n + i] = samples[(cursor + i) * channels + ch] }
                }
                try planar.withUnsafeMutableBufferPointer { buf in
                    let base = buf.baseAddress!
                    for ch in 0..<channels {
                        abl[ch] = AudioBuffer(
                            mNumberChannels: 1,
                            mDataByteSize: UInt32(n * MemoryLayout<Float>.stride),
                            mData: UnsafeMutableRawPointer(base + ch * n)
                        )
                    }
                    try planarMeter.add(abl, frames: n)
                }
                cursor += n
                idx += 1
            }
            let actual = planarMeter.rawMeasurements()
            XCTAssertEqual(try XCTUnwrap(actual.integratedLUFS), try XCTUnwrap(expected.integratedLUFS),
                           accuracy: 1e-9, "planar ch-\(channels) LUFS")
            XCTAssertEqual(try XCTUnwrap(actual.truePeakDB), try XCTUnwrap(expected.truePeakDB),
                           accuracy: 1e-9, "planar ch-\(channels) dBTP")
            XCTAssertEqual(actual.seconds, expected.seconds, accuracy: 1e-12, "planar ch-\(channels) seconds")

            // Verify interleaved AudioBufferList ingestion too.
            var interleavedMeter = LoudnessMeter(channels: channels)
            let interleavedABL = AudioBufferList.allocate(maximumBuffers: 1)
            defer { free(interleavedABL.unsafeMutablePointer) }
            var interleavedCopy = samples
            try interleavedCopy.withUnsafeMutableBufferPointer { buf in
                interleavedABL[0] = AudioBuffer(
                    mNumberChannels: UInt32(channels),
                    mDataByteSize: UInt32(samples.count * MemoryLayout<Float>.stride),
                    mData: UnsafeMutableRawPointer(buf.baseAddress!)
                )
                try interleavedMeter.add(interleavedABL, frames: frames)
            }
            let interActual = interleavedMeter.rawMeasurements()
            XCTAssertEqual(try XCTUnwrap(interActual.integratedLUFS), try XCTUnwrap(expected.integratedLUFS),
                           accuracy: 1e-9, "interleaved ABL ch-\(channels) LUFS")
            XCTAssertEqual(try XCTUnwrap(interActual.truePeakDB), try XCTUnwrap(expected.truePeakDB),
                           accuracy: 1e-9, "interleaved ABL ch-\(channels) dBTP")
            XCTAssertEqual(interActual.seconds, expected.seconds, accuracy: 1e-12, "interleaved ABL ch-\(channels) seconds")
        }
    }

    func testMeasureLoudnessSupportsMonoStereoAndSixChannelFiles() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        for channels in [1, 2, 6] {
            let url = folder.appendingPathComponent("tone_\(channels)ch.wav")
            try writeTestWAV(to: url, channels: channels, frames: 48000, amplitude: 0.1)
            let loudness = try await measureLoudness(url)
            XCTAssertEqual(loudness.seconds, 1.0, accuracy: 0.01, "ch-\(channels) duration")
            XCTAssertNotNil(loudness.integratedLUFS, "ch-\(channels) LUFS")
            XCTAssertNotNil(loudness.truePeakDB, "ch-\(channels) dBTP")
        }
    }

    private func writeTestWAV(to url: URL, channels: Int, frames: Int, amplitude: Float) throws {
        let format: AVAudioFormat
        if channels > 2 {
            let layout = try XCTUnwrap(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_MPEG_5_1_A))
            format = AVAudioFormat(standardFormatWithSampleRate: 48000, channelLayout: layout)
        } else {
            format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: AVAudioChannelCount(channels)))
        }
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
        buffer.frameLength = AVAudioFrameCount(frames)
        let channelData = try XCTUnwrap(buffer.floatChannelData)
        for ch in 0..<channels {
            for i in 0..<frames {
                channelData[ch][i] = amplitude * sin(Float(2 * Double.pi * 997 * Double(i) / 48000))
            }
        }
        var settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 48000,
            AVNumberOfChannelsKey: channels,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        if channels > 2, let layout = format.channelLayout {
            var acl = layout.layout.pointee
            settings[AVChannelLayoutKey] = Data(bytes: &acl, count: MemoryLayout<AudioChannelLayout>.size)
        }
        let file = try AVAudioFile(forWriting: url, settings: settings)
        try file.write(from: buffer)
    }

    // MARK: - Audio-Only Recipe Loudness Parity Tests

    private func writeSolidMovie(to url: URL, width: Int = 160, height: Int = 90, frames: Int = 60, rate: Int32 = 30) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
            ]
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height
        ])
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<frames {
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 1_000_000) }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, try XCTUnwrap(adaptor.pixelBufferPool), &buffer)
            let pixels = try XCTUnwrap(buffer)
            CVPixelBufferLockBaseAddress(pixels, [])
            memset(CVPixelBufferGetBaseAddress(pixels), 96, CVPixelBufferGetDataSize(pixels))
            CVPixelBufferUnlockBaseAddress(pixels, [])
            XCTAssertTrue(adaptor.append(pixels, withPresentationTime: CMTime(value: Int64(frame), timescale: rate)))
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: Int64(frames), timescale: rate))
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
    }

    private func writeToneWAV(to url: URL, seconds: Double, amplitude: Double, frequency: Double = 997,
                              from start: Double = 0, until end: Double? = nil) throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2))
        let count = Int(seconds * 48000)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)))
        buffer.frameLength = AVAudioFrameCount(count)
        let startFrame = Int(start * 48000)
        let endFrame = Int((end ?? seconds) * 48000)
        let data = try XCTUnwrap(buffer.floatChannelData)
        for ch in 0..<2 {
            let phase = ch == 0 ? 0.0 : 0.4
            for i in 0..<count {
                if i >= startFrame && i < endFrame {
                    data[ch][i] = Float(amplitude * sin(2 * .pi * frequency * Double(i) / 48000 + phase))
                } else {
                    data[ch][i] = 0
                }
            }
        }
        let file = try AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 48000,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ])
        try file.write(from: buffer)
    }

    private func muxAudioIntoMovie(video: URL, audio: URL, to output: URL) async throws {
        let composition = AVMutableComposition()
        let vAsset = AVURLAsset(url: video)
        let aAsset = AVURLAsset(url: audio)
        let vTracks = try await vAsset.loadTracks(withMediaType: .video)
        let aTracks = try await aAsset.loadTracks(withMediaType: .audio)
        let vTrack = try XCTUnwrap(vTracks.first)
        let aTrack = try XCTUnwrap(aTracks.first)
        let vTarget = try XCTUnwrap(composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid))
        let aTarget = try XCTUnwrap(composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid))
        try vTarget.insertTimeRange(try await vTrack.load(.timeRange), of: vTrack, at: .zero)
        try aTarget.insertTimeRange(try await aTrack.load(.timeRange), of: aTrack, at: .zero)
        let session = try XCTUnwrap(AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough))
        session.outputURL = output
        session.outputFileType = .mov
        await session.export()
        XCTAssertEqual(session.status, .completed, "\(session.error.map(String.init(describing:)) ?? "")")
    }

    private func writeSolidPNG(to url: URL, width: Int = 64, height: Int = 64) throws {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8,
            samplesPerPixel: 3, hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: width * 3, bitsPerPixel: 24))
        memset(try XCTUnwrap(bitmap.bitmapData), 120, width * height * 3)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: url)
    }

    /// Compares `measureLoudness` (audio-only `prepare`) against full `prepare(..., audioOnly: false)`.
    private func assertRecipeLoudnessParity(_ recipeURL: URL, graphics: GraphicsAccess = .denied,
                                            file: StaticString = #filePath, line: UInt = #line) async throws {
        let fast = try await measureLoudness(recipeURL, graphics: graphics)
        guard MTLCreateSystemDefaultDevice() != nil else { return }
        let recipe = try loadRecipe(recipeURL)
        try recipe.check()
        try graphics.check(recipe)
        let fullTimeline = try await prepare(recipe, root: recipeURL.deletingLastPathComponent(),
                                             scope: nil, graphics: graphics, audioOnly: false)
        let full = try await measureLoudness(asset: fullTimeline.asset, mix: fullTimeline.mix,
                                             name: recipeURL.lastPathComponent)
        XCTAssertEqual(fast.json, full.json, file: file, line: line)
    }

    func testMeasureLoudnessRecipeParityMainAudioTracksDuckingAndKeyframes() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        try await writeSolidMovie(to: folder.appendingPathComponent("vid.mov"), frames: 90)
        try writeToneWAV(to: folder.appendingPathComponent("main.wav"), seconds: 3.0, amplitude: 0.25, frequency: 440, from: 0.4, until: 1.4)
        try await muxAudioIntoMovie(video: folder.appendingPathComponent("vid.mov"),
                                    audio: folder.appendingPathComponent("main.wav"),
                                    to: folder.appendingPathComponent("talk.mov"))
        try writeToneWAV(to: folder.appendingPathComponent("voice.wav"), seconds: 1.0, amplitude: 0.3, frequency: 660, from: 0.1, until: 0.9)
        try writeToneWAV(to: folder.appendingPathComponent("music.wav"), seconds: 4.0, amplitude: 0.2, frequency: 220)

        let recipeURL = folder.appendingPathComponent("mix.json")
        try Data(#"""
        {
          "mode": "sdr",
          "layout": "landscape",
          "clips": [{"file": "talk.mov", "start": 0.2, "end": 2.6}],
          "audio": {
            "volume": 0.9,
            "fadeIn": 0.2,
            "fadeOut": 0.3,
            "keyframes": [{"time": 0.5, "volume": 0.7}, {"time": 1.8, "volume": 1.0}]
          },
          "audioTracks": [
            {"file": "voice.wav", "start": 1.2, "voice": true, "audio": {"volume": 0.8}},
            {
              "file": "music.wav",
              "start": 0.0,
              "end": 2.4,
              "audio": {
                "volume": 0.5,
                "fadeIn": 0.3,
                "fadeOut": 0.4,
                "keyframes": [{"time": 1.0, "volume": 0.8}, {"time": 2.0, "volume": 0.4}],
                "ducking": {"thresholdDB": -38, "floor": 0.2, "attack": 0.08, "hold": 0.04, "release": 0.2}
              }
            }
          ]
        }
        """#.utf8).write(to: recipeURL)

        try await assertRecipeLoudnessParity(recipeURL)
    }

    func testMeasureLoudnessRecipeParitySpeedHoldStillAndBlankClips() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        try await writeSolidMovie(to: folder.appendingPathComponent("vid.mov"), frames: 60)
        try writeToneWAV(to: folder.appendingPathComponent("tone.wav"), seconds: 2.0, amplitude: 0.25, frequency: 997)
        try await muxAudioIntoMovie(video: folder.appendingPathComponent("vid.mov"),
                                    audio: folder.appendingPathComponent("tone.wav"),
                                    to: folder.appendingPathComponent("clip.mov"))
        try writeToneWAV(to: folder.appendingPathComponent("bed.wav"), seconds: 6.0, amplitude: 0.12, frequency: 330)
        try writeSolidPNG(to: folder.appendingPathComponent("still.png"))

        // With audioTracks spanning cursor duration (tests blank + still + speed + hold cursor math).
        let mixedURL = folder.appendingPathComponent("speed_hold_mix.json")
        try Data(#"""
        {
          "mode": "sdr",
          "layout": "landscape",
          "clips": [
            {"duration": 0.4},
            {"file": "still.png", "duration": 0.5},
            {"file": "clip.mov", "end": 1.5, "speed": 1.5, "hold": 0.6},
            {"file": "clip.mov", "start": 0.2, "end": 1.1, "speed": 0.75},
            {"duration": 0.5}
          ],
          "audio": {"volume": 0.85, "fadeOut": 0.5},
          "audioTracks": [
            {"file": "bed.wav", "audio": {"volume": 0.4, "fadeIn": 0.3, "fadeOut": 0.4}}
          ]
        }
        """#.utf8).write(to: mixedURL)
        try await assertRecipeLoudnessParity(mixedURL)

        // Single audio track without mix + trailing hold & blank (tests AVAssetReaderTrackOutput path).
        let singleURL = folder.appendingPathComponent("single_hold_blank.json")
        try Data(#"""
        {
          "mode": "sdr",
          "layout": "landscape",
          "clips": [
            {"duration": 0.5},
            {"file": "clip.mov", "end": 1.2, "speed": 1.2, "hold": 0.8},
            {"duration": 0.5}
          ]
        }
        """#.utf8).write(to: singleURL)
        try await assertRecipeLoudnessParity(singleURL)
    }

    func testMeasureLoudnessRecipeParityUnmutedVideoAndGraphicsOverlay() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        try await writeSolidMovie(to: folder.appendingPathComponent("v.mov"), frames: 90)
        try writeToneWAV(to: folder.appendingPathComponent("main.wav"), seconds: 3.0, amplitude: 0.2, frequency: 440)
        try writeToneWAV(to: folder.appendingPathComponent("pip.wav"), seconds: 3.0, amplitude: 0.3, frequency: 880)
        try writeToneWAV(to: folder.appendingPathComponent("gfx.wav"), seconds: 3.0, amplitude: 0.22, frequency: 660)
        try await muxAudioIntoMovie(video: folder.appendingPathComponent("v.mov"),
                                    audio: folder.appendingPathComponent("main.wav"),
                                    to: folder.appendingPathComponent("main.mov"))
        try await muxAudioIntoMovie(video: folder.appendingPathComponent("v.mov"),
                                    audio: folder.appendingPathComponent("pip.wav"),
                                    to: folder.appendingPathComponent("pip.mov"))
        try await muxAudioIntoMovie(video: folder.appendingPathComponent("v.mov"),
                                    audio: folder.appendingPathComponent("gfx.wav"),
                                    to: folder.appendingPathComponent("gfx.mov"))

        try Data(#"{"pip":{"kind":"video","x":0.5,"y":0,"width":0.5,"height":0.5},"title":{"kind":"text"}}"#.utf8)
            .write(to: folder.appendingPathComponent("styles.json"))

        // Fake hyperframes tool copies gfx.mov and records runs.
        let tools = folder.appendingPathComponent("node_modules/.bin")
        let unmutedProj = folder.appendingPathComponent("unmuted_gfx")
        let mutedProj = folder.appendingPathComponent("muted_gfx")
        for dir in [tools, unmutedProj, mutedProj] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try Data("unmuted".utf8).write(to: unmutedProj.appendingPathComponent("index.html"))
        try Data("muted".utf8).write(to: mutedProj.appendingPathComponent("index.html"))
        let tool = tools.appendingPathComponent("hyperframes")
        try Data("""
        #!/bin/sh
        echo "$(basename "$PWD")" >> "$PWD/../runs"
        while [ "$1" != --output ]; do shift; done
        cp "$PWD/../gfx.mov" "$2"
        """.utf8).write(to: tool)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)

        let recipeURL = folder.appendingPathComponent("unmuted.json")
        try Data(#"""
        {
          "mode": "sdr",
          "layout": "landscape",
          "styles": "styles.json",
          "clips": [{"file": "main.mov"}],
          "layers": [
            {
              "style": "pip",
              "file": "pip.mov",
              "sourceStart": 0.2,
              "start": 0.3,
              "end": 1.3,
              "speed": 1.5,
              "audio": {
                "volume": 0.7,
                "fadeIn": 0.1,
                "ducking": {"thresholdDB": -40, "floor": 0.3, "attack": 0.05, "hold": 0.02, "release": 0.1}
              }
            },
            {
              "style": "pip",
              "file": "pip.mov",
              "enabled": false,
              "audio": {"volume": 1.0}
            },
            {
              "project": "unmuted_gfx",
              "start": 1.0,
              "end": 2.2,
              "audio": {"volume": 0.6}
            },
            {
              "project": "muted_gfx",
              "start": 0.0,
              "end": 1.0
            }
          ]
        }
        """#.utf8).write(to: recipeURL)

        let access = GraphicsAccess(allowed: true)
        let fast = try await measureLoudness(recipeURL, graphics: access)
        let ranProjects = try String(contentsOf: folder.appendingPathComponent("runs"), encoding: .utf8)
            .split(separator: "\n").map(String.init)
        XCTAssertEqual(ranProjects, ["unmuted_gfx"], "Audio-only loudness must render only unmuted graphics projects")

        if MTLCreateSystemDefaultDevice() != nil {
            let fullSpec = try loadRecipe(recipeURL)
            let fullTimeline = try await prepare(fullSpec, root: folder, scope: nil, graphics: access, audioOnly: false)
            let full = try await measureLoudness(asset: fullTimeline.asset, mix: fullTimeline.mix, name: recipeURL.lastPathComponent)
            XCTAssertEqual(fast.json, full.json)
        }

        // Unmuted non-video layer must still fail validation.
        let badLayerURL = folder.appendingPathComponent("bad_layer_audio.json")
        try Data(#"""
        {
          "mode": "sdr",
          "layout": "landscape",
          "styles": "styles.json",
          "clips": [{"file": "main.mov"}],
          "layers": [{"style": "title", "text": "Hi", "audio": {"volume": 0.5}}]
        }
        """#.utf8).write(to: badLayerURL)
        do {
            _ = try await measureLoudness(badLayerURL)
            XCTFail("Expected non-video layer audio to fail")
        } catch {
            XCTAssertTrue(String(describing: error).contains("Layer audio requires video"), "\(error)")
        }
    }

    func testMeasureLoudnessSkipsFollowSpeakersLUTTextAndMutedOverlays() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        try await writeSolidMovie(to: folder.appendingPathComponent("v.mov"), frames: 60)
        try writeToneWAV(to: folder.appendingPathComponent("main.wav"), seconds: 2.0, amplitude: 0.2, frequency: 997)
        try await muxAudioIntoMovie(video: folder.appendingPathComponent("v.mov"),
                                    audio: folder.appendingPathComponent("main.wav"),
                                    to: folder.appendingPathComponent("clip.mov"))
        try writeToneWAV(to: folder.appendingPathComponent("music.wav"), seconds: 2.0, amplitude: 0.1, frequency: 330)

        // Deliberately broken LUT and broken muted graphics tool: neither should be touched.
        try Data("not a valid cube lut".utf8).write(to: folder.appendingPathComponent("broken.cube"))
        try Data(#"{"title":{"kind":"text","font":"NonexistentFontName"},"pip":{"kind":"video"}}"#.utf8)
            .write(to: folder.appendingPathComponent("styles.json"))
        let tools = folder.appendingPathComponent("node_modules/.bin")
        let mutedProj = folder.appendingPathComponent("muted_gfx")
        for dir in [tools, mutedProj] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try Data("muted".utf8).write(to: mutedProj.appendingPathComponent("index.html"))
        let tool = tools.appendingPathComponent("hyperframes")
        try Data("#!/bin/sh\necho ran >> \"$PWD/../runs\"\nexit 1\n".utf8).write(to: tool)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)

        let baselineURL = folder.appendingPathComponent("clean.json")
        try Data(#"""
        {
          "mode": "sdr",
          "layout": "reel",
          "clips": [{"file": "clip.mov"}],
          "audioTracks": [{"file": "music.wav", "audio": {"volume": 0.4}}]
        }
        """#.utf8).write(to: baselineURL)

        let heavyURL = folder.appendingPathComponent("heavy.json")
        try Data(#"""
        {
          "mode": "sdr",
          "layout": "reel",
          "followSpeakers": true,
          "lut": "broken.cube",
          "styles": "styles.json",
          "clips": [{"file": "clip.mov"}],
          "layers": [
            {"style": "title", "text": "Title"},
            {"style": "pip", "file": "missing_muted_overlay.mov"},
            {"project": "muted_gfx"}
          ],
          "audioTracks": [{"file": "music.wav", "audio": {"volume": 0.4}}]
        }
        """#.utf8).write(to: heavyURL)

        // Permission check still applies before skipping muted projects.
        do {
            _ = try await measureLoudness(heavyURL, graphics: .denied)
            XCTFail("Expected --allow-projects check")
        } catch {
            XCTAssertTrue(String(describing: error).contains("--allow-projects"), "\(error)")
        }

        let expected = try await measureLoudness(baselineURL)
        let actual = try await measureLoudness(heavyURL, graphics: GraphicsAccess(allowed: true))
        XCTAssertEqual(actual.json, expected.json)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("runs").path),
                       "Muted graphics project must not be rendered during loudness measurement")
    }
}
