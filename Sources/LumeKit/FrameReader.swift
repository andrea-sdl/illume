import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Dispatch
import Foundation
import VideoToolbox

func frameReaderEnd(for last: CMTime, duration: CMTime) -> CMTime {
    min(duration, last + CMTime(value: 1, timescale: 30))
}

func hasHeldSegment(in asset: AVComposition, from first: CMTime, to end: CMTime) -> Bool {
    let margin = CMTime(value: 1, timescale: 30)
    let checkStart = max(.zero, first - margin)
    let checkEnd = end + margin
    for segment in asset.tracks(withMediaType: .video).flatMap(\.segments) where !segment.isEmpty {
        guard segment.timeMapping.source.duration.seconds <= 0.1 else { continue }
        let target = segment.timeMapping.target
        if target.start < checkEnd && target.end > checkStart { return true }
    }
    return false
}

/// Draws a list of moments in one pass through the media. An image generator goes back
/// to the previous keyframe for every picture, which can be hundreds of frames away.
/// The reader gives up at the first surprise, so the caller must be able to draw the rest.
final class FrameReader {
    private let reader: AVAssetReader
    private let output: AVAssetReaderVideoCompositionOutput
    private let checks: [DecodeCheck]
    private let patience: Double
    private let queue = DispatchQueue(label: "illume.frames")
    private var working = true

    /// `times` must increase. `sample` is the first picture, made by an image generator.
    /// `patience` is how many seconds one picture may take.
    init(_ timeline: Timeline, at times: [CMTime], like sample: CGImage, patience: Double = 10) async throws {
        guard timeline.recipe.mode == .sdr, let first = times.first, let last = times.last,
              let asset = timeline.asset.mutableCopy() as? AVMutableComposition,
              let composition = timeline.composition?.mutableCopy() as? AVMutableVideoComposition,
              let instruction = composition.instructions.first as? FrameInstruction,
              let track = asset.track(withTrackID: instruction.trackID),
              let clock = asset.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw Failure("Cannot read frames in order") }
        // A reader gives HDR sources different standard colors than an image generator does.
        for format in asset.tracks(withMediaType: .video).flatMap(\.formatDescriptions) {
            let transfer = CMFormatDescriptionGetExtension(format as! CMFormatDescription, extensionKey: kCMFormatDescriptionExtension_TransferFunction)
            try require(!isHDR(transfer as? String), "Cannot read HDR frames in order")
        }
        let end = frameReaderEnd(for: last, duration: timeline.duration)
        // A reader that starts inside or crosses a held frame never returns.
        try require(!hasHeldSegment(in: timeline.asset, from: first, to: end), "Cannot read held frames in order")
        // The timeline's frame rate would move each time to a frame boundary. Instead, a hidden
        // track changes picture at exactly these times, and AVFoundation draws at each change.
        let blank = try await blankMovie()
        guard let source = try await blank.loadTracks(withMediaType: .video).first else { throw Failure("Missing background") }
        for (index, (time, next)) in zip(times, times.dropFirst() + [end]).enumerated() {
            try require(time < next, "Frame times must increase")
            // Repeating one picture would not count as a change. Neighbors in the source could be
            // merged into one longer section, which rounds the times, so use every second picture.
            let picture = CMTimeRange(start: CMTime(value: Int64(index % 15 * 2), timescale: 30), duration: CMTime(value: 1, timescale: 30))
            try clock.insertTimeRange(picture, of: source, at: time)
            clock.scaleTimeRange(CMTimeRange(start: time, duration: picture.duration), toDuration: next - time)
        }
        composition.sourceTrackIDForFrameTiming = clock.trackID
        composition.instructions = [FrameInstruction(track: track, duration: timeline.duration,
                                                     overlays: instruction.overlays + [clock.trackID],
                                                     gaps: instruction.gaps, draw: instruction.draw)]
        reader = try AVAssetReader(asset: asset)
        // Scaling here gives the same pixels as an image generator and keeps large frames out of memory.
        output = AVAssetReaderVideoCompositionOutput(videoTracks: asset.tracks(withMediaType: .video), videoSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: sample.bitsPerComponent > 8 ? kCVPixelFormatType_64RGBAHalf : kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: sample.width, kCVPixelBufferHeightKey as String: sample.height])
        output.videoComposition = composition
        output.alwaysCopiesSampleData = false
        try require(reader.canAdd(output), "Cannot read frames in order")
        reader.add(output)
        self.patience = patience
        let range = CMTimeRange(start: first, end: end)
        reader.timeRange = range
        checks = try timeline.asset.tracks(withMediaType: .video).map { try DecodeCheck($0, of: timeline.asset, in: range) }
        guard reader.startReading() else { throw reader.error ?? Failure("Cannot read frames in order") }
        guard let picture = image(at: first), try jpeg(picture) == jpeg(sample) else {
            cancel()
            throw Failure("Frames read in order look different")
        }
    }

    /// The next picture. After the first failure there are no more.
    func image(at time: CMTime) -> CGImage? {
        guard working else { return nil }
        // AVFoundation can wait forever, and cancelling does not wake it. Leave it behind then.
        let answer = Answer(), done = DispatchSemaphore(value: 0)
        queue.async { [output, checks] in
            answer.picture = Self.picture(at: time, output, checks)
            done.signal()
        }
        working = done.wait(timeout: .now() + patience) == .success && answer.picture != nil
        guard working, let buffer = answer.picture else { return nil }
        var image: CGImage?
        VTCreateCGImageFromCVPixelBuffer(buffer, options: nil, imageOut: &image)
        working = image != nil
        return image
    }

    private static func picture(at time: CMTime, _ output: AVAssetReaderOutput, _ checks: [DecodeCheck]) -> CVPixelBuffer? {
        autoreleasepool {
            guard checks.allSatisfy({ $0.reaches(time) }), let sample = output.copyNextSampleBuffer(),
                  sample.presentationTimeStamp == time else { return nil }
            return sample.imageBuffer
        }
    }

    func cancel() {
        reader.cancelReading()
        checks.forEach { $0.reader.cancelReading() }
    }
}

private final class Answer: @unchecked Sendable { var picture: CVPixelBuffer? }

/// Where a frame is damaged, a reader that draws a timeline silently repeats an earlier one.
/// A reader that only decodes stops with an error.
private final class DecodeCheck {
    let reader: AVAssetReader
    private let output: AVAssetReaderTrackOutput
    private var latest = CMTime.negativeInfinity

    init(_ track: AVCompositionTrack, of asset: AVComposition, in range: CMTimeRange) throws {
        reader = try AVAssetReader(asset: asset)
        output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
        output.alwaysCopiesSampleData = false
        try require(reader.canAdd(output), "Cannot check frames")
        reader.add(output)
        reader.timeRange = range
        try require(reader.startReading(), "Cannot check frames")
    }

    /// Whether every frame up to this time can be decoded.
    func reaches(_ time: CMTime) -> Bool {
        while latest <= time {
            guard let sample = output.copyNextSampleBuffer() else { return reader.status == .completed }
            if sample.numSamples > 0 { latest = sample.presentationTimeStamp }
        }
        return true
    }
}
