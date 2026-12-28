import AppKit
import AVFoundation
import CoreGraphics
import CoreMedia
import Foundation

struct OverlayEdit: Checked {
    let index: Int?
    let layer: Layer?
    let remove: Bool?

    enum CodingKeys: String, CodingKey, CaseIterable { case index, layer, remove }
    static let fields = Fields(CodingKeys.self, nested: ["layer": Layer.fields])

    func apply(to recipe: inout Recipe) throws {
        var layers = recipe.layers ?? []
        if let index {
            try require(layers.indices.contains(index), "Layer index out of range")
            if remove == true && layer == nil {
                layers.remove(at: index)
            } else if let layer, remove != true {
                layers[index] = layer
            } else {
                throw Failure("Specify a replacement layer or remove")
            }
        } else {
            guard let layer, remove != true else { throw Failure("Expected a layer to append") }
            layers.append(layer)
        }
        recipe.layers = layers
    }
}

/// Playback and frame sampling use the same timeline as export, without a writer.
public struct Preview {
    let timeline: Timeline
    public var duration: Double { timeline.duration.seconds }

    /// Graphics projects on the timeline.
    public let graphics: [PlacedGraphic]

    /// Set `showing` to the first and last second you need, to skip graphics projects outside them.
    /// Set `silent` when you only need pictures, to skip stretching, measuring and mixing the sound.
    public init(_ path: URL, scope: MediaScope? = nil, edit: String? = nil, graphics access: GraphicsAccess = .denied,
                showing times: (first: Double, last: Double)? = nil, silent: Bool = false) async throws {
        var recipe = try Self.recipe(path, scope: scope, edit: edit)
        try access.check(recipe)
        if let times { recipe.skipGraphics(before: times.first, after: times.last) }
        try require(recipe.mode != .audio, "Preview requires video")
        let root = path.deletingLastPathComponent()
        timeline = try await prepare(recipe, root: root, scope: scope, graphics: access, silent: silent)
        graphics = try PlacedGraphic.list(timeline.recipe, root: root, duration: timeline.duration.seconds)
    }

    private static func recipe(_ path: URL, scope: MediaScope?, edit: String?) throws -> Recipe {
        try scope?.validate(path)
        var recipe = try loadRecipe(path)
        if let edit {
            let change: OverlayEdit = try decodeChecked(Data(edit.utf8), from: "edit")
            try change.apply(to: &recipe)
        }
        try recipe.check()
        try scope?.validate(recipe, at: path.deletingLastPathComponent())
        return recipe
    }

    /// Changes when the recipe or one of its graphics projects does.
    public static func version(of path: URL, scope: MediaScope? = nil, edit: String? = nil) async throws -> String {
        try scope?.validate(path)
        let date = try FileManager.default.attributesOfItem(atPath: path.path)[.modificationDate] as? Date
        var parts = [String(date?.timeIntervalSince1970 ?? 0)]
        // An unfinished recipe has no readable projects. Its own date is enough.
        if let recipe = try? recipe(path, scope: scope, edit: edit) {
            let root = path.deletingLastPathComponent()
            var fingerprints = [URL: String]()
            for layer in recipe.layers ?? [] {
                guard let project = try? recipe.graphicsProject(layer, root: root) else { continue }
                // Read a shared project once, but keep one part per layer: its composition can
                // disappear from a folder that the fingerprint skips.
                let fingerprint = fingerprints[project.folder] ?? (try? project.fingerprint()) ?? ""
                fingerprints[project.folder] = fingerprint
                parts.append(fingerprint)
            }
        }
        return parts.joined(separator: " ")
    }

    /// Projects whose code the recipe runs.
    public static func projects(in path: URL) throws -> [String] {
        let recipe = try loadRecipe(path)
        return recipe.projects
    }

    public func playerItem() -> AVPlayerItem {
        let item = AVPlayerItem(asset: timeline.asset)
        item.videoComposition = timeline.composition
        item.audioMix = timeline.mix
        // Playback cannot wait for a picture to decode, so get them ready without delaying the player.
        let pictures = timeline.pictures
        Task.detached(priority: .userInitiated) {
            for picture in pictures { _ = picture.image }
        }
        return item
    }

