import Foundation

public struct Failure: Error, CustomStringConvertible {
    public let description: String
    public init(_ message: String) { description = message }
}
func require(_ ok: Bool, _ why: String) throws {
    if !ok { throw Failure(why) }
}
func load<T: Decodable>(_ url: URL) throws -> T {
    try JSONDecoder().decode(T.self, from: Data(contentsOf: url))
}
enum Mode: String, Decodable { case copy, audio, sdr, sdr2020, hlg, pq }
struct Clip: Codable {
    let file: String
    let start, end: Double?
    var soundtrack: String? = nil
    func bounds(_ seconds: Double) throws -> Range<Double> {
        let a = start ?? 0, b = end ?? seconds
        try require(a >= 0 && b <= seconds && b - a >= 0.0001, "Invalid cut in \(file)")
        return a..<b
    }
}
struct Look: Decodable {
    enum Kind: String, Decodable { case gradient, text, image, video }
    let kind: Kind
    let x, y, width, height, opacity, size: Double?
    enum Direction: String, Decodable { case bottom, right }
    let direction: Direction?
    let centered, outline: Bool?
    let font, color: String?

    static let fullFrame = Look(kind: .video, x: 0, y: 0, width: 1, height: 1, opacity: 1, size: nil,
                                direction: nil, centered: nil, outline: nil, font: nil, color: nil)
}
struct Layer: Decodable {
    var enabled: Bool? = nil
    let style: String?
    /// A HyperFrames or Remotion folder, and the composition to render from it.
    var project: String? = nil
    var composition: String? = nil
    /// Set by Illume after rendering `project`. Recipes cannot provide it.
    var rendered: URL? = nil
    let text, file, font: String?
    let highlight: Int?
    let keyframes: [Keyframe]?
    let sourceStart: Double?
    let audio: AudioSettings?
    let start: Double?
    var end: Double?
    let fade, fadeOut: Double?

    private enum CodingKeys: String, CodingKey {
        case enabled, style, project, composition, text, file, font, highlight, keyframes, sourceStart, audio
        case start, end, fade, fadeOut
    }

    func check() throws {
        try require(style != nil || project != nil, "Layers need a style")
        try require(project == nil || file == nil, "Use project or file, not both")
        guard let composition else { return }
        try require(project != nil, "composition requires project")
        // The value becomes a command argument and a file inside the project.
        try require(!composition.isEmpty && !composition.hasPrefix("-") && !composition.hasPrefix("/") &&
                    !composition.split(separator: "/").contains(".."), "Invalid composition: \(composition)")
    }

    func videoRange(duration: Double, available: Double) throws -> Range<Double> {
        let offset = sourceStart ?? 0
        let length = (end ?? duration) - (start ?? 0)
        try require(offset >= 0 && length > 0 && offset + length <= available + 0.000001,
                    "Video overlay exceeds source: \(project ?? file ?? "")")
        return offset..<(offset + length)
    }

    func alpha(_ time: Double, _ duration: Double) -> Double {
        let a = start ?? 0, b = end ?? duration
        guard time >= a && time < b else { return 0 }
        let entry = fade ?? 0
        let exit = fadeOut ?? entry
        var opacity = 1.0
        if entry > 0 { opacity = min(opacity, (time-a)/entry) }
        if exit > 0 { opacity = min(opacity, (b-time)/exit) }
        return opacity
    }
}
struct Recipe: Decodable {
    var mode: Mode
    enum Layout: String, Decodable { case landscape, reel }
    let layout: Layout?
    let focus, stabilization: String?
    let cropZoom: Double?
    let shots: [Shot]?
    let followSpeakers: Bool?
    let pqLUT: String?
    let convertSDR: Bool?

    func outputSize(_ source: CGSize) -> CGSize {
        switch layout {
        case .landscape: return CGSize(width: 1920, height: 1080)
        case .reel: return CGSize(width: 1080, height: 1920)
        case nil: return source
        }
    }

