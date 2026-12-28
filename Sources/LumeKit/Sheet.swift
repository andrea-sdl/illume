import AppKit
import AVFoundation
import CoreGraphics
import CoreMedia
import CoreText
import CoreVideo
import Foundation

/// The moments worth looking at: both sides of every cut, the middle of every
/// clip and layer, and the end of every zoom.
func sheetTimes(clips: [Range<Double>], layers: [Range<Double>], zooms: [Double], frame: Double, limit: Int = 48) -> [Double] {
    guard let end = clips.last?.upperBound else { return [] }
    let cuts = clips.dropFirst().flatMap { [$0.lowerBound - frame, $0.lowerBound] }
    let middles = (clips + layers).map { ($0.lowerBound + $0.upperBound) / 2 }
    var times = [Double]()
    func add(_ candidates: [Double], apart: Double) {
        for time in candidates.map({ min(max(0, $0), end - frame) }).sorted() {
            if !times.contains(where: { abs($0 - time) < apart }) { times.append(time) }
        }
    }
    // Cuts come first, because their two sides are only a frame apart.
    add([0] + cuts, apart: frame / 2)
    add(zooms + [end], apart: frame * 3)
    add(middles, apart: 0.2)
    times.sort()
    guard times.count > limit else { return times }
    return (0..<limit).map { times[$0 * (times.count - 1) / (limit - 1)] }
}

struct SheetMetrics {
    var clusters = 0
    var readerFrames = 0
    var generatorFrames = 0
}

private struct SourceKey: Hashable, Sendable {
    let url: URL
    let trackID: CMPersistentTrackID
}

private struct GOPKey: Hashable, Sendable {
    let source: SourceKey
    let keyframe: CMTime
    /// The clip, unless the source can be read by itself.
    let segment: Int?
}

/// Pictures that one keyframe leads to.
private struct Cluster {
    let timeline: Timeline
    /// When each picture shows on `timeline`, and its places on the sheet.
    let pictures: [(time: CMTime, indices: [Int])]
}

private final class WorkCursor: @unchecked Sendable {
    private let lock = NSLock()
    private var position = 0
    private var count: Int

    init(count: Int) { self.count = count }

    func next() -> Int? {
        lock.lock()
        defer { lock.unlock() }
        guard position < count else { return nil }
        let current = position
        position += 1
        return current
    }

    func stop() { lock.withLock { count = 0 } }
}

/// Finds the decode timestamp of the sync sample (keyframe) governing `sourceTime`.
private func keyframe(for sourceTime: CMTime, in track: AVAssetTrack) -> CMTime? {
    guard let cursor = track.makeSampleCursor(presentationTimeStamp: sourceTime) else { return nil }
    var steps = 0
    while !cursor.currentSampleSyncInfo.sampleIsFullSync.boolValue && steps < 2000 {
        let deps = cursor.currentSampleDependencyInfo
        if deps.sampleIndicatesWhetherItDependsOnOthers.boolValue && !deps.sampleDependsOnOthers.boolValue {
            break
        }
        if cursor.stepInDecodeOrder(byCount: -1) == 0 { break }
        steps += 1
    }
    guard steps < 2000 else { return nil }
    let dts = cursor.decodeTimeStamp
    return dts.isValid ? dts : cursor.presentationTimeStamp
}