    func frameGenerator(maximum: CGFloat) -> AVAssetImageGenerator {
        let generator = AVAssetImageGenerator(asset: timeline.asset)
        generator.videoComposition = timeline.composition
        generator.appliesPreferredTrackTransform = timeline.composition == nil
        generator.maximumSize = CGSize(width: maximum, height: maximum)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        return generator
    }

    /// The picture at this time. AVFoundation waits forever when it cannot reach the data, as with
    /// an incomplete movie or a disconnected disk, so look for that when a picture takes long.
    func image(at time: CMTime, from generator: AVAssetImageGenerator) async throws -> (image: CGImage, actualTime: CMTime) {
        let answer = FirstAnswer<Result<(image: CGImage, actualTime: CMTime), Error>>()
        let watch = Task {
            while true {
                try await Task.sleep(for: .seconds(3))
                do { try await checkMedia(at: time) } catch { answer.give(.failure(error)) }
            }
        }
        defer { watch.cancel() }
        return try await withTaskCancellationHandler {
            await withCheckedContinuation { waiting in
                answer.expect(waiting)
                generator.generateCGImageAsynchronously(for: time) { image, actual, error in
                    if let image {
                        answer.give(.success((image, actual)))
                    } else {
                        answer.give(.failure(error ?? Failure("Could not decode preview frame")))
                    }
                }
            }
        } onCancel: {
            generator.cancelAllCGImageGeneration()
            answer.give(.failure(CancellationError()))
        }.get()
    }

    /// Finds sources that are gone, or that end before their picture at this time.
    private func checkMedia(at time: CMTime) async throws {
        for segment in timeline.asset.tracks(withMediaType: .video).flatMap(\.segments) where !segment.isEmpty {
            let target = segment.timeMapping.target
            guard target.containsTime(time), let url = segment.sourceURL else { continue }
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int64
            guard let size else { throw Failure("Cannot read \(url.lastPathComponent)") }
            let moment = CMTimeMapTimeFromRangeToRange(time, fromRange: target, toRange: segment.timeMapping.source)
            let movie = AVURLAsset(url: url)
            guard let track = try? await movie.loadTrack(withTrackID: segment.sourceTrackID),
                  (try? await track.load(.isSelfContained)) == true,
                  let sample = track.makeSampleCursor(presentationTimeStamp: moment)?.currentSampleStorageRange else { continue }
            try require(sample.offset + sample.length <= size, "\(url.lastPathComponent) is incomplete")
        }
    }

    public func frames(start: Double, count: Int, step: Double,
                       emit: (Double, Data) throws -> Void) async throws {
        try require((1...300).contains(count) && start >= 0 && step > 0 && step.isFinite &&
                    start + Double(count - 1) * step < duration, "Invalid preview range")
        let times = (0..<count).map { CMTime(seconds: start + Double($0) * step, preferredTimescale: 60000) }
        if count == 1 {
            try Task.checkCancellation()
            let generator = frameGenerator(maximum: 1280)
            let (image, actual) = try await image(at: times[0], from: generator)
            let data = try autoreleasepool { try jpeg(image) }
            try emit(actual.seconds, data)
            return
        }

        var nextIndex = 0
        if await shouldUseFrameReader(at: times, step: step) {
            try Task.checkCancellation()
            let (first, actual) = try await image(at: times[0], from: frameGenerator(maximum: 1280))
            let firstData = try autoreleasepool { try jpeg(first) }
            try emit(actual.seconds, firstData)
            nextIndex = 1

            if let reader = try? await FrameReader(timeline, at: times, like: first) {
                defer { reader.cancel() }
                while nextIndex < times.count {
                    try Task.checkCancellation()
                    let time = times[nextIndex]
                    guard let image = await reader.image(at: time) else { break }
                    try emit(time.seconds, try autoreleasepool { try jpeg(image) })
                    nextIndex += 1
                }
            }
        }

        if nextIndex < times.count {
            try await streamWithGenerators(times: Array(times[nextIndex...]), emit: emit)
        }
    }