    let clips: [Clip]
    let audio: AudioSettings?
    let styles, lut: String?
    var layers: [Layer]?
    let fps: Int?
    func check() throws {
        try require(!clips.isEmpty, "Empty timeline")
        try require(mode != .copy || audio == nil, "Mixing requires rendering")
        if mode == .copy || mode == .audio {
            try require((layers ?? []).isEmpty && lut == nil && fps == nil && layout == nil && stabilization == nil, "Effects require rendering")
        }
        if stabilization != nil {
            try require(clips.count == 1 && (clips.first?.start ?? 0) == 0 && clips.first?.end == nil,
                        "Stabilization requires one complete source clip")
        }
        try require(focus == nil || layout == .reel, "Focus requires reel layout")
        if let cropZoom {
            try require(layout == .reel && stabilization == nil && (1...3).contains(cropZoom), "Invalid reel zoom")
        }
        if followSpeakers == true {
            try require(layout == .reel && shots == nil && focus == nil && stabilization == nil,
                        "Speaker tracking needs a reel without other tracking")
        }
        if let shots {
            try require(layout == .reel && focus == nil && shots.first?.time == 0, "Start reel shots at zero without focus")
            var last = -1.0
            for shot in shots {
                try require(shot.time > last && (0...1).contains(shot.center), "Invalid shot")
                last = shot.time
            }
        }
        try require(convertSDR != true || mode == .pq, "SDR conversion requires PQ output")
        try require(pqLUT == nil || mode == .sdr2020, "PQ LUT requires sdr2020")
        for layer in layers ?? [] { try layer.check() }
        if let fps { try require((1...120).contains(fps), "Invalid fps") }
        if mode != .sdr { try require(lut == nil, "Only linear SDR LUTs supported") }
    }
}

struct Cube {
    let n: Int
    let data: Data
    init(_ input: String) throws {
        var size = 0, values = [Float]()
        for line in input.split(whereSeparator: { $0.isNewline }) {
            let fields = line.prefix(while: { $0 != "#" }).split(whereSeparator: { $0.isWhitespace })
            guard let tag = fields.first else { continue }
            switch tag {
            case "TITLE": continue
            case "LUT_3D_SIZE":
                guard fields.count == 2, size == 0, let d = Int(fields[1]), (2...65).contains(d)
                else { throw Failure("Invalid LUT size") }
                size = d
            case "DOMAIN_MIN", "DOMAIN_MAX":
                let expected: Float = tag == "DOMAIN_MIN" ? 0 : 1
                try require(fields.count == 4 && fields.dropFirst().allSatisfy { Float($0) == expected }, "Unsupported LUT domain")
            default:
                try require(fields.count == 3 && values.count < 4*size*size*size, "Invalid LUT row")
                for field in fields {
                    guard let v = Float(field), v.isFinite else { throw Failure("Invalid LUT value") }
                    values.append(v)
                }
                values.append(1)
            }
        }
        try require(size > 0 && values.count == 4*size*size*size, "Incomplete LUT")
        n = size
        data = values.withUnsafeBytes { Data($0) }
    }
}

struct Shot: Decodable {
    let time, center: Double
    let pan: Bool?
}

extension Array where Element == Shot {
    func center(at seconds: Double) -> Double? {
        guard let i = lastIndex(where: { $0.time <= seconds }) else { return nil }
        let shot = self[i]
        guard i+1 < count, self[i+1].pan == true else { return shot.center }
        let next = self[i+1]
        return shot.center + (next.center-shot.center) * (seconds-shot.time)/(next.time-shot.time)
    }
}

struct FocusPath {
    let points: [Double]

    init(_ values: [Double]) throws {
        try require(!values.isEmpty && values.allSatisfy { (0...1).contains($0) }, "Invalid focus path")
        points = values
    }

    func center(at seconds: Double) -> Double {
        let position = min(max(0, seconds * 5), Double(points.count - 1))
        let index = Int(position)
        let next = min(index + 1, points.count - 1)
        return points[index] + (points[next] - points[index]) * (position - Double(index))
    }
}
