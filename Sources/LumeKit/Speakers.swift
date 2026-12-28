import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox
import Vision

struct SpeakerSample {
    let center, opening: Double
}

@Sendable private func detect(_ image: CGImage) throws -> [SpeakerSample?] {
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
    let count = Int(ceil(duration * 5))
    if let rows = try await readFrames(asset, count: count, like: generator, analyze: detect) { return try speakerShots(rows) }
    let rows = try await generateFrames(asset, count: count, like: generator, analyze: detect)
    return try speakerShots(rows)
}

private final class FrameCursor: @unchecked Sendable {
    private let lock = NSLock()
    private var nextIndex = 0
    private let count: Int
    private let chunk: Int

    init(count: Int, chunk: Int) {
        self.count = count
        self.chunk = max(1, chunk)
    }

    func nextRange() -> Range<Int>? {
        lock.lock()
        defer { lock.unlock() }
        guard nextIndex < count else { return nil }
        let start = nextIndex
        nextIndex = min(count, start + chunk)
        return start..<nextIndex
    }
}

/// Generates and analyzes one picture per fifth of a second using bounded worker concurrency.
/// Results are placed at their exact timeline index so output order matches serial generation.
func generateFrames<Row: Sendable>(_ asset: AVAsset, count: Int, like generator: AVAssetImageGenerator,
                                   analyze: @escaping @Sendable (CGImage) throws -> Row) async throws -> [Row] {
    guard count > 0 else { return [] }
    let appliesTransform = generator.appliesPreferredTrackTransform
    let maximumSize = generator.maximumSize
    let toleranceBefore = generator.requestedTimeToleranceBefore
    let toleranceAfter = generator.requestedTimeToleranceAfter
    let workerCount = min(count, min(6, max(1, ProcessInfo.processInfo.activeProcessorCount)))
    let cursor = FrameCursor(count: count, chunk: min(8, count / (workerCount * 2)))
    return try await withThrowingTaskGroup(of: [(Int, Row)].self) { group in
        for _ in 0..<workerCount {
            group.addTask {
                let worker = AVAssetImageGenerator(asset: asset)
                worker.appliesPreferredTrackTransform = appliesTransform
                worker.maximumSize = maximumSize
                worker.requestedTimeToleranceBefore = toleranceBefore
                worker.requestedTimeToleranceAfter = toleranceAfter
                return try await withTaskCancellationHandler {
                    var local = [(Int, Row)]()
                    while let range = cursor.nextRange() {
                        for index in range {
                            try Task.checkCancellation()
                            let row: Row
                            do {
                                let frame = try await worker.image(at: CMTime(value: Int64(index), timescale: 5))
                                try Task.checkCancellation()
                                row = try analyze(frame.image)
                            } catch {
                                try Task.checkCancellation()
                                throw error
                            }
                            local.append((index, row))
                        }
                    }
                    return local
                } onCancel: {
                    worker.cancelAllCGImageGeneration()
                }
            }
        }
        var rows = [Row?](repeating: nil, count: count)
        for try await batch in group {
            for (index, row) in batch { rows[index] = row }
        }
        return rows.compactMap { $0 }
    }
}

