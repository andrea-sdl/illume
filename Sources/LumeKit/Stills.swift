import AVFoundation
import CoreMedia
import Foundation

/// Part of the finished timeline, in whole seconds. A part that repeats is encoded once.
struct ExportPart: Equatable {
    let start: Int
    /// Nil runs to the end of the timeline.
    let length: Int?
    var count = 1
}

/// Splits a timeline where nothing moves for a long time, such as a cover picture under a podcast.
/// Whole seconds always fall between two frames, because frame rates are whole numbers here.
/// Returns nil unless repeating saves half the work, because the parts also take disk space.
func repeatingParts(_ spec: Recipe, segments: [Segment], styles: [String: Look], duration: Double) throws -> [ExportPart]? {
    let loop = 5, shortest = 20.0
    guard spec.focus == nil, spec.shots == nil, spec.followSpeakers != true, spec.stabilization == nil else { return nil }
    var edges = [0, duration], moving = [Range<Double>]()
    for (index, segment) in segments.enumerated() {
        let start = segment.start.seconds
        let end = index + 1 < segments.count ? segments[index + 1].start.seconds : duration
        edges += [start, end]
        if (!segment.isStill || !segment.zooms.isEmpty) && start < end { moving.append(start..<end) }
    }
    for layer in spec.layers ?? [] where layer.enabled != false {
        let start = layer.start ?? 0, end = layer.end ?? duration
        let shown = start + (layer.fade ?? 0), hiding = end - (layer.fadeOut ?? layer.fade ?? 0)
        let animated = try layer.look(in: styles).kind == .video || layer.keyframes != nil || layer.zooms?.isEmpty == false
        edges += [start, end]
        if animated || shown > hiding {
            moving.append(start..<end)
            continue
        }
        edges += [shown, hiding]
        if start < shown { moving.append(start..<shown) }
        if hiding < end { moving.append(hiding..<end) }
    }
    edges.sort()
    var parts = [ExportPart](), done = 0, saved = 0
    for (from, to) in zip(edges, edges.dropFirst()) where to - from >= shortest {
        if moving.contains(where: { $0.lowerBound < to && $0.upperBound > from }) { continue }
        let start = Int(from.rounded(.up))
        // Leave at least a second, so the part after it is never just a frame.
        let count = (Int(to) - 1 - start) / loop
        if start > done { parts.append(ExportPart(start: done, length: start - done)) }
        parts.append(ExportPart(start: start, length: loop, count: count))
        done = start + count * loop
        saved += (count - 1) * loop
    }
    guard Double(saved * 2) >= duration else { return nil }
    return parts + [ExportPart(start: done, length: nil)]
}

/// Cuts one part out of the timeline, as a short timeline of its own that starts at zero.
/// An export of a time range that starts or ends inside a stretched frame may never return. So the
/// stand-in movie of a still ends where the part does and begins again. Its frames are never drawn.
/// Returns nil when an edge of the part is inside anything else.
func cutPart(_ range: CMTimeRange, of timeline: Timeline) -> (asset: AVComposition, video: AVVideoComposition)? {
    guard let asset = timeline.asset.mutableCopy() as? AVMutableComposition,
          let video = timeline.composition?.mutableCopy() as? AVMutableVideoComposition,
          let instruction = video.instructions.first as? FrameInstruction,
          let main = asset.track(withTrackID: instruction.trackID) else { return nil }
    asset.tracks(withMediaType: .audio).forEach(asset.removeTrack)
    for track in asset.tracks(withMediaType: .video) {
        var segments = [AVCompositionTrackSegment]()
        for segment in track.segments {
            let target = segment.timeMapping.target
            let inside = [range.start, range.end].filter { target.start < $0 && $0 < target.end }
            guard !segment.isEmpty, !inside.isEmpty else {
                segments.append(segment)
                continue
            }
            guard track == main, timeline.segments.current(at: target.start).isStill, let movie = segment.sourceURL else { return nil }
            for (start, end) in zip([target.start] + inside, inside + [target.end]) {
                segments.append(AVCompositionTrackSegment(url: movie, trackID: segment.sourceTrackID,
                                                          sourceTimeRange: segment.timeMapping.source,
                                                          targetTimeRange: CMTimeRange(start: start, end: end)))
            }
        }
        track.segments = segments
    }
    if range.end < asset.duration { asset.removeTimeRange(CMTimeRange(start: range.end, end: asset.duration)) }
    if range.start > .zero { asset.removeTimeRange(CMTimeRange(start: .zero, end: range.start)) }
    guard asset.duration == range.duration else { return nil }
    let shown = instruction.overlays.filter { id in asset.track(withTrackID: id)?.segments.contains { !$0.isEmpty } == true }
    // The compositor looks for these at times on this timeline.
    let gaps = instruction.gaps.map { $0.intersection(range) }.filter { !$0.isEmpty }
        .map { CMTimeRange(start: $0.start - range.start, duration: $0.duration) }
    video.instructions = [FrameInstruction(track: main, duration: range.duration, overlays: shown, gaps: gaps, offset: range.start,
                                           draw: instruction.draw)]
    return (asset, video)
}

