import AVFoundation
import CoreImage

// AVFoundation supplies the frame at the composition timestamp, including
// repeated or out-of-order requests. Audio follows the same source range.
struct VideoLayer {
    let id: CMPersistentTrackID
    let orientation: CGAffineTransform
    let mapper: ToneMapper?
    let audio: MixInput?

    init(_ layer: Layer, in composition: AVMutableComposition, root: URL,
         duration: Double, mode: Mode) async throws {
        guard let file = layer.file, !file.isEmpty else { throw Failure("Missing overlay video") }
        let url = root.appendingPathComponent(file)
        try require(FileManager.default.isReadableFile(atPath: url.path), "Cannot read overlay video: \(file)")
        let source = AVURLAsset(url: url,
                                options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let track = try await source.loadTracks(withMediaType: .video).first else {
            throw Failure("No overlay video track: \(file)")
        }
        let available = try await track.load(.timeRange)
        let range = try layer.videoRange(duration: duration, available: available.duration.seconds)
        let transferFunction = try await transfer(track)
        try require(mode != .sdr2020, "SDR 2020 supports still overlays only")
        if mode == .hlg || mode == .pq {
            let expected = mode == .hlg ? AVVideoTransferFunction_ITU_R_2100_HLG : AVVideoTransferFunction_SMPTE_ST_2084_PQ
            try require(transferFunction == expected, "HDR overlay must match output transfer")
        }
        if mode == .sdr && isHDR(transferFunction) {
            mapper = try await ToneMapper(size: track.load(.naturalSize))
        } else {
            mapper = nil
        }
        let flip = CGAffineTransform(scaleX: 1, y: -1)
        let matrix = try await track.load(.preferredTransform)
        orientation = flip.concatenating(matrix).concatenating(flip)
        guard let target = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw Failure("Cannot create overlay video track") }
        id = target.trackID
        let start = CMTime(seconds: layer.start ?? 0, preferredTimescale: 60000)
        let end = CMTime(seconds: layer.end ?? duration, preferredTimescale: 60000)
        let offset = CMTime(seconds: range.lowerBound, preferredTimescale: 60000)
        let sourceRange = CMTimeRange(start: available.start + offset, duration: end - start)
        try target.insertTimeRange(sourceRange, of: track, at: start)
        guard let settings = layer.audio else {
            audio = nil
            return
        }
        guard let sound = try await selectAudio(source, preferStereo: true),
              let destination = composition.addMutableTrack(withMediaType: .audio,
                                                             preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw Failure("No overlay audio: \(file)") }
        let audioRange = try await sound.load(.timeRange)
        let overlap = CMTimeRangeGetIntersection(sourceRange, otherRange: audioRange)
        try require(overlap.isValid && !overlap.isEmpty, "Missing overlay audio in selected range")
        try destination.insertTimeRange(overlap, of: sound, at: start + (overlap.start - sourceRange.start))
        audio = MixInput(track: destination, settings: settings, start: start.seconds,
                         duration: sourceRange.duration.seconds)
    }

    func frame(_ request: AVAsynchronousVideoCompositionRequest, sdr: Bool) throws -> CIImage {
        guard let source = request.sourceFrame(byTrackID: id) else {
            throw Failure("Missing overlay frame at \(request.compositionTime.seconds)")
        }
        var options: [CIImageOption: Any] = [:]
        if !sdr { options[.colorSpace] = NSNull() }
        if mapper != nil { options[.colorSpace] = CGColorSpace(name: CGColorSpace.itur_709) }
        let buffer = try mapper?.convert(source) ?? source
        return CIImage(cvPixelBuffer: buffer, options: options).transformed(by: orientation)
    }
}
