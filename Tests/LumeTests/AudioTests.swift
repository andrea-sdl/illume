import AVFoundation
import CoreAudio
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
}
