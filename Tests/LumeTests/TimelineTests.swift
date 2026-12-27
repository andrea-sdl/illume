import AVFoundation
import AppKit
import XCTest
@testable import LumeKit

/// Renders small synthetic timelines and reads the result back.
final class TimelineTests: XCTestCase {
    private var root = URL(fileURLWithPath: "/")
    private let red: [UInt8] = [255, 0, 0], green: [UInt8] = [0, 255, 0], blue: [UInt8] = [0, 0, 255]
    private let gray: [UInt8] = [64, 64, 64]

    override func setUpWithError() throws {
        try XCTSkipIf(MTLCreateSystemDefaultDevice() == nil, "Rendering needs Metal")
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func recipe(_ body: String, styles: String = "{}") throws -> URL {
        try Data(styles.utf8).write(to: root.appendingPathComponent("styles.json"))
        let file = root.appendingPathComponent(UUID().uuidString + ".json")
        try Data(#"{"mode":"sdr","layout":"landscape","fps":30,"background":"404040","styles":"styles.json",\#(body)}"#.utf8).write(to: file)
        return file
    }

    /// `color` receives the frame and whether the pixel is in the right half.
    private func movie(_ name: String, width: Int, height: Int, frames: Int, hlg: Bool = false, color: (Int, Bool) -> [UInt8]) async throws {
        let writer = try AVAssetWriter(outputURL: root.appendingPathComponent(name), fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.proRes422, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: [AVVideoColorPrimariesKey: hlg ? AVVideoColorPrimaries_ITU_R_2020 : AVVideoColorPrimaries_ITU_R_709_2,
                                        AVVideoTransferFunctionKey: hlg ? AVVideoTransferFunction_ITU_R_2100_HLG : AVVideoTransferFunction_ITU_R_709_2,
                                        AVVideoYCbCrMatrixKey: hlg ? AVVideoYCbCrMatrix_ITU_R_2020 : AVVideoYCbCrMatrix_ITU_R_709_2]])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height])
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<frames {
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 1_000_000) }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, try XCTUnwrap(adaptor.pixelBufferPool), &buffer)
            let pixels = try XCTUnwrap(buffer)
            CVPixelBufferLockBaseAddress(pixels, [])
            let bytes = try XCTUnwrap(CVPixelBufferGetBaseAddress(pixels)).assumingMemoryBound(to: UInt8.self)
            let sides = [color(frame, false), color(frame, true)]
            for row in 0..<height {
                for column in 0..<width {
                    let rgb = sides[column < width / 2 ? 0 : 1]
                    let offset = row * CVPixelBufferGetBytesPerRow(pixels) + column * 4
                    for channel in 0..<3 { bytes[offset + channel] = rgb[2 - channel] }
                    bytes[offset + 3] = 255
                }
            }
            CVPixelBufferUnlockBaseAddress(pixels, [])
            XCTAssertTrue(adaptor.append(pixels, withPresentationTime: CMTime(value: Int64(frame), timescale: 30)))
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: Int64(frames), timescale: 30))
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
    }

    private func picture(_ name: String, width: Int, height: Int, color: [UInt8]) throws {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8,
                                                    samplesPerPixel: 3, hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB,
                                                    bytesPerRow: width * 3, bitsPerPixel: 24))
        let bytes = try XCTUnwrap(bitmap.bitmapData)
        for index in 0..<(width * height * 3) { bytes[index] = color[index % 3] }
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: root.appendingPathComponent(name))
    }

    private func tone(_ name: String, seconds: Double, amplitude: Double, from start: Double = 0) throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2))
        let count = Int(seconds * 48000)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)))
        buffer.frameLength = AVAudioFrameCount(count)
        for channel in 0..<2 {
            for frame in 0..<count {
                buffer.floatChannelData?[channel][frame] = Double(frame) < start * 48000 ? 0 : Float(amplitude * sin(2 * .pi * 997 * Double(frame) / 48000))
            }
        }
        try AVAudioFile(forWriting: root.appendingPathComponent(name), settings: format.settings).write(from: buffer)
    }

    /// Colors at points given as fractions of the frame, from the top left.
    private func colors(_ file: URL, at seconds: Double, _ points: [(Double, Double)]) async throws -> [[UInt8]] {
        var data = Data()
        try await Preview(file).frames(start: seconds, count: 1, step: 1) { data = $1 }
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: data))
        return try points.map { point in
            var pixel = [Int](repeating: 0, count: 4)
            bitmap.getPixel(&pixel, atX: Int(point.0 * Double(bitmap.pixelsWide - 1)), y: Int(point.1 * Double(bitmap.pixelsHigh - 1)))
            return try pixel.prefix(3).map { try XCTUnwrap(UInt8(exactly: $0)) }
        }
    }
    private func expect(_ found: [[UInt8]], _ wanted: [[UInt8]], _ message: String = "", line: UInt = #line) {
        // JPEG and the change of color space shift primaries, so compare loosely.
        let close = zip(found, wanted).allSatisfy { zip($0, $1).allSatisfy { abs(Int($0) - Int($1)) < 45 } }
        XCTAssertTrue(close && found.count == wanted.count, "\(message) \(found) is not \(wanted)", line: line)
    }

    func testBackgroundPictureAndMoviesOfDifferentSizes() async throws {
        let (red, blue) = (red, blue)
        try picture("tall.png", width: 100, height: 200, color: green)
        try await movie("small.mov", width: 320, height: 180, frames: 30) { _, _ in red }
        try await movie("square.mov", width: 240, height: 240, frames: 30) { _, _ in blue }
        let file = try recipe(#""clips":[{"duration":1},{"file":"tall.png","duration":1,"fit":"contain"},{"file":"small.mov"},{"file":"square.mov"},{"duration":0.5}]"#)
        let points = [(0.05, 0.5), (0.5, 0.5)]
        expect(try await colors(file, at: 0.5, points), [gray, gray], "background")
        expect(try await colors(file, at: 1.5, points), [gray, green], "contained picture")
        expect(try await colors(file, at: 2.5, points), [red, red], "first movie")
        expect(try await colors(file, at: 3.5, points), [blue, blue], "square movie fills the frame")
        expect(try await colors(file, at: 4.25, points), [gray, gray], "background at the end")
        let preview = try await Preview(file)
        XCTAssertEqual(preview.duration, 4.5, accuracy: 0.01)
        let without = root.appendingPathComponent("no-layout.json")
        try Data(#"{"mode":"sdr","clips":[{"file":"small.mov"},{"file":"square.mov"}]}"#.utf8).write(to: without)
        let report = try await check(without)
        XCTAssertEqual(report.errors.first?.message, "Clips have different sizes. Set layout to join them")
    }

    /// The encoder used to store a dark background as gray until it caught up.
    func testFirstFrameKeepsTheBackgroundColor() async throws {
        let file = try recipe(#""clips":[{"duration":1}]"#)
        let json = try String(contentsOf: file, encoding: .utf8).replacingOccurrences(of: "404040", with: "101418")
        try Data(json.utf8).write(to: file)
        let output = root.appendingPathComponent("dark.mp4")
        _ = try await export(file, to: output)

        let asset = AVURLAsset(url: output)
        let reader = try AVAssetReader(asset: asset)
        let track = try await asset.loadTracks(withMediaType: .video)[0]
        let frames = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
        reader.add(frames)
        XCTAssertTrue(reader.startReading())
        let pixels = try XCTUnwrap(frames.copyNextSampleBuffer().flatMap(CMSampleBufferGetImageBuffer))
        CVPixelBufferLockBaseAddress(pixels, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
        let chroma = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(pixels, 1)).assumingMemoryBound(to: UInt8.self)
        // 101418 is slightly blue: Cb 130 and Cr 126, where 128 is gray.
        XCTAssertGreaterThan(chroma[0], 128)
        XCTAssertLessThan(chroma[1], 128)
    }

    func testSpeedAndHold() async throws {
        let (red, green, blue) = (red, green, blue)
        // One second of red, one second of green, and a single blue frame at the end.
        try await movie("steps.mov", width: 320, height: 180, frames: 61) { frame, _ in frame < 30 ? red : (frame < 60 ? green : blue) }
        let clip = try recipe(#""clips":[{"file":"steps.mov","speed":2,"hold":1},{"duration":0.5}]"#)
        let layer = try recipe(#""clips":[{"duration":2.5}],"layers":[{"style":"full","file":"steps.mov","speed":2,"hold":0.984,"end":2}]"#,
                               styles: #"{"full":{"kind":"video"}}"#)
        for (name, file) in [("clip", clip), ("layer", layer)] {
            for (time, color) in [(0.4, red), (0.6, green), (0.9, green), (1.1, blue), (1.9, blue), (2.2, gray)] {
                expect(try await colors(file, at: time, [(0.5, 0.5)]), [color], "\(name) at \(time)")
            }
        }
        let long = try recipe(#""clips":[{"duration":4}],"layers":[{"style":"full","file":"steps.mov"}]"#, styles: #"{"full":{"kind":"video"}}"#)
        let message = try await check(long).errors.first?.message
        XCTAssertTrue(message?.contains("hold to keep the last frame") == true, message ?? "")
    }

    func testZoomAndRoundedCorners() async throws {
        let (red, blue) = (red, blue)
        try await movie("halves.mov", width: 320, height: 180, frames: 60) { _, right in right ? blue : red }
        let zoom = #""zooms":[{"time":0.5,"left":0.6,"top":0.2,"width":0.3,"height":0.3,"move":0.2},{"time":1.2,"move":0}]"#
        let file = try recipe(#""clips":[{"file":"halves.mov",\#(zoom)}]"#)
        let sides = [(0.1, 0.5), (0.9, 0.5)]
        expect(try await colors(file, at: 0.4, sides), [red, blue])
        expect(try await colors(file, at: 0.8, sides), [blue, blue])
        expect(try await colors(file, at: 1.3, sides), [red, blue])

        let framed = try recipe(#""clips":[{"duration":2}],"layers":[{"style":"box","file":"halves.mov",\#(zoom)}]"#,
                                styles: #"{"box":{"kind":"video","x":0.25,"y":0.25,"width":0.5,"height":0.5,"radius":0.1}}"#)
        let points = [(0.255, 0.26), (0.3, 0.5), (0.7, 0.5), (0.2, 0.5), (0.8, 0.5)]
        expect(try await colors(framed, at: 0.2, points), [gray, red, blue, gray, gray])
        expect(try await colors(framed, at: 0.9, points), [gray, blue, blue, gray, gray], "The zoom stays inside its box")
    }

    func testCenteredVideo() async throws {
        let red = red
        try await movie("square.mov", width: 180, height: 180, frames: 30) { _, _ in red }
        let file = try recipe(#""clips":[{"duration":1}],"layers":[{"style":"box","file":"square.mov"}]"#,
                              styles: #"{"box":{"kind":"video","centered":true}}"#)
        expect(try await colors(file, at: 0.5, [(0.1, 0.5), (0.5, 0.5), (0.9, 0.5)]), [gray, red, gray])
    }

    func testAudioTracks() async throws {
        try tone("voice.wav", seconds: 1, amplitude: 0.25)
        try tone("music.wav", seconds: 6, amplitude: 0.25)
        let settings = #"{"thresholdDB":-40,"floor":0.1,"attack":0.05,"hold":0.05,"release":0.05}"#
        let file = try recipe(#""clips":[{"duration":4}],"audioTracks":[{"file":"voice.wav","start":1,"voice":true,"audio":{"volume":0}},{"file":"music.wav","audio":{"ducking":\#(settings)}}]"#)
        let output = root.appendingPathComponent("result.mp4")
        let seconds = try await export(file, to: output)
        XCTAssertEqual(seconds, 4, accuracy: 0.1)
        let asset = AVURLAsset(url: output)
        let track = try await asset.loadTracks(withMediaType: .audio).first
        let levels = try AudioLevels.read(asset, track: try XCTUnwrap(track)).db
        func level(_ time: Double) -> Double { levels[Int(time / AudioLevels.step)] }
        XCTAssertEqual(level(0.5) - level(1.5), 20, accuracy: 1.5, "Music gets quieter under the voice")
        XCTAssertEqual(level(0.5), level(3), accuracy: 1, "Music returns after the voice")

        let video = try await asset.loadTracks(withMediaType: .video).first
        let format = try await XCTUnwrap(video).load(.formatDescriptions).first
        XCTAssertEqual(format.map { CMFormatDescriptionGetMediaSubType($0) }, kCMVideoCodecType_H264)

        for (track, message) in [(#"{"file":"voice.wav","start":5}"#, "starts outside"), (#"{"file":"voice.wav","end":3}"#, "cannot play until"),
                                 (#"{"file":"missing.wav"}"#, "Cannot read missing.wav"),
                                 (#"{"file":"music.wav","audio":{"ducking":\#(settings)}}"#, "Ducking needs")] {
            let error = try await check(recipe(#""clips":[{"duration":4}],"audioTracks":[\#(track)]"#)).errors.first?.message ?? "nothing"
            XCTAssertTrue(error.contains(message), error)
        }
    }

    func testSoundStaysInSyncAfterSpeedChanges() async throws {
        // One second of silence, then one second of sound.
        try tone("late.wav", seconds: 2, amplitude: 0.25, from: 1)
        let file = root.appendingPathComponent("sound.json"), output = root.appendingPathComponent("sound.m4a")
        let clips = [4, 2, 1.5, 2, 1].map { #"{"file":"late.wav","speed":\#($0)}"# }.joined(separator: ",")
        try Data(#"{"mode":"audio","clips":[\#(clips)]}"#.utf8).write(to: file)
        _ = try await export(file, to: output)
        let asset = AVURLAsset(url: output)
        let track = try await asset.loadTracks(withMediaType: .audio).first
        let levels = try AudioLevels.read(asset, track: try XCTUnwrap(track)).db
        let loud = levels.map { $0 > -30 }
        let starts = loud.indices.dropFirst().filter { loud[$0] && !loud[$0 - 1] }.map { Double($0) * AudioLevels.step }
        // Each clip lasts 2 / speed, and its sound starts halfway through.
        let wanted = [0.25, 1, 2.167, 3.333, 4.833]
        XCTAssertEqual(starts.count, wanted.count, "\(starts)")
        for (found, wanted) in zip(starts, wanted) { XCTAssertEqual(found, wanted, accuracy: 0.05, "\(starts)") }
        XCTAssertEqual(try XCTUnwrap(starts.last), 4.833, accuracy: 0.03, "Delays must not add up")
    }

    func testLoudnessOfAReferenceTone() async throws {
        // BS.1770 reads a full-scale 997 Hz tone in both channels as 0 LUFS.
        try tone("tone.wav", seconds: 3, amplitude: 0.1)
        let result = try await measureLoudness(root.appendingPathComponent("tone.wav"))
        XCTAssertEqual(try XCTUnwrap(result.integratedLUFS), -20, accuracy: 0.15)
        XCTAssertEqual(try XCTUnwrap(result.truePeakDB), -20, accuracy: 0.15)
        try tone("silence.wav", seconds: 1, amplitude: 0)
        let silence = try await measureLoudness(root.appendingPathComponent("silence.wav"))
        XCTAssertNil(silence.integratedLUFS)
        XCTAssertNil(silence.truePeakDB)
    }

    func testCheckFindsUnreadableText() async throws {
        let styles = #"{"title":{"kind":"text","y":0.4,"height":0.2,"size":0.08},"low":{"kind":"text","y":0.1,"size":0.05},"tiny":{"kind":"text","y":0.8,"size":0.015}}"#
        func warnings(_ layers: String) async throws -> [String] {
            let report = try await check(recipe(#""clips":[{"duration":6}],"layers":[\#(layers)]"#, styles: styles))
            XCTAssertTrue(report.ok, report.json)
            return report.warnings.map(\.message)
        }
        let clean = try await warnings(#"{"style":"title","text":"A clear title","end":3},{"style":"low","text":"With a subtitle","end":3},{"style":"title","text":"Next one","start":3}"#)
        XCTAssertEqual(clean, [])
        let captions = try await warnings((0..<3).map { #"{"style":"low","text":"One small step","highlight":\#($0),"start":\#(Double($0) * 0.5),"end":\#(Double($0 + 1) * 0.5)}"# }.joined(separator: ","))
        XCTAssertEqual(captions, [], "Highlighted captions count as one line")
        for (layers, message) in [
            (#"{"style":"title","text":"First"},{"style":"title","text":"Second"}"#, "overlaps layer 0"),
            (#"{"style":"title","text":"Gone too soon","end":0.4}"#, "shows for 0.4 seconds"),
            (#"{"style":"tiny","text":"Small print"}"#, "too small"),
            (#"{"style":"title","text":"\#(String(repeating: "long ", count: 14))","end":6}"#, "shrinks to"),
            (#"{"style":"title","text":"Outside","keyframes":[{"time":0,"x":-0.2}]}"#, "leaves the frame")] {
            let found = try await warnings(layers)
            XCTAssertTrue(found.contains { $0.contains(message) }, "\(message) not in \(found)")
        }
    }

    func testCheckSkipsProjectsWithoutPermission() async throws {
        let report = try await check(recipe(#""clips":[{"duration":2}],"layers":[{"project":"intro"}]"#))
        XCTAssertTrue(report.ok)
        XCTAssertEqual(report.warnings.map(\.layer), [0])
    }

    func testBrokenGraphicOnlyBlocksItsOwnFrames() async throws {
        let tools = root.appendingPathComponent("node_modules/.bin"), title = root.appendingPathComponent("title")
        for folder in [tools, title] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        try Data().write(to: title.appendingPathComponent("index.html"))
        let tool = tools.appendingPathComponent("hyperframes")
        try Data("#!/bin/sh\necho Line 3 is broken\nexit 1\n".utf8).write(to: tool)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        let file = try recipe(#""clips":[{"duration":6}],"layers":[{"project":"title","start":2,"end":4}]"#)
        func frame(_ time: Double, _ access: GraphicsAccess = GraphicsAccess(allowed: true)) async -> String {
            do {
                var size = 0
                try await Preview(file, graphics: access, showing: (time, time)).frames(start: time, count: 1, step: 1) { size = $1.count }
                return size > 0 ? "drawn" : "empty"
            } catch { return String(describing: error) }
        }
        for time in [0.5, 5] {
            let result = await frame(time)
            XCTAssertEqual(result, "drawn", "\(time)")
        }
        let broken = await frame(3), denied = await frame(0.5, .denied)
        XCTAssertTrue(broken.contains("Line 3 is broken"), broken)
        XCTAssertTrue(denied.contains("--allow-projects"), "Skipping a project must not skip the question")
    }

    /// A stream reads nearby frames in one pass. Moving parts must not snap to the timeline's frame rate.
    func testStreamMatchesSingleFrames() async throws {
        let (red, green, blue) = (red, green, blue)
        try await movie("flicker.mov", width: 320, height: 180, frames: 60) { frame, right in right ? blue : (frame % 2 == 0 ? red : green) }
        try picture("dot.png", width: 100, height: 100, color: [255, 255, 255])
        let zoom = #""zooms":[{"time":0.1,"left":0.6,"top":0.2,"width":0.3,"height":0.3,"move":0.8}]"#
        let layers = #""layers":[{"style":"dot","file":"dot.png","keyframes":[{"time":0,"x":-0.4},{"time":2,"x":0.4}]},{"style":"box","file":"flicker.mov","start":0.5,"end":1.7}]"#
        let styles = #"{"dot":{"kind":"image","x":0.4,"y":0.4,"width":0.2,"height":0.2},"box":{"kind":"video","x":0.7,"y":0,"width":0.3,"height":0.3}}"#
        let movies = try recipe(#""clips":[{"file":"flicker.mov","end":1.01,\#(zoom)},{"file":"flicker.mov","start":0.4}],\#(layers)"#, styles: styles)
        let still = try recipe(#""clips":[{"duration":1},{"file":"dot.png","duration":1.5}],\#(layers)"#, styles: styles)
        for (file, start, step) in [(movies, 0.0, 0.0333333), (movies, 0.21, 0.033), (movies, 0.3, 0.1), (still, 0.207, 0.041)] {
            try await expectStreamMatchesSingleFrames(file, start: start, step: step)
        }
    }

    /// Timelines and steps that one pass cannot draw correctly.
    func testStreamDrawsWhatTheReaderRefuses() async throws {
        let (red, green, blue) = (red, green, blue)
        try await movie("plain.mov", width: 320, height: 180, frames: 30) { frame, right in right ? blue : (frame % 2 == 0 ? red : green) }
        try await movie("hlg.mov", width: 320, height: 180, frames: 30, hlg: true) { frame, right in right ? blue : (frame % 2 == 0 ? red : green) }
        let plain = #""clips":[{"file":"plain.mov"}]"#
        let held = #""clips":[{"file":"plain.mov","end":0.5,"hold":0.5},{"file":"plain.mov"}]"#
        let hdr = #""clips":[{"file":"hlg.mov"}]"#
        for (body, start, step) in [(plain, 0.2, 0.00001), (held, 0.6, 0.033), (hdr, 0.2, 0.033)] {
            let file = try recipe(body)
            let preview = try await Preview(file)
            let times = (0..<14).map { CMTime(seconds: start + Double($0) * step, preferredTimescale: 60000) }
            let sample = try await preview.frameGenerator(maximum: 1280).image(at: times[0]).image
            let reader = try? await FrameReader(preview.timeline, at: times, like: sample)
            XCTAssertNil(reader, body)
            try await expectStreamMatchesSingleFrames(file, start: start, step: step)
        }
    }

    private func expectStreamMatchesSingleFrames(_ file: URL, start: Double, step: Double) async throws {
        let preview = try await Preview(file)
        var stream = [(time: Double, picture: Data)]()
        try await preview.frames(start: start, count: 14, step: step) { stream.append(($0, $1)) }
        XCTAssertEqual(stream.count, 14)
        for (index, frame) in stream.enumerated() {
            try await preview.frames(start: start + Double(index) * step, count: 1, step: 1) { time, picture in
                XCTAssertEqual(frame.time, time)
                XCTAssertLessThan(try self.difference(frame.picture, picture), 0.2, "\(step) \(time)")
            }
        }
    }

    func testReaderDrawsEveryRequestedTime() async throws {
        let (red, blue) = (red, blue)
        try await movie("halves.mov", width: 320, height: 180, frames: 60) { _, right in right ? blue : red }
        let preview = try await Preview(try recipe(#""clips":[{"file":"halves.mov"}]"#))
        for step in [0.0011, 0.033, 0.0333333, 0.1, 0.13] {
            let times = (0..<14).map { CMTime(seconds: 0.1 + Double($0) * step, preferredTimescale: 60000) }
            let sample = try await preview.frameGenerator(maximum: 1280).image(at: times[0]).image
            let reader = try await FrameReader(preview.timeline, at: times, like: sample)
            defer { reader.cancel() }
            for time in times.dropFirst() { XCTAssertNotNil(reader.image(at: time), "\(step) \(time.seconds)") }
        }
    }

    /// AVFoundation may behave differently on another version of macOS.
    func testReaderGivesUpAtTheFirstSurprise() async throws {
        let (red, blue) = (red, blue)
        try await movie("halves.mov", width: 320, height: 180, frames: 60) { _, right in right ? blue : red }
        let preview = try await Preview(try recipe(#""clips":[{"file":"halves.mov"}]"#))
        let times = (0..<14).map { CMTime(seconds: 0.1 + Double($0) * 0.033, preferredTimescale: 60000) }
        let sample = try await preview.frameGenerator(maximum: 1280).image(at: times[0]).image

        let late = try await FrameReader(preview.timeline, at: times, like: sample)
        XCTAssertNil(late.image(at: times[2]), "A picture for another time")
        XCTAssertNil(late.image(at: times[2]), "Nothing after a failure")

        let stopped = try await FrameReader(preview.timeline, at: times, like: sample)
        XCTAssertNotNil(stopped.image(at: times[1]))
        stopped.cancel()
        XCTAssertNil(stopped.image(at: times[2]), "The reader stopped early")

        let slow = try? await FrameReader(preview.timeline, at: times, like: sample, patience: 0)
        XCTAssertNil(slow, "The reader does not answer")

        let other = try XCTUnwrap(sample.cropping(to: CGRect(x: 0, y: 0, width: 640, height: 720)))
        let different = try? await FrameReader(preview.timeline, at: times, like: other)
        XCTAssertNil(different, "The first pictures differ")
    }

    /// A reader that draws a timeline repeats an earlier picture where an image generator reports the damage.
    func testStreamStopsBeforeDamagedFrames() async throws {
        let (red, blue) = (red, blue)
        try await movie("damaged.mov", width: 320, height: 180, frames: 60) { frame, _ in frame % 2 == 0 ? red : blue }
        let movie = root.appendingPathComponent("damaged.mov")
        let track = try await AVURLAsset(url: movie).loadTracks(withMediaType: .video)[0]
        let place = try XCTUnwrap(track.makeSampleCursor(presentationTimeStamp: CMTime(value: 30, timescale: 30))).currentSampleStorageRange
        let file = try FileHandle(forUpdating: movie)
        try file.seek(toOffset: UInt64(place.offset))
        try file.write(contentsOf: Data(repeating: 0, count: Int(place.length)))
        try file.close()
        let preview = try await Preview(try recipe(#""clips":[{"file":"damaged.mov"}]"#))
        for step in [0.011, 0.0333333, 0.0707] {
            var last = 0.0
            do {
                try await preview.frames(start: 1.01 - 6 * step, count: 9, step: step) { time, _ in last = time }
                XCTFail("The damaged frame must stop the stream")
            } catch { XCTAssertGreaterThan(last, 0.99 - step, "\(step)") }
            XCTAssertLessThan(last, 1, "\(step)")
        }
    }

    func testStreamStopsWhenCancelledOrRefused() async throws {
        let preview = try await Preview(try recipe(#""clips":[{"duration":2}]"#))
        var shown = 0
        do {
            try await preview.frames(start: 0, count: 30, step: 0.033) { _, _ in
                shown += 1
                if shown == 5 { throw Failure("closed") }
            }
            XCTFail("A closed output must stop the stream")
        } catch { XCTAssertEqual("\(error)", "closed") }
        XCTAssertEqual(shown, 5)

        let task = Task {
            var count = 0
            do {
                try await preview.frames(start: 0, count: 30, step: 0.033) { _, _ in
                    count += 1
                    if count == 5 { withUnsafeCurrentTask { $0?.cancel() } }
                }
            } catch is CancellationError { return count }
            return -1
        }
        let count = try await task.value
        XCTAssertEqual(count, 5)
    }

    /// The average change of a color channel, from 0 to 255.
    private func difference(_ first: Data, _ second: Data) throws -> Double {
        let bitmaps = try [first, second].map { try XCTUnwrap(NSBitmapImageRep(data: $0)) }
        let count = bitmaps[0].bytesPerRow * bitmaps[0].pixelsHigh
        XCTAssertEqual(count, bitmaps[1].bytesPerRow * bitmaps[1].pixelsHigh)
        let (a, b) = (try XCTUnwrap(bitmaps[0].bitmapData), try XCTUnwrap(bitmaps[1].bitmapData))
        return Double((0..<count).reduce(0) { $0 + abs(Int(a[$1]) - Int(b[$1])) }) / Double(count)
    }

    func testSheet() async throws {
        let file = try recipe(#""clips":[{"duration":1},{"duration":1}]"#)
        let sheet = try await Preview(file).sheet()
        XCTAssertEqual(NSBitmapImageRep(data: sheet)?.pixelsWide, 1920)
        let times = sheetTimes(clips: [0..<2, 2..<4], layers: [0.5..<1.5], zooms: [3], frame: 0.1)
        for (found, wanted) in zip(times, [0, 1, 1.9, 2, 3, 3.9]) { XCTAssertEqual(found, wanted, accuracy: 0.001) }
        XCTAssertEqual(times.count, 6)
        XCTAssertEqual(sheetTimes(clips: [0..<500], layers: (0..<200).map { Double($0)..<Double($0 + 1) }, zooms: [], frame: 0.1).count, 48)
    }
}