/// Analyzes the picture at every fifth of a second in one pass over the timeline. For each picture,
/// the generator decodes again from the keyframe before it, which takes most of its time.
/// Returns nil when the pictures could differ from the generator's.
func readFrames<Row: Sendable>(_ asset: AVAsset, count: Int, like generator: AVAssetImageGenerator,
                               analyze: @escaping @Sendable (CGImage) throws -> Row) async throws -> [Row]? {
    guard count > 0 else { return [] }
    guard let track = try await asset.loadTracks(withMediaType: .video).first as? AVCompositionTrack,
          track.preferredTransform.isIdentity else { return nil }
    // Every ProRes picture is a keyframe, so one pass gains little, and its decoder reads
    // hundreds of megabytes ahead.
    let codecs = track.formatDescriptions.map { CMFormatDescriptionGetMediaSubType($0 as! CMFormatDescription) }
    guard codecs.allSatisfy({ $0 == kCMVideoCodecType_H264 || $0 == kCMVideoCodecType_HEVC }) else { return nil }
    // Compare two pictures from each movie, as size and color can change between movies.
    // The first finds a difference early, and the second helps when a movie starts black.
    // Probe with zero tolerance so the generator returns the exact frame at `step / 5`
    // rather than snapping to a nearby keyframe on 24/29.97 fps clips.
    let probe = AVAssetImageGenerator(asset: asset)
    probe.appliesPreferredTrackTransform = generator.appliesPreferredTrackTransform
    probe.maximumSize = generator.maximumSize
    probe.requestedTimeToleranceBefore = .zero
    probe.requestedTimeToleranceAfter = .zero
    var samples = [Int: CGImage]()
    var model: CGImage?
    var seen = Set<String>()
    for segment in track.segments where !segment.isEmpty {
        let shown = segment.timeMapping.target
        let steps = [shown.start.seconds, shown.start.seconds + shown.duration.seconds / 2].map { Int(ceil($0 * 5)) }
            .filter { $0 < count && shown.containsTime(CMTime(value: Int64($0), timescale: 5)) }
        guard !steps.isEmpty, seen.insert("\(segment.sourceURL?.path ?? "") \(segment.sourceTrackID)").inserted else { continue }
        for step in steps where samples[step] == nil {
            try Task.checkCancellation()
            let image: CGImage? = await withTaskCancellationHandler {
                try? await probe.image(at: CMTime(value: Int64(step), timescale: 5)).image
            } onCancel: {
                probe.cancelAllCGImageGeneration()
            }
            try Task.checkCancellation()
            guard let image else { return nil }
            if let model {
                guard image.width == model.width, image.height == model.height,
                      image.bitsPerComponent == model.bitsPerComponent,
                      image.bitmapInfo == model.bitmapInfo else { return nil }
            } else {
                model = image
            }
            samples[step] = image
        }
    }
    guard let model, let reader = try? AVAssetReader(asset: asset) else { return nil }
    // The generator keeps the precision of movies with more than 8 bits.
    let format = model.bitsPerComponent == 16 ? kCVPixelFormatType_64RGBAHalf : kCVPixelFormatType_32BGRA
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
        kCVPixelBufferPixelFormatTypeKey as String: format,
        kCVPixelBufferWidthKey as String: model.width, kCVPixelBufferHeightKey as String: model.height])
    output.alwaysCopiesSampleData = false
    guard reader.canAdd(output) else { return nil }
    reader.add(output)
    guard reader.startReading() else { return nil }
    defer { reader.cancelReading() }

    return try await withThrowingTaskGroup(of: (Range<Int>, Row).self) { group in
        var rows = [Row?](repeating: nil, count: count)
        var step = 0
        var inFlight = 0
        var current: CVPixelBuffer?
        while step < count {
            try Task.checkCancellation()
            let next = output.copyNextSampleBuffer()
            if next == nil, reader.status != .completed { return nil }
            if let next, next.imageBuffer == nil { continue }
            let start = step
            var image: CGImage?
            // Each picture stays until the next one starts.
            while step < count, next.map({ CMTime(value: Int64(step), timescale: 5) < $0.presentationTimeStamp }) ?? true {
                if image == nil {
                    guard let current, VTCreateCGImageFromCVPixelBuffer(current, options: nil, imageOut: &image) == noErr,
                          image != nil else { return nil }
                }
                if let sample = samples[step], !samePicture(image!, sample) { return nil }
                step += 1
            }
            if let image {
                let span = start..<step
                // A few at a time, so that waiting pictures do not fill the memory.
                if inFlight >= 4, let (done, row) = try await group.next() {
                    inFlight -= 1
                    for index in done { rows[index] = row }
                }
                group.addTask {
                    try Task.checkCancellation()
                    return (span, try analyze(image))
                }
                inFlight += 1
            }
            current = next?.imageBuffer
        }
        for try await (done, row) in group {
            for index in done { rows[index] = row }
        }
        return rows.compactMap { $0 }
    }
}

private func samePicture(_ a: CGImage, _ b: CGImage) -> Bool {
    a.width == b.width && a.height == b.height && a.bytesPerRow == b.bytesPerRow && a.bitmapInfo == b.bitmapInfo
        && a.colorSpace == b.colorSpace && a.dataProvider?.data == b.dataProvider?.data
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
