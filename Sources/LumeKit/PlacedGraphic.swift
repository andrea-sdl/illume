import CoreGraphics
import Foundation

/// The graphic a review note points at.
public struct GraphicReference: Codable, Equatable, Sendable {
    /// Position in the recipe's layers, starting at zero.
    public let layer: Int
    public let project: String
    public let composition: String?
    /// Time inside the graphic, not the movie.
    public let seconds: Double
}

public struct PlacedGraphic: Sendable {
    let layer: Int
    let project: String
    let composition: String?
    let start, end, sourceStart: Double
    var speed = 1.0, hold = 0.0
    /// Fractions of the frame, measured from the top left. Missing when the graphic moves.
    let box: CGRect?

    static func list(_ recipe: Recipe, root: URL, duration: Double) throws -> [PlacedGraphic] {
        let styles = try loadStyles(recipe, root: root)
        return try (recipe.layers ?? []).enumerated().compactMap { index, layer in
            guard layer.enabled != false, let project = layer.project else { return nil }
            let look = try layer.look(in: styles)
            let x = look.x ?? 0, y = look.y ?? 0
            let width = look.width ?? (1 - x), height = look.height ?? (1 - y)
            let box = CGRect(x: x, y: 1 - y - height, width: width, height: height)
            return PlacedGraphic(layer: index, project: project, composition: layer.composition,
                                 start: layer.start ?? 0, end: layer.end ?? duration, sourceStart: layer.sourceStart ?? 0,
                                 speed: layer.speed ?? 1, hold: layer.hold ?? 0,
                                 box: layer.keyframes == nil && layer.zooms == nil ? box : nil)
        }
    }
}

extension [PlacedGraphic] {
    /// Graphics visible at a time or during a range. A drawing keeps the ones under it.
    public func visible(from start: Double, to end: Double? = nil, drawing: CGRect? = nil) -> [GraphicReference] {
        filter { graphic in
            guard graphic.start <= (end ?? start), start < graphic.end else { return false }
            guard let drawing, let box = graphic.box else { return true }
            // A straight stroke has no area, which intersects() treats as empty.
            return box.intersects(drawing.insetBy(dx: -0.001, dy: -0.001))
        }.map { graphic in
            let played = Swift.min(Swift.max(0, start - graphic.start), graphic.end - graphic.start - graphic.hold)
            let time = played * graphic.speed + graphic.sourceStart
            return GraphicReference(layer: graphic.layer, project: graphic.project, composition: graphic.composition,
                                    seconds: (time * 1000).rounded() / 1000)
        }
    }
}
