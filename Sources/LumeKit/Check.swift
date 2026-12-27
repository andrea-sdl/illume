import AVFoundation
import CoreImage

public struct CheckReport: Encodable, Sendable {
    public struct Problem: Encodable, Sendable {
        /// Position in the recipe's layers, starting at zero.
        public let layer: Int?
        public let seconds: Double?
        public let message: String
    }
    public var ok: Bool { errors.isEmpty }
    public internal(set) var errors = [Problem]()
    public internal(set) var warnings = [Problem]()
    public internal(set) var seconds: Double?
    public internal(set) var width, height: Int?

    private enum CodingKeys: String, CodingKey { case ok, seconds, width, height, errors, warnings }
    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(ok, forKey: .ok)
        try values.encodeIfPresent(seconds, forKey: .seconds)
        try values.encodeIfPresent(width, forKey: .width)
        try values.encodeIfPresent(height, forKey: .height)
        try values.encode(errors, forKey: .errors)
        try values.encode(warnings, forKey: .warnings)
    }
    public var json: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }
}

/// Opens every file and prepares the timeline as an export would, then looks for
/// text a viewer would struggle to read. Graphics projects run only when allowed.
public func check(_ path: URL, scope: MediaScope? = nil, graphics access: GraphicsAccess = .denied) async throws -> CheckReport {
    var report = CheckReport()
    do {
        try scope?.validate(path)
        var recipe = try loadRecipe(path)
        try recipe.check()
        let root = path.deletingLastPathComponent()
        try scope?.validate(recipe, at: root)
        if !access.allowed {
            for (index, layer) in (recipe.layers ?? []).enumerated() where layer.enabled != false && layer.project != nil {
                recipe.layers?[index].enabled = false
                report.warnings.append(.init(layer: index, seconds: layer.start,
                                             message: "Not checked: \(layer.project ?? ""). Add --allow-projects to render it"))
            }
        }
        let timeline = try await prepare(recipe, root: root, scope: scope, graphics: access)
        report.seconds = (timeline.duration.seconds * 1000).rounded() / 1000
        if recipe.mode != .audio {
            report.width = Int(timeline.canvas.width)
            report.height = Int(timeline.canvas.height)
        }
        report.warnings += try textProblems(recipe, styles: loadStyles(recipe, root: root), canvas: timeline.canvas,
                                            duration: timeline.duration.seconds)
        report.warnings.sort { ($0.seconds ?? 0, $0.layer ?? 0) < ($1.seconds ?? 0, $1.layer ?? 0) }
    } catch is CancellationError {
        throw CancellationError()
    } catch {
        report.errors.append(.init(layer: nil, seconds: nil, message: String(describing: error)))
    }
    return report
}

private struct PlacedText {
    let index: Int
    let layer: Layer
    let text: String
    let start, end: Double
    let bounds: CGRect
    let animation: Animation?

    func bounds(at time: Double, in canvas: CGSize) -> CGRect {
        guard let animation else { return bounds }
        return bounds.applying(animation.pose(at: time - start).transform(in: canvas, around: bounds))
    }
    /// Faded out text cannot collide with anything.
    func visible(at time: Double, duration: Double) -> Bool {
        layer.alpha(time, duration) * (animation?.pose(at: time - start).opacity ?? 1) > 0.2
    }
}

func textProblems(_ recipe: Recipe, styles: [String: Look], canvas: CGSize, duration: Double) throws -> [CheckReport.Problem] {
    var problems = [CheckReport.Problem]()
    var texts = [PlacedText]()
    let shortSide = min(canvas.width, canvas.height)
    for (index, layer) in (recipe.layers ?? []).enumerated() where layer.enabled != false {
        let look = try layer.look(in: styles)
        guard look.kind == .text, let text = layer.text else { continue }
        let start = layer.start ?? 0, end = layer.end ?? duration
        let drawn = try drawText(layer, look, box: look.box(in: canvas, style: layer.style), canvas: canvas,
                                 color: color(look.color ?? "FFFFFF", alpha: look.opacity ?? 1))
        let animation = try layer.keyframes.map { try Animation($0, duration: end - start) }
        texts.append(PlacedText(index: index, layer: layer, text: text, start: start, end: end,
                                bounds: drawn.image.extent, animation: animation))
        func warn(_ message: String) {
            problems.append(.init(layer: index, seconds: start, message: message))
        }
        if start == 0, (layer.fade ?? 0) > 0 {
            warn("The fade hides this text on the first frame. For a thumbnail, use fadeOut alone")
        }
        let requested = (look.size ?? 0.06) * canvas.height
        if text.contains(where: \.isNewline) {
            warn("Text has a line break. Use one layer per line")
        } else if drawn.size < requested * 0.8 {
            warn("Text shrinks to \(Int((100 * drawn.size / requested).rounded()))% of its size to fit the box")
        }
        if drawn.size < shortSide * 0.026 {
            warn("Text is \(Int(drawn.size.rounded())) pixels high, too small to read on a phone")
        }
        let middle = texts[texts.count - 1].bounds(at: (start + end) / 2, in: canvas)
        if !CGRect(origin: .zero, size: canvas).insetBy(dx: -1, dy: -1).contains(middle) {
            warn("Text leaves the frame")
        }
    }
    return problems + briefTexts(texts) + collisions(texts, canvas: canvas, duration: duration)
}

/// Half a second to notice a line, then 0.3 seconds a word.
private func briefTexts(_ texts: [PlacedText]) -> [CheckReport.Problem] {
    var lines = [(first: PlacedText, end: Double)]()
    for text in texts.sorted(by: { $0.start < $1.start }) {
        // Captions repeat a line to highlight each word. Count it once.
        if let line = lines.lastIndex(where: { $0.first.text == text.text && $0.first.layer.style == text.layer.style &&
                                               text.start <= $0.end + 0.05 }) {
            lines[line].end = max(lines[line].end, text.end)
        } else {
            lines.append((text, text.end))
        }
    }
    return lines.compactMap { line in
        let words = line.first.text.split(whereSeparator: \.isWhitespace).count
        let needed = 0.5 + 0.3 * Double(words), shown = line.end - line.first.start
        guard shown < needed - 0.01 else { return nil }
        return .init(layer: line.first.index, seconds: line.first.start,
                     message: String(format: "Text shows for %.1f seconds. %d %@ about %.1f", shown, words, words == 1 ? "word needs" : "words need", needed))
    }
}

private func collisions(_ texts: [PlacedText], canvas: CGSize, duration: Double) -> [CheckReport.Problem] {
    var problems = [CheckReport.Problem]()
    let ordered = texts.sorted { $0.start < $1.start }
    for (position, first) in ordered.enumerated() {
        for second in ordered[(position + 1)...] {
            guard second.start < first.end else { break }
            // The same words twice are usually a shadow.
            if first.text == second.text { continue }
            let start = second.start, end = min(first.end, second.end)
            let steps = min(40, max(1, Int((end - start) / 0.1)))
            let hit = (0..<steps).map { start + (Double($0) + 0.5) * (end - start) / Double(steps) }.first { time in
                guard first.visible(at: time, duration: duration), second.visible(at: time, duration: duration) else { return false }
                let shared = first.bounds(at: time, in: canvas).intersection(second.bounds(at: time, in: canvas))
                // Line boxes include empty space above and below the letters.
                return !shared.isNull && shared.width > 2 && shared.height > 0.35 * min(first.bounds.height, second.bounds.height)
            }
            if let hit {
                problems.append(.init(layer: second.index, seconds: (hit * 100).rounded() / 100,
                                      message: "Text overlaps layer \(first.index)"))
            }
        }
    }
    return problems
}
