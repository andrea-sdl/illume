import AVFoundation
import AppKit
import CoreGraphics
import CoreMedia
import CoreText
import CoreVideo
import Foundation
import Metal
import VideoToolbox
import XCTest
@testable import LumeKit

final class PreviewTests: XCTestCase {
    private var root = URL(fileURLWithPath: "/")

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testTemporaryLayerEditLeavesRecipeIntact() throws {
        let data = Data(#"{"mode":"sdr","clips":[{"file":"v.mov"}],"layers":[{"style":"badge"}]}"#.utf8)
        let saved = try JSONDecoder().decode(Recipe.self, from: data)
        var working = saved
        func apply(_ json: String) throws {
            let edit = try JSONDecoder().decode(OverlayEdit.self, from: Data(json.utf8))
            try edit.apply(to: &working)
        }
        try apply(#"{"layer":{"style":"title","start":3,"end":5}}"#)
        XCTAssertEqual(working.layers?.last?.start, 3)
        try apply(#"{"index":0,"layer":{"style":"new","enabled":false}}"#)
        XCTAssertEqual(working.layers?.first?.enabled, false)
        try apply(#"{"index":1,"remove":true}"#)
        XCTAssertEqual(working.layers?.count, 1)
        XCTAssertEqual(saved.layers?.first?.style, "badge")
        XCTAssertThrowsError(try apply(#"{"index":-1,"remove":true}"#))
        XCTAssertThrowsError(try apply(#"{"index":1,"remove":true}"#))
        XCTAssertThrowsError(try apply(#"{"index":0,"remove":true,"layer":{"style":"new"}}"#))
        XCTAssertThrowsError(try apply("{}"))
    }

    private func writeMovie(
        _ name: String,
        width: Int = 320,
        height: Int = 180,
        frames: Int,
        fps: Int32 = 30,
        codec: AVVideoCodecType = .h264,
        keyframeInterval: Int? = nil,
        hlg: Bool = false,
        color: (Int, Bool) -> [UInt8]
    ) async throws -> URL {
        let url = root.appendingPathComponent(name)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        var settings: [String: Any] = [
            AVVideoCodecKey: codec,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: hlg ? AVVideoColorPrimaries_ITU_R_2020 : AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: hlg ? AVVideoTransferFunction_ITU_R_2100_HLG : AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: hlg ? AVVideoYCbCrMatrix_ITU_R_2020 : AVVideoYCbCrMatrix_ITU_R_709_2
            ]
        ]
        var compression: [String: Any] = [:]
        if codec == .hevc {
            compression[AVVideoProfileLevelKey] = kVTProfileLevel_HEVC_Main10_AutoLevel
        }
        if let keyframeInterval {
            compression[AVVideoMaxKeyFrameIntervalKey] = keyframeInterval
            compression[AVVideoAllowFrameReorderingKey] = false
        }
        if !compression.isEmpty {
            settings[AVVideoCompressionPropertiesKey] = compression
        }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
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
            let bytes = try XCTUnwrap(CVPixelBufferGetBaseAddress(pixels)).assumingMemoryBound(to: UInt8.self)
            let left = color(frame, false), right = color(frame, true)
            let stride = CVPixelBufferGetBytesPerRow(pixels)
            for row in 0..<height {
                for col in 0..<width {
                    let rgb = col < width / 2 ? left : right
                    let offset = row * stride + col * 4
                    bytes[offset] = rgb[2]
                    bytes[offset + 1] = rgb[1]
                    bytes[offset + 2] = rgb[0]
                    bytes[offset + 3] = 255
                }
            }
            CVPixelBufferUnlockBaseAddress(pixels, [])
            XCTAssertTrue(adaptor.append(pixels, withPresentationTime: CMTime(value: Int64(frame), timescale: fps)))
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: Int64(frames), timescale: fps))
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
        return url
    }

    private func writeRecipe(_ json: String, styles: String = "{}") throws -> URL {
        try Data(styles.utf8).write(to: root.appendingPathComponent("styles.json"))
        let url = root.appendingPathComponent(UUID().uuidString + ".json")
        try Data(json.utf8).write(to: url)
        return url
    }

    /// Reference serial `AVAssetImageGenerator` implementation for exact sheet equivalence checks.
    private func serialSheet(_ preview: LumeKit.Preview) async throws -> Data {
        let recipe = preview.timeline.recipe
        let starts = preview.timeline.segments.map(\.start.seconds)
        let clips = zip(starts, starts.dropFirst() + [preview.duration]).map { $0..<max($0, $1) }
        let layers = (recipe.layers ?? []).filter { $0.enabled != false }.map { layer -> Range<Double> in
            let start = layer.start ?? 0
            return start..<max(start, layer.end ?? preview.duration)
        }
        var zooms = preview.timeline.segments.flatMap { segment in
            segment.zooms.map { segment.start.seconds + $0.time + $0.moveLength }
        }
        for layer in recipe.layers ?? [] where layer.enabled != false {
            zooms += (layer.zooms ?? []).map { (layer.start ?? 0) + $0.time + $0.moveLength }
        }
        let frame = preview.timeline.composition?.frameDuration.seconds ?? 1.0 / 30
        let times = sheetTimes(clips: clips, layers: layers, zooms: zooms, frame: frame)
        let upright = preview.timeline.canvas.height > preview.timeline.canvas.width
        let columns = min(times.count, upright ? 8 : 4), gap = 8, label = 26
        let width = (1920 - gap * (columns + 1)) / (upright ? 8 : 4)
        let height = Int((Double(width) * preview.timeline.canvas.height / preview.timeline.canvas.width).rounded())
        let rows = (times.count + columns - 1) / columns
        let size = CGSize(width: gap + columns * (width + gap), height: gap + rows * (height + label + gap))
        let context = try XCTUnwrap(CGContext(
            data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.setFillColor(CGColor(gray: 0.12, alpha: 1))
        context.fill(CGRect(origin: .zero, size: size))
        context.interpolationQuality = .high
        let generator = preview.frameGenerator(maximum: CGFloat(max(width, height)))
        for (index, time) in times.enumerated() {
            let image = try await generator.image(at: CMTime(seconds: time, preferredTimescale: 60000)).image
            let x = gap + index % columns * (width + gap)
            let top = gap + index / columns * (height + label + gap)
            context.draw(image, in: CGRect(x: x, y: Int(size.height) - top - height, width: width, height: height))
            let text = NSAttributedString(string: String(format: "%.2f s", time), attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 17, weight: .medium), .foregroundColor: NSColor.white
            ])
            context.textPosition = CGPoint(x: x + 2, y: Int(size.height) - top - height - 19)
            CTLineDraw(CTLineCreateWithAttributedString(text), context)
        }
        let sheet = try XCTUnwrap(context.makeImage())
        return try XCTUnwrap(NSBitmapImageRep(cgImage: sheet).representation(using: .jpeg, properties: [.compressionFactor: 0.88]))
    }

    private func rgbDiff(_ a: Data, _ b: Data) throws -> (maxDiff: Int, meanDiff: Double) {
        let ba = try XCTUnwrap(NSBitmapImageRep(data: a))
        let bb = try XCTUnwrap(NSBitmapImageRep(data: b))
        XCTAssertEqual(ba.pixelsWide, bb.pixelsWide)
        XCTAssertEqual(ba.pixelsHigh, bb.pixelsHigh)
        XCTAssertEqual(ba.bytesPerRow, bb.bytesPerRow)
        let count = ba.bytesPerRow * ba.pixelsHigh
        let pa = try XCTUnwrap(ba.bitmapData)
        let pb = try XCTUnwrap(bb.bitmapData)
        var maxDiff = 0
        var sum = 0
        for i in 0..<count {
            let d = abs(Int(pa[i]) - Int(pb[i]))
            if d > maxDiff { maxDiff = d }
            sum += d
        }
        return (maxDiff, Double(sum) / Double(count))
    }

    func testSheetSparseGOPDirectClusteringAndEquivalence() async throws {
        try XCTSkipIf(MTLCreateSystemDefaultDevice() == nil, "Rendering needs Metal")
        // 120 frames (4s) with a single 4s GOP (keyframeInterval = 120) so all clips share 1 GOP.
        _ = try await writeMovie("sparse_h264.mov", frames: 120, codec: .h264, keyframeInterval: 120) { frame, right in
            [UInt8((frame * 2) % 250), UInt8(right ? 210 : 40), UInt8(240 - (frame * 2) % 240)]
        }
        _ = try await writeMovie("sparse_hevc.mov", frames: 120, codec: .hevc, keyframeInterval: 120) { frame, right in
            [UInt8(240 - (frame * 2) % 240), UInt8(right ? 50 : 200), UInt8((frame * 2) % 250)]
        }
        for file in ["sparse_h264.mov", "sparse_hevc.mov"] {
            let recipe = try writeRecipe(#"""
                {"mode":"sdr","clips":[
                    {"file":"\#(file)","start":0.0,"end":1.0},
                    {"file":"\#(file)","start":1.2,"end":2.2},
                    {"file":"\#(file)","start":2.4,"end":3.4}
                ]}
                """#)
            let preview = try await Preview(recipe, silent: true)
            let expected = try await serialSheet(preview)
            let actual = try await preview.sheet()
            let diff = try rgbDiff(expected, actual)
            XCTAssertLessThan(diff.meanDiff, 1.0, "\(file) meanDiff=\(diff.meanDiff) maxDiff=\(diff.maxDiff)")

            // Verify the direct GOP cluster fast path actually ran (not just generator fallback).
            let times = stride(from: 0.0, through: 2.8, by: 0.35).map { CMTime(seconds: $0, preferredTimescale: 60000) }
            let (images, metrics) = try await preview.sheetImages(at: times, maximum: 470)
            XCTAssertEqual(images.count, times.count)
            XCTAssertGreaterThan(metrics.directClusters, 0, "\(file) should use direct GOP clusters")
            XCTAssertGreaterThan(metrics.directFrames, 0, "\(file) should decode frames via direct GOP clusters")
        }
    }

    func testSheetCompositedOverlaysAndZoomsEquivalence() async throws {
        try XCTSkipIf(MTLCreateSystemDefaultDevice() == nil, "Rendering needs Metal")
        _ = try await writeMovie("comp.mov", frames: 120, codec: .h264, keyframeInterval: 120) { frame, right in
            [UInt8((frame * 2) % 250), UInt8(right ? 190 : 60), UInt8(220 - (frame * 2) % 220)]
        }
        let styles = #"{"title":{"kind":"text","y":0.75,"height":0.15,"size":0.08}}"#
        let recipe = try writeRecipe(#"""
            {"mode":"sdr","styles":"styles.json",
             "clips":[{"file":"comp.mov","zooms":[{"time":0.5,"left":0.2,"top":0.2,"width":0.5,"height":0.5,"move":0.5},{"time":2.5,"move":0.5}]}],
             "layers":[
               {"style":"title","text":"Part One","start":0.0,"end":1.8},
               {"style":"title","text":"Part Two","start":2.0,"end":3.8}
             ]}
            """#, styles: styles)
        let preview = try await Preview(recipe, silent: true)
        let expected = try await serialSheet(preview)
        let actual = try await preview.sheet()
        let diff = try rgbDiff(expected, actual)
        XCTAssertLessThan(diff.meanDiff, 0.2, "composited meanDiff=\(diff.meanDiff)")
    }

    func testSheetHDRProResHoldAndCopyFallback() async throws {
        try XCTSkipIf(MTLCreateSystemDefaultDevice() == nil, "Rendering needs Metal")
        _ = try await writeMovie("hdr.mov", frames: 60, codec: .proRes422, hlg: true) { frame, right in
            [UInt8((frame * 4) % 240), UInt8(right ? 200 : 80), 120]
        }
        _ = try await writeMovie("prores.mov", frames: 60, codec: .proRes422) { frame, right in
            [UInt8(240 - (frame * 4) % 240), 100, UInt8(right ? 200 : 50)]
        }
        _ = try await writeMovie("plain.mov", frames: 60, codec: .h264, keyframeInterval: 60) { frame, right in
            [UInt8((frame * 4) % 240), 180, UInt8(right ? 60 : 200)]
        }

        let exactFallbackCases: [(name: String, json: String)] = [
            ("hlg", #"{"mode":"hlg","clips":[{"file":"hdr.mov","start":0,"end":1},{"file":"hdr.mov","start":1,"end":2}]}"#),
            ("prores", #"{"mode":"sdr","clips":[{"file":"prores.mov","start":0,"end":1},{"file":"prores.mov","start":1,"end":2}]}"#),
            ("copy-prores", #"{"mode":"copy","clips":[{"file":"prores.mov"}]}"#)
        ]

        for testCase in exactFallbackCases {
            let recipe = try writeRecipe(testCase.json)
            let preview = try await Preview(recipe, silent: true)
            let expected = try await serialSheet(preview)
            let actual = try await preview.sheet()
            let diff = try rgbDiff(expected, actual)
            XCTAssertEqual(diff.maxDiff, 0, "\(testCase.name) should match serial generator exactly")
            let times = [0.0, 0.5, 1.0, 1.5].filter { $0 < preview.duration - 0.05 }.map { CMTime(seconds: $0, preferredTimescale: 60000) }
            let (_, metrics) = try await preview.sheetImages(at: times, maximum: 470)
            XCTAssertEqual(metrics.directFrames, 0, "\(testCase.name) should use generator path")
            XCTAssertEqual(metrics.compositedFrames, 0, "\(testCase.name) should use generator path")
        }

        // Held segments must never enter the direct reader (readers can hang on held segments).
        let holdRecipe = try writeRecipe(#"{"mode":"sdr","clips":[{"file":"plain.mov","end":0.8,"hold":0.8},{"file":"plain.mov","start":1,"end":2}]}"#)
        let holdPreview = try await Preview(holdRecipe, silent: true)
        let holdExpected = try await serialSheet(holdPreview)
        let holdActual = try await holdPreview.sheet()
        let holdDiff = try rgbDiff(holdExpected, holdActual)
        XCTAssertLessThan(holdDiff.meanDiff, 1.0, "hold meanDiff=\(holdDiff.meanDiff)")
        let heldTimes = [0.9, 1.1, 1.3, 1.5].map { CMTime(seconds: $0, preferredTimescale: 60000) }
        let (_, heldMetrics) = try await holdPreview.sheetImages(at: heldTimes, maximum: 470)
        XCTAssertEqual(heldMetrics.directFrames, 0, "held frames must fall back to generator")
        XCTAssertEqual(heldMetrics.generatorFrames, heldTimes.count)

        // mode: "copy" with H.264/HEVC uses direct GOP clustering and matches serial generator.
        let copyH264Recipe = try writeRecipe(#"{"mode":"copy","clips":[{"file":"plain.mov"}]}"#)
        let copyH264Preview = try await Preview(copyH264Recipe, silent: true)
        let copyExpected = try await serialSheet(copyH264Preview)
        let copyActual = try await copyH264Preview.sheet()
        let copyDiff = try rgbDiff(copyExpected, copyActual)
        XCTAssertEqual(copyDiff.maxDiff, 0, "copy mode H.264 should match serial generator exactly")
    }

    func testSheetThrowsOnDamagedFrame() async throws {
        try XCTSkipIf(MTLCreateSystemDefaultDevice() == nil, "Rendering needs Metal")
        let movie = try await writeMovie("damaged.mov", frames: 90, codec: .h264, keyframeInterval: 90) { frame, _ in
            frame % 2 == 0 ? [220, 40, 40] : [40, 40, 220]
        }
        let track = try await AVURLAsset(url: movie).loadTracks(withMediaType: .video)[0]
        let place = try XCTUnwrap(track.makeSampleCursor(presentationTimeStamp: CMTime(value: 30, timescale: 30))).currentSampleStorageRange
        let handle = try FileHandle(forUpdating: movie)
        try handle.seek(toOffset: UInt64(place.offset))
        try handle.write(contentsOf: Data(repeating: 0, count: Int(place.length)))
        try handle.close()

        let recipe = try writeRecipe(#"{"mode":"sdr","clips":[{"file":"damaged.mov","start":0,"end":1.5},{"file":"damaged.mov","start":1.5,"end":3}]}"#)
        let preview = try await Preview(recipe, silent: true)
        do {
            _ = try await preview.sheet()
            XCTFail("Damaged frame must cause sheet() to throw")
        } catch {
            // Expected: reader fails and falls back to AVAssetImageGenerator which throws.
        }
    }

    func testSheetCancellation() async throws {
        try XCTSkipIf(MTLCreateSystemDefaultDevice() == nil, "Rendering needs Metal")
        _ = try await writeMovie("cancel.mov", frames: 60, codec: .h264, keyframeInterval: 60) { frame, _ in
            [UInt8((frame * 4) % 250), 120, 180]
        }
        let recipe = try writeRecipe(#"{"mode":"sdr","clips":[{"file":"cancel.mov","start":0,"end":1},{"file":"cancel.mov","start":1,"end":2}]}"#)
        let preview = try await Preview(recipe, silent: true)
        let task = Task {
            try await preview.sheet()
        }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Cancelled sheet() should throw CancellationError")
        } catch is CancellationError {
            // Expected
        }
    }
}