    /// Whether single-pass `FrameReader` is expected to beat parallel `AVAssetImageGenerator`.
    func shouldUseFrameReader(at times: [CMTime], step: Double) async -> Bool {
        guard times.count > 3,
              step <= 2.0,
              timeline.recipe.mode == .sdr,
              let composition = timeline.composition,
              let first = times.first,
              let last = times.last
        else { return false }

        let videoTracks = timeline.asset.tracks(withMediaType: .video)
        guard !videoTracks.isEmpty else { return false }

        let end = frameReaderEnd(for: last, duration: timeline.duration)
        if hasHeldSegment(in: timeline.asset, from: first, to: end) { return false }

        let allFormats = videoTracks.flatMap(\.formatDescriptions)
        guard !allFormats.isEmpty else { return false }
        for format in allFormats {
            let transfer = CMFormatDescriptionGetExtension(format as! CMFormatDescription,
                                                           extensionKey: kCMFormatDescriptionExtension_TransferFunction)
            if isHDR(transfer as? String) { return false }
        }

        if step <= 0.25 { return true }

        // For wider steps (0.25 < step <= 2.0), skip all-intra codecs (e.g. ProRes) and use
        // FrameReader only when requested frames share GOPs (sparse keyframes).
        let allInterFrame = allFormats.allSatisfy {
            isInterFrameCodec(CMFormatDescriptionGetMediaSubType($0 as! CMFormatDescription))
        }
        let anyInterFrame = allInterFrame || allFormats.contains {
            isInterFrameCodec(CMFormatDescriptionGetMediaSubType($0 as! CMFormatDescription))
        }
        guard anyInterFrame else { return false }

        var sourceTracks = [StreamSourceKey: AVAssetTrack?]()
        func loadSourceTrack(_ key: StreamSourceKey) async -> AVAssetTrack? {
            if let cached = sourceTracks[key] { return cached }
            let asset = AVURLAsset(url: key.url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            let track = try? await asset.loadTrack(withTrackID: key.trackID)
            sourceTracks[key] = track
            return track
        }

        if !allInterFrame {
            for track in videoTracks {
                for segment in track.segments where !segment.isEmpty {
                    let target = segment.timeMapping.target
                    guard target.start < end && target.end > first, let url = segment.sourceURL else { continue }
                    guard let srcTrack = await loadSourceTrack(StreamSourceKey(url: url, trackID: segment.sourceTrackID)),
                          let formats = try? await srcTrack.load(.formatDescriptions),
                          !formats.isEmpty,
                          formats.allSatisfy({ isInterFrameCodec(CMFormatDescriptionGetMediaSubType($0)) })
                    else { return false }
                }
            }
        }

        // For wider steps (0.25 < step <= 2.0), use FrameReader when requested frames share GOPs
        // (e.g., sparse keyframes where multiple requested frames sit inside the same GOP).
        let mainTrackID = (composition.instructions.first as? FrameInstruction)?.trackID
        let mainTrack = mainTrackID.flatMap { timeline.asset.track(withTrackID: $0) } ?? videoTracks.first
        guard let mainTrack else { return false }
        let compSegments = mainTrack.segments

        var segmentIndex = 0
        var inspected = 0
        var clusters = [StreamGOPKey: Int]()
        var previousBySource = [StreamSourceKey: (sampleDTS: CMTime, keyframeDTS: CMTime)]()

        for time in times {
            if Task.isCancelled { return false }
            while segmentIndex < compSegments.count && compSegments[segmentIndex].timeMapping.target.end <= time {
                segmentIndex += 1
            }
            guard segmentIndex < compSegments.count else { break }
            let compSeg = compSegments[segmentIndex]
            guard !compSeg.isEmpty,
                  compSeg.timeMapping.target.containsTime(time),
                  let url = compSeg.sourceURL
            else { continue }

            let targetRange = compSeg.timeMapping.target
            let sourceRange = compSeg.timeMapping.source
            guard targetRange.duration.seconds > 0 else { continue }
            let fraction = CMTimeSubtract(time, targetRange.start).seconds / targetRange.duration.seconds
            let sourceTime = CMTimeAdd(sourceRange.start, CMTime(seconds: fraction * sourceRange.duration.seconds, preferredTimescale: 60000))
            let sourceKey = StreamSourceKey(url: url, trackID: compSeg.sourceTrackID)
            guard let srcTrack = await loadSourceTrack(sourceKey),
                  let gop = streamGOPKeyframe(for: sourceTime, in: srcTrack, previous: previousBySource[sourceKey])
            else { continue }
            previousBySource[sourceKey] = gop
            let key = StreamGOPKey(segmentIndex: segmentIndex, source: sourceKey,
                                   keyframeValue: gop.keyframeDTS.value, keyframeTimescale: gop.keyframeDTS.timescale)
            clusters[key, default: 0] += 1
            inspected += 1
        }

        guard inspected >= 4, !clusters.isEmpty else { return false }
        return Double(inspected) / Double(clusters.count) > 2.0
    }

    private func streamWithGenerators(times: [CMTime],
                                      emit: (Double, Data) throws -> Void) async throws {
        guard !times.isEmpty else { return }
        if times.count == 1 {
            try Task.checkCancellation()
            let generator = frameGenerator(maximum: 1280)
            let (image, actual) = try await image(at: times[0], from: generator)
            let data = try autoreleasepool { try jpeg(image) }
            try emit(actual.seconds, data)
            return
        }

        let workers = min(6, max(1, ProcessInfo.processInfo.activeProcessorCount))
        let workerCount = min(workers, times.count)
        let window = workers * 2
        let dispatch = FrameDispatch(count: times.count, window: window)
        let (stream, continuation) = AsyncStream<(Int, Result<DecodedFrame, Error>)>.makeStream()

        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                defer { continuation.finish() }
                await withTaskGroup(of: Void.self) { pool in
                    for _ in 0..<workerCount {
                        pool.addTask {
                            let generator = frameGenerator(maximum: 1280)
                            while let index = await dispatch.next() {
                                if Task.isCancelled { break }
                                let outcome: Result<DecodedFrame, Error>
                                do {
                                    let (image, actual) = try await image(at: times[index], from: generator)
                                    let data = try autoreleasepool { try jpeg(image) }
                                    outcome = .success(DecodedFrame(time: actual, data: data))
                                } catch {
                                    outcome = .failure(error)
                                }
                                continuation.yield((index, outcome))
                                if case .failure = outcome {
                                    await dispatch.stop(after: index)
                                }
                            }
                        }
                    }
                }
            }

            var ready = [Int: Result<DecodedFrame, Error>]()
            var nextEmit = 0
            do {
                for await (index, outcome) in stream {
                    ready[index] = outcome
                    while let current = ready.removeValue(forKey: nextEmit) {
                        try Task.checkCancellation()
                        switch current {
                        case .success(let frame):
                            try emit(frame.time.seconds, frame.data)
                        case .failure(let error):
                            await dispatch.stop()
                            group.cancelAll()
                            throw error
                        }
                        nextEmit += 1
                        if nextEmit == times.count {
                            await dispatch.stop()
                            group.cancelAll()
                            return
                        }
                        await dispatch.allowUpTo(nextEmit + window)
                    }
                    try Task.checkCancellation()
                }
                if nextEmit < times.count {
                    try Task.checkCancellation()
                    throw Failure("Could not decode preview frame")
                }
            } catch {
                await dispatch.stop()
                group.cancelAll()
                throw error
            }
        }
    }
}

