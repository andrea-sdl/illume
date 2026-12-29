import AppKit
import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import Metal
import VideoToolbox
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
    private func movie(_ name: String, width: Int, height: Int, frames: Int, rate: Int32 = 30, hlg: Bool = false,
                       codec: AVVideoCodecType = .proRes422, maxKeyFrameInterval: Int? = nil,
                       color: (Int, Bool) -> [UInt8]) async throws {
        let writer = try AVAssetWriter(outputURL: root.appendingPathComponent(name), fileType: .mov)
        var settings: [String: Any] = [
            AVVideoCodecKey: codec, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: [AVVideoColorPrimariesKey: hlg ? AVVideoColorPrimaries_ITU_R_2020 : AVVideoColorPrimaries_ITU_R_709_2,
                                        AVVideoTransferFunctionKey: hlg ? AVVideoTransferFunction_ITU_R_2100_HLG : AVVideoTransferFunction_ITU_R_709_2,
                                        AVVideoYCbCrMatrixKey: hlg ? AVVideoYCbCrMatrix_ITU_R_2020 : AVVideoYCbCrMatrix_ITU_R_709_2]]
        // Ten bits, like ProRes and HDR phone movies.
        var compression = [String: Any]()
        if codec == .hevc { compression[AVVideoProfileLevelKey] = kVTProfileLevel_HEVC_Main10_AutoLevel }
        if let maxKeyFrameInterval {
            compression[AVVideoMaxKeyFrameIntervalKey] = maxKeyFrameInterval
            compression[AVVideoAllowFrameReorderingKey] = false
        }
        if !compression.isEmpty { settings[AVVideoCompressionPropertiesKey] = compression }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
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
            XCTAssertTrue(adaptor.append(pixels, withPresentationTime: CMTime(value: Int64(frame), timescale: rate)))
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: Int64(frames), timescale: rate))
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

    private func tone(_ name: String, seconds: Double, amplitude: Double, from start: Double = 0, rate: Double = 48000,
                      layout: AudioChannelLayoutTag = kAudioChannelLayoutTag_Stereo, settings: [String: Any]? = nil) throws {
        let layout = try XCTUnwrap(AVAudioChannelLayout(layoutTag: layout))
        let format = AVAudioFormat(standardFormatWithSampleRate: rate, channelLayout: layout)
        let count = Int(seconds * rate)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)))
        buffer.frameLength = AVAudioFrameCount(count)
        for channel in 0..<Int(format.channelCount) {
            // After the first two, every channel is quieter, so a changed order is noticed.
            let level = amplitude / Double(max(1, channel))
            for frame in 0..<count {
                let time = Double(frame) / rate
                buffer.floatChannelData?[channel][frame] = time < start ? 0 : Float(level * sin(2 * .pi * 997 * time))
            }
        }
        try AVAudioFile(forWriting: root.appendingPathComponent(name), settings: settings ?? format.settings).write(from: buffer)
    }

    /// Lossless sound that opens like any other file but cannot be decoded.
    private func damagedTone(_ name: String) throws {
        try tone(name, seconds: 1, amplitude: 0.25, settings: [AVFormatIDKey: kAudioFormatAppleLossless, AVSampleRateKey: 48000,
                                                              AVNumberOfChannelsKey: 2, AVEncoderBitDepthHintKey: 16])
        let file = root.appendingPathComponent(name)
        var data = try Data(contentsOf: file)
        let box = try XCTUnwrap(data.range(of: Data("mdat".utf8)))
        let size = data[(box.lowerBound - 4)..<box.lowerBound].reduce(0) { $0 << 8 | Int($1) }
        for index in box.upperBound..<(box.lowerBound - 4 + size) { data[index] ^= 0xA5 }
        try data.write(to: file)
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

    /// Decoding every screenshot made one frame of a long slideshow take seconds.
    func testPicturesLoadWhenAFrameShowsThem() async throws {
        let names = ["red.png", "green.png", "logo.png"]
        for (name, color) in zip(names, [red, green, blue]) { try picture(name, width: 192, height: 108, color: color) }
        let file = try recipe(#""clips":[{"file":"red.png","duration":1},{"file":"green.png","duration":1}],"layers":[{"style":"logo","file":"logo.png","end":1}]"#,
                              styles: #"{"logo":{"kind":"image","x":0.8,"y":0,"width":0.2,"height":0.2}}"#)
        let preview = try await Preview(file)
        XCTAssertEqual(preview.timeline.pictures.map(\.isLoaded), [false, false, false])

        // An open preview keeps the pictures it started with.
        for name in names { try FileManager.default.removeItem(at: root.appendingPathComponent(name)) }
        var frame = Data()
        try await preview.frames(start: 1.5, count: 1, step: 1) { frame = $1 }
        XCTAssertEqual(preview.timeline.pictures.map(\.isLoaded), [false, true, false])
        var pixel = [Int](repeating: 0, count: 4)
        try XCTUnwrap(NSBitmapImageRep(data: frame)).getPixel(&pixel, atX: 20, y: 20)
        expect([try pixel.prefix(3).map { try XCTUnwrap(UInt8(exactly: $0)) }], [green])

        _ = preview.playerItem()
        for _ in 0..<500 where !preview.timeline.pictures.allSatisfy(\.isLoaded) { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(preview.timeline.pictures.allSatisfy(\.isLoaded), "Playback prepares every picture")
    }

    func testCheckReportsAnUnreadablePicture() async throws {
        try Data("not a picture".utf8).write(to: root.appendingPathComponent("bad.png"))
        let report = try await check(recipe(#""clips":[{"file":"bad.png","duration":1}]"#))
        XCTAssertEqual(report.errors.first?.message, "Cannot read picture bad.png")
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

    func testReadsTheSamePicturesAsTheGenerator() async throws {
        for (name, codec) in [("eight.mov", AVVideoCodecType.h264), ("ten.mov", .hevc), ("keyframes.mov", .proRes422)] {
            // Every frame has its own color, so a neighbor cannot pass for the right one.
            try await movie(name, width: 320, height: 180, frames: 90, codec: codec) { frame, right in
                [UInt8(frame * 2), UInt8(right ? 200 : 40), UInt8(220 - frame * 2)]
            }
            let source = AVURLAsset(url: root.appendingPathComponent(name))
            let tracks = try await source.loadTracks(withMediaType: .video)
            let track = try XCTUnwrap(tracks.first)
            let timeline = AVMutableComposition()
            let video = try XCTUnwrap(timeline.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid))
            var cursor = CMTime.zero
            for (start, end, speed, hold) in [(1.513, 2.747, 1.0, 0.0), (0, 1.01, 0.7, 0.9), (0.333, 0.45, 1, 0), (0.6, 3, 1.6, 0)] {
                let range = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 60000), end: CMTime(seconds: end, preferredTimescale: 60000))
                cursor = cursor + (try insert(range, of: track, into: video, at: cursor, speed: speed, hold: hold))
            }
            let generator = AVAssetImageGenerator(asset: timeline)
            generator.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 20)
            generator.requestedTimeToleranceAfter = generator.requestedTimeToleranceBefore
            let count = Int(ceil(cursor.seconds * 5))
            let read = try await readFrames(timeline, count: count, like: generator) { $0.dataProvider?.data as Data? }
            if codec == .proRes422 {
                XCTAssertNil(read, "ProRes takes too much memory to read ahead")
                continue
            }
            let pictures = try XCTUnwrap(read, name)
            XCTAssertEqual(pictures.count, count)
            for step in pictures.indices {
                let expected = try await generator.image(at: CMTime(value: Int64(step), timescale: 5)).image
                XCTAssertEqual(pictures[step], expected.dataProvider?.data as Data?, "\(name) at step \(step)")
            }

            // A reader that starts inside a held frame can wait forever.
            let held = AVMutableComposition()
            let still = try XCTUnwrap(held.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid))
            let moment = CMTimeRange(start: CMTime(value: 1, timescale: 2), duration: CMTime(value: 1, timescale: 600))
            try still.insertTimeRange(moment, of: track, at: .zero)
            still.scaleTimeRange(CMTimeRange(start: .zero, duration: moment.duration), toDuration: CMTime(value: 2, timescale: 1))
            let waiting = try await readFrames(held, count: 10, like: AVAssetImageGenerator(asset: held)) { _ in true }
            XCTAssertEqual(waiting?.count, 10, "\(name) starts with a held frame")

            video.preferredTransform = CGAffineTransform(rotationAngle: .pi)
            let turned = try await readFrames(timeline, count: count, like: generator) { _ in true }
            XCTAssertNil(turned, "The reader does not turn pictures")
        }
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

    func testPicturesNeedNoSoundMix() async throws {
        try tone("voice.wav", seconds: 1, amplitude: 0.25)
        try tone("music.wav", seconds: 4, amplitude: 0.25)
        try damagedTone("damaged.m4a")
        let settings = #"{"thresholdDB":-40,"floor":0.1,"attack":0.05,"hold":0.05,"release":0.05}"#
        func ducked(under voice: String) throws -> URL {
            try recipe(#""clips":[{"duration":4}],"audioTracks":[{"file":"\#(voice)","voice":true},{"file":"music.wav","audio":{"ducking":\#(settings)}}]"#)
        }
        func frame(_ preview: LumeKit.Preview) async throws -> Data {
            var data = Data()
            try await preview.frames(start: 1, count: 1, step: 1) { data = $1 }
            return data
        }
        let file = try ducked(under: "voice.wav")
        let full = try await Preview(file), silent = try await Preview(file, silent: true)
        XCTAssertNotNil(full.timeline.mix, "Playback needs the mix")
        XCTAssertEqual(silent.timeline.asset.duration, full.timeline.asset.duration)
        let expected = try await frame(full), found = try await frame(silent)
        XCTAssertEqual(found, expected)

        let damaged = try ducked(under: "damaged.m4a")
        let picture = try await frame(Preview(damaged, silent: true))
        XCTAssertEqual(picture, expected, "A picture must not decode the sound")
        let report = try await check(damaged)
        XCTAssertFalse(report.ok, "Check still decodes the sound")
    }

    func testPicturesStillReportAudioMistakes() async throws {
        try tone("voice.wav", seconds: 1, amplitude: 0.25)
        let settings = #"{"thresholdDB":-40,"floor":0.1,"attack":0,"hold":0.05,"release":0.05}"#
        for (audio, message) in [(#""audio":{"volume":0.5}"#, "Missing main audio"),
                                 (#""audioTracks":[{"file":"voice.wav","audio":{"volume":2}}]"#, "Invalid volume"),
                                 (#""audioTracks":[{"file":"voice.wav","audio":{"fadeIn":2}}]"#, "Invalid volume or audio fade"),
                                 (#""audioTracks":[{"file":"voice.wav","audio":{"keyframes":[{"time":3,"volume":1}]}}]"#, "Invalid volume keyframe"),
                                 (#""audioTracks":[{"file":"voice.wav","audio":{"ducking":\#(settings)}}]"#, "Invalid ducking settings"),
                                 (#""audioTracks":[{"file":"voice.wav","audio":{"ducking":\#(settings.replacingOccurrences(of: #""attack":0"#, with: #""attack":1"#))}}]"#, "Ducking needs"),
                                 (#""audioTracks":[{"file":"missing.wav"}]"#, "Cannot read missing.wav")] {
            do {
                _ = try await Preview(recipe(#""clips":[{"duration":4}],\#(audio)"#), silent: true)
                XCTFail("\(message) was not reported")
            } catch {
                XCTAssertTrue(String(describing: error).contains(message), "\(error) is not \(message)")
            }
        }
    }

    /// Joins a video file and an audio file without decoding either track.
    private func mux(video videoName: String, audio audioName: String, to outputName: String) async throws {
        let composition = AVMutableComposition()
        let vAsset = AVURLAsset(url: root.appendingPathComponent(videoName))
        let aAsset = AVURLAsset(url: root.appendingPathComponent(audioName))
        let vTracks = try await vAsset.loadTracks(withMediaType: .video)
        let aTracks = try await aAsset.loadTracks(withMediaType: .audio)
        let vTrack = try XCTUnwrap(vTracks.first)
        let aTrack = try XCTUnwrap(aTracks.first)
        let vTarget = try XCTUnwrap(composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid))
        let aTarget = try XCTUnwrap(composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid))
        try vTarget.insertTimeRange(try await vTrack.load(.timeRange), of: vTrack, at: .zero)
        try aTarget.insertTimeRange(try await aTrack.load(.timeRange), of: aTrack, at: .zero)
        let session = try XCTUnwrap(AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough))
        session.outputURL = root.appendingPathComponent(outputName)
        session.outputFileType = .mov
        await session.export()
        XCTAssertEqual(session.status, .completed, "\(session.error.map(String.init(describing:)) ?? "")")
    }

    private func cachedStretchedFiles() -> Set<String> {
        guard let cache = try? FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
            .appendingPathComponent("Illume/media"),
              let names = try? FileManager.default.contentsOfDirectory(atPath: cache.path) else { return [] }
        return Set(names.filter { $0.hasSuffix(".caf") })
    }

    func testSilentPreviewSkipsStretchingSound() async throws {
        try await movie("video.mov", width: 320, height: 180, frames: 30) { frame, right in
            [UInt8(frame * 8), UInt8(right ? 200 : 40), UInt8(240 - frame * 8)]
        }
        try tone("clean.wav", seconds: 1, amplitude: 0.25)
        try damagedTone("damaged.m4a")
        try await mux(video: "video.mov", audio: "clean.wav", to: "clean.mov")

        func collect(_ preview: LumeKit.Preview, step: Double) async throws -> (single: Data, stream: [Data], sheet: Data) {
            var single = Data()
            try await preview.frames(start: 0.2, count: 1, step: 1) { single = $1 }
            var stream = [Data]()
            try await preview.frames(start: 0.05, count: 5, step: step) { stream.append($1) }
            let sheet = try await preview.sheet()
            return (single, stream, sheet)
        }

        for (speed, step) in [(1.5, 0.1), (0.5, 0.2)] {
            let cleanFile = try recipe(#""clips":[{"file":"clean.mov","speed":\#(speed)}]"#)
            let before = cachedStretchedFiles()
            let silent = try await Preview(cleanFile, silent: true)
            let silentOut = try await collect(silent, step: step)
            XCTAssertEqual(cachedStretchedFiles().subtracting(before), [], "Silent preview must not write stretched .caf files for speed \(speed)")

            let full = try await Preview(cleanFile, silent: false)
            let fullOut = try await collect(full, step: step)
            XCTAssertEqual(silent.duration, full.duration, accuracy: 1e-6)
            XCTAssertEqual(silent.timeline.asset.duration.seconds, full.timeline.asset.duration.seconds, accuracy: 1e-4)
            XCTAssertEqual(silentOut.single, fullOut.single, "Single frame mismatch at speed \(speed)")
            XCTAssertEqual(silentOut.stream, fullOut.stream, "Stream mismatch at speed \(speed)")
            XCTAssertEqual(silentOut.sheet, fullOut.sheet, "Sheet mismatch at speed \(speed)")

            let damagedFile = try recipe(#""clips":[{"file":"video.mov","soundtrack":"damaged.m4a","speed":\#(speed)}]"#)
            let damagedOut = try await collect(try await Preview(damagedFile, silent: true), step: step)
            XCTAssertEqual(damagedOut.single, fullOut.single, "Silent preview must not decode damaged soundtrack at speed \(speed)")
            XCTAssertEqual(damagedOut.sheet, fullOut.sheet)
            let report = try await check(damagedFile)
            XCTAssertFalse(report.ok, "Check must still decode and fail on damaged soundtrack at speed \(speed)")
        }
    }

    func testSilentAudioOnlyModePreservesDurationAndValidation() async throws {
        try tone("two.wav", seconds: 2, amplitude: 0.25)
        try tone("short.wav", seconds: 0.5, amplitude: 0.25)
        try damagedTone("damaged.m4a")
        try await movie("mute.mov", width: 160, height: 90, frames: 30) { _, _ in [128, 128, 128] }

        func prepareSilent(_ json: String) async throws -> Timeline {
            let file = root.appendingPathComponent(UUID().uuidString + ".json")
            try Data(json.utf8).write(to: file)
            let spec = try loadRecipe(file)
            try spec.check()
            return try await prepare(spec, root: root, scope: nil, graphics: .denied, silent: true)
        }

        let before = cachedStretchedFiles()
        let timeline = try await prepareSilent(#"{"mode":"audio","clips":[{"file":"two.wav","speed":1.5},{"file":"two.wav","speed":0.5}]}"#)
        XCTAssertEqual(cachedStretchedFiles().subtracting(before), [], "Silent audio-only prepare must not write stretched .caf files")
        let expected = 2.0 / 1.5 + 2.0 / 0.5
        XCTAssertEqual(timeline.duration.seconds, expected, accuracy: 1e-4)
        XCTAssertEqual(timeline.asset.duration.seconds, expected, accuracy: 1e-4)
        XCTAssertTrue(timeline.hasAudio)

        let damaged = try await prepareSilent(#"{"mode":"audio","clips":[{"file":"damaged.m4a","speed":1.5}]}"#)
        XCTAssertEqual(damaged.duration.seconds, 1.0 / 1.5, accuracy: 1e-4)
        XCTAssertEqual(damaged.asset.duration.seconds, 1.0 / 1.5, accuracy: 1e-4)

        for (json, message) in [
            (#"{"mode":"audio","clips":[{"file":"two.wav","soundtrack":"missing.wav","speed":1.5}]}"#, "Cannot read missing.wav"),
            (#"{"mode":"audio","clips":[{"file":"two.wav","soundtrack":"short.wav","speed":1.5}]}"#, "Replacement audio does not cover cut"),
            (#"{"mode":"audio","clips":[{"file":"mute.mov","speed":1.5}]}"#, "Missing audio"),
            (#"{"mode":"audio","clips":[{"file":"two.wav","speed":1.5}],"audio":{"volume":2}}"#, "Invalid volume")
        ] {
            do {
                _ = try await prepareSilent(json)
                XCTFail("\(message) was not reported")
            } catch {
                XCTAssertTrue(String(describing: error).contains(message), "\(error) is not \(message)")
            }
        }
    }

    func testSilentVideoOverlayWithSpeedAndAudio() async throws {
        let (red, blue) = (red, blue)
        try await movie("overlay.mov", width: 320, height: 180, frames: 30) { frame, _ in frame < 15 ? red : blue }
        try tone("late.wav", seconds: 1, amplitude: 0.25, from: 0.5)
        try damagedTone("damaged.m4a")
        try await mux(video: "overlay.mov", audio: "late.wav", to: "overlay-clean.mov")
        try await mux(video: "overlay.mov", audio: "damaged.m4a", to: "overlay-damaged.mov")

        let styles = #"{"pip":{"kind":"video","x":0.5,"y":0,"width":0.5,"height":0.5}}"#
        let cleanFile = try recipe(#""clips":[{"duration":2}],"layers":[{"style":"pip","file":"overlay-clean.mov","start":0,"end":0.5,"speed":2,"audio":{"volume":1}}]"#, styles: styles)
        let damagedFile = try recipe(#""clips":[{"duration":2}],"layers":[{"style":"pip","file":"overlay-damaged.mov","start":0,"end":0.5,"speed":2,"audio":{"volume":1}}]"#, styles: styles)

        func frame(_ preview: LumeKit.Preview, at time: Double) async throws -> Data {
            var data = Data()
            try await preview.frames(start: time, count: 1, step: 1) { data = $1 }
            return data
        }

        let before = cachedStretchedFiles()
        let silent = try await Preview(cleanFile, silent: true)
        let silentFrame = try await frame(silent, at: 0.35)
        let silentSheet = try await silent.sheet()
        XCTAssertEqual(cachedStretchedFiles().subtracting(before), [], "Silent overlay preview must not write stretched .caf files")

        let full = try await Preview(cleanFile, silent: false)
        let fullFrame = try await frame(full, at: 0.35)
        let fullSheet = try await full.sheet()
        XCTAssertEqual(silentFrame, fullFrame)
        XCTAssertEqual(silentSheet, fullSheet)

        let damagedSilent = try await Preview(damagedFile, silent: true)
        let damagedFrame = try await frame(damagedSilent, at: 0.35)
        XCTAssertEqual(damagedFrame, silentFrame, "Silent overlay preview must not decode damaged overlay audio")
        let damagedReport = try await check(damagedFile)
        XCTAssertFalse(damagedReport.ok, "Check must still decode overlay audio")

        let ducking = #"{"thresholdDB":-40,"floor":0.1,"attack":0.05,"hold":0.05,"release":0.05}"#
        for (layer, message) in [
            (#"{"style":"pip","file":"overlay.mov","start":0,"end":0.5,"speed":2,"audio":{"volume":0.5}}"#, "No overlay audio"),
            (#"{"style":"pip","file":"overlay-clean.mov","start":0,"end":0.5,"speed":2,"audio":{"volume":2}}"#, "Invalid volume"),
            (#"{"style":"pip","file":"overlay-clean.mov","start":0,"end":0.5,"speed":2,"audio":{"ducking":\#(ducking)}}"#, "Ducking needs")
        ] {
            do {
                _ = try await Preview(recipe(#""clips":[{"duration":2}],"layers":[\#(layer)]"#, styles: styles), silent: true)
                XCTFail("\(message) was not reported")
            } catch {
                XCTAssertTrue(String(describing: error).contains(message), "\(error) is not \(message)")
            }
        }

        let output = root.appendingPathComponent("overlay-export.mp4")
        let seconds = try await export(cleanFile, to: output)
        XCTAssertEqual(seconds, 2, accuracy: 0.1)
        let exported = AVURLAsset(url: output)
        let exportedTracks = try await exported.loadTracks(withMediaType: .audio)
        let track = try XCTUnwrap(exportedTracks.first)
        let levels = try AudioLevels.read(exported, track: track).db
        let loud = levels.map { $0 > -30 }
        let firstLoud = try XCTUnwrap(loud.firstIndex(of: true)).advanced(by: 0)
        // Sound starts at 0.5s in the overlay, which plays at 0.25s at 2x speed.
        XCTAssertEqual(Double(firstLoud) * AudioLevels.step, 0.25, accuracy: 0.05)
    }

    func testVoicesReadAloneMatchTheTimeline() async throws {
        try tone("voice.wav", seconds: 1.3, amplitude: 0.25, from: 0.1)
        let asset = AVMutableComposition()
        let tracks = try [0, 0.013, 7.1234, 3600].map {
            try JSONDecoder().decode(AudioTrack.self, from: Data(#"{"file":"voice.wav","start":\#($0),"voice":true}"#.utf8))
        }
        let voices = try await addAudioTracks(tracks, to: asset, library: MediaLibrary(root: root), duration: 3602).voices
        for voice in voices {
            let expected = try AudioLevels.read(asset, track: voice).db
            let found = try AudioLevels.read(asset, voice: voice).db
            XCTAssertEqual(found.count, expected.count)
            // The system can split the same samples differently, which rounds the last digits differently.
            let worst = zip(found, expected).map { abs($0 - $1) }.max() ?? .infinity
            XCTAssertLessThan(worst, 1e-5)
        }
    }

    func testManyLateVoicesStayFast() async throws {
        try tone("voice.wav", seconds: 1, amplitude: 0.25)
        try tone("music.wav", seconds: 1, amplitude: 0.25)
        let ducking = #"{"thresholdDB":-40,"floor":0.1,"attack":0.05,"hold":0.05,"release":0.05}"#
        let voices = (0..<20).map { #"{"file":"voice.wav","start":\#(3500 + 2 * $0),"voice":true}"# }.joined(separator: ",")
        let file = try recipe(#""clips":[{"duration":3600}],"audioTracks":[\#(voices),{"file":"music.wav","start":3500,"audio":{"ducking":\#(ducking)}}]"#)
        let start = clock()
        let report = try await check(file)
        XCTAssertTrue(report.ok, report.json)
        // Takes a tenth of a second of work, or more than ten when each voice is read from the start of the timeline.
        XCTAssertLessThan(Double(clock() - start) / Double(CLOCKS_PER_SEC), 5)
    }

    func testLateVoicesStayCompactAndMatchActiveRanges() async throws {
        try tone("voice.wav", seconds: 1, amplitude: 0.25, from: 0.1)
        let asset = AVMutableComposition()
        let starts = [0.0, 0.013, 7.1234, 3600.0]
        let tracks = try starts.map {
            try JSONDecoder().decode(AudioTrack.self, from: Data(#"{"file":"voice.wav","start":\#($0),"voice":true}"#.utf8))
        }
        let voices = try await addAudioTracks(tracks, to: asset, library: MediaLibrary(root: root), duration: 3602).voices
        for (start, voice) in zip(starts, voices) {
            let expected = try AudioLevels.read(asset, track: voice)
            let found = try AudioLevels.read(asset, voice: voice)
            XCTAssertEqual(found.offset, Int(floor(start) / AudioLevels.step))
            XCTAssertLessThan(found.levels.count, 150, "Late voice at \(start)s should store only its own windows")
            for threshold in [-120.0, -40.0] {
                let got = found.activeRanges(threshold: threshold, hold: 0.05)
                let wanted = expected.activeRanges(threshold: threshold, hold: 0.05)
                XCTAssertEqual(got.count, wanted.count, "start \(start) threshold \(threshold)")
                for (a, b) in zip(got, wanted) {
                    XCTAssertEqual(a.lowerBound, b.lowerBound, accuracy: 1e-9)
                    XCTAssertEqual(a.upperBound, b.upperBound, accuracy: 1e-9)
                }
            }
        }
    }

    func testHundredsOfLateVoicesStayCompactAndFast() async throws {
        try tone("voice.wav", seconds: 1, amplitude: 0.25)
        try tone("music.wav", seconds: 1, amplitude: 0.25)
        let asset = AVMutableComposition()
        let tracks = try (0..<200).map { i in
            try JSONDecoder().decode(AudioTrack.self, from: Data(#"{"file":"voice.wav","start":\#(3000 + 2 * i),"voice":true}"#.utf8))
        }
        let voices = try await addAudioTracks(tracks, to: asset, library: MediaLibrary(root: root), duration: 3600).voices
        var storedBuckets = 0
        for voice in voices {
            let levels = try AudioLevels.read(asset, voice: voice)
            storedBuckets += levels.levels.count
            XCTAssertGreaterThanOrEqual(levels.offset, 150_000)
        }
        // Without offset storage, 200 late voices would allocate ~32 million buckets (~256 MB).
        XCTAssertLessThan(storedBuckets, 30_000)

        let ducking = #"{"thresholdDB":-40,"floor":0.1,"attack":0.05,"hold":0.05,"release":0.05}"#
        let voiceJSON = (0..<200).map { #"{"file":"voice.wav","start":\#(3000 + 2 * $0),"voice":true}"# }.joined(separator: ",")
        let file = try recipe(#""clips":[{"duration":3600}],"audioTracks":[\#(voiceJSON),{"file":"music.wav","start":3500,"audio":{"ducking":\#(ducking)}}]"#)
        let start = clock()
        let report = try await check(file)
        XCTAssertTrue(report.ok, report.json)
        XCTAssertLessThan(Double(clock() - start) / Double(CLOCKS_PER_SEC), 5)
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

    /// Sound at one level, so that the volume can be read back from the samples.
    private func steady(_ name: String, seconds: Double, rate: Double = 48000, channels: AVAudioChannelCount = 2) throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: channels))
        let frames = AVAudioFrameCount(seconds * rate)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        for channel in 0..<Int(channels) {
            for frame in 0..<Int(frames) { buffer.floatChannelData?[channel][frame] = 0.5 }
        }
        try AVAudioFile(forWriting: root.appendingPathComponent(name), settings: format.settings).write(from: buffer)
    }

    private func soundTimeline(_ body: String, root folder: URL? = nil) async throws -> Timeline {
        let data = Data(#"{"mode":"audio",\#(body)}"#.utf8)
        let spec: Recipe = try decodeChecked(data, from: "recipe")
        return try await prepare(spec, root: folder ?? root, scope: nil, graphics: .denied)
    }

    func testVolumeStaysOnTimeWhenTheAudioFormatChanges() async throws {
        try steady("steady.wav", seconds: 2)
        try steady("mono.wav", seconds: 2, channels: 1)
        let volume = #""audio":{"keyframes":[{"time":0,"volume":1},{"time":4,"volume":0.2}]}"#
        let clips = #"{"file":"steady.wav","end":1},{"file":"steady.wav","end":2,"speed":2},{"file":"mono.wav","end":1},{"file":"steady.wav","end":1}"#
        let timeline = try await soundTimeline(#""clips":[\#(clips)],\#(volume)"#)
        let tracks = timeline.asset.tracks(withMediaType: .audio)
        XCTAssertEqual(tracks.count, 3, "The file, the stretched sound and the mono file have different formats")
        XCTAssertEqual(timeline.mix?.inputParameters.count, 3)
        let codecs = tracks.flatMap(\.formatDescriptions).map { CMFormatDescriptionGetMediaSubType($0 as! CMFormatDescription) }
        XCTAssertEqual(Set(codecs), [kAudioFormatLinearPCM], "Compressed stretched sound can stop the reader forever")

        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false])
        output.audioMix = timeline.mix
        let reader = try AVAssetReader(asset: timeline.asset)
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        var samples = [Float]()
        while let sample = output.copyNextSampleBuffer() {
            guard let data = sample.dataBuffer else { continue }
            var part = [Float](repeating: 0, count: data.dataLength / 4)
            part.withUnsafeMutableBytes { _ = CMBlockBufferCopyDataBytes(data, atOffset: 0, dataLength: data.dataLength, destination: $0.baseAddress!) }
            samples += part
        }
        XCTAssertEqual(samples.count, 2 * 4 * 48000)
        guard samples.count == 2 * 4 * 48000 else { return }
        // Stay away from the cuts, where stretched sound rings.
        for time in stride(from: 0.1, to: 4, by: 0.1) where (0.05...0.95).contains(time.truncatingRemainder(dividingBy: 1)) {
            XCTAssertEqual(Double(samples[2 * Int(time * 48000)]), 0.5 * (1 - 0.2 * time), accuracy: 0.004, "Volume at \(time)")
        }
    }

    func testSeparatesAudioFormatsOnlyWhenTheSoundStaysTheSame() async throws {
        try steady("steady.wav", seconds: 2)
        try steady("mono.wav", seconds: 2, channels: 1)
        try steady("slow.wav", seconds: 2, rate: 44100)
        func count(_ body: String) async throws -> Int {
            try await soundTimeline(body).asset.tracks(withMediaType: .audio).count
        }
        let same = try await count(#""clips":[{"file":"steady.wav","end":1},{"file":"steady.wav","start":1}]"#)
        XCTAssertEqual(same, 1)
        let different = #""clips":[{"file":"steady.wav"},{"file":"mono.wav"}]"#
        let folder = URL(fileURLWithPath: root.lastPathComponent + "/", relativeTo: root.deletingLastPathComponent())
        let relative = try await soundTimeline(different, root: folder)
        XCTAssertEqual(relative.asset.tracks(withMediaType: .audio).count, 2, "A relative recipe path finds its sounds")
        let rates = try await count(#""clips":[{"file":"steady.wav"},{"file":"slow.wav"}]"#)
        XCTAssertEqual(rates, 1, "Converting the sample rate after a gap moves the sound")

        let monoFirst = #""clips":[{"file":"mono.wav"},{"file":"steady.wav"}]"#
        let alone = try await count(monoFirst)
        XCTAssertEqual(alone, 1, "An export that starts with mono sound stays mono")
        let withMusic = try await count(monoFirst + #","audioTracks":[{"file":"steady.wav"}]"#)
        XCTAssertEqual(withMusic, 3)
    }

    func testExportJoinsAudioFormatsIntoOneTrack() async throws {
        try tone("high.wav", seconds: 2, amplitude: 0.25)
        try steady("mono.wav", seconds: 2, channels: 1)
        try await movie("picture.mov", width: 160, height: 90, frames: 60) { _, _ in [128, 128, 128] }
        let clips = #"{"file":"picture.mov","end":1,"soundtrack":"high.wav"},{"file":"picture.mov","end":1,"soundtrack":"mono.wav"},{"file":"picture.mov","soundtrack":"high.wav","speed":2}"#
        let output = root.appendingPathComponent("joined.mov")
        _ = try await export(recipe(#""clips":[\#(clips)]"#), to: output)
        let asset = AVURLAsset(url: output)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        XCTAssertEqual(tracks.count, 1, "Players play only one of several tracks")
        let levels = try AudioLevels.read(asset, track: try XCTUnwrap(tracks.first)).db
        for time in [0.5, 1.5, 2.5] {
            XCTAssertGreaterThan(levels[Int(time / AudioLevels.step)], -20, "Sound at \(time)")
        }
    }

    func testDuckingFollowsEveryAudioFormat() async throws {
        try steady("steady.wav", seconds: 2)
        try steady("mono.wav", seconds: 2, channels: 1)
        let settings = #"{"thresholdDB":-40,"floor":0.1,"attack":0.05,"hold":0.05,"release":0.05}"#
        let clips = #"{"file":"steady.wav","end":1},{"file":"mono.wav","end":1},{"file":"steady.wav","end":1}"#
        let timeline = try await soundTimeline(#""clips":[\#(clips)],"audioTracks":[{"file":"steady.wav","audio":{"ducking":\#(settings)}}]"#)
        let music = try XCTUnwrap(timeline.mix?.inputParameters.first)
        for time in [0.5, 1.5] {
            var volume: Float = 0
            _ = music.getVolumeRamp(for: CMTime(seconds: time, preferredTimescale: 600), startVolume: &volume, endVolume: nil, timeRange: nil)
            XCTAssertEqual(volume, 0.1, accuracy: 0.001, "Music at \(time)")
        }
    }

    func testPauseRecipeCanBeCheckedAndExported() async throws {
        try await movie("picture.mov", width: 160, height: 90, frames: 180) { _, _ in [128, 128, 128] }
        try tone("voice.wav", seconds: 2, amplitude: 0.25)
        let talk = root.appendingPathComponent("talk.mov")
        let sounds = #"{"file":"voice.wav","end":2},{"file":"voice.wav","start":4,"end":6}"#
        _ = try await export(recipe(#""clips":[{"file":"picture.mov"}],"audioTracks":[\#(sounds)]"#), to: talk)

        let plan = root.appendingPathComponent("talk.pauses.json")
        let count = try await planPauses(talk, to: plan)
        XCTAssertEqual(count, 1)
        let seconds = try await export(plan, to: root.appendingPathComponent("short.mov"))
        XCTAssertEqual(seconds, 6 - 2 + 0.66, accuracy: 0.1)
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: plan)) as? [String: Any])
        XCTAssertEqual((saved["pauses"] as? [Any])?.count, 1, "The review player shows these")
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
        let fades = try await warnings(#"{"style":"title","text":"Opening","end":3,"fadeOut":0.5},{"style":"title","text":"Later","start":3,"fade":0.5}"#)
        XCTAssertEqual(fades, [])
        let captions = try await warnings((0..<3).map { #"{"style":"low","text":"One small step","highlight":\#($0),"start":\#(Double($0) * 0.5),"end":\#(Double($0 + 1) * 0.5)}"# }.joined(separator: ","))
        XCTAssertEqual(captions, [], "Highlighted captions count as one line")
        for (layers, message) in [
            (#"{"style":"title","text":"First"},{"style":"title","text":"Second"}"#, "overlaps layer 0"),
            (#"{"style":"title","text":"Gone too soon","end":0.4}"#, "shows for 0.4 seconds"),
            (#"{"style":"title","text":"Opening","fade":0.5}"#, "first frame"),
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
            for time in times.dropFirst() {
                let image = await reader.image(at: time)
                XCTAssertNotNil(image, "\(step) \(time.seconds)")
            }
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
        let wrong = await late.image(at: times[2])
        XCTAssertNil(wrong, "A picture for another time")
        let after = await late.image(at: times[1])
        XCTAssertNil(after, "Nothing after a failure")

        let stopped = try await FrameReader(preview.timeline, at: times, like: sample)
        let second = await stopped.image(at: times[1])
        XCTAssertNotNil(second)
        stopped.cancel()
        let third = await stopped.image(at: times[2])
        XCTAssertNil(third, "The reader stopped early")

        let cancelled = try await FrameReader(preview.timeline, at: times, like: sample)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await cancelled.image(at: times[1])
        }
        let ignored = await task.value
        XCTAssertNil(ignored, "A cancelled task does not wait")
        // The read may still be running.
        cancelled.cancel()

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

    /// AVFoundation never answers for a picture past the end of the file.
    func testIncompleteMovieFailsInsteadOfWaiting() async throws {
        let (red, blue) = (red, blue)
        try await movie("whole.mov", width: 320, height: 180, frames: 60, codec: .h264) { frame, right in right == (frame % 2 == 0) ? red : blue }
        let whole = root.appendingPathComponent("whole.mov"), part = root.appendingPathComponent("part.mov")
        // The index has to come first, or the movie does not open at all.
        let export = try XCTUnwrap(AVAssetExportSession(asset: AVURLAsset(url: whole), presetName: AVAssetExportPresetPassthrough))
        export.shouldOptimizeForNetworkUse = true
        try await export.export(to: part, as: .mov)
        let track = try await AVURLAsset(url: part).loadTracks(withMediaType: .video)[0]
        let middle = try XCTUnwrap(track.makeSampleCursor(presentationTimeStamp: CMTime(value: 1, timescale: 1))).currentSampleStorageRange
        let handle = try FileHandle(forUpdating: part)
        try handle.truncate(atOffset: UInt64(middle.offset))
        try handle.close()

        let preview = try await Preview(try recipe(#""clips":[{"file":"part.mov"}]"#))
        try await preview.frames(start: 0.5, count: 1, step: 1) { _, _ in }
        var shown = 0
        do {
            try await preview.frames(start: 0.5, count: 12, step: 0.1) { _, _ in shown += 1 }
            XCTFail("The end is missing")
        } catch { XCTAssertEqual("\(error)", "part.mov is incomplete") }
        XCTAssertTrue((1...5).contains(shown), "\(shown)")
        do {
            _ = try await preview.sheet()
            XCTFail("The end is missing")
        } catch { XCTAssertEqual("\(error)", "part.mov is incomplete") }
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

    func testStreamSparseGOPUsesReaderAndMatchesSingleFrames() async throws {
        try await movie("sparse.mov", width: 320, height: 180, frames: 180, codec: .h264, maxKeyFrameInterval: 180) { frame, right in
            [UInt8(min(255, frame)), UInt8(right ? 200 : 40), UInt8(max(0, 255 - frame))]
        }
        try await movie("shortgop.mov", width: 320, height: 180, frames: 120, codec: .h264, maxKeyFrameInterval: 15) { frame, right in
            [UInt8(min(255, frame * 2)), UInt8(right ? 200 : 40), UInt8(max(0, 255 - frame * 2))]
        }

        let sparseFile = try recipe(#""clips":[{"file":"sparse.mov"}]"#)
        let sparsePreview = try await Preview(sparseFile)
        let sparseTimes = (0..<10).map { CMTime(seconds: 0.1 + Double($0) * 0.5, preferredTimescale: 60000) }
        let useReaderSparse = await sparsePreview.shouldUseFrameReader(at: sparseTimes, step: 0.5)
        XCTAssertTrue(useReaderSparse, "Sparse-GOP wide-step stream should use FrameReader")
        let sample = try await sparsePreview.frameGenerator(maximum: 1280).image(at: sparseTimes[0]).image
        let reader = try await FrameReader(sparsePreview.timeline, at: sparseTimes, like: sample)
        reader.cancel()

        var stream = [(time: Double, picture: Data)]()
        try await sparsePreview.frames(start: 0.1, count: 10, step: 0.5) { stream.append(($0, $1)) }
        XCTAssertEqual(stream.count, 10)
        for (index, frame) in stream.enumerated() {
            try await sparsePreview.frames(start: 0.1 + Double(index) * 0.5, count: 1, step: 1) { time, picture in
                XCTAssertEqual(frame.time, time)
                XCTAssertLessThan(try self.difference(frame.picture, picture), 0.2, "sparse 0.5 \(time)")
            }
        }

        let shortFile = try recipe(#""clips":[{"file":"shortgop.mov"}]"#)
        let shortPreview = try await Preview(shortFile)
        let shortTimes = (0..<7).map { CMTime(seconds: 0.1 + Double($0) * 0.5, preferredTimescale: 60000) }
        let useReaderShort = await shortPreview.shouldUseFrameReader(at: shortTimes, step: 0.5)
        XCTAssertFalse(useReaderShort, "Short-GOP wide-step stream should use parallel image generators")

        var shortStream = [(time: Double, picture: Data)]()
        try await shortPreview.frames(start: 0.1, count: 7, step: 0.5) { shortStream.append(($0, $1)) }
        XCTAssertEqual(shortStream.count, 7)
        for (index, frame) in shortStream.enumerated() {
            try await shortPreview.frames(start: 0.1 + Double(index) * 0.5, count: 1, step: 1) { time, picture in
                XCTAssertEqual(frame.time, time)
                XCTAssertLessThan(try self.difference(frame.picture, picture), 0.2, "shortgop 0.5 \(time)")
            }
        }
    }

    func testStreamWithDistantHoldUsesReaderAndMatchesSingleFrames() async throws {
        try await movie("clip.mov", width: 320, height: 180, frames: 90, codec: .h264) { frame, right in
            [UInt8(min(255, frame * 2)), UInt8(right ? 200 : 40), UInt8(max(0, 255 - frame * 2))]
        }
        // Hold is at t = 4.0..6.0s, well outside the [0.1, 1.4] streamed window.
        let file = try recipe(#""clips":[{"file":"clip.mov"},{"file":"clip.mov","end":1.0,"hold":2.0}]"#)
        let preview = try await Preview(file)

        let distantTimes = (0..<14).map { CMTime(seconds: 0.1 + Double($0) * 0.1, preferredTimescale: 60000) }
        let useReaderDistant = await preview.shouldUseFrameReader(at: distantTimes, step: 0.1)
        XCTAssertTrue(useReaderDistant, "Hold outside streamed window should allow FrameReader")
        let distantSample = try await preview.frameGenerator(maximum: 1280).image(at: distantTimes[0]).image
        let reader = try await FrameReader(preview.timeline, at: distantTimes, like: distantSample)
        reader.cancel()
        try await expectStreamMatchesSingleFrames(file, start: 0.1, step: 0.1)

        // Streaming inside the held segment must still refuse FrameReader and match via parallel fallback.
        let heldTimes = (0..<10).map { CMTime(seconds: 4.2 + Double($0) * 0.1, preferredTimescale: 60000) }
        let useReaderHeld = await preview.shouldUseFrameReader(at: heldTimes, step: 0.1)
        XCTAssertFalse(useReaderHeld, "Hold overlapping streamed window must skip FrameReader")
        let heldSample = try await preview.frameGenerator(maximum: 1280).image(at: heldTimes[0]).image
        let heldReader = try? await FrameReader(preview.timeline, at: heldTimes, like: heldSample)
        XCTAssertNil(heldReader, "FrameReader must reject held segment overlapping [first, end]")

        var heldStream = [(time: Double, picture: Data)]()
        try await preview.frames(start: 4.2, count: 10, step: 0.1) { heldStream.append(($0, $1)) }
        XCTAssertEqual(heldStream.count, 10)
        for (index, frame) in heldStream.enumerated() {
            try await preview.frames(start: 4.2 + Double(index) * 0.1, count: 1, step: 1) { time, picture in
                XCTAssertEqual(frame.time, time)
                XCTAssertLessThan(try self.difference(frame.picture, picture), 0.2, "held \(time)")
            }
        }
    }

    func testStreamHDRAndProResUseParallelFallbackAndMatchSingleFrames() async throws {
        try await movie("hlg.mov", width: 320, height: 180, frames: 60, hlg: true) { frame, right in
            [UInt8(min(255, frame * 4)), UInt8(right ? 200 : 40), UInt8(max(0, 255 - frame * 4))]
        }
        try await movie("prores.mov", width: 320, height: 180, frames: 90, codec: .proRes422) { frame, right in
            [UInt8(min(255, frame * 2)), UInt8(right ? 200 : 40), UInt8(max(0, 255 - frame * 2))]
        }

        // HLG HDR recipe (mode: "hlg")
        let hlgFile = root.appendingPathComponent("hlg.json")
        try Data(#"{"mode":"hlg","clips":[{"file":"hlg.mov"}]}"#.utf8).write(to: hlgFile)
        let hlgPreview = try await Preview(hlgFile)
        let hlgTimes = (0..<14).map { CMTime(seconds: 0.1 + Double($0) * 0.1, preferredTimescale: 60000) }
        let useReaderHLG = await hlgPreview.shouldUseFrameReader(at: hlgTimes, step: 0.1)
        XCTAssertFalse(useReaderHLG, "HLG HDR must use parallel image generator fallback")
        try await expectStreamMatchesSingleFrames(hlgFile, start: 0.1, step: 0.1)

        // ProRes recipe at step=0.5 must skip FrameReader (all-intra) and match single frames via parallel fallback;
        // at step=0.25 it stays on FrameReader and matches single frames.
        let proresFile = try recipe(#""clips":[{"file":"prores.mov"}]"#)
        let proresPreview = try await Preview(proresFile)
        for (step, count, expectReader) in [(0.5, 6, false), (0.25, 10, true)] {
            let times = (0..<count).map { CMTime(seconds: 0.1 + Double($0) * step, preferredTimescale: 60000) }
            let useReader = await proresPreview.shouldUseFrameReader(at: times, step: step)
            XCTAssertEqual(useReader, expectReader, "ProRes at step \(step)")
            var stream = [(time: Double, picture: Data)]()
            try await proresPreview.frames(start: 0.1, count: count, step: step) { stream.append(($0, $1)) }
            XCTAssertEqual(stream.count, count)
            for (index, frame) in stream.enumerated() {
                try await proresPreview.frames(start: 0.1 + Double(index) * step, count: 1, step: 1) { time, picture in
                    XCTAssertEqual(frame.time, time)
                    XCTAssertLessThan(try self.difference(frame.picture, picture), 0.2, "prores \(step) \(time)")
                }
            }
        }

        // Parallel fallback must stop immediately when emit throws or the task is cancelled.
        var shown = 0
        do {
            try await hlgPreview.frames(start: 0.1, count: 14, step: 0.1) { _, _ in
                shown += 1
                if shown == 5 { throw Failure("closed") }
            }
            XCTFail("A closed output must stop the parallel stream")
        } catch { XCTAssertEqual("\(error)", "closed") }
        XCTAssertEqual(shown, 5)

        let task = Task {
            var count = 0
            do {
                try await hlgPreview.frames(start: 0.1, count: 14, step: 0.1) { _, _ in
                    count += 1
                    if count == 5 { withUnsafeCurrentTask { $0?.cancel() } }
                }
            } catch is CancellationError { return count }
            return -1
        }
        let cancelledCount = try await task.value
        XCTAssertEqual(cancelledCount, 5)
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

    /// Clips, layers and sounds cut from one file share it, whatever order the cuts are in.
    func testManyCutsFromOneMovie() async throws {
        let shades = [red, green, blue]
        try await movie("source.mov", width: 160, height: 90, frames: 90) { frame, _ in shades[frame / 30] }
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("alias.mov"),
                                                   withDestinationURL: root.appendingPathComponent("source.mov"))
        let cuts = (0..<60).map { index in
            let start = Double(index % 3) + 0.2
            return #"{"file":"\#(index % 2 == 0 ? "source.mov" : "alias.mov")","start":\#(start),"end":\#(start + 0.5)}"#
        }
        let layers = #""layers":[{"style":"pip","file":"source.mov","sourceStart":2.2,"start":0,"end":0.5}]"#
        let styles = #"{"pip":{"kind":"video","x":0,"y":0,"width":0.25,"height":0.25}}"#
        let file = try recipe(#""clips":[\#(cuts.joined(separator: ","))],\#(layers)"#, styles: styles)
        let preview = try await Preview(file)
        XCTAssertEqual(preview.duration, 30, accuracy: 0.001)
        expect(try await colors(file, at: 0.25, [(0.1, 0.9), (0.5, 0.5)]), [blue, red], "layer over the first cut")
        for (index, shade) in [(1, green), (2, blue), (31, green), (59, blue)] {
            expect(try await colors(file, at: Double(index) * 0.5 + 0.25, [(0.5, 0.5)]), [shade], "cut \(index)")
        }

        let missing = try recipe(#""clips":[\#(cuts.joined(separator: ",")),{"file":"gone.mov"}]"#)
        let report = try await check(missing)
        XCTAssertEqual(report.errors.map(\.message), ["Cannot read gone.mov"])
    }

    /// The compressed pictures of a movie in stored order.
    private func samples(_ file: URL) async throws -> (codec: FourCharCode, pictures: [Data]) {
        let asset = AVURLAsset(url: file)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(tracks.first)
        let formats = try await track.load(.formatDescriptions)
        XCTAssertEqual(formats.count, 1)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        var pictures = [Data]()
        while let sample = output.copyNextSampleBuffer() {
            if let block = CMSampleBufferGetDataBuffer(sample) { pictures.append(try block.dataBytes()) }
        }
        return (CMFormatDescriptionGetMediaSubType(try XCTUnwrap(formats.first)), pictures)
    }

    func testWholeHEVCFilesJoinWithoutEncoding() async throws {
        // Longer than one group of pictures, so later groups may lean on earlier ones.
        try await movie("a.mov", width: 320, height: 180, frames: 90, codec: .hevc) { frame, right in right ? blue : [UInt8(frame * 2), 0, 0] }
        try await movie("b.mov", width: 320, height: 180, frames: 45, codec: .hevc) { frame, right in right ? red : [0, UInt8(frame * 4), 0] }
        func joinRecipe(_ clips: String) throws -> URL {
            let file = root.appendingPathComponent(UUID().uuidString + ".json")
            try Data(#"{"mode":"copy","clips":[\#(clips)]}"#.utf8).write(to: file)
            return file
        }
        func join(_ clips: String) async throws -> URL {
            let output = root.appendingPathComponent(UUID().uuidString + ".mov")
            _ = try await export(joinRecipe(clips), to: output)
            return output
        }
        let a = try await samples(root.appendingPathComponent("a.mov")).pictures
        let b = try await samples(root.appendingPathComponent("b.mov")).pictures
        let whole = #"{"file":"a.mov"},{"file":"b.mov"},{"file":"a.mov"}"#
        let copied = try await samples(join(whole))
        XCTAssertEqual(copied.codec, kCMVideoCodecType_HEVC)
        XCTAssertEqual(copied.pictures, a + b + a)
        try await expect(colors(joinRecipe(whole), at: 2.99, [(0.75, 0.5)]), [blue], "The last frame of the first clip")
        try await expect(colors(joinRecipe(whole), at: 3.01, [(0.75, 0.5)]), [red], "The first frame of the second clip")

        // A cut needs pictures outside it, so it is encoded again.
        let cuts = [#"{"file":"a.mov","start":0.5},{"file":"b.mov"}"#, #"{"file":"a.mov","end":2},{"file":"b.mov"}"#,
                    #"{"file":"a.mov"},{"file":"b.mov","end":1}"#]
        for clips in cuts {
            let codec = try await samples(join(clips)).codec
            XCTAssertEqual(codec, kCMVideoCodecType_H264, clips)
        }

        // This file is whole, but it still holds the pictures that a cut left out.
        let source = AVURLAsset(url: root.appendingPathComponent("a.mov"))
        let trimmer = try XCTUnwrap(AVAssetExportSession(asset: source, presetName: AVAssetExportPresetPassthrough))
        trimmer.timeRange = CMTimeRange(start: CMTime(value: 1, timescale: 2), duration: CMTime(value: 2, timescale: 1))
        trimmer.outputURL = root.appendingPathComponent("trimmed.mov")
        trimmer.outputFileType = .mov
        await trimmer.export()
        XCTAssertEqual(trimmer.status, .completed)
        for clips in [#"{"file":"trimmed.mov"},{"file":"b.mov"}"#, #"{"file":"b.mov"},{"file":"trimmed.mov"}"#] {
            let codec = try await samples(join(clips)).codec
            XCTAssertEqual(codec, kCMVideoCodecType_H264, clips)
        }
    }

    func testReplacedMovieIsReadAgain() async throws {
        let (red, blue) = (red, blue)
        try await movie("take.mov", width: 160, height: 90, frames: 30) { _, _ in red }
        try await movie("retake.mov", width: 160, height: 90, frames: 60) { _, _ in blue }
        let file = try recipe(#""clips":[{"file":"take.mov"},{"file":"take.mov"}]"#)
        let before = try await Preview(file)
        XCTAssertEqual(before.duration, 2, accuracy: 0.001)
        _ = try FileManager.default.replaceItemAt(root.appendingPathComponent("take.mov"), withItemAt: root.appendingPathComponent("retake.mov"))
        let after = try await Preview(file)
        XCTAssertEqual(after.duration, 4, accuracy: 0.001)
        expect(try await colors(file, at: 1.5, [(0.5, 0.5)]), [blue], "replaced movie")
    }

    func testTimelineOpensEachFileOnce() async throws {
        let red = red
        try await movie("source.mov", width: 160, height: 90, frames: 3) { _, _ in red }
        let library = MediaLibrary(root: root)
        let first = try await library.open("source.mov"), second = try await library.open("source.mov")
        XCTAssertTrue(first === second)
    }

    /// Without `fps`, exports follow the rate AVFoundation picks for the timeline.
    func testFrameRateMatchesAVFoundation() async throws {
        let red = red
        let rates: [Int32] = [24, 25, 30, 60]
        for rate in rates {
            try await movie("\(rate).mov", width: 160, height: 90, frames: Int(rate) * 2, rate: rate) { _, _ in red }
        }
        let library = MediaLibrary(root: root)
        /// Each track is a list of rates and seconds. A rate of zero leaves a gap.
        func timeline(_ tracks: [[(rate: Int32, seconds: Double)]], speed: Double = 1) async throws -> AVMutableComposition {
            let composition = AVMutableComposition()
            for clips in tracks {
                let track = try XCTUnwrap(composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid))
                var cursor = CMTime.zero
                for clip in clips {
                    let length = CMTime(seconds: clip.seconds, preferredTimescale: 60000)
                    if clip.rate == 0 {
                        track.insertEmptyTimeRange(CMTimeRange(start: cursor, duration: length))
                        cursor = cursor + length
                        continue
                    }
                    let source = try await library.open("\(clip.rate).mov")
                    let video = try await source.loadTracks(withMediaType: .video)[0]
                    cursor = cursor + (try insert(CMTimeRange(start: .zero, duration: length), of: video, into: track, at: cursor, speed: speed))
                }
            }
            return composition
        }
        var timelines = [
            "mixed rates": try await timeline([[(24, 1.5), (60, 0.4), (25, 1)]]),
            "faster layer": try await timeline([[(24, 2)], [(0, 1), (60, 0.5)]]),
            "slower layer": try await timeline([[(60, 2)], [(0, 1), (24, 0.5)]]),
            "gap": try await timeline([[(25, 1), (0, 1), (25, 0.5)]]),
            "changed speed": try await timeline([[(30, 1), (24, 1.1)]], speed: 1.3),
            "empty track": try await timeline([[]]),
            "only a gap": try await timeline([[(0, 1)]])
        ]
        for rate in rates { timelines["\(rate) fps"] = try await timeline([[(rate, 1), (rate, 0.3)]]) }
        for (name, composition) in timelines {
            let expected = try await AVMutableVideoComposition.videoComposition(withPropertiesOf: composition)
            XCTAssertEqual(naturalFrameDuration(of: composition), expected.frameDuration, name)
        }
    }

    /// Counts how often the shots are worked out instead of read from the cache.
    private func speakerRuns(_ body: String, styles: String = "{}", cache: URL, during work: () throws -> Void = {}) async throws -> Int {
        let recipe = try loadRecipe(recipe(body, styles: styles))
        let sources = sourceStates(recipe.clips, root: root)
        let asset = try await prepare(recipe, root: root, scope: nil, graphics: .denied).asset
        let found = [Shot(time: 0, center: 0.3, pan: false), Shot(time: 0.6, center: 1.0 / 3, pan: true), Shot(time: 1.2, center: 0.7, pan: false)]
        var runs = 0
        let shots = try await speakerPath(asset, clips: recipe.clips, root: root, sources: sources, cache: cache) { _ in
            runs += 1
            try work()
            return found
        }
        XCTAssertEqual(shots.map(\.time), found.map(\.time))
        XCTAssertEqual(shots.map(\.center), found.map(\.center))
        XCTAssertEqual(shots.map(\.pan), found.map(\.pan))
        return runs
    }

    private func speakerCache() throws -> URL {
        let cache = root.appendingPathComponent("cache")
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        return cache
    }

    func testSpeakersAreFoundAgainOnlyWhenThePictureChanges() async throws {
        let manager = FileManager.default
        let (red, green) = (red, green)
        try await movie("a.mov", width: 320, height: 180, frames: 60) { _, _ in red }
        try await movie("b.mov", width: 320, height: 180, frames: 60) { _, _ in green }
        try tone("music.wav", seconds: 2, amplitude: 0.1)
        let file = root.appendingPathComponent("a.mov"), date = Date(timeIntervalSince1970: 1_700_000_000)
        try manager.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
        let cache = try speakerCache(), unused = cache.appendingPathComponent("unused.json")
        try Data("[]".utf8).write(to: unused)
        try manager.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -31 * 24 * 3600)], ofItemAtPath: unused.path)
        func expectRuns(_ wanted: Int, _ body: String, styles: String = "{}", _ message: String, line: UInt = #line) async throws {
            let runs = try await speakerRuns(body, styles: styles, cache: cache)
            XCTAssertEqual(runs, wanted, message, line: line)
        }
        // The plain clip uses a movie that Illume touches on every run.
        let clip = #""clips":[{"file":"a.mov","end":1.5},{"duration":0.5}]"#
        try await expectRuns(1, clip, "first run")
        XCTAssertFalse(manager.fileExists(atPath: unused.path), "Kept shots nobody used for a month")
        try await expectRuns(0, clip, "same recipe")
        try await expectRuns(0, clip + #","layers":[{"text":"Hi","style":"title"}]"#,
                             styles: #"{"title":{"kind":"text","x":0,"y":0,"width":1,"height":0.2}}"#, "caption")
        try await expectRuns(0, clip + #","audioTracks":[{"file":"music.wav"}]"#, "music")
        for change in [#"{"file":"a.mov","end":1.4},{"duration":0.6}"#, #"{"file":"a.mov","start":0.1,"end":1.6},{"duration":0.5}"#,
                       #"{"file":"a.mov","end":1.5,"speed":1.5},{"duration":1}"#, #"{"file":"a.mov","end":1,"hold":0.5},{"duration":0.5}"#,
                       #"{"duration":0.5},{"file":"a.mov","end":1.5}"#, #"{"file":"b.mov","end":1.5},{"duration":0.5}"#] {
            try await expectRuns(1, #""clips":[\#(change)]"#, change)
        }

        // Another file with the same name, size and modification date.
        let other = root.appendingPathComponent("other.mov")
        try manager.copyItem(at: file, to: other)
        try manager.setAttributes([.modificationDate: date], ofItemAtPath: other.path)
        try manager.removeItem(at: file)
        try manager.moveItem(at: other, to: file)
        try await expectRuns(1, clip, "replaced movie")
        try await expectRuns(0, clip, "same replaced movie")
    }

    func testDamagedSpeakerCacheIsIgnored() async throws {
        let manager = FileManager.default
        let red = red
        try await movie("a.mov", width: 320, height: 180, frames: 60) { _, _ in red }
        let cache = try speakerCache(), clip = #""clips":[{"file":"a.mov"}]"#
        var runs = try await speakerRuns(clip, cache: cache)
        XCTAssertEqual(runs, 1)
        let name = try XCTUnwrap(manager.contentsOfDirectory(atPath: cache.path).first)
        let saved = cache.appendingPathComponent(name), whole = try Data(contentsOf: saved)
        func shots(_ times: Double..., center: Double = 0.5) -> Data {
            Data("[\(times.map { "{\"time\":\($0),\"center\":\(center)}" }.joined(separator: ","))]".utf8)
        }
        for damage in [Data(), whole.prefix(whole.count / 2), Data("[]".utf8), shots(0, 0.6, 1.2, center: 7), shots(0, 0.6),
                       shots(0, 1.2), shots(0.6, 1.2), shots(0, 1.2, 0.6, 1.4), shots(0, 0.6, 1.2, 2, 2.4),
                       Data(#"{"version":2,"shots":[{"time":0,"center":0.5}]}"#.utf8)] {
            try damage.write(to: saved)
            runs = try await speakerRuns(clip, cache: cache)
            XCTAssertEqual(runs, 1, String(decoding: damage, as: UTF8.self))
            runs = try await speakerRuns(clip, cache: cache)
            XCTAssertEqual(runs, 0, "Did not replace the damaged file")
        }

        try manager.setAttributes([.posixPermissions: 0], ofItemAtPath: saved.path)
        try manager.setAttributes([.posixPermissions: 0o500], ofItemAtPath: cache.path)
        defer { try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cache.path) }
        runs = try await speakerRuns(clip, cache: cache)
        XCTAssertEqual(runs, 1, "Unreadable file in a read-only folder")
        runs = try await speakerRuns(clip, cache: root.appendingPathComponent("a.mov"))
        XCTAssertEqual(runs, 1, "Cache folder is a file")
    }

    func testUnfinishedSpeakerAnalysisIsNotKept() async throws {
        let red = red
        try await movie("a.mov", width: 320, height: 180, frames: 30) { _, _ in red }
        let cache = try speakerCache(), clip = #""clips":[{"file":"a.mov"}]"#
        for error in [CancellationError(), Failure("No speaker found")] as [Error] {
            do {
                _ = try await speakerRuns(clip, cache: cache) { throw error }
                XCTFail("Expected \(error)")
            } catch {}
        }
        // The movie is saved again while Illume is still looking at the old one.
        let file = root.appendingPathComponent("a.mov")
        _ = try await speakerRuns(clip, cache: cache) { try Data(contentsOf: file).write(to: file) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: cache.path), [])
    }

    func testParallelSpeakerFallbackMatchesSerialOnProResAndRotatedClips() async throws {
        try await movie("prores-speakers.mov", width: 320, height: 180, frames: 90, codec: .proRes422) { frame, right in
            [UInt8((frame * 2) % 256), UInt8(right ? 200 : 40), UInt8(220 - (frame * 2) % 220)]
        }
        try await movie("rot-speakers.mov", width: 320, height: 180, frames: 90, codec: .h264) { frame, right in
            [UInt8((frame * 2) % 256), UInt8(right ? 180 : 60), UInt8(240 - (frame * 2) % 240)]
        }

        let cases: [(String, CGAffineTransform)] = [
            ("prores-speakers.mov", .identity),
            ("rot-speakers.mov", CGAffineTransform(rotationAngle: .pi)),
            ("rot-speakers.mov", CGAffineTransform(rotationAngle: .pi / 2))
        ]
        for (name, transform) in cases {
            let source = AVURLAsset(url: root.appendingPathComponent(name))
            let tracks = try await source.loadTracks(withMediaType: .video)
            let track = try XCTUnwrap(tracks.first)
            let timeline = AVMutableComposition()
            let video = try XCTUnwrap(timeline.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid))
            let range = try await track.load(.timeRange)
            let duration = try insert(range, of: track, into: video, at: .zero)
            video.preferredTransform = transform

            let generator = AVAssetImageGenerator(asset: timeline)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 960, height: 540)
            generator.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 20)
            generator.requestedTimeToleranceAfter = generator.requestedTimeToleranceBefore
            let count = Int(ceil(duration.seconds * 5))

            // Both ProRes and rotated timelines must bypass readFrames and use the fallback path.
            let readerResult = try await readFrames(timeline, count: count, like: generator) { _ in true }
            XCTAssertNil(readerResult, "\(name) \(transform)")

            struct FrameSnapshot: Equatable, Sendable {
                let width, height: Int
                let data: Data?
            }
            @Sendable func snapshot(_ image: CGImage) -> FrameSnapshot {
                FrameSnapshot(width: image.width, height: image.height, data: image.dataProvider?.data as Data?)
            }

            let parallel = try await generateFrames(timeline, count: count, like: generator, analyze: snapshot)
            var serial = [FrameSnapshot]()
            for i in 0..<count {
                let frame = try await generator.image(at: CMTime(value: Int64(i), timescale: 5))
                serial.append(snapshot(frame.image))
            }
            XCTAssertEqual(parallel.count, count, "\(name) \(transform)")
            XCTAssertEqual(parallel, serial, "\(name) \(transform)")

            // Deterministic row order must also yield bit-identical shots.
            @Sendable func syntheticSamples(_ image: CGImage) -> [SpeakerSample?] {
                let bytes = (image.dataProvider?.data as Data?) ?? Data()
                let first = Double(bytes.first ?? 0) / 255.0
                return [SpeakerSample(center: 0.25 + 0.1 * first, opening: first * 0.5),
                        SpeakerSample(center: 0.75 - 0.1 * first, opening: (1 - first) * 0.5)]
            }
            let parallelRows = try await generateFrames(timeline, count: count, like: generator, analyze: syntheticSamples)
            var serialRows = [[SpeakerSample?]]()
            for i in 0..<count {
                let frame = try await generator.image(at: CMTime(value: Int64(i), timescale: 5))
                serialRows.append(syntheticSamples(frame.image))
            }
            let parallelShots = try speakerShots(parallelRows)
            let serialShots = try speakerShots(serialRows)
            XCTAssertEqual(parallelShots.map(\.time), serialShots.map(\.time))
            XCTAssertEqual(parallelShots.map(\.center), serialShots.map(\.center))
            XCTAssertEqual(parallelShots.map(\.pan), serialShots.map(\.pan))
        }
    }

    func testParallelSpeakerFallbackCancellationDoesNotWriteCache() async throws {
        try await movie("cancel-prores.mov", width: 320, height: 180, frames: 120, codec: .proRes422) { frame, right in
            [UInt8(frame * 2), UInt8(right ? 200 : 40), 100]
        }
        let cache = try speakerCache()
        let spec = try loadRecipe(recipe(#""clips":[{"file":"cancel-prores.mov"}]"#))
        let sources = sourceStates(spec.clips, root: root)
        let asset = try await prepare(spec, root: root, scope: nil, graphics: .denied).asset

        let started = AsyncStream.makeStream(of: Void.self)
        let task = Task {
            try await speakerPath(asset, clips: spec.clips, root: root, sources: sources, cache: cache) { asset in
                let generator = AVAssetImageGenerator(asset: asset)
                generator.appliesPreferredTrackTransform = true
                generator.maximumSize = CGSize(width: 960, height: 540)
                generator.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 20)
                generator.requestedTimeToleranceAfter = generator.requestedTimeToleranceBefore
                let count = Int(ceil(try await asset.load(.duration).seconds * 5))
                let rows = try await generateFrames(asset, count: count, like: generator) { _ -> [SpeakerSample?] in
                    started.continuation.yield()
                    Thread.sleep(forTimeInterval: 0.05)
                    return [SpeakerSample(center: 0.3, opening: 0.5), nil]
                }
                return try speakerShots(rows)
            }
        }
        var iterator = started.stream.makeAsyncIterator()
        _ = await iterator.next()
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {}
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: cache.path), [])
    }

    func testReadFramesDeduplicatesHeldFramesAndMatchesGenerator() async throws {
        try await movie("hold-h264.mov", width: 320, height: 180, frames: 45, codec: .h264) { frame, right in
            [UInt8(frame * 5), UInt8(right ? 210 : 50), UInt8(240 - frame * 5)]
        }
        let source = AVURLAsset(url: root.appendingPathComponent("hold-h264.mov"))
        let tracks = try await source.loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(tracks.first)
        let timeline = AVMutableComposition()
        let video = try XCTUnwrap(timeline.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid))
        // 0.6s moving + 2.0s hold (10 ticks on the same decoded frame) + 0.6s moving = 3.2s (16 ticks).
        var cursor = CMTime.zero
        cursor = cursor + (try insert(CMTimeRange(start: .zero, duration: CMTime(value: 18, timescale: 30)),
                                      of: track, into: video, at: cursor, speed: 1, hold: 2.0))
        cursor = cursor + (try insert(CMTimeRange(start: CMTime(value: 20, timescale: 30), duration: CMTime(value: 18, timescale: 30)),
                                      of: track, into: video, at: cursor))
        let count = Int(ceil(cursor.seconds * 5))

        let generator = AVAssetImageGenerator(asset: timeline)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero

        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func increment() { lock.withLock { value += 1 } }
            var total: Int { lock.withLock { value } }
        }
        let calls = Counter()
        let read = try await readFrames(timeline, count: count, like: generator) { image -> Data? in
            calls.increment()
            return image.dataProvider?.data as Data?
        }
        let pictures = try XCTUnwrap(read)
        XCTAssertEqual(pictures.count, count)
        // Without deduplication, `analyze` would be called `count` (16) times; the 2s hold collapses ~10 ticks into 1 call.
        XCTAssertLessThan(calls.total, count - 6, "Expected held frames to reuse one analysis call, got \(calls.total) for \(count) steps")
        for step in pictures.indices {
            let expected = try await generator.image(at: CMTime(value: Int64(step), timescale: 5)).image
            XCTAssertEqual(pictures[step], expected.dataProvider?.data as Data?, "Mismatch at step \(step)")
        }

        // Errors thrown inside `analyze` on a held frame must still propagate.
        do {
            _ = try await readFrames(timeline, count: count, like: generator) { _ -> Bool in
                throw Failure("boom")
            }
            XCTFail("Expected failure")
        } catch {
            XCTAssertEqual("\(error)", "boom")
        }
    }

    func testReadFramesHandlesFractionalRatesAndMixedClips() async throws {
        // 1. Mixed-format (8-bit H.264 + 10-bit HEVC) and mixed-size (320x180 + 64x64) compositions:
        //    if probe formats match, every decoded frame must match the zero-tolerance generator;
        //    if probe formats differ, readFrames must bail out before analyzing any frame.
        try await movie("eight-mix.mov", width: 320, height: 180, frames: 60, codec: .h264) { frame, _ in [UInt8(frame * 4), 100, 150] }
        try await movie("ten-mix.mov", width: 320, height: 180, frames: 30, codec: .hevc) { _, _ in [50, 120, 200] }
        try await movie("tiny-mix.mov", width: 64, height: 64, frames: 30, codec: .h264) { _, _ in [0, 0, 0] }
        for secondName in ["ten-mix.mov", "tiny-mix.mov"] {
            let firstAsset = AVURLAsset(url: root.appendingPathComponent("eight-mix.mov"))
            let secondAsset = AVURLAsset(url: root.appendingPathComponent(secondName))
            let firstTracks = try await firstAsset.loadTracks(withMediaType: .video)
            let secondTracks = try await secondAsset.loadTracks(withMediaType: .video)
            let firstTrack = try XCTUnwrap(firstTracks.first)
            let secondTrack = try XCTUnwrap(secondTracks.first)
            let mixed = AVMutableComposition()
            let mixedVideo = try XCTUnwrap(mixed.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid))
            var cursor = CMTime.zero
            let firstRange = try await firstTrack.load(.timeRange)
            let secondRange = try await secondTrack.load(.timeRange)
            cursor = cursor + (try insert(firstRange, of: firstTrack, into: mixedVideo, at: cursor))
            cursor = cursor + (try insert(secondRange, of: secondTrack, into: mixedVideo, at: cursor))
            let count = Int(ceil(cursor.seconds * 5))
            let mixedGenerator = AVAssetImageGenerator(asset: mixed)
            mixedGenerator.appliesPreferredTrackTransform = true
            mixedGenerator.maximumSize = CGSize(width: 960, height: 540)
            mixedGenerator.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 20)
            mixedGenerator.requestedTimeToleranceAfter = mixedGenerator.requestedTimeToleranceBefore
            final class Counter: @unchecked Sendable {
                private let lock = NSLock()
                private var value = 0
                func increment() { lock.withLock { value += 1 } }
                var total: Int { lock.withLock { value } }
            }
            let calls = Counter()
            let mixedRead = try await readFrames(mixed, count: count, like: mixedGenerator) { image -> Data? in
                calls.increment()
                return image.dataProvider?.data as Data?
            }
            if let pictures = mixedRead {
                XCTAssertEqual(pictures.count, count, secondName)
                let exact = AVAssetImageGenerator(asset: mixed)
                exact.appliesPreferredTrackTransform = true
                exact.maximumSize = CGSize(width: 960, height: 540)
                exact.requestedTimeToleranceBefore = .zero
                exact.requestedTimeToleranceAfter = .zero
                for step in pictures.indices {
                    let expected = try await exact.image(at: CMTime(value: Int64(step), timescale: 5)).image
                    XCTAssertEqual(pictures[step], expected.dataProvider?.data as Data?, "\(secondName) step \(step)")
                }
            } else {
                XCTAssertEqual(calls.total, 0, "\(secondName): mismatched probes must bail out before running analyze")
            }
        }

        // 2. 24fps and 29.97fps H.264 with keyframes offset by < 0.05s from the midpoint probe
        //    must still succeed in readFrames without false samePicture mismatches from tolerance snapping.
        let fractionalCases: [(name: String, frames: Int, stepValue: Int64, timescale: Int32, keyframeInterval: Int)] = [
            ("fps24.mov", 48, 1, 24, 25),
            ("fps2997.mov", 60, 1001, 30000, 31)
        ]
        for item in fractionalCases {
            let writer = try AVAssetWriter(outputURL: root.appendingPathComponent(item.name), fileType: .mov)
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 320, AVVideoHeightKey: 180,
                AVVideoCompressionPropertiesKey: [AVVideoMaxKeyFrameIntervalKey: item.keyframeInterval],
                AVVideoColorPropertiesKey: [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                                            AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                                            AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2]])
            let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: 320, kCVPixelBufferHeightKey as String: 180])
            writer.add(input)
            XCTAssertTrue(writer.startWriting())
            writer.startSession(atSourceTime: .zero)
            for frame in 0..<item.frames {
                while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 1_000_000) }
                var buffer: CVPixelBuffer?
                CVPixelBufferPoolCreatePixelBuffer(nil, try XCTUnwrap(adaptor.pixelBufferPool), &buffer)
                let pixels = try XCTUnwrap(buffer)
                CVPixelBufferLockBaseAddress(pixels, [])
                let bytes = try XCTUnwrap(CVPixelBufferGetBaseAddress(pixels)).assumingMemoryBound(to: UInt8.self)
                let rgb: [UInt8] = [UInt8((frame * 4) % 256), 120, UInt8(240 - (frame * 4) % 240)]
                for row in 0..<180 {
                    for col in 0..<320 {
                        let offset = row * CVPixelBufferGetBytesPerRow(pixels) + col * 4
                        bytes[offset] = rgb[2]; bytes[offset + 1] = rgb[1]; bytes[offset + 2] = rgb[0]; bytes[offset + 3] = 255
                    }
                }
                CVPixelBufferUnlockBaseAddress(pixels, [])
                XCTAssertTrue(adaptor.append(pixels, withPresentationTime: CMTime(value: Int64(frame) * item.stepValue, timescale: item.timescale)))
            }
            input.markAsFinished()
            writer.endSession(atSourceTime: CMTime(value: Int64(item.frames) * item.stepValue, timescale: item.timescale))
            await writer.finishWriting()
            XCTAssertEqual(writer.status, .completed)

            let asset = AVURLAsset(url: root.appendingPathComponent(item.name))
            let tracks = try await asset.loadTracks(withMediaType: .video)
            let track = try XCTUnwrap(tracks.first)
            let timeline = AVMutableComposition()
            let video = try XCTUnwrap(timeline.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid))
            let range = try await track.load(.timeRange)
            let duration = try insert(range, of: track, into: video, at: .zero)
            let count = Int(ceil(duration.seconds * 5))
            let tolerantGen = AVAssetImageGenerator(asset: timeline)
            tolerantGen.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 20)
            tolerantGen.requestedTimeToleranceAfter = tolerantGen.requestedTimeToleranceBefore
            let read = try await readFrames(timeline, count: count, like: tolerantGen) { $0.dataProvider?.data as Data? }
            let pictures = try XCTUnwrap(read, "\(item.name) must not fail samePicture from tolerance snapping")
            XCTAssertEqual(pictures.count, count, item.name)

            let exactGen = AVAssetImageGenerator(asset: timeline)
            exactGen.requestedTimeToleranceBefore = .zero
            exactGen.requestedTimeToleranceAfter = .zero
            for step in pictures.indices {
                let expected = try await exactGen.image(at: CMTime(value: Int64(step), timescale: 5)).image
                XCTAssertEqual(pictures[step], expected.dataProvider?.data as Data?, "\(item.name) mismatch at step \(step)")
            }
        }
    }

    /// Decodes video frames to 8-bit video-range luma and returns frame count, display size, transfer function, and per-frame mean luma.
    private func inspectVideo(_ url: URL) async throws -> (frames: Int, size: CGSize, transfer: String?, luma: [Double]) {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(tracks.first)
        let (natural, transform) = try await track.load(.naturalSize, .preferredTransform)
        let display = CGRect(origin: .zero, size: natural).applying(transform).standardized.size
        let tf = try await transfer(track)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        ])
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        var means = [Double]()
        while let sample = output.copyNextSampleBuffer() {
            guard let pixels = CMSampleBufferGetImageBuffer(sample) else { continue }
            CVPixelBufferLockBaseAddress(pixels, .readOnly)
            let w = CVPixelBufferGetWidthOfPlane(pixels, 0)
            let h = CVPixelBufferGetHeightOfPlane(pixels, 0)
            let stride = CVPixelBufferGetBytesPerRowOfPlane(pixels, 0)
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(pixels, 0)).assumingMemoryBound(to: UInt8.self)
            var sum = 0
            for row in 0..<h {
                for col in 0..<w { sum += Int(base[row * stride + col]) }
            }
            CVPixelBufferUnlockBaseAddress(pixels, .readOnly)
            means.append(Double(sum) / Double(w * h))
        }
        XCTAssertEqual(reader.status, .completed)
        return (means.count, display, tf, means)
    }

    /// Writes a synthetic movie with optional transform and explicit max keyframe interval.
    private func encodedMovie(_ name: String, width: Int, height: Int, frames: Int, rate: Int32 = 30,
                              hlg: Bool = false, codec: AVVideoCodecType = .h264, primaries: String? = nil,
                              transform: CGAffineTransform = .identity,
                              maxKeyFrameInterval: Int? = nil, timescale: CMTimeScale = 0,
                              color: (Int, Bool) -> [UInt8]) async throws {
        let writer = try AVAssetWriter(outputURL: root.appendingPathComponent(name), fileType: .mov)
        var compression: [String: Any] = [:]
        if codec == .hevc { compression[AVVideoProfileLevelKey] = kVTProfileLevel_HEVC_Main10_AutoLevel as String }
        if let maxKeyFrameInterval { compression[AVVideoMaxKeyFrameIntervalKey] = maxKeyFrameInterval }
        var settings: [String: Any] = [
            AVVideoCodecKey: codec, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: primaries ?? (hlg ? AVVideoColorPrimaries_ITU_R_2020 : AVVideoColorPrimaries_ITU_R_709_2),
                AVVideoTransferFunctionKey: hlg ? AVVideoTransferFunction_ITU_R_2100_HLG : AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: hlg ? AVVideoYCbCrMatrix_ITU_R_2020 : AVVideoYCbCrMatrix_ITU_R_709_2
            ]
        ]
        if !compression.isEmpty { settings[AVVideoCompressionPropertiesKey] = compression }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.transform = transform
        input.mediaTimeScale = timescale
        let pixelFormat = hlg ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_32BGRA
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: pixelFormat,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height
        ])
        writer.add(input)
        XCTAssertTrue(writer.startWriting(), "\(writer.error.map(String.init(describing:)) ?? "")")
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<frames {
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 1_000_000) }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, try XCTUnwrap(adaptor.pixelBufferPool), &buffer)
            let pixels = try XCTUnwrap(buffer)
            CVPixelBufferLockBaseAddress(pixels, [])
            let sides = [color(frame, false), color(frame, true)]
            if hlg {
                let yStride = CVPixelBufferGetBytesPerRowOfPlane(pixels, 0) / 2
                let yPlane = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(pixels, 0)).assumingMemoryBound(to: UInt16.self)
                for row in 0..<height {
                    for col in 0..<width {
                        let rgb = sides[col < width / 2 ? 0 : 1]
                        let y8 = UInt16(16 + (Int(rgb[0]) * 219) / 255)
                        yPlane[row * yStride + col] = y8 << 8
                    }
                }
                let uvHeight = CVPixelBufferGetHeightOfPlane(pixels, 1)
                let uvStride = CVPixelBufferGetBytesPerRowOfPlane(pixels, 1) / 2
                let uvPlane = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(pixels, 1)).assumingMemoryBound(to: UInt16.self)
                for i in 0..<(uvHeight * uvStride) { uvPlane[i] = 0x8000 }
            } else {
                let bytes = try XCTUnwrap(CVPixelBufferGetBaseAddress(pixels)).assumingMemoryBound(to: UInt8.self)
                for row in 0..<height {
                    for col in 0..<width {
                        let rgb = sides[col < width / 2 ? 0 : 1]
                        let offset = row * CVPixelBufferGetBytesPerRow(pixels) + col * 4
                        for ch in 0..<3 { bytes[offset + ch] = rgb[2 - ch] }
                        bytes[offset + 3] = 255
                    }
                }
            }
            CVPixelBufferUnlockBaseAddress(pixels, [])
            XCTAssertTrue(adaptor.append(pixels, withPresentationTime: CMTime(value: Int64(frame), timescale: rate)))
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: Int64(frames), timescale: rate))
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
    }

    func testAudioOnlyRemuxPreservesSDRAndHLGVideoAndMatchesLoudness() async throws {
        try await encodedMovie("sdr-raw.mov", width: 320, height: 180, frames: 60, codec: .h264) { frame, right in
            [UInt8(min(255, frame * 3)), UInt8(right ? 180 : 60), UInt8(220 - min(220, frame * 3))]
        }
        try tone("voice.wav", seconds: 2, amplitude: 0.25, from: 0.5)
        try tone("music.wav", seconds: 4, amplitude: 0.2)
        try await mux(video: "sdr-raw.mov", audio: "voice.wav", to: "sdr.mov")

        let duck = #"{"thresholdDB":-40,"floor":0.2,"attack":0.05,"hold":0.05,"release":0.1}"#
        let sdrRecipeURL = root.appendingPathComponent("sdr-audio.json")
        try Data(#"{"mode":"sdr","clips":[{"file":"sdr.mov"}],"audio":{"volume":0.85},"audioTracks":[{"file":"music.wav","end":2,"audio":{"volume":0.4,"fadeIn":0.2,"fadeOut":0.2,"ducking":\#(duck)}}]}"#.utf8)
            .write(to: sdrRecipeURL)

        let sdrSpec = try loadRecipe(sdrRecipeURL)
        let sdrTimeline = try await prepare(sdrSpec, root: root, scope: nil, graphics: .denied, allowVideoRemux: true)
        XCTAssertNotNil(sdrTimeline.remuxVideo, "Audio-only SDR H.264 edit should use compressed video remux")

        let sdrSource = root.appendingPathComponent("sdr.mov")
        let sdrSourceSamples = try await samples(sdrSource)
        let sdrSourceInfo = try await inspectVideo(sdrSource)
        let expectedSDRLoudness = try await measureLoudness(sdrRecipeURL)

        for ext in ["mov", "mp4"] {
            let output = root.appendingPathComponent("sdr-out.\(ext)")
            let seconds = try await export(sdrRecipeURL, to: output)
            XCTAssertEqual(seconds, 2.0, accuracy: 0.1)
            let outSamples = try await samples(output)
            XCTAssertEqual(outSamples.codec, sdrSourceSamples.codec, ext)
            XCTAssertEqual(outSamples.pictures, sdrSourceSamples.pictures, "Compressed H.264 packets must pass through unchanged (\(ext))")
            let outInfo = try await inspectVideo(output)
            XCTAssertEqual(outInfo.size, sdrSourceInfo.size, ext)
            XCTAssertEqual(outInfo.frames, sdrSourceInfo.frames, ext)
            XCTAssertEqual(outInfo.transfer, sdrSourceInfo.transfer, ext)
            let maxLumaDiff = zip(outInfo.luma, sdrSourceInfo.luma).map { abs($0 - $1) }.max() ?? .infinity
            XCTAssertLessThan(maxLumaDiff, 2.0, "SDR mean luma parity (\(ext))")
            let outLoudness = try await measureLoudness(output)
            XCTAssertEqual(try XCTUnwrap(outLoudness.integratedLUFS), try XCTUnwrap(expectedSDRLoudness.integratedLUFS),
                           accuracy: 0.2, "SDR loudness (\(ext))")
            XCTAssertEqual(try XCTUnwrap(outLoudness.truePeakDB), try XCTUnwrap(expectedSDRLoudness.truePeakDB),
                           accuracy: 0.5, "SDR true peak (\(ext))")
        }

        // HLG 10-bit HEVC with music bed
        try await encodedMovie("hlg.mov", width: 320, height: 180, frames: 60, hlg: true, codec: .hevc) { frame, right in
            [UInt8(40 + frame * 2), UInt8(right ? 190 : 70), UInt8(200 - frame * 2)]
        }
        let hlgRecipeURL = root.appendingPathComponent("hlg-audio.json")
        try Data(#"{"mode":"hlg","clips":[{"file":"hlg.mov"}],"audioTracks":[{"file":"music.wav","end":2,"audio":{"volume":0.5,"fadeIn":0.2}}]}"#.utf8)
            .write(to: hlgRecipeURL)
        let hlgSpec = try loadRecipe(hlgRecipeURL)
        let hlgTimeline = try await prepare(hlgSpec, root: root, scope: nil, graphics: .denied, allowVideoRemux: true)
        XCTAssertNotNil(hlgTimeline.remuxVideo, "Audio-only HLG HEVC edit should use compressed video remux")

        let hlgSource = root.appendingPathComponent("hlg.mov")
        let hlgOut = root.appendingPathComponent("hlg-out.mov")
        _ = try await export(hlgRecipeURL, to: hlgOut)
        let hlgSourceSamples = try await samples(hlgSource)
        let hlgOutSamples = try await samples(hlgOut)
        XCTAssertEqual(hlgOutSamples.codec, kCMVideoCodecType_HEVC)
        XCTAssertEqual(hlgOutSamples.pictures, hlgSourceSamples.pictures, "Compressed HLG HEVC packets must pass through unchanged")
        let hlgSourceInfo = try await inspectVideo(hlgSource)
        let hlgOutInfo = try await inspectVideo(hlgOut)
        XCTAssertEqual(hlgOutInfo.size, hlgSourceInfo.size)
        XCTAssertEqual(hlgOutInfo.frames, hlgSourceInfo.frames)
        XCTAssertEqual(hlgOutInfo.transfer, AVVideoTransferFunction_ITU_R_2100_HLG)
        let maxHLGLumaDiff = zip(hlgOutInfo.luma, hlgSourceInfo.luma).map { abs($0 - $1) }.max() ?? .infinity
        XCTAssertLessThan(maxHLGLumaDiff, 2.0, "HLG mean luma parity")
        let expectedHLGLoudness = try await measureLoudness(hlgRecipeURL)
        let outHLGLoudness = try await measureLoudness(hlgOut)
        XCTAssertEqual(try XCTUnwrap(outHLGLoudness.integratedLUFS), try XCTUnwrap(expectedHLGLoudness.integratedLUFS), accuracy: 0.2)
        XCTAssertEqual(try XCTUnwrap(outHLGLoudness.truePeakDB), try XCTUnwrap(expectedHLGLoudness.truePeakDB), accuracy: 0.5)

        // Rotated video preserves preferredTransform and display dimensions
        let rotate90 = CGAffineTransform(rotationAngle: .pi / 2)
        try await encodedMovie("rot.mov", width: 320, height: 180, frames: 30, codec: .h264, transform: rotate90) { _, right in
            right ? [0, 0, 255] : [255, 0, 0]
        }
        let rotRecipeURL = root.appendingPathComponent("rot-audio.json")
        try Data(#"{"mode":"sdr","clips":[{"file":"rot.mov"}],"audioTracks":[{"file":"music.wav","end":1,"audio":{"volume":0.3}}]}"#.utf8)
            .write(to: rotRecipeURL)
        let rotOut = root.appendingPathComponent("rot-out.mp4")
        _ = try await export(rotRecipeURL, to: rotOut)
        let rotSourceSamples = try await samples(root.appendingPathComponent("rot.mov"))
        let rotOutSamples = try await samples(rotOut)
        XCTAssertEqual(rotOutSamples.pictures, rotSourceSamples.pictures)
        let rotInfo = try await inspectVideo(rotOut)
        XCTAssertEqual(rotInfo.size, CGSize(width: 180, height: 320))

        // Multi-clip whole-file join with audio edit remuxes both clips cleanly
        let joinRecipeURL = root.appendingPathComponent("join-audio.json")
        try Data(#"{"mode":"sdr","clips":[{"file":"sdr.mov"},{"file":"sdr.mov"}],"audioTracks":[{"file":"music.wav","end":4,"audio":{"volume":0.3}}]}"#.utf8)
            .write(to: joinRecipeURL)
        let joinOut = root.appendingPathComponent("join-out.mov")
        _ = try await export(joinRecipeURL, to: joinOut)
        let joinOutSamples = try await samples(joinOut)
        XCTAssertEqual(joinOutSamples.pictures, sdrSourceSamples.pictures + sdrSourceSamples.pictures)
        let expectedJoinLoudness = try await measureLoudness(joinRecipeURL)
        let actualJoinLoudness = try await measureLoudness(joinOut)
        XCTAssertEqual(try XCTUnwrap(actualJoinLoudness.integratedLUFS), try XCTUnwrap(expectedJoinLoudness.integratedLUFS), accuracy: 0.2)
    }

    func testMidGOPTrimmedClipsFallBackToReencode() async throws {
        let (red, green, blue) = (red, green, blue)
        // Keyframe interval 60 frames (2s) so cutting at 0.5s (frame 15) is guaranteed mid-GOP.
        try await encodedMovie("gop.mov", width: 320, height: 180, frames: 90, codec: .h264, maxKeyFrameInterval: 60) { frame, _ in
            frame < 15 ? red : (frame < 45 ? green : blue)
        }
        try tone("music.wav", seconds: 3, amplitude: 0.2)

        let trimRecipeURL = root.appendingPathComponent("trim-midgop.json")
        try Data(#"{"mode":"sdr","clips":[{"file":"gop.mov","start":0.5,"end":2.0}],"audioTracks":[{"file":"music.wav","end":1.5,"audio":{"volume":0.4}}]}"#.utf8)
            .write(to: trimRecipeURL)
        let trimSpec = try loadRecipe(trimRecipeURL)
        let trimTimeline = try await prepare(trimSpec, root: root, scope: nil, graphics: .denied, allowVideoRemux: true)
        XCTAssertNil(trimTimeline.remuxVideo, "Mid-GOP trimmed clip must not use compressed video remux")

        let output = root.appendingPathComponent("trim-out.mov")
        let seconds = try await export(trimRecipeURL, to: output)
        XCTAssertEqual(seconds, 1.5, accuracy: 0.1)

        // Verify the first frame is cleanly decoded green (not red or corrupt) and later frame is blue.
        let verifyRecipe = root.appendingPathComponent("verify-trim.json")
        try Data(#"{"mode":"sdr","clips":[{"file":"trim-out.mov"}]}"#.utf8).write(to: verifyRecipe)
        expect(try await colors(verifyRecipe, at: 0.05, [(0.5, 0.5)]), [green], "First frame after mid-GOP cut")
        expect(try await colors(verifyRecipe, at: 1.2, [(0.5, 0.5)]), [blue], "Later frame after mid-GOP cut")

        let expectedLoudness = try await measureLoudness(trimRecipeURL)
        let actualLoudness = try await measureLoudness(output)
        XCTAssertEqual(try XCTUnwrap(actualLoudness.integratedLUFS), try XCTUnwrap(expectedLoudness.integratedLUFS), accuracy: 0.2)

        // A file that already contains a passthrough edit list (non-plain timing) must also fall back.
        let source = AVURLAsset(url: root.appendingPathComponent("gop.mov"))
        let trimmer = try XCTUnwrap(AVAssetExportSession(asset: source, presetName: AVAssetExportPresetPassthrough))
        trimmer.timeRange = CMTimeRange(start: CMTime(value: 1, timescale: 2), duration: CMTime(value: 2, timescale: 1))
        trimmer.outputURL = root.appendingPathComponent("pretrimmed.mov")
        trimmer.outputFileType = .mov
        await trimmer.export()
        XCTAssertEqual(trimmer.status, .completed)

        let pretrimRecipeURL = root.appendingPathComponent("pretrimmed-audio.json")
        try Data(#"{"mode":"sdr","clips":[{"file":"pretrimmed.mov"}],"audioTracks":[{"file":"music.wav","end":2,"audio":{"volume":0.4}}]}"#.utf8)
            .write(to: pretrimRecipeURL)
        let pretrimSpec = try loadRecipe(pretrimRecipeURL)
        let pretrimTimeline = try await prepare(pretrimSpec, root: root, scope: nil, graphics: .denied, allowVideoRemux: true)
        XCTAssertNil(pretrimTimeline.remuxVideo, "Pre-trimmed file with edit list must fall back to re-encoding")
    }

    func testSoundOfCopiedVideoMatchesEncodedVideo() async throws {
        func sound(_ name: String) async throws -> (rate: Double, channels: UInt32, layout: Data, samples: Data) {
            let asset = AVURLAsset(url: root.appendingPathComponent(name))
            let tracks = try await asset.loadTracks(withMediaType: .audio)
            let track = try XCTUnwrap(tracks.first)
            let formats = try await track.load(.formatDescriptions)
            let format = try XCTUnwrap(formats.first)
            let description = try XCTUnwrap(format.audioStreamBasicDescription)
            var size = 0
            let layout = CMAudioFormatDescriptionGetChannelLayout(format, sizeOut: &size)
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM])
            reader.add(output)
            XCTAssertTrue(reader.startReading())
            var samples = Data()
            while let sample = output.copyNextSampleBuffer() {
                if let block = CMSampleBufferGetDataBuffer(sample) { samples.append(try block.dataBytes()) }
            }
            return (description.mSampleRate, description.mChannelsPerFrame, layout.map { Data(bytes: $0, count: size) } ?? Data(), samples)
        }
        try await encodedMovie("picture.mov", width: 320, height: 180, frames: 60) { frame, _ in [UInt8(frame * 4), 80, 80] }
        try tone("music.wav", seconds: 2, amplitude: 0.1)
        let cases: [(String, Double, AudioChannelLayoutTag, UInt32, Double)] = [
            ("surround", 48000, kAudioChannelLayoutTag_MPEG_5_1_A, 6, 2),
            ("mono", 44100, kAudioChannelLayoutTag_Mono, 1, 2),
            ("stereo", 44100, kAudioChannelLayoutTag_Stereo, 2, 2),
            ("short", 44100, kAudioChannelLayoutTag_Stereo, 2, 1.5)
        ]
        for (name, rate, layout, channels, seconds) in cases {
            try tone(name + ".caf", seconds: seconds, amplitude: 0.2, rate: rate, layout: layout)
            try await mux(video: "picture.mov", audio: name + ".caf", to: name + ".mov")
            var edits = [(#""audio":{"volume":0.8}"#, rate)]
            if name == "surround" {
                edits.append((#""audioTracks":[{"file":"music.wav","end":2,"audio":{"volume":0.5}}]"#, 48000))
            }
            for (index, (edit, outputRate)) in edits.enumerated() {
                // Setting the frame rate encodes the pictures.
                for (output, fps) in [("copied", ""), ("encoded", #""fps":30,"#)] {
                    let file = root.appendingPathComponent(output + ".json")
                    try Data(#"{"mode":"sdr",\#(fps)"clips":[{"file":"\#(name).mov"}],\#(edit)}"#.utf8).write(to: file)
                    let timeline = try await prepare(loadRecipe(file), root: root, scope: nil, graphics: .denied, allowVideoRemux: true)
                    XCTAssertEqual(timeline.remuxVideo != nil, output == "copied")
                    _ = try await export(file, to: root.appendingPathComponent("\(name)\(index)-\(output).mov"))
                }
                let copied = try await sound("\(name)\(index)-copied.mov")
                let encoded = try await sound("\(name)\(index)-encoded.mov")
                XCTAssertEqual(copied.rate, outputRate, name)
                XCTAssertEqual(copied.channels, channels, name)
                XCTAssertEqual(copied.rate, encoded.rate, name)
                XCTAssertEqual(copied.channels, encoded.channels, name)
                XCTAssertEqual(copied.layout, encoded.layout, name)
                XCTAssertFalse(copied.samples.isEmpty, name)
                XCTAssertTrue(copied.samples == encoded.samples, "\(name): the sound differs")
            }
        }
        let left = try FileManager.default.contentsOfDirectory(atPath: root.path).filter { UUID(uuidString: String($0.prefix(36))) != nil }
        XCTAssertEqual(left, [], "The temporary sound must be removed")
    }

    func testVisualEditsBypassVideoRemux() async throws {
        let (red, blue) = (red, blue)
        try await encodedMovie("sdr.mov", width: 320, height: 180, frames: 30, codec: .h264) { _, right in right ? blue : red }
        try await encodedMovie("hlg.mov", width: 320, height: 180, frames: 30, hlg: true, codec: .hevc) { _, right in right ? blue : red }
        try await encodedMovie("p3.mov", width: 320, height: 180, frames: 30, primaries: AVVideoColorPrimaries_P3_D65) { _, right in right ? blue : red }
        try tone("music.wav", seconds: 2, amplitude: 0.2)
        try Data(#"{"title":{"kind":"text","y":0.4,"height":0.2}}"#.utf8).write(to: root.appendingPathComponent("styles.json"))
        // Minimal 2x2x2 identity .cube LUT
        let cube = """
        LUT_3D_SIZE 2
        0 0 0
        1 0 0
        0 1 0
        1 1 0
        0 0 1
        1 0 1
        0 1 1
        1 1 1
        """
        try Data(cube.utf8).write(to: root.appendingPathComponent("id.cube"))

        let music = #""audioTracks":[{"file":"music.wav","end":1,"audio":{"volume":0.3}}]"#
        let cases: [(name: String, json: String)] = [
            ("overlay", #"{"mode":"sdr","styles":"styles.json","clips":[{"file":"sdr.mov"}],"layers":[{"style":"title","text":"Hi"}],\#(music)}"#),
            ("lut", #"{"mode":"sdr","lut":"id.cube","clips":[{"file":"sdr.mov"}],\#(music)}"#),
            ("speed", #"{"mode":"sdr","clips":[{"file":"sdr.mov","speed":1.5}],"audioTracks":[{"file":"music.wav","end":0.5,"audio":{"volume":0.3}}]}"#),
            ("hold", #"{"mode":"sdr","clips":[{"file":"sdr.mov","hold":0.5}],\#(music)}"#),
            ("zoom", #"{"mode":"sdr","clips":[{"file":"sdr.mov","zooms":[{"time":0.2,"left":0.2,"top":0.2,"width":0.5,"height":0.5,"move":0.2}]}],\#(music)}"#),
            ("layout", #"{"mode":"sdr","layout":"landscape","clips":[{"file":"sdr.mov"}],\#(music)}"#),
            ("fps", #"{"mode":"sdr","fps":24,"clips":[{"file":"sdr.mov"}],\#(music)}"#),
            ("fit", #"{"mode":"sdr","layout":"landscape","clips":[{"file":"sdr.mov","fit":"contain"}],\#(music)}"#),
            ("tone-map", #"{"mode":"sdr","clips":[{"file":"hlg.mov"}],\#(music)}"#),
            ("wide-color", #"{"mode":"sdr","clips":[{"file":"p3.mov"}],\#(music)}"#),
            ("no-audio-edit", #"{"mode":"sdr","clips":[{"file":"sdr.mov"}]}"#)
        ]

        for (name, json) in cases {
            let url = root.appendingPathComponent("\(name).json")
            try Data(json.utf8).write(to: url)
            let spec = try loadRecipe(url)
            try spec.check()
            let timeline = try await prepare(spec, root: root, scope: nil, graphics: .denied, allowVideoRemux: true)
            XCTAssertNil(timeline.remuxVideo, "\(name) must take the normal render path")
            XCTAssertNotNil(timeline.composition, "\(name) must build an AVVideoComposition")
        }

        // Export HDR -> SDR tone-map with audioTracks and verify it actually tone-maps to SDR (non-HDR transfer).
        let toneMapOut = root.appendingPathComponent("tonemap-out.mov")
        _ = try await export(root.appendingPathComponent("tone-map.json"), to: toneMapOut)
        let toneMapInfo = try await inspectVideo(toneMapOut)
        XCTAssertFalse(isHDR(toneMapInfo.transfer), "HDR -> SDR tone-map must produce SDR transfer")
    }

    /// Copies a movie's samples so that decoding starts before the first picture. The edit then
    /// starts at that picture instead of zero, as in files from FFmpeg with B-frames.
    private func shift(_ name: String, to output: String) async throws {
        let asset = AVURLAsset(url: root.appendingPathComponent(name))
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(tracks.first)
        let (formats, range, timescale) = try await track.load(.formatDescriptions, .timeRange, .naturalTimeScale)
        let reader = try AVAssetReader(asset: asset)
        let source = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        reader.add(source)
        XCTAssertTrue(reader.startReading())
        let writer = try AVAssetWriter(outputURL: root.appendingPathComponent(output), fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: formats.first)
        input.mediaTimeScale = timescale
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        let delay = CMTime(value: 2, timescale: timescale)
        writer.startSession(atSourceTime: delay)
        while let sample = source.copyNextSampleBuffer() {
            if sample.numSamples == 0 { continue }
            let timing = CMSampleTimingInfo(duration: sample.duration, presentationTimeStamp: sample.presentationTimeStamp + delay,
                                            decodeTimeStamp: sample.decodeTimeStamp.isValid ? sample.decodeTimeStamp : sample.presentationTimeStamp)
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 1_000_000) }
            XCTAssertTrue(input.append(try CMSampleBuffer(copying: sample, withNewTiming: [timing])))
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: range.duration + delay)
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
    }

    private func pictureTimes(_ file: URL) async throws -> [Double] {
        let asset = AVURLAsset(url: file)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: try XCTUnwrap(tracks.first), outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        var times = [Double]()
        while let sample = output.copyNextSampleBuffer() {
            if sample.imageBuffer != nil { times.append(sample.presentationTimeStamp.seconds) }
        }
        return times
    }

    private func soundRecipe(_ clips: [String], mode: String = "sdr") throws -> URL {
        let list = clips.map { #"{"file":"\#($0)"}"# }.joined(separator: ",")
        let sound = mode == "copy" ? "" : #","audioTracks":[{"file":"music.wav","end":1,"audio":{"volume":0.3}}]"#
        let file = root.appendingPathComponent(UUID().uuidString + ".json")
        try Data(#"{"mode":"\#(mode)","clips":[\#(list)]\#(sound)}"#.utf8).write(to: file)
        return file
    }

    private func copiesPictures(_ file: URL) async throws -> Bool {
        try await prepare(loadRecipe(file), root: root, scope: nil, graphics: .denied, allowVideoRemux: true).remuxVideo != nil
    }

    func testSoundEditsKeepPicturesAndTimesOfShiftedFiles() async throws {
        // At 23 fps, no picture falls on a 600th of a second.
        try await encodedMovie("plain.mov", width: 320, height: 180, frames: 46, rate: 23, timescale: 2300) { frame, _ in [UInt8(frame * 5), 80, 80] }
        try await shift("plain.mov", to: "shifted.mov")
        try tone("music.wav", seconds: 2, amplitude: 0.2)
        let recipe = try soundRecipe(["shifted.mov", "shifted.mov"])
        let shifted = AVURLAsset(url: root.appendingPathComponent("shifted.mov"))
        let segments = try await shifted.loadTracks(withMediaType: .video).first?.load(.segments)
        XCTAssertGreaterThan(try XCTUnwrap(segments?.first).timeMapping.source.start, .zero)
        let isCopied = try await copiesPictures(recipe)
        XCTAssertTrue(isCopied)
        let output = root.appendingPathComponent("out.mov")
        _ = try await export(recipe, to: output)
        let pictures = try await samples(root.appendingPathComponent("plain.mov")).pictures
        let copied = try await samples(output).pictures
        XCTAssertEqual(copied, pictures + pictures)
        let times = try await pictureTimes(output)
        XCTAssertEqual(times.count, 92)
        for (index, time) in times.enumerated() {
            XCTAssertEqual(time, Double(index) / 23, accuracy: 0.0001, "Picture \(index)")
        }
    }

    func testPlainJoinsOfWholeH264FilesAreCopied() async throws {
        try await encodedMovie("a.mov", width: 320, height: 180, frames: 45) { frame, _ in [UInt8(frame * 5), 80, 80] }
        try await encodedMovie("b.mov", width: 320, height: 180, frames: 30) { frame, _ in [80, UInt8(frame * 8), 80] }
        try await encodedMovie("hevc.mov", width: 320, height: 180, frames: 30, codec: .hevc) { _, _ in [80, 80, 80] }
        func file(_ fields: String) throws -> URL {
            let file = root.appendingPathComponent(UUID().uuidString + ".json")
            try Data("{\(fields)}".utf8).write(to: file)
            return file
        }
        let join = try file(#""mode":"sdr","clips":[{"file":"a.mov"},{"file":"b.mov"}]"#)
        let output = root.appendingPathComponent("join.mp4")
        let seconds = try await export(join, to: output)
        XCTAssertEqual(seconds, 2.5, accuracy: 0.01)
        let first = try await samples(root.appendingPathComponent("a.mov")).pictures
        let second = try await samples(root.appendingPathComponent("b.mov")).pictures
        let joined = try await samples(output).pictures
        XCTAssertEqual(joined, first + second)

        let encoded = [
            "a single file": #""mode":"sdr","clips":[{"file":"a.mov"}]"#,
            "a trimmed clip": #""mode":"sdr","clips":[{"file":"a.mov","end":1},{"file":"b.mov"}]"#,
            "a set frame rate": #""mode":"sdr","fps":30,"clips":[{"file":"a.mov"},{"file":"b.mov"}]"#,
            "HEVC, as sdr promises H.264": #""mode":"sdr","clips":[{"file":"hevc.mov"},{"file":"hevc.mov"}]"#
        ]
        for (name, fields) in encoded {
            let isCopied = try await copiesPictures(file(fields))
            XCTAssertFalse(isCopied, name)
        }
    }

    func testDamagedFilesAreNotCopied() async throws {
        try tone("music.wav", seconds: 2, amplitude: 0.2)
        // Noise keeps the pictures large enough to damage one.
        try await encodedMovie("whole.mov", width: 320, height: 180, frames: 60, codec: .hevc) { frame, right in
            [UInt8(frame * 97 % 256), UInt8(frame * 31 % 256), right ? 200 : 20]
        }
        let isWholeCopied = try await copiesPictures(soundRecipe(["whole.mov"]))
        XCTAssertTrue(isWholeCopied)

        let asset = AVURLAsset(url: root.appendingPathComponent("whole.mov"))
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(tracks.first)
        let cursor = try XCTUnwrap(track.makeSampleCursor(presentationTimeStamp: CMTime(value: 1, timescale: 1)))
        let place = cursor.currentSampleStorageRange
        var bytes = try Data(contentsOf: root.appendingPathComponent("whole.mov"))
        let start = Int(place.offset)
        bytes.replaceSubrange(start..<start + 4, with: Data(count: 4))
        try bytes.write(to: root.appendingPathComponent("damaged.mov"))

        let isDamagedCopied = try await copiesPictures(soundRecipe(["damaged.mov"]))
        XCTAssertFalse(isDamagedCopied)
        let join = try soundRecipe(["whole.mov", "damaged.mov"], mode: "copy")
        let mode = try await prepare(loadRecipe(join), root: root, scope: nil, graphics: .denied, allowVideoRemux: true).recipe.mode
        XCTAssertNotEqual(mode, .copy)
    }

    func testLastPictureStaysWhileSoundGoesOn() async throws {
        let (red, blue) = (red, blue)
        try await encodedMovie("picture.mov", width: 320, height: 180, frames: 30) { frame, _ in frame < 15 ? red : blue }
        try await encodedMovie("next.mov", width: 320, height: 180, frames: 30) { _, _ in red }
        try tone("sound.wav", seconds: 1.5, amplitude: 0.2)
        try tone("music.wav", seconds: 2, amplitude: 0.2)
        try await mux(video: "picture.mov", audio: "sound.wav", to: "phone.mov")

        let clips = #"[{"file":"phone.mov"},{"file":"next.mov"}]"#
        let encoded = root.appendingPathComponent("encoded.json")
        try Data(#"{"mode":"sdr","fps":30,"clips":\#(clips)}"#.utf8).write(to: encoded)
        for (name, recipe) in [("encoded", encoded), ("copied", try soundRecipe(["phone.mov", "next.mov"]))] {
            let isCopied = try await copiesPictures(recipe)
            XCTAssertEqual(isCopied, name == "copied")
            let output = root.appendingPathComponent(name + ".mov")
            let seconds = try await export(recipe, to: output)
            XCTAssertEqual(seconds, 2.5, accuracy: 0.05, name)
            let result = try self.recipe(#""clips":[{"file":"\#(name).mov"}]"#)
            try await expect(colors(result, at: 1.4, [(0.5, 0.5)]), [blue], "\(name): the last picture stays")
            try await expect(colors(result, at: 1.6, [(0.5, 0.5)]), [red], "\(name): the next clip starts on time")
        }
    }

    func testFindsPartsWhereNothingMoves() throws {
        func parts(_ body: String) throws -> [ExportPart]? {
            let styles = #"{"title":{"kind":"text"},"inset":{"kind":"video"}}"#
            let file = try recipe(body, styles: styles)
            let spec = try loadRecipe(file)
            var segments = [Segment](), start = 0.0
            for clip in spec.clips {
                let movie = Segment.Content.movie(.identity, nil)
                segments.append(Segment(content: clip.isMovie ? movie : .blank, start: CMTime(seconds: start, preferredTimescale: 600),
                                        contain: false, zooms: clip.zooms ?? []))
                start += clip.duration ?? clip.end ?? 0
            }
            return try repeatingParts(spec, segments: segments, styles: loadStyles(spec, root: root), duration: start)
        }
        func tail(_ start: Int) -> ExportPart { ExportPart(start: start, length: nil) }

        let card = #""clips":[{"duration":60.5}]"#
        let whole = [ExportPart(start: 0, length: 5, count: 11), tail(55)]
        XCTAssertEqual(try parts(card), whole)
        XCTAssertEqual(try parts(#"\#(card),"layers":[{"style":"title","text":"Hi"}]"#), whole)
        XCTAssertEqual(try parts(#"\#(card),"layers":[{"style":"title","text":"Hi","start":1,"end":8.2,"fade":0.5}]"#),
                       [ExportPart(start: 0, length: 9), ExportPart(start: 9, length: 5, count: 10), tail(59)])
        XCTAssertEqual(try parts(#"\#(card),"layers":[{"style":"title","text":"Hi","fade":0,"fadeOut":10}]"#),
                       [ExportPart(start: 0, length: 5, count: 9), tail(45)])
        XCTAssertEqual(try parts(#""clips":[{"file":"a.mov","end":3},{"duration":60}]"#),
                       [ExportPart(start: 0, length: 3), ExportPart(start: 3, length: 5, count: 11), tail(58)])

        let keys = #""keyframes":[{"time":0,"x":0},{"time":60,"x":0.5}]"#
        XCTAssertNil(try parts(#"\#(card),"layers":[{"style":"title","text":"Hi",\#(keys)}]"#), "moving title")
        XCTAssertNil(try parts(#"\#(card),"layers":[{"style":"title","text":"Hi","fade":30}]"#), "title that always fades")
        XCTAssertNil(try parts(#"\#(card),"layers":[{"style":"inset","file":"a.mov"}]"#), "video layer")
        XCTAssertNil(try parts(#"\#(card),"shots":[{"time":0,"center":0.5}]"#), "shots")
        XCTAssertNil(try parts(#""clips":[{"file":"a.png","duration":60,"zooms":[{"time":0,"left":0,"top":0,"width":1,"height":1}]}]"#), "zoom")
        XCTAssertNil(try parts(#""clips":[{"file":"a.mov","end":60},{"duration":30}]"#), "mostly footage")
        XCTAssertNil(try parts(#""clips":[{"duration":15},{"duration":15},{"duration":15}]"#), "slideshow")
        let captions = (0..<6).map { #"{"style":"title","text":"\#($0)","start":\#($0 * 10),"end":\#($0 * 10 + 9)}"# }
        XCTAssertNil(try parts(#"\#(card),"layers":[\#(captions.joined(separator: ","))]"#), "captions")
    }

    func testLongStillsRepeatEncodedFrames() async throws {
        try picture("green.png", width: 320, height: 180, color: [0, 255, 0])
        try await movie("red.mov", width: 320, height: 180, frames: 60) { _, _ in [255, 0, 0] }
        try tone("music.wav", seconds: 45, amplitude: 0.2)
        let file = try recipe(#"""
        "clips":[{"file":"red.mov"},{"file":"green.png","duration":40},{"duration":3.5}],
        "layers":[{"style":"title","text":"Episode 12","start":2,"end":42}],
        "audioTracks":[{"file":"music.wav","end":45}]
        """#, styles: #"{"title":{"kind":"text","y":0.8,"height":0.2,"size":0.1}}"#)
        let output = root.appendingPathComponent("out.mp4")
        let seconds = try await export(file, to: output)
        XCTAssertEqual(seconds, 45.5, accuracy: 0.01)

        let encoded = try await samples(output)
        XCTAssertEqual(encoded.pictures.count, 1365)
        // The still part starts after 2 seconds and repeats every 5.
        XCTAssertTrue(encoded.pictures[60..<210] == encoded.pictures[210..<360], "Encoded frames of the still part must repeat")
        let check = root.appendingPathComponent("check.json")
        try Data(#"{"mode":"sdr","clips":[{"file":"out.mp4"}]}"#.utf8).write(to: check)
        let shown = [(0.0, red), (1.95, red), (2.0, green), (7.0, green), (31.99, green), (41.9, green), (42.05, gray), (45.4, gray)]
        for (time, color) in shown {
            expect(try await colors(check, at: time, [(0.5, 0.5)]), [color], "At \(time) seconds")
        }
        let wanted = try await measureLoudness(file)
        let found = try await measureLoudness(output)
        XCTAssertEqual(try XCTUnwrap(found.integratedLUFS), try XCTUnwrap(wanted.integratedLUFS), accuracy: 0.2)
        let left = try FileManager.default.contentsOfDirectory(atPath: root.path)
        XCTAssertEqual(Set(left), ["green.png", "red.mov", "music.wav", "styles.json", file.lastPathComponent, "out.mp4", "check.json"],
                       "Temporary files must be deleted")
    }

    func testCancellingARepeatedStillLeavesNothing() async throws {
        let file = try recipe(#""clips":[{"duration":600}]"#)
        let output = root.appendingPathComponent("out.mov")
        let task = Task { try await export(file, to: output) }
        try await Task.sleep(for: .milliseconds(300))
        task.cancel()
        let result = await task.result
        XCTAssertThrowsError(try result.get())
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: root.path)), ["styles.json", file.lastPathComponent])
    }

    func testRepeatedPartsNeverCutAStretchedStill() async throws {
        try picture("green.png", width: 320, height: 180, color: [0, 255, 0])
        try await movie("red.mov", width: 320, height: 180, frames: 120) { _, _ in [255, 0, 0] }
        try tone("music.wav", seconds: 60, amplitude: 0.2)
        let file = try recipe(#"""
        "clips":[{"file":"red.mov"},{"file":"green.png","duration":56.37}],
        "layers":[{"style":"title","text":"Hello there","start":6,"end":50,"fade":0.5}],
        "audioTracks":[{"file":"music.wav","end":60}]
        """#, styles: #"{"title":{"kind":"text","y":0.8,"height":0.2,"size":0.1}}"#)

        let timeline = try await prepare(loadRecipe(file), root: root, scope: nil, graphics: .denied)
        let parts = try XCTUnwrap(repeatingParts(timeline.recipe, segments: timeline.segments,
                                                 styles: loadStyles(timeline.recipe, root: root), duration: timeline.duration.seconds))
        XCTAssertEqual(parts.map(\.start), [0, 7, 47])
        for part in parts {
            let start = CMTime(value: Int64(part.start), timescale: 1)
            let length = part.length.map { CMTime(value: Int64($0), timescale: 1) } ?? timeline.duration - start
            let cut = try XCTUnwrap(cutPart(CMTimeRange(start: start, duration: length), of: timeline))
            let still = try XCTUnwrap(cut.asset.tracks(withMediaType: .video).first?.segments.last).timeMapping
            XCTAssertEqual(still.source, CMTimeRange(start: .zero, duration: CMTime(value: 1, timescale: 1)), "A part must use the whole stand-in")
            XCTAssertEqual(still.target.end, length)
        }
        let second = CMTime(value: 1, timescale: 1)
        XCTAssertNil(cutPart(CMTimeRange(start: second, duration: second), of: timeline), "Footage must stay whole")

        // This export never returned when a part started or ended inside the still.
        let output = root.appendingPathComponent("out.mp4")
        let seconds = try await export(file, to: output)
        XCTAssertEqual(seconds, 60.37, accuracy: 0.05)
        let encoded = try await samples(output)
        XCTAssertEqual(encoded.pictures.count, 1812)
        let start = 7 * 30
        XCTAssertTrue(encoded.pictures[start..<start + 150] == encoded.pictures[start + 150..<start + 300], "The still part must repeat")
        let check = root.appendingPathComponent("check.json")
        try Data(#"{"mode":"sdr","clips":[{"file":"out.mp4"}]}"#.utf8).write(to: check)
        for (time, color) in [(3.95, red), (4.0, green), (7.0, green), (46.99, green), (47.0, green), (60.3, green)] {
            expect(try await colors(check, at: time, [(0.5, 0.5)]), [color], "At \(time) seconds")
        }
    }
}
