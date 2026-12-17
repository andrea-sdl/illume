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
enum Mode: String, Decodable { case copy, audio, sdr, hlg, pq }
struct Clip: Decodable {
    let file: String
    let start, end: Double?
    func bounds(_ seconds: Double) throws -> Range<Double> {
        let a = start ?? 0, b = end ?? seconds
        try require(a >= 0 && b <= seconds && b - a >= 0.0001, "Invalid cut in \(file)")
        return a..<b
    }
}
struct Look: Decodable {
    enum Kind: String, Decodable { case gradient, text, image }
    let kind: Kind
    let x, y, width, height, opacity, size: Double?
    let font, color: String?
}
struct Layer: Decodable {
    let style: String
    let text, file, font: String?
    let start, end, fade: Double?
    func alpha(_ time: Double, _ duration: Double) -> Double {
        let a = start ?? 0, b = end ?? duration
        guard time >= a && time < b else { return 0 }
        guard let f = fade, f > 0 else { return 1 }
        return min(1, min(time-a,b-time)/f)
    }
}
struct Recipe: Decodable {
    let mode: Mode
    let clips: [Clip]
    let styles, lut: String?
    let layers: [Layer]?
    let fps: Int?
    func check() throws {
        try require(!clips.isEmpty, "Empty timeline")
        if mode == .copy || mode == .audio {
            try require((layers ?? []).isEmpty && lut == nil && fps == nil, "Effects require rendering")
        }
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