extension Preview {
    /// One JPEG with labeled frames from the whole recipe.
    public func sheet() async throws -> Data {
        let recipe = timeline.recipe
        let starts = timeline.segments.map(\.start.seconds)
        let clips = zip(starts, starts.dropFirst() + [duration]).map { $0..<max($0, $1) }
        let layers = (recipe.layers ?? []).filter { $0.enabled != false }.map { layer -> Range<Double> in
            let start = layer.start ?? 0
            return start..<max(start, layer.end ?? duration)
        }
        var zooms = timeline.segments.flatMap { segment in segment.zooms.map { segment.start.seconds + $0.time + $0.moveLength } }
        for layer in recipe.layers ?? [] where layer.enabled != false {
            zooms += (layer.zooms ?? []).map { (layer.start ?? 0) + $0.time + $0.moveLength }
        }
        let frame = timeline.composition?.frameDuration.seconds ?? 1.0 / 30
        let times = sheetTimes(clips: clips, layers: layers, zooms: zooms, frame: frame)
        try require(!times.isEmpty, "Nothing to show")

        let upright = timeline.canvas.height > timeline.canvas.width
        let columns = min(times.count, upright ? 8 : 4), gap = 8, label = 26
        let width = (1920 - gap * (columns + 1)) / (upright ? 8 : 4)
        let height = Int((Double(width) * timeline.canvas.height / timeline.canvas.width).rounded())
        let rows = (times.count + columns - 1) / columns
        let size = CGSize(width: gap + columns * (width + gap), height: gap + rows * (height + label + gap))
        guard let context = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { throw Failure("Cannot draw the sheet") }
        context.setFillColor(CGColor(gray: 0.12, alpha: 1))
        context.fill(CGRect(origin: .zero, size: size))
        context.interpolationQuality = .high

        let cmTimes = times.map { CMTime(seconds: $0, preferredTimescale: 60000) }
        let (images, _) = try await sheetImages(at: cmTimes, maximum: CGFloat(max(width, height)))
        for (index, (time, image)) in zip(times, images).enumerated() {
            try Task.checkCancellation()
            let x = gap + index % columns * (width + gap)
            let top = gap + index / columns * (height + label + gap)
            context.draw(image, in: CGRect(x: x, y: Int(size.height) - top - height, width: width, height: height))
            let text = NSAttributedString(string: String(format: "%.2f s", time), attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 17, weight: .medium), .foregroundColor: NSColor.white])
            context.textPosition = CGPoint(x: x + 2, y: Int(size.height) - top - height - 19)
            CTLineDraw(CTLineCreateWithAttributedString(text), context)
        }
        guard let sheet = context.makeImage(),
              let data = NSBitmapImageRep(cgImage: sheet).representation(using: .jpeg, properties: [.compressionFactor: 0.88])
        else { throw Failure("Could not encode the sheet") }
        return data
    }

    /// Decodes all sheet timestamps using GOP-clustered readers where they give the same pictures,
    /// with bounded concurrent `AVAssetImageGenerator` workers for all remaining frames and fallbacks.
    func sheetImages(at times: [CMTime], maximum: CGFloat) async throws -> (images: [CGImage], metrics: SheetMetrics) {
        var metrics = SheetMetrics()
        guard !times.isEmpty else { return ([], metrics) }
        if times.count == 1 {
            try Task.checkCancellation()
            let image = try await image(at: times[0], from: frameGenerator(maximum: maximum)).image
            metrics.generatorFrames = 1
            return ([image], metrics)
        }

        let workers = min(6, max(1, ProcessInfo.processInfo.activeProcessorCount))
        var results = [CGImage?](repeating: nil, count: times.count)

        // A reader decodes each GOP once. It gives the same pictures or none.
        if timeline.recipe.mode == .sdr, timeline.composition != nil {
            try await fillClusters(at: times, maximum: maximum, into: &results, metrics: &metrics)
        }

        // Image generators draw the rest: HDR, ProRes, held frames, short GOPs and anything the reader refuses.
        let remaining = results.indices.filter { results[$0] == nil }
        if !remaining.isEmpty {
            let cursor = WorkCursor(count: remaining.count)
            let workerCount = min(workers, remaining.count)
            try await withThrowingTaskGroup(of: [(Int, CGImage)].self) { group in
                for _ in 0..<workerCount {
                    group.addTask {
                        let generator = frameGenerator(maximum: maximum)
                        var local = [(Int, CGImage)]()
                        while let slot = cursor.next() {
                            try Task.checkCancellation()
                            let index = remaining[slot]
                            guard let image = try? await image(at: times[index], from: generator).image else {
                                cursor.stop()
                                break
                            }
                            local.append((index, image))
                        }
                        return local
                    }
                }
                for try await batch in group {
                    for (index, image) in batch {
                        results[index] = image
                        metrics.generatorFrames += 1
                    }
                }
            }
        }

        // Workers stop at a failure. Try again in order, so the earliest picture gives the error.
        var images = [CGImage]()
        for (result, time) in zip(results, times) {
            try Task.checkCancellation()
            if let result {
                images.append(result)
                continue
            }
            images.append(try await image(at: time, from: frameGenerator(maximum: maximum)).image)
        }
        return (images, metrics)
    }

    /// Whether clips without zooms look the same as their source by itself.
    private var showsSources: Bool {
        let recipe = timeline.recipe
        return recipe.layout == nil && recipe.lut == nil && recipe.stabilization == nil
            && (recipe.layers ?? []).allSatisfy { $0.enabled == false }
    }

    /// Only H.264 and HEVC benefit from reading a GOP once. ProRes is fast with image generators.
    private func interFrameTrack(_ key: SourceKey) async -> AVAssetTrack? {
        let asset = AVURLAsset(url: key.url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let track = try? await asset.loadTrack(withTrackID: key.trackID),
              let formats = try? await track.load(.formatDescriptions), !formats.isEmpty
        else { return nil }
        for format in formats {
            let codec = CMFormatDescriptionGetMediaSubType(format)
            let transfer = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_TransferFunction)
            guard codec == kCMVideoCodecType_H264 || codec == kCMVideoCodecType_HEVC, !isHDR(transfer as? String) else { return nil }
        }
        return track
    }

    /// A timeline with only this movie, where every picture is at its own time in the movie.
    private func sourceTimeline(_ movie: URL) async throws -> Timeline {
        let recipe: [String: Any] = ["mode": "sdr", "clips": [["file": movie.lastPathComponent]]]
        return try await prepare(JSONDecoder().decode(Recipe.self, from: JSONSerialization.data(withJSONObject: recipe)),
                                 root: movie.deletingLastPathComponent(), scope: nil, graphics: .denied, silent: true)
    }

    private func fillClusters(at times: [CMTime], maximum: CGFloat, into results: inout [CGImage?],
                              metrics: inout SheetMetrics) async throws {
        guard let mainTrack = timeline.asset.tracks(withMediaType: .video).first else { return }
        let segments = mainTrack.segments
        var tracks = [SourceKey: AVAssetTrack?]()
        var grouped = [GOPKey: [CMTime: [Int]]]()

        for (index, time) in times.enumerated() {
            try Task.checkCancellation()
            guard let place = segments.firstIndex(where: { !$0.isEmpty && $0.timeMapping.target.containsTime(time) }),
                  let url = segments[place].sourceURL else { continue }
            let target = segments[place].timeMapping.target, source = segments[place].timeMapping.source
            guard target.duration.seconds > 0 else { continue }
            let clip = timeline.segments.current(at: time)
            // Held frames and other speeds have no exact time in the source.
            let alone = showsSources && source.duration == target.duration && !clip.contain && clip.zooms.isEmpty
            let fraction = (time - target.start).seconds / target.duration.seconds
            let scaled = CMTime(seconds: fraction * source.duration.seconds, preferredTimescale: 60000)
            let sourceTime = source.start + (alone ? time - target.start : scaled)
            let key = SourceKey(url: url, trackID: segments[place].sourceTrackID)
            if tracks[key] == nil { tracks[key] = await interFrameTrack(key) }
            guard let track = tracks[key] ?? nil, let keyframe = keyframe(for: sourceTime, in: track) else { continue }
            let gop = GOPKey(source: key, keyframe: keyframe, segment: alone ? nil : place)
            let shown = alone ? sourceTime : time
            grouped[gop, default: [:]][shown, default: []].append(index)
        }

        // The reader decodes everything twice to notice damage, so it only wins with three pictures or more.
        var sources = [URL: Timeline]()
        var clusters = [Cluster]()
        for (key, group) in grouped where group.count >= 3 {
            let pictures = group.sorted { $0.key < $1.key }.map { (time: $0.key, indices: $0.value) }
            if key.segment != nil {
                clusters.append(Cluster(timeline: timeline, pictures: pictures))
                continue
            }
            let url = key.source.url
            if sources[url] == nil { sources[url] = try? await sourceTimeline(url) }
            try Task.checkCancellation()
            if let source = sources[url] { clusters.append(Cluster(timeline: source, pictures: pictures)) }
        }
        guard !clusters.isEmpty else { return }
        metrics.clusters = clusters.count

        let cursor = WorkCursor(count: clusters.count), work = clusters
        try await withThrowingTaskGroup(of: [(indices: [Int], image: CGImage, read: Bool)].self) { group in
            // They share one hardware decoder, so more than two readers use memory without saving time.
            for _ in 0..<min(2, work.count) {
                group.addTask {
                    let generator = frameGenerator(maximum: maximum)
                    var local = [(indices: [Int], image: CGImage, read: Bool)]()
                    while let slot = cursor.next() {
                        try Task.checkCancellation()
                        let pictures = work[slot].pictures
                        // Image generators draw what is left out here, and report what fails.
                        guard let first = try? await image(at: times[pictures[0].indices[0]], from: generator).image else {
                            cursor.stop()
                            break
                        }
                        local.append((pictures[0].indices, first, false))
                        guard let reader = try? await FrameReader(work[slot].timeline, at: pictures.map(\.time), like: first) else { continue }
                        defer { reader.cancel() }
                        for picture in pictures.dropFirst() {
                            guard let image = await reader.image(at: picture.time) else { break }
                            local.append((picture.indices, image, true))
                        }
                    }
                    return local
                }
            }
            for try await batch in group {
                for (indices, image, read) in batch {
                    for index in indices { results[index] = image }
                    if read { metrics.readerFrames += 1 } else { metrics.generatorFrames += 1 }
                }
            }
        }
        try Task.checkCancellation()
    }
}
