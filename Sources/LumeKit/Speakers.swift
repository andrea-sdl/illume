import AVFoundation
import Vision

struct SpeakerSample {
    let center, opening: Double
}

private func detect(_ image: CGImage) throws -> [SpeakerSample?] {
    let request = VNDetectFaceLandmarksRequest()
    try VNImageRequestHandler(cgImage: image).perform([request])
    var row = [SpeakerSample?](repeating: nil, count: 2)
    for face in (request.results ?? []).sorted(by: { $0.boundingBox.width < $1.boundingBox.width }) {
        let x = face.boundingBox.midX
        guard x > 0.13, x < 0.88, let lips = face.landmarks?.innerLips?.normalizedPoints,
              lips.count > 3 else { continue }
        let bounds = lips.reduce(CGRect.null) { $0.union(CGRect(origin: $1, size: .zero)) }
        guard bounds.width > 0 else { continue }
        row[x > 0.5 ? 1 : 0] = SpeakerSample(center: x, opening: min(0.9, bounds.height / bounds.width))
    }
    return row
}

/// The analysis reads every part of the timeline, so keep the shots until the picture changes.
/// `sources` is the state of the movies before they were opened. Without it the cache is not used.
/// A cache that cannot be read or written only costs time.
func speakerPath(_ asset: AVComposition, clips: [Clip], root: URL, sources: [String]?, cache: URL? = nil,
                 analyze: (AVAsset) async throws -> [Shot] = findSpeakers) async throws -> [Shot] {
    guard let sources, let cache = try? cache ?? speakerCache() else { return try await analyze(asset) }
    let saved = cache.appendingPathComponent(speakerKey(asset, sources: sources) + ".json")
    if reuse(saved), let shots: [Shot] = try? load(saved), usable(shots, duration: asset.duration.seconds) { return shots }
    let shots = try await analyze(asset)
    // A movie replaced during the analysis would leave shots that match neither version.
    guard sourceStates(clips, root: root) == sources else { return shots }
    try? JSONEncoder().encode(shots).write(to: saved, options: .atomic)
    removeOldMovies(in: cache, types: ["json"])
    return shots
}

private func speakerCache() throws -> URL {
    let folder = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        .appendingPathComponent("Illume/speakers")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder
}

/// Path, size and dates of each movie. The attribute date also changes when another file takes
/// its place and keeps the old size and modification date.
func sourceStates(_ clips: [Clip], root: URL) -> [String]? {
    let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey, .attributeModificationDateKey]
    var states = [String]()
    for clip in clips where clip.isMovie {
        let file = root.appendingPathComponent(clip.file ?? "").resolvingSymlinksInPath()
        guard let info = try? file.resourceValues(forKeys: keys), let size = info.fileSize,
              let modified = info.contentModificationDate, let changed = info.attributeModificationDate else { return nil }
        states.append("\(file.path)\t\(size)\t\(modified.timeIntervalSince1970)\t\(changed.timeIntervalSince1970)")
    }
    return states
}

/// Everything the analysis depends on. Text, styles and sound stay out, so editing them keeps the shots.
/// Change "speakers 1" whenever the analysis can give a different answer.
private func speakerKey(_ asset: AVComposition, sources: [String]) -> String {
    // Vision can change with macOS, or with the SDK that built Illume.
    var parts = ["speakers 1", ProcessInfo.processInfo.operatingSystemVersionString,
                 String(VNDetectFaceLandmarksRequest.defaultRevision)] + sources
    func text(_ range: CMTimeRange) -> String {
        "\(range.start.value)/\(range.start.timescale) \(range.duration.value)/\(range.duration.timescale)"
    }
    // Sound can end after the picture, and the analysis runs to the end of the timeline.
    parts.append("\(asset.duration.value)/\(asset.duration.timescale)")
    for track in asset.tracks(withMediaType: .video) {
        parts.append("\(track.preferredTransform)")
        for segment in track.segments {
            parts.append("\(segment.sourceURL?.path ?? "")\t\(segment.sourceTrackID)\t"
                         + text(segment.timeMapping.source) + "\t" + text(segment.timeMapping.target))
        }
    }
    return digest(parts)
}

/// A damaged file can still be valid JSON. The analysis leaves at most 0.8 seconds between shots,
/// and after the last one, so a longer gap means that some are missing.
private func usable(_ shots: [Shot], duration: Double) -> Bool {
    guard shots.first?.time == 0, shots.allSatisfy({ (0...1).contains($0.center) }) else { return false }
    let times = shots.map(\.time)
    return zip(times, times.dropFirst() + [duration]).allSatisfy { $0 < $1 && $1 - $0 < 0.9 }
}

// Two seated speakers, one on each side. Sample the edited timeline so all
// positions are relative to playback, even when the reel joins several cuts.
private func findSpeakers(_ asset: AVAsset) async throws -> [Shot] {
    let generator = AVAssetImageGenerator(asset: asset)
    generator.appliesPreferredTrackTransform = true
    generator.maximumSize = CGSize(width: 960, height: 540)
    generator.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 20)
    generator.requestedTimeToleranceAfter = generator.requestedTimeToleranceBefore
    let duration = try await asset.load(.duration).seconds
    var rows = [[SpeakerSample?]]()
    for i in 0..<Int(ceil(duration * 5)) {
        try Task.checkCancellation()
        let frame = try await generator.image(at: CMTime(value: Int64(i), timescale: 5))
        rows.append(try detect(frame.image))
    }
    return try speakerShots(rows)
}

func speakerShots(_ rows: [[SpeakerSample?]]) throws -> [Shot] {
    guard rows.joined().contains(where: { $0 != nil }) else { throw Failure("No speaker found. Specify shots manually.") }
    let scores = rows.indices.map { i in
        let window = rows[max(0,i-1)...min(rows.count-1,i+1)]
        return [0,1].map { side -> Double in
            let values = window.compactMap { $0[side]?.opening }
            guard let high = values.max(), let low = values.min() else { return 0 }
            return values.reduce(0,+) / Double(values.count) + 1.2 * (high-low)
        }
    }
    var side = 0
    var lastChange = -6
    var shots = [Shot]()
    for i in stride(from: 0, to: rows.count, by: 2) {
        let window = scores[max(0,i-2)...min(rows.count-1,i+4)]
        let lead = window.reduce(0.0) { $0 + $1[1-side] - $1[side] } / Double(window.count)
        let change = i-lastChange >= 6 && lead > 0.15
        if change {
            side = 1-side
            lastChange = i
        }
        guard change || shots.isEmpty || Double(i)/5 - (shots.last?.time ?? 0) >= 0.799 else { continue }
        let positions = rows[max(0,i-2)...min(rows.count-1,i+2)].compactMap { $0[side]?.center }.sorted()
        var center = side == 0 ? 0.30 : 0.71
        if !change, let previous = shots.last { center = previous.center }
        if !positions.isEmpty { center = positions[positions.count/2] }
        shots.append(Shot(time: Double(i)/5, center: center, pan: !change && i > 0))
    }
    return shots
}