/// Exports a timeline where nothing moves for a long time by encoding each part once and copying
/// it as often as it repeats. Returns false when the parts would not play as one movie,
/// and throws `Stalled` when AVFoundation gets stuck on one.
func exportRepeating(_ timeline: Timeline, root: URL, to file: URL) async throws -> Bool {
    guard timeline.composition != nil, timeline.segments.contains(where: \.isStill),
          let parts = try repeatingParts(timeline.recipe, segments: timeline.segments,
                                         styles: loadStyles(timeline.recipe, root: root), duration: timeline.duration.seconds)
    else { return false }
    let folder = file.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
    // The normal export reports a folder it cannot write to.
    guard (try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)) != nil else { return false }
    defer { try? FileManager.default.removeItem(at: folder) }

    let joined = AVMutableComposition()
    guard let sound = timeline.asset.mutableCopy() as? AVMutableComposition,
          let copies = joined.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
    else { return false }
    sound.tracks(withMediaType: .video).forEach(sound.removeTrack)

    var format: CMFormatDescription?
    for (index, part) in parts.enumerated() {
        try Task.checkCancellation()
        let start = CMTime(value: Int64(part.start), timescale: 1)
        let length = part.length.map { CMTime(value: Int64($0), timescale: 1) } ?? timeline.asset.duration - start
        let encoded = folder.appendingPathComponent("\(index).mov")
        guard let (picture, video) = cutPart(CMTimeRange(start: start, duration: length), of: timeline) else { return false }
        try await encode(picture, preset: timeline.preset, to: encoded, givesUp: true) { session in
            session.videoComposition = video
            // As in a whole export, a part that opens on a flat background needs two passes.
            session.canPerformMultiplePassesOverSourceMediaData = timeline.segments.current(at: start).isStill
        }
        let movie = AVURLAsset(url: encoded, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let track = try await movie.loadTracks(withMediaType: .video).first else { return false }
        let (formats, range) = try await track.load(.formatDescriptions, .timeRange)
        // Some players only read the first format of a movie.
        guard formats.count == 1, let found = formats.first, range.start == .zero, part.length == nil || range.duration == length,
              format == nil || CMFormatDescriptionEqual(found, otherFormatDescription: format) else { return false }
        format = found
        for copy in 0..<part.count {
            try copies.insertTimeRange(range, of: track, at: start + CMTimeMultiply(length, multiplier: Int32(copy)))
        }
    }
    if !sound.tracks.isEmpty {
        let encoded = folder.appendingPathComponent("sound.mov")
        try await encode(sound, preset: timeline.preset, to: encoded, givesUp: true) { $0.audioMix = timeline.mix }
        let movie = AVURLAsset(url: encoded, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let track = try await movie.loadTracks(withMediaType: .audio).first,
              let audio = joined.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { return false }
        let range = try await track.load(.timeRange)
        try audio.insertTimeRange(range, of: track, at: range.start)
    }
    try await encode(joined, preset: AVAssetExportPresetPassthrough, to: file, givesUp: true)
    return true
}
