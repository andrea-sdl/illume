import AppKit
import AVFoundation
import CoreGraphics
import CoreMedia
import CoreText
import CoreVideo
import Foundation
import VideoToolbox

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
    var directClusters = 0
    var directFrames = 0
    var compositedClusters = 0
    var compositedFrames = 0
    var generatorFrames = 0
}

private struct SourceKey: Hashable, Sendable {
    let url: URL
    let trackID: CMPersistentTrackID
}

private struct GOPKey: Hashable, Sendable {
    let source: SourceKey
    let keyframeValue: CMTimeValue
    let keyframeTimescale: CMTimeScale
}

private struct DirectTarget: Sendable {
    let index: Int
    let timelineTime: CMTime
    let sourceTime: CMTime
    let samplePTS: CMTime
    let distanceFromKeyframe: Double
}

private struct DirectCluster: Sendable {
    let source: SourceKey
    let items: [DirectTarget]
}

private struct DirectOutputSpec: Sendable {
    let width: Int
    let height: Int
    let pixelFormat: OSType
}

private struct CompositionClusterKey: Hashable, Sendable {
    let segmentIndex: Int
    let gop: GOPKey
}

private struct CompositionCluster: Sendable {
    let indices: [Int]
    let times: [CMTime]
}

private final class WorkCursor: @unchecked Sendable {
    private let lock = NSLock()
    private var position = 0
    private let count: Int

    init(count: Int) { self.count = count }

    func next() -> Int? {
        lock.lock()
        defer { lock.unlock() }
        guard position < count else { return nil }
        let current = position
        position += 1
        return current
    }
}

/// Finds the decode timestamp of the sync sample (keyframe) governing `sourceTime`,
/// along with the presentation timestamp of the sample displayed at `sourceTime`.
private func sampleGOPInfo(for sourceTime: CMTime, in track: AVAssetTrack) -> (samplePTS: CMTime, keyframeDTS: CMTime)? {
    guard let cursor = track.makeSampleCursor(presentationTimeStamp: sourceTime) else { return nil }
    let samplePTS = cursor.presentationTimeStamp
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
    return (samplePTS, dts.isValid ? dts : cursor.presentationTimeStamp)
}

