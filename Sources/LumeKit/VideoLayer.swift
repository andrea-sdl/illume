import AVFoundation
import CoreGraphics
import CoreImage
import CoreMedia
import Foundation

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

    private static func open(_ layer: Layer, library: MediaLibrary, duration: Double) async throws
        -> (file: String, source: AVURLAsset, track: AVAssetTrack, sourceRange: CMTimeRange,
            start: CMTime, speed: Double, hold: Double) {
        guard let file = layer.project ?? layer.file, !file.isEmpty else { throw Failure("Missing overlay video") }
        let source: AVURLAsset
        if let rendered = layer.rendered {
            source = AVURLAsset(url: rendered, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        } else {
            source = try await library.open(file)
        }
        guard let track = try await source.loadTracks(withMediaType: .video).first else {
            throw Failure("No overlay video track: \(file)")
        }
        let available = try await track.load(.timeRange)
        let range = try layer.videoRange(duration: duration, available: available.duration.seconds)
        let start = CMTime(seconds: layer.start ?? 0, preferredTimescale: 60000)
        let end = CMTime(seconds: layer.end ?? duration, preferredTimescale: 60000)
        let speed = layer.speed ?? 1, hold = layer.hold ?? 0
        let offset = CMTime(seconds: range.lowerBound, preferredTimescale: 60000)
        var length = end - start
        if speed != 1 || hold > 0 { length = CMTime(seconds: range.upperBound - range.lowerBound, preferredTimescale: 60000) }
        let sourceRange = CMTimeRange(start: available.start + offset, duration: length)
        return (file, source, track, sourceRange, start, speed, hold)
    }

    private static func insertAudio(_ layer: Layer, file: String, source: AVURLAsset, sourceRange: CMTimeRange,
                                    start: CMTime, speed: Double, in composition: AVMutableComposition,
                                    silent: Bool) async throws -> MixInput? {
        guard let settings = layer.audio else { return nil }
        guard let sound = try await selectAudio(source, preferStereo: true),
              let destination = composition.addMutableTrack(withMediaType: .audio,
                                                             preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw Failure("No overlay audio: \(file)") }
        let audioRange = try await sound.load(.timeRange)
        let overlap = CMTimeRangeGetIntersection(sourceRange, otherRange: audioRange)
        try require(overlap.isValid && !overlap.isEmpty, "Missing overlay audio in selected range")
        try await insertSound(overlap, of: sound, from: source, into: destination,
                              at: start + scaled(overlap.start - sourceRange.start, by: speed), speed: speed, silent: silent)
        return MixInput(track: destination, settings: settings, start: start.seconds,
                        duration: scaled(sourceRange.duration, by: speed).seconds)
    }

    /// Adds only the overlay's audio track without decoding video or checking color tags.
    static func addAudio(_ layer: Layer, to composition: AVMutableComposition, library: MediaLibrary,
                         duration: Double, silent: Bool = false) async throws -> MixInput? {
        guard layer.audio != nil else { return nil }
        let opened = try await open(layer, library: library, duration: duration)
        return try await insertAudio(layer, file: opened.file, source: opened.source, sourceRange: opened.sourceRange,
                                     start: opened.start, speed: opened.speed, in: composition, silent: silent)
    }

    init(_ layer: Layer, in composition: AVMutableComposition, library: MediaLibrary,
         duration: Double, mode: Mode, silent: Bool = false) async throws {
        let opened = try await Self.open(layer, library: library, duration: duration)
        let track = opened.track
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
        orientation = coreImageTransform(try await track.load(.preferredTransform))
        guard let target = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw Failure("Cannot create overlay video track") }
        id = target.trackID
        try insert(opened.sourceRange, of: track, into: target, at: opened.start, speed: opened.speed, hold: opened.hold)
        audio = try await Self.insertAudio(layer, file: opened.file, source: opened.source, sourceRange: opened.sourceRange,
                                           start: opened.start, speed: opened.speed, in: composition, silent: silent)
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
