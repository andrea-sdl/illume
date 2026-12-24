import AppKit
import AVFoundation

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
        let generator = frameGenerator(maximum: CGFloat(max(width, height)))
        for (index, time) in times.enumerated() {
            try Task.checkCancellation()
            let image = try await generator.image(at: CMTime(seconds: time, preferredTimescale: 60000)).image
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
}
