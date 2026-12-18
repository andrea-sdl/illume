import VideoToolbox
import Foundation

// Each export owns its transfer session. AVFoundation may request frames concurrently.
final class ToneMapper: @unchecked Sendable {
    private let session: VTPixelTransferSession
    private let pool: CVPixelBufferPool
    private let lock = NSLock()

    init(size: CGSize) throws {
        var transfer: VTPixelTransferSession?
        guard VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &transfer) == noErr,
              let transfer else { throw Failure("Cannot create HDR transfer session") }
        session = transfer
        let properties: [CFString: CFString] = [
            kVTPixelTransferPropertyKey_DestinationColorPrimaries: kCVImageBufferColorPrimaries_ITU_R_709_2,
            kVTPixelTransferPropertyKey_DestinationTransferFunction: kCVImageBufferTransferFunction_ITU_R_709_2,
            kVTPixelTransferPropertyKey_DestinationYCbCrMatrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2
        ]
        for (key, value) in properties {
            try require(VTSessionSetProperty(transfer, key: key, value: value) == noErr, "Cannot configure Rec.709")
        }
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
            kCVPixelBufferWidthKey: Int(size.width), kCVPixelBufferHeightKey: Int(size.height),
            kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true
        ]
        var buffers: CVPixelBufferPool?
        guard CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &buffers) == kCVReturnSuccess,
              let buffers else { throw Failure("Cannot allocate tone mapping pool") }
        pool = buffers
    }

    func convert(_ source: CVPixelBuffer) throws -> CVPixelBuffer {
        lock.lock()
        defer { lock.unlock() }
        var result: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &result) == kCVReturnSuccess,
              let result else { throw Failure("Cannot allocate SDR frame") }
        let status = VTPixelTransferSessionTransferImage(session, from: source, to: result)
        try require(status == noErr, "HDR conversion failed (\(status))")
        return result
    }
}