/// Compares two tile images as drawn into the sheet's sRGB context.
/// Accepts pixel-equivalent output (identical dimensions and color space, mean diff < 1.5/255,
/// and < 2% of channels differing by more than 8/255, accounting for 4:2:0 chroma resampling
/// through the 10-bit compositor round-trip).
private func tileImagesMatch(_ a: CGImage, _ b: CGImage) -> Bool {
    guard a.width == b.width, a.height == b.height, a.width > 0, a.height > 0 else { return false }
    if a.bytesPerRow == b.bytesPerRow && a.bitmapInfo == b.bitmapInfo && a.colorSpace == b.colorSpace
        && a.dataProvider?.data == b.dataProvider?.data {
        return true
    }
    guard a.colorSpace == b.colorSpace, let srgb = CGColorSpace(name: CGColorSpace.sRGB) else { return false }
    let width = a.width, height = a.height, bytesPerRow = width * 4, count = bytesPerRow * height
    func pixels(_ image: CGImage) -> [UInt8]? {
        var data = [UInt8](repeating: 0, count: count)
        guard let ctx = CGContext(data: &data, width: width, height: height, bitsPerComponent: 8,
                                  bytesPerRow: bytesPerRow, space: srgb,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return data
    }
    guard let pa = pixels(a), let pb = pixels(b) else { return false }
    var sumDiff = 0
    var largeDiffs = 0
    let channels = width * height * 3
    var index = 0
    while index < count {
        // Compare R, G, B (skip unused alpha byte at +3).
        for channel in 0..<3 {
            let diff = abs(Int(pa[index + channel]) - Int(pb[index + channel]))
            sumDiff += diff
            if diff > 8 { largeDiffs += 1 }
        }
        index += 4
    }
    let meanDiff = Double(sumDiff) / Double(channels)
    let largeFraction = Double(largeDiffs) / Double(channels)
    return meanDiff < 1.5 && largeFraction < 0.02
}

/// Reads all target timestamps sharing one GOP in a single forward pass over the source track.
/// Stops immediately after the last target and returns partial/empty results on any decode error
/// so the caller falls back to `AVAssetImageGenerator` (which surfaces decode errors accurately).
private func readDirectGOPCluster(_ cluster: DirectCluster, spec: DirectOutputSpec) async throws -> [(Int, CGImage)] {
    guard let first = cluster.items.first, let last = cluster.items.last else { return [] }
    try Task.checkCancellation()
    let asset = AVURLAsset(url: cluster.source.url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
    guard let track = try await asset.loadTrack(withTrackID: cluster.source.trackID) else { return [] }
    let reader = try AVAssetReader(asset: asset)
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
        kCVPixelBufferPixelFormatTypeKey as String: spec.pixelFormat,
        kCVPixelBufferWidthKey as String: spec.width,
        kCVPixelBufferHeightKey as String: spec.height
    ])
    output.alwaysCopiesSampleData = false
    guard reader.canAdd(output) else { return [] }
    reader.add(output)
    let rangeStart = min(first.samplePTS, first.sourceTime)
    let rangeEnd = CMTimeAdd(last.sourceTime, CMTime(value: 1, timescale: 2))
    reader.timeRange = CMTimeRange(start: rangeStart, end: rangeEnd)
    guard reader.startReading() else { return [] }
    defer { reader.cancelReading() }

    let items = cluster.items
    var decoded = [(Int, CGImage)]()
    decoded.reserveCapacity(items.count)
    var cursor = 0
    var currentBuffer: CVPixelBuffer?
    var currentPTS = CMTime.negativeInfinity
    var currentImage: CGImage?

    func imageForCurrent() -> CGImage? {
        if let currentImage { return currentImage }
        guard let currentBuffer else { return nil }
        var image: CGImage?
        guard VTCreateCGImageFromCVPixelBuffer(currentBuffer, options: nil, imageOut: &image) == noErr,
              let image else { return nil }
        currentImage = image
        return image
    }

    while cursor < items.count {
        try Task.checkCancellation()
        var nextBuffer: CVPixelBuffer?
        var nextPTS = CMTime.invalid
        let hasMore: Bool = autoreleasepool {
            guard let sample = output.copyNextSampleBuffer() else { return false }
            if let buffer = sample.imageBuffer {
                nextBuffer = buffer
                nextPTS = sample.presentationTimeStamp
            }
            return true
        }
        if !hasMore { break }
        guard let nextBuffer else { continue }
        while cursor < items.count && items[cursor].sourceTime < nextPTS {
            if let image = imageForCurrent() {
                decoded.append((items[cursor].index, image))
            }
            cursor += 1
        }
        if cursor >= items.count { break }
        currentBuffer = nextBuffer
        currentPTS = nextPTS
        currentImage = nil
    }

    // If the reader failed (e.g., damaged frame), discard this cluster so AVAssetImageGenerator throws the error.
    if reader.status == .failed { return [] }

    if reader.status == .completed {
        while cursor < items.count {
            if currentPTS <= items[cursor].sourceTime, let image = imageForCurrent() {
                decoded.append((items[cursor].index, image))
            }
            cursor += 1
        }
    }
    return decoded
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

    /// Decodes all sheet timestamps using GOP-clustered readers where safe and pixel-equivalent,
    /// with bounded concurrent `AVAssetImageGenerator` workers for all remaining frames and fallbacks.
    func sheetImages(at times: [CMTime], maximum: CGFloat) async throws -> (images: [CGImage], metrics: SheetMetrics) {
        var metrics = SheetMetrics()
        guard !times.isEmpty else { return ([], metrics) }
        if times.count == 1 {
            try Task.checkCancellation()
            let generator = frameGenerator(maximum: maximum)
            let image = try await withTaskCancellationHandler {
                try await generator.image(at: times[0]).image
            } onCancel: {
                generator.cancelAllCGImageGeneration()
            }
            metrics.generatorFrames = 1
            return ([image], metrics)
        }

        let workers = min(6, max(1, ProcessInfo.processInfo.activeProcessorCount))
        var results = [CGImage?](repeating: nil, count: times.count)

        // Path 1: Source-level GOP-clustered decoding for plain SDR/copy inter-frame clips.
        // Decodes each GOP once even across cuts from the same file, in parallel across GOPs.
        if canReadDirectSource() {
            try await fillDirectSourceClusters(at: times, maximum: maximum, workers: workers, into: &results, metrics: &metrics)
        } else if timeline.recipe.mode == .sdr, timeline.composition != nil {
            // Path 2: Composited SDR GOP-clustered FrameReader for segments with >= 3 frames in one GOP.
            try await fillCompositedClusters(at: times, maximum: maximum, workers: workers, into: &results, metrics: &metrics)
        }

        // Path 3: Bounded concurrent AVAssetImageGenerator workers for all remaining frames
        // (HDR, ProRes, held frames, short-GOP singletons, rotated clips, and any fallback).
        let remaining = results.indices.filter { results[$0] == nil }
        if !remaining.isEmpty {
            let cursor = WorkCursor(count: remaining.count)
            let workerCount = min(workers, remaining.count)
            try await withThrowingTaskGroup(of: [(Int, CGImage)].self) { group in
                for _ in 0..<workerCount {
                    group.addTask {
                        let generator = frameGenerator(maximum: maximum)
                        return try await withTaskCancellationHandler {
                            var local = [(Int, CGImage)]()
                            while let slot = cursor.next() {
                                try Task.checkCancellation()
                                let index = remaining[slot]
                                let image = try await generator.image(at: times[index]).image
                                local.append((index, image))
                            }
                            return local
                        } onCancel: {
                            generator.cancelAllCGImageGeneration()
                        }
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

        let images = try results.map { image in
            guard let image else { throw Failure("Could not decode sheet frame") }
            return image
        }
        return (images, metrics)
    }

    private func canReadDirectSource() -> Bool {
        let recipe = timeline.recipe
        guard recipe.mode == .sdr || recipe.mode == .copy,
              recipe.lut == nil, recipe.pqLUT == nil,
              recipe.stabilization == nil, recipe.layout == nil,
              (recipe.layers ?? []).allSatisfy({ $0.enabled == false }),
              let track = timeline.asset.tracks(withMediaType: .video).first,
              track.preferredTransform.isIdentity
        else { return false }
        return true
    }

    private func inspectInterFrameSource(_ key: SourceKey, requireIdentityAndCanvas: Bool) async -> AVAssetTrack? {
        let asset = AVURLAsset(url: key.url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let track = try? await asset.loadTrack(withTrackID: key.trackID),
              let (formats, transform, size, segments) = try? await track.load(.formatDescriptions, .preferredTransform, .naturalSize, .segments),
              !formats.isEmpty
        else { return nil }
        // Only H.264/HEVC benefit from GOP clustering; ProRes and other intra codecs are fast with image generators.
        let interFrame = formats.allSatisfy { format in
            let codec = CMFormatDescriptionGetMediaSubType(format)
            return codec == kCMVideoCodecType_H264 || codec == kCMVideoCodecType_HEVC
        }
        guard interFrame else { return nil }
        for format in formats {
            let transfer = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_TransferFunction)
            if isHDR(transfer as? String) { return nil }
        }
        if requireIdentityAndCanvas {
            guard transform.isIdentity, size == timeline.canvas else { return nil }
            // Skip sources with non-trivial edit lists (shifted start or multiple edit segments).
            guard segments.count == 1, let only = segments.first, !only.isEmpty,
                  only.timeMapping.source == only.timeMapping.target else { return nil }
        }
        return track
    }

    private func fillDirectSourceClusters(at times: [CMTime], maximum: CGFloat, workers: Int,
                                          into results: inout [CGImage?], metrics: inout SheetMetrics) async throws {
        guard let mainTrack = timeline.asset.tracks(withMediaType: .video).first else { return }
        let compSegments = mainTrack.segments.filter { !$0.isEmpty }
        guard !compSegments.isEmpty else { return }

        var sourceTracks = [SourceKey: AVAssetTrack?]()
        var grouped = [GOPKey: [DirectTarget]]()

        for (index, time) in times.enumerated() {
            try Task.checkCancellation()
            let segment = timeline.segments.current(at: time)
            guard case .movie(let orientation, let mapper) = segment.content,
                  orientation.isIdentity, mapper == nil, !segment.contain, segment.zooms.isEmpty
            else { continue }
            guard let compSeg = compSegments.first(where: { $0.timeMapping.target.containsTime(time) }),
                  let url = compSeg.sourceURL
            else { continue }
            let targetRange = compSeg.timeMapping.target
            let sourceRange = compSeg.timeMapping.source
            // Skip held frames and speed-changed clips.
            guard sourceRange.duration.seconds > 0.1,
                  abs(sourceRange.duration.seconds - targetRange.duration.seconds) < 0.001 else { continue }
            let sourceTime = CMTimeAdd(sourceRange.start, CMTimeSubtract(time, targetRange.start))
            let sourceKey = SourceKey(url: url, trackID: compSeg.sourceTrackID)

            let srcTrack: AVAssetTrack?
            if let cached = sourceTracks[sourceKey] {
                srcTrack = cached
            } else {
                let loaded = await inspectInterFrameSource(sourceKey, requireIdentityAndCanvas: true)
                sourceTracks[sourceKey] = loaded
                srcTrack = loaded
            }
            guard let srcTrack, let gop = sampleGOPInfo(for: sourceTime, in: srcTrack) else { continue }
            let gopKey = GOPKey(source: sourceKey, keyframeValue: gop.keyframeDTS.value, keyframeTimescale: gop.keyframeDTS.timescale)
            let distance = max(0, sourceTime.seconds - gop.keyframeDTS.seconds)
            grouped[gopKey, default: []].append(DirectTarget(
                index: index, timelineTime: time, sourceTime: sourceTime,
                samplePTS: gop.samplePTS, distanceFromKeyframe: distance
            ))
        }

        // Only clusters with >= 2 targets avoid redundant keyframe decodes.
        let candidateClusters = grouped.compactMap { (key, items) -> DirectCluster? in
            guard items.count >= 2 else { return nil }
            let sorted = items.sorted { $0.sourceTime < $1.sourceTime }
            return DirectCluster(source: key.source, items: sorted)
        }
        guard !candidateClusters.isEmpty else { return }

        // Verify one probe frame per source against AVAssetImageGenerator (picking the frame closest to a keyframe).
        var verifiedSpecs = [SourceKey: DirectOutputSpec]()
        let sourcesNeeded = Set(candidateClusters.map(\.source))
        for source in sourcesNeeded {
            try Task.checkCancellation()
            let probe = candidateClusters
                .filter { $0.source == source }
                .flatMap(\.items)
                .min { $0.distanceFromKeyframe < $1.distanceFromKeyframe }
            guard let probe else { continue }
            let generator = frameGenerator(maximum: maximum)
            let reference = try await withTaskCancellationHandler {
                try await generator.image(at: probe.timelineTime).image
            } onCancel: {
                generator.cancelAllCGImageGeneration()
            }
            results[probe.index] = reference
            metrics.generatorFrames += 1
            let spec = DirectOutputSpec(
                width: reference.width,
                height: reference.height,
                pixelFormat: reference.bitsPerComponent > 8 ? kCVPixelFormatType_64RGBAHalf : kCVPixelFormatType_32BGRA
            )
            let probeCluster = DirectCluster(source: source, items: [probe])
            do {
                if let decoded = try await readDirectGOPCluster(probeCluster, spec: spec).first?.1,
                   tileImagesMatch(decoded, reference) {
                    verifiedSpecs[source] = spec
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Reader probe failed; this source will fall back to AVAssetImageGenerator.
            }
        }

        let verifiedClusters = candidateClusters.compactMap { cluster -> (DirectCluster, DirectOutputSpec)? in
            guard let spec = verifiedSpecs[cluster.source] else { return nil }
            let remainingItems = cluster.items.filter { results[$0.index] == nil }
            guard !remainingItems.isEmpty else { return nil }
            return (DirectCluster(source: cluster.source, items: remainingItems), spec)
        }
        guard !verifiedClusters.isEmpty else { return }
        metrics.directClusters = verifiedClusters.count

        // Decode independent GOP clusters concurrently, bounded by `workers`.
        let cursor = WorkCursor(count: verifiedClusters.count)
        let workerCount = min(workers, verifiedClusters.count)
        try await withThrowingTaskGroup(of: [(Int, CGImage)].self) { group in
            for _ in 0..<workerCount {
                group.addTask {
                    var local = [(Int, CGImage)]()
                    while let slot = cursor.next() {
                        try Task.checkCancellation()
                        let (cluster, spec) = verifiedClusters[slot]
                        do {
                            let batch = try await readDirectGOPCluster(cluster, spec: spec)
                            local.append(contentsOf: batch)
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch {
                            // Fall back to AVAssetImageGenerator for this cluster.
                        }
                    }
                    return local
                }
            }
            for try await batch in group {
                for (index, image) in batch {
                    results[index] = image
                    metrics.directFrames += 1
                }
            }
        }
    }

    private func fillCompositedClusters(at times: [CMTime], maximum: CGFloat, workers: Int,
                                        into results: inout [CGImage?], metrics: inout SheetMetrics) async throws {
        guard let mainTrack = timeline.asset.tracks(withMediaType: .video).first else { return }
        // FrameReader refuses timelines containing any held segment.
        let allSegments = timeline.asset.tracks(withMediaType: .video).flatMap(\.segments)
        guard allSegments.allSatisfy({ $0.isEmpty || $0.timeMapping.source.duration.seconds > 0.1 }) else { return }
        let compSegments = mainTrack.segments

        var sourceTracks = [SourceKey: AVAssetTrack?]()
        var grouped = [CompositionClusterKey: [(Int, CMTime)]]()

        for (index, time) in times.enumerated() {
            try Task.checkCancellation()
            guard let segIndex = compSegments.firstIndex(where: { !$0.isEmpty && $0.timeMapping.target.containsTime(time) }) else { continue }
            let compSeg = compSegments[segIndex]
            guard let url = compSeg.sourceURL else { continue }
            let targetRange = compSeg.timeMapping.target
            let sourceRange = compSeg.timeMapping.source
            guard targetRange.duration.seconds > 0 else { continue }
            let fraction = CMTimeSubtract(time, targetRange.start).seconds / targetRange.duration.seconds
            let sourceTime = CMTimeAdd(sourceRange.start, CMTime(seconds: fraction * sourceRange.duration.seconds, preferredTimescale: 60000))
            let sourceKey = SourceKey(url: url, trackID: compSeg.sourceTrackID)

            let srcTrack: AVAssetTrack?
            if let cached = sourceTracks[sourceKey] {
                srcTrack = cached
            } else {
                let loaded = await inspectInterFrameSource(sourceKey, requireIdentityAndCanvas: false)
                sourceTracks[sourceKey] = loaded
                srcTrack = loaded
            }
            guard let srcTrack, let gop = sampleGOPInfo(for: sourceTime, in: srcTrack) else { continue }
            let gopKey = GOPKey(source: sourceKey, keyframeValue: gop.keyframeDTS.value, keyframeTimescale: gop.keyframeDTS.timescale)
            let clusterKey = CompositionClusterKey(segmentIndex: segIndex, gop: gopKey)
            grouped[clusterKey, default: []].append((index, time))
        }

        // FrameReader runs DecodeCheck alongside VideoCompositionOutput (2x decode), so it wins when >= 3 frames share a GOP in one segment.
        let clusters = grouped.values.compactMap { pairs -> CompositionCluster? in
            guard pairs.count >= 3 else { return nil }
            let sorted = pairs.sorted { $0.1 < $1.1 }
            return CompositionCluster(indices: sorted.map(\.0), times: sorted.map(\.1))
        }
        guard !clusters.isEmpty else { return }
        metrics.compositedClusters = clusters.count

        let cursor = WorkCursor(count: clusters.count)
        let workerCount = min(workers, clusters.count)
        try await withThrowingTaskGroup(of: [(Int, CGImage, Bool)].self) { group in
            for _ in 0..<workerCount {
                group.addTask {
                    let generator = frameGenerator(maximum: maximum)
                    return try await withTaskCancellationHandler {
                        var local = [(Int, CGImage, Bool)]()
                        while let slot = cursor.next() {
                            try Task.checkCancellation()
                            let cluster = clusters[slot]
                            let first = try await generator.image(at: cluster.times[0]).image
                            local.append((cluster.indices[0], first, false))
                            do {
                                let reader = try await FrameReader(timeline, at: cluster.times, like: first)
                                defer { reader.cancel() }
                                for pos in 1..<cluster.times.count {
                                    try Task.checkCancellation()
                                    guard let image = reader.image(at: cluster.times[pos]) else { break }
                                    local.append((cluster.indices[pos], image, true))
                                }
                            } catch is CancellationError {
                                throw CancellationError()
                            } catch {
                                // FrameReader refused or failed; remaining frames fall back to AVAssetImageGenerator.
                            }
                        }
                        return local
                    } onCancel: {
                        generator.cancelAllCGImageGeneration()
                    }
                }
            }
            for try await batch in group {
                for (index, image, fromReader) in batch {
                    results[index] = image
                    if fromReader { metrics.compositedFrames += 1 } else { metrics.generatorFrames += 1 }
                }
            }
        }
    }
}
