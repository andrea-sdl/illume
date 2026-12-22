import AVFoundation
import CoreImage
import XCTest
@testable import LumeKit

final class ColorTests: XCTestCase {
    private let width = 640, height = 360
    private let levels: [UInt8] = [16, 24, 33, 44, 62, 90, 135, 200]

    func testExportPreservesRec709Levels() async throws {
        try await check(mode: "sdr", primaries: AVVideoColorPrimaries_ITU_R_709_2,
                        transfer: AVVideoTransferFunction_ITU_R_709_2, matrix: AVVideoYCbCrMatrix_ITU_R_709_2)
    }

    func testTitleColorsMatchTheirTags() throws {
        // sRGB 50% grey is 21.4% linear. Gamma 1.961 stores it as 0.4557.
        let linear = try XCTUnwrap(CGColorSpace(name: CGColorSpace.extendedLinearSRGB))
        let context = CIContext(options: [.workingFormat: CIFormat.RGBAh, .workingColorSpace: linear])
        let grey = try XCTUnwrap(CIColor(red: 0.5, green: 0.5, blue: 0.5,
                                         colorSpace: try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))))
        let pixel = CGRect(x: 0, y: 0, width: 1, height: 1)
        for mode in [Mode.sdr, .sdr2020] {
            var result = [Float](repeating: 0, count: 4)
            context.render(CIImage(color: grey).cropped(to: pixel), toBitmap: &result, rowBytes: 16,
                           bounds: pixel, format: .RGBAf, colorSpace: try XCTUnwrap(colorSpace(for: mode)))
            XCTAssertEqual(result[1], 0.4557, accuracy: 0.003, "\(mode)")
        }
    }

    private func check(mode: String, primaries: String, transfer: String, matrix: String) async throws {
        try XCTSkipIf(MTLCreateSystemDefaultDevice() == nil, "Rendering needs Metal")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source.mov")
        try await writeRamp(to: source, colors: [AVVideoColorPrimariesKey: primaries,
                                                 AVVideoTransferFunctionKey: transfer,
                                                 AVVideoYCbCrMatrixKey: matrix])
        let recipe = root.appendingPathComponent("recipe.json")
        try Data(#"{"mode":"\#(mode)","clips":[{"file":"source.mov"}]}"#.utf8).write(to: recipe)
        let output = root.appendingPathComponent("output.mov")
        _ = try await export(recipe, to: output)
        let before = try await luma(source), after = try await luma(output)
        for (index, level) in levels.enumerated() {
            XCTAssertEqual(before[index], Double(level), accuracy: 2, "Fixture lost level \(level)")
            XCTAssertEqual(after[index], before[index], accuracy: 2, "Export changed level \(level)")
        }
    }

    /// Eight grey bars holding known video-range luma codes.
    private func writeRamp(to url: URL, colors: [String: String]) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: colors
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
        ])
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<15 {
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 1_000_000) }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, try XCTUnwrap(adaptor.pixelBufferPool), &buffer)
            let pixels = try XCTUnwrap(buffer)
            for (key, value) in [(kCVImageBufferColorPrimariesKey, colors[AVVideoColorPrimariesKey]),
                                 (kCVImageBufferTransferFunctionKey, colors[AVVideoTransferFunctionKey]),
                                 (kCVImageBufferYCbCrMatrixKey, colors[AVVideoYCbCrMatrixKey])] {
                CVBufferSetAttachment(pixels, key, try XCTUnwrap(value) as CFString, .shouldPropagate)
            }
            CVPixelBufferLockBaseAddress(pixels, [])
            let stride = CVPixelBufferGetBytesPerRowOfPlane(pixels, 0)
            let y = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(pixels, 0)).assumingMemoryBound(to: UInt8.self)
            for row in 0..<height {
                for column in 0..<width { y[row * stride + column] = levels[column * levels.count / width] }
            }
            memset(CVPixelBufferGetBaseAddressOfPlane(pixels, 1), 128,
                   CVPixelBufferGetBytesPerRowOfPlane(pixels, 1) * CVPixelBufferGetHeightOfPlane(pixels, 1))
            CVPixelBufferUnlockBaseAddress(pixels, [])
            XCTAssertTrue(adaptor.append(pixels, withPresentationTime: CMTime(value: Int64(frame), timescale: 30)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
    }

    /// Stored luma at the middle of each bar, without color conversion.
    private func luma(_ url: URL) async throws -> [Double] {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let output = AVAssetReaderTrackOutput(track: try XCTUnwrap(tracks.first), outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        ])
        let reader = try AVAssetReader(asset: asset)
        reader.add(output)
        XCTAssertTrue(reader.startReading())
        let sample = try XCTUnwrap(output.copyNextSampleBuffer())
        let pixels = try XCTUnwrap(CMSampleBufferGetImageBuffer(sample))
        CVPixelBufferLockBaseAddress(pixels, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
        let stride = CVPixelBufferGetBytesPerRowOfPlane(pixels, 0)
        let y = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(pixels, 0)).assumingMemoryBound(to: UInt8.self)
        return levels.indices.map { bar in
            let center = (2 * bar + 1) * width / (2 * levels.count)
            var sum = 0
            for row in height/2-4..<height/2+4 {
                for column in center-4..<center+4 { sum += Int(y[row * stride + column]) }
            }
            return Double(sum) / 64
        }
    }
}