private struct StreamSourceKey: Hashable {
    let url: URL
    let trackID: CMPersistentTrackID
}

private struct StreamGOPKey: Hashable {
    let segmentIndex: Int
    let source: StreamSourceKey
    let keyframeValue: CMTimeValue
    let keyframeTimescale: CMTimeScale
}

private struct DecodedFrame: Sendable {
    let time: CMTime
    let data: Data
}

private func isInterFrameCodec(_ codec: FourCharCode) -> Bool {
    codec == kCMVideoCodecType_H264 || codec == kCMVideoCodecType_HEVC
}

/// Finds the decode timestamp of the sync sample (keyframe) governing `sourceTime`.
/// Reuses `previous` when stepping back to `previous.sampleDTS` finds no sync sample.
private func streamGOPKeyframe(for sourceTime: CMTime, in track: AVAssetTrack,
                               previous: (sampleDTS: CMTime, keyframeDTS: CMTime)? = nil) -> (sampleDTS: CMTime, keyframeDTS: CMTime)? {
    guard let cursor = track.makeSampleCursor(presentationTimeStamp: sourceTime) else { return nil }
    let rawDTS = cursor.decodeTimeStamp
    let sampleDTS = rawDTS.isValid ? rawDTS : cursor.presentationTimeStamp
    let canReuse = previous.map { sampleDTS >= $0.sampleDTS } ?? false
    var steps = 0
    while !cursor.currentSampleSyncInfo.sampleIsFullSync.boolValue && steps < 2000 {
        let deps = cursor.currentSampleDependencyInfo
        if deps.sampleIndicatesWhetherItDependsOnOthers.boolValue && !deps.sampleDependsOnOthers.boolValue {
            break
        }
        if canReuse, let previous {
            let curDTS = cursor.decodeTimeStamp.isValid ? cursor.decodeTimeStamp : cursor.presentationTimeStamp
            if curDTS <= previous.sampleDTS {
                return (sampleDTS, previous.keyframeDTS)
            }
        }
        if cursor.stepInDecodeOrder(byCount: -1) == 0 { break }
        steps += 1
    }
    guard steps < 2000 else { return nil }
    let kfRaw = cursor.decodeTimeStamp
    let keyframeDTS = kfRaw.isValid ? kfRaw : cursor.presentationTimeStamp
    return (sampleDTS, keyframeDTS)
}

