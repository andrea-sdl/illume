import AVFoundation
import AppKit

struct OverlayEdit: Decodable {
    let index: Int?
    let layer: Layer?
    let remove: Bool?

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
    private let timeline: Timeline
    public var duration: Double { timeline.duration.seconds }

    public init(_ path: URL, scope: MediaScope? = nil, edit: String? = nil) async throws {
        try scope?.validate(path)
        var recipe: Recipe = try load(path)
        if let edit {
            let change = try JSONDecoder().decode(OverlayEdit.self, from: Data(edit.utf8))
            try change.apply(to: &recipe)
        }
        try recipe.check()
        try require(recipe.mode != .audio, "Preview requires video")
        let root = path.deletingLastPathComponent()
        try scope?.validate(recipe, at: root)
        timeline = try await prepare(recipe, root: root, scope: scope)
    }

    public func playerItem() -> AVPlayerItem {
        let item = AVPlayerItem(asset: timeline.asset)
        item.videoComposition = timeline.composition
        item.audioMix = timeline.mix
        return item
    }

    public func frames(start: Double, count: Int, step: Double,
                       emit: (Double, Data) throws -> Void) async throws {
        try require((1...300).contains(count) && start >= 0 && step > 0 && step.isFinite &&
                    start + Double(count - 1) * step < duration, "Invalid preview range")
        let generator = AVAssetImageGenerator(asset: timeline.asset)
        generator.videoComposition = timeline.composition
        generator.appliesPreferredTrackTransform = timeline.composition == nil
        generator.maximumSize = CGSize(width: 1280, height: 1280)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        for index in 0..<count {
            try Task.checkCancellation()
            let time = CMTime(seconds: start + Double(index) * step, preferredTimescale: 60000)
            let (image, actual) = try await generator.image(at: time)
            try autoreleasepool {
                let bitmap = NSBitmapImageRep(cgImage: image)
                guard let data = bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.88])
                else { throw Failure("Could not encode preview frame") }
                try emit(actual.seconds, data)
            }
        }
    }
}
