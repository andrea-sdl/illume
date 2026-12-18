import CoreImage
import AVFoundation
import Vision

// Print horizontal face centers in display coordinates at 5 Hz.
guard CommandLine.arguments.count == 2 else {
    FileHandle.standardError.write(Data("Usage: illume-focus input.mov > focus.json\n".utf8))
    exit(2)
}
let asset = AVURLAsset(url: URL(fileURLWithPath: CommandLine.arguments[1]))
guard let track = try await asset.loadTracks(withMediaType: .video).first else {
    throw CocoaError(.fileReadCorruptFile)
}
let reader = try AVAssetReader(asset: asset)
let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
])
guard reader.canAdd(output) else {
    FileHandle.standardError.write(Data("Cannot decode video for face tracking.\n".utf8))
    exit(1)
}
output.alwaysCopiesSampleData = false
reader.add(output)
let transform = try await track.load(.preferredTransform)
var next = 0.0
var centers = [Double?]()
let context = CIContext(options: [.cacheIntermediates: false])
guard reader.startReading() else { throw reader.error ?? CocoaError(.fileReadUnknown) }
while let sample = output.copyNextSampleBuffer() {
    guard sample.presentationTimeStamp.seconds >= next, let buffer = sample.imageBuffer else { continue }
    next += 0.2
    let center: Double? = try autoreleasepool {
        let flip = CGAffineTransform(scaleX: 1, y: -1)
        let oriented = CIImage(cvPixelBuffer: buffer).transformed(by: flip.concatenating(transform).concatenating(flip))
        let scale = min(1, 640 / oriented.extent.width)
        let small = oriented.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let image = context.createCGImage(small, from: small.extent) else { return nil }
        let request = VNDetectFaceRectanglesRequest()
        try VNImageRequestHandler(cgImage: image).perform([request])
        return request.results?.max { $0.boundingBox.width < $1.boundingBox.width }.map { Double($0.boundingBox.midX) }
    }
    centers.append(center)
}
if let error = reader.error { throw error }
guard let first = centers.compactMap({ $0 }).first else { throw CocoaError(.fileReadCorruptFile) }
var previous = first
let filled = centers.map { value in
    previous = value ?? previous
    return previous
}
let smoothed = filled.indices.map { index -> Double in
    let window = filled[max(0,index-2)...min(filled.count-1,index+2)].sorted()
    return window[window.count/2]
}
FileHandle.standardOutput.write(try JSONEncoder().encode(smoothed))