private actor FrameDispatch {
    private var nextIndex = 0
    private var endIndex: Int
    private var limitIndex: Int
    private var waiters = [CheckedContinuation<Int?, Never>]()
    private var stopped = false

    init(count: Int, window: Int) {
        self.endIndex = count
        self.limitIndex = min(count, window)
    }

    func next() async -> Int? {
        if stopped || nextIndex >= endIndex { return nil }
        if nextIndex < limitIndex {
            let index = nextIndex
            nextIndex += 1
            return index
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if stopped || nextIndex >= endIndex {
                    continuation.resume(returning: nil)
                } else if nextIndex < limitIndex {
                    let index = nextIndex
                    nextIndex += 1
                    continuation.resume(returning: index)
                } else {
                    waiters.append(continuation)
                }
            }
        } onCancel: {
            Task { await self.stop() }
        }
    }

    func allowUpTo(_ newLimit: Int) {
        guard !stopped else { return }
        let clamped = min(endIndex, newLimit)
        guard clamped > limitIndex else { return }
        limitIndex = clamped
        drainWaiters()
    }

    func stop(after index: Int? = nil) {
        if let index {
            endIndex = min(endIndex, index)
            limitIndex = min(limitIndex, endIndex)
            if nextIndex >= endIndex {
                resumeAllWaitersWithNil()
            }
            return
        }
        stopped = true
        resumeAllWaitersWithNil()
    }

    private func drainWaiters() {
        while !waiters.isEmpty && nextIndex < limitIndex {
            let continuation = waiters.removeFirst()
            let index = nextIndex
            nextIndex += 1
            continuation.resume(returning: index)
        }
        if nextIndex >= endIndex {
            resumeAllWaitersWithNil()
        }
    }

    private func resumeAllWaitersWithNil() {
        let pending = waiters
        waiters.removeAll()
        for continuation in pending {
            continuation.resume(returning: nil)
        }
    }
}

func jpeg(_ image: CGImage) throws -> Data {
    let bitmap = NSBitmapImageRep(cgImage: image)
    guard let data = bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.88])
    else { throw Failure("Could not encode preview frame") }
    return data
}
