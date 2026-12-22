import AVFoundation
import CoreImage

// AVFoundation supplies the frame at the composition timestamp, including
// repeated or out-of-order requests. Audio follows the same source range.
struct VideoLayer {
    let id: CMPersistentTrackID
    let orientation: CGAffineTransform
    let mapper: ToneMapper?
    let audio: MixInput?
    let transparent: Bool
    /// Standard color placed on an HDR timeline.
    let graded: Bool

    init(_ layer: Layer, in composition: AVMutableComposition, root: URL,
         duration: Double, mode: Mode) async throws {
        guard let file = layer.project ?? layer.file, !file.isEmpty else { throw Failure("Missing overlay video") }
        let url = layer.rendered ?? root.appendingPathComponent(file)
        try require(FileManager.default.isReadableFile(atPath: url.path), "Cannot read overlay video: \(file)")
        let source = AVURLAsset(url: url,
                                options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let track = try await source.loadTracks(withMediaType: .video).first else {
            throw Failure("No overlay video track: \(file)")
        }
        let available = try await track.load(.timeRange)
        let range = try layer.videoRange(duration: duration, available: available.duration.seconds)
        let transferFunction = try await transfer(track)
        let hdr = isHDR(transferFunction)
        try require(mode != .sdr2020 || !hdr, "SDR 2020 needs SDR overlays")
        if hdr && (mode == .hlg || mode == .pq) {
            let expected = mode == .hlg ? AVVideoTransferFunction_ITU_R_2100_HLG : AVVideoTransferFunction_SMPTE_ST_2084_PQ
            try require(transferFunction == expected, "HDR overlay must match output transfer")
        }
        graded = !hdr && (mode == .hlg || mode == .pq)
        transparent = try await track.load(.mediaCharacteristics).contains(.containsAlphaChannel)
        try require(!transparent || !hdr, "Transparent overlays need standard color")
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

    /// `managed` lets Core Image convert the overlay from its own color tags.
    func frame(_ request: AVAsynchronousVideoCompositionRequest, managed: Bool, white: Cube?) throws -> CIImage {
        guard let source = request.sourceFrame(byTrackID: id) else {
            throw Failure("Missing overlay frame at \(request.compositionTime.seconds)")
        }
        var options: [CIImageOption: Any] = [:]
        if !managed { options[.colorSpace] = NSNull() }
        if mapper != nil { options[.colorSpace] = colorSpace(for: .sdr) }
        let buffer = try mapper?.convert(source) ?? source
        var image = CIImage(cvPixelBuffer: buffer, options: options)
        if let white, graded { image = image.applying(white) }
        return image.transformed(by: orientation)
    }
}
