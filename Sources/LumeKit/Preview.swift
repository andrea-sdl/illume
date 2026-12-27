import AVFoundation
import AppKit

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

    public func frames(start: Double, count: Int, step: Double,
                       emit: (Double, Data) throws -> Void) async throws {
        try require((1...300).contains(count) && start >= 0 && step > 0 && step.isFinite &&
                    start + Double(count - 1) * step < duration, "Invalid preview range")
        let times = (0..<count).map { CMTime(seconds: start + Double($0) * step, preferredTimescale: 60000) }
        func write(_ image: CGImage, at time: CMTime) throws {
            try emit(time.seconds, jpeg(image))
        }
        var generator = frameGenerator(maximum: 1280)
        func sample(_ time: CMTime) async throws -> CGImage {
            try Task.checkCancellation()
            let (image, actual) = try await generator.image(at: time)
            try autoreleasepool { try write(image, at: actual) }
            return image
        }
        let first = try await sample(times[0])
        var reader: FrameReader?
        // A few frames, or frames further apart, can be as fast to find one by one.
        if count > 3 && step <= 0.25 {
            // Let go of the decoded frames of the first generator before the reader needs its own.
            generator = frameGenerator(maximum: 1280)
            reader = try? await FrameReader(timeline, at: times, like: first)
        }
        defer { reader?.cancel() }
        for time in times.dropFirst() {
            try Task.checkCancellation()
            let written = try autoreleasepool {
                guard let image = reader?.image(at: time) else { return false }
                try write(image, at: time)
                return true
            }
            if !written { _ = try await sample(time) }
        }
    }
}

func jpeg(_ image: CGImage) throws -> Data {
    let bitmap = NSBitmapImageRep(cgImage: image)
    guard let data = bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.88])
    else { throw Failure("Could not encode preview frame") }
    return data
}
