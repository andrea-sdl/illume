import AVFoundation
import VideoToolbox

/// Draws a list of moments in one pass through the media. An image generator goes back
/// to the previous keyframe for every picture, which can be hundreds of frames away.
struct FrameReader {
    private let reader: AVAssetReader
    private let output: AVAssetReaderVideoCompositionOutput
    private let repeats: Repeats

    /// `times` must increase. The pictures get the size and depth of `sample`, which an image generator made.
    init(_ timeline: Timeline, at times: [CMTime], like sample: CGImage) async throws {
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
        // The timeline's frame rate would move each time to a frame boundary. Instead, a hidden
        // track changes picture at exactly these times, and AVFoundation draws at each change.
        let blank = try await blankMovie()
        guard let source = try await blank.loadTracks(withMediaType: .video).first else { throw Failure("Missing background") }
        let end = min(timeline.duration, last + CMTime(value: 1, timescale: 30))
        for (index, (time, next)) in zip(times, times.dropFirst() + [end]).enumerated() {
            try require(time < next, "Frame times must increase")
            // Repeating one picture would not count as a change. Neighbors in the source could be
            // merged into one longer section, which rounds the times, so use every second picture.
            let picture = CMTimeRange(start: CMTime(value: Int64(index % 15 * 2), timescale: 30), duration: CMTime(value: 1, timescale: 30))
            try clock.insertTimeRange(picture, of: source, at: time)
            clock.scaleTimeRange(CMTimeRange(start: time, duration: picture.duration), toDuration: next - time)
        }
        let repeats = Repeats([track.trackID] + instruction.overlays, in: asset)
        self.repeats = repeats
        composition.sourceTrackIDForFrameTiming = clock.trackID
        composition.instructions = [FrameInstruction(track: track, duration: timeline.duration,
                                                     overlays: instruction.overlays + [clock.trackID]) { source, output, request in
            repeats.check(request)
            try instruction.draw(source, output, request)
        }]
        reader = try AVAssetReader(asset: asset)
        // Scaling here gives the same pixels as an image generator and keeps large frames out of memory.
        output = AVAssetReaderVideoCompositionOutput(videoTracks: asset.tracks(withMediaType: .video), videoSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: sample.bitsPerComponent > 8 ? kCVPixelFormatType_64RGBAHalf : kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: sample.width, kCVPixelBufferHeightKey as String: sample.height])
        output.videoComposition = composition
        output.alwaysCopiesSampleData = false
        try require(reader.canAdd(output), "Cannot read frames in order")
        reader.add(output)
        reader.timeRange = CMTimeRange(start: first, end: end)
        guard reader.startReading() else { throw reader.error ?? Failure("Cannot read frames in order") }
    }

    /// The next picture, or nothing if this time needs an image generator.
    func image(at time: CMTime) -> CGImage? {
        guard let sample = output.copyNextSampleBuffer(), sample.presentationTimeStamp == time,
              !repeats.found(at: time), let buffer = sample.imageBuffer else { return nil }
        var image: CGImage?
        VTCreateCGImageFromCVPixelBuffer(buffer, options: nil, imageOut: &image)
        return image
    }

    func cancel() { reader.cancelReading() }
}

/// A reader skips damaged frames and repeats the last good one, while an image generator reports
/// the damage. This finds times that show a picture for longer than a frame of its movie lasts.
private final class Repeats: @unchecked Sendable {
    private let tracks: [(track: AVCompositionTrack, frame: Double)]
    // Keeping the last picture stops a new one from reusing its buffer, which would look like a repeat.
    private var shown = [CMPersistentTrackID: (picture: CVPixelBuffer, since: CMTime)]()
    private var times = Set<CMTime>()
    private let lock = NSLock()

    init(_ ids: [CMPersistentTrackID], in asset: AVComposition) {
        tracks = ids.compactMap { asset.track(withTrackID: $0) }.map { ($0, $0.minFrameDuration.seconds) }
    }

    func check(_ request: AVAsynchronousVideoCompositionRequest) {
        lock.lock()
        defer { lock.unlock() }
        let time = request.compositionTime
        for (track, frame) in tracks {
            guard let picture = request.sourceFrame(byTrackID: track.trackID) else { continue }
            guard let last = shown[track.trackID], last.picture === picture else {
                shown[track.trackID] = (picture, time)
                continue
            }
            // Slow motion and held frames last longer on the timeline than in the movie.
            guard let mapping = track.segment(forTrackTime: time)?.timeMapping else { continue }
            let length = frame * mapping.target.duration.seconds / mapping.source.duration.seconds
            // Times are rounded to 1/60000 of a second.
            if (time - last.since).seconds > length - 1.0 / 120_000 { times.insert(time) }
        }
    }

    func found(at time: CMTime) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return times.contains(time)
    }
}
