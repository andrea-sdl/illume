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
private let pictureTypes: Set = ["png", "jpg", "jpeg", "heic", "tif", "tiff", "webp"]

/// Part of a movie, a picture, or a plain background when there is no file.
struct Clip: Codable {
    var file: String? = nil
    var start, end: Double?
    var soundtrack: String? = nil
    var duration: Double? = nil
    var speed: Double? = nil
    /// Seconds to keep the last frame on screen.
    var hold: Double? = nil
    var fit: Fit? = nil
    var zooms: [Zoom]? = nil

    enum Fit: String, Codable { case cover, contain }
    enum CodingKeys: String, CodingKey, CaseIterable {
        case file, start, end, soundtrack, duration, speed, hold, fit, zooms
    }
    static let fields = Fields(CodingKeys.self, nested: ["zooms": Zoom.fields])

    var isPicture: Bool { file.map { pictureTypes.contains(($0 as NSString).pathExtension.lowercased()) } ?? false }
    var isMovie: Bool { file != nil && !isPicture }

    func bounds(_ seconds: Double) throws -> Range<Double> {
        let a = start ?? 0, b = end ?? seconds
        try require(a >= 0 && b <= seconds && b - a >= 0.0001,
                    "Invalid cut in \(file ?? "clip"), which lasts \((seconds * 1000).rounded() / 1000) seconds")
        return a..<b
    }

    func check(mode: Mode) throws {
        if !isMovie {
            try require(mode == .sdr, "Pictures and plain backgrounds need sdr mode")
            try require((duration ?? 0) > 0, "A picture or a clip without a file needs a duration")
            try require(start == nil && end == nil && soundtrack == nil && speed == nil && hold == nil,
                        "start, end, soundtrack, speed and hold need a movie")
            try require(file != nil || (fit == nil && zooms == nil), "fit and zooms need a file")
        } else {
            try require(duration == nil, "Set start and end on a movie instead of duration")
        }
        try checkSpeed(speed, hold: hold)
        try require(mode != .copy || (speed == nil && hold == nil), "Speed and hold require rendering")
        try require(![.copy, .audio].contains(mode) || zooms == nil, "Zooms require rendering")
        try require(fit == nil || mode == .sdr, "fit needs sdr mode")
    }
}
func checkSpeed(_ speed: Double?, hold: Double?) throws {
    try require((0.1...10).contains(speed ?? 1), "Speed must be from 0.1 to 10")
    try require((hold ?? 0) >= 0, "Invalid hold")
}
/// Music, a voice or a sound effect, placed on the final timeline.
struct AudioTrack: Decodable {
    let file: String
    let start, end, sourceStart: Double?
    let audio: AudioSettings?
    /// Other tracks with ducking get quieter while this one plays.
    let voice: Bool?

    enum CodingKeys: String, CodingKey, CaseIterable { case file, start, end, sourceStart, audio, voice }
    static let fields = Fields(CodingKeys.self, nested: ["audio": AudioSettings.fields])
}
struct Look: Decodable {
    enum Kind: String, Decodable { case gradient, text, image, video }
    let kind: Kind
    let x, y, width, height, opacity, size: Double?
    enum Direction: String, Decodable { case bottom, right }
    let direction: Direction?
    let centered, outline: Bool?
    let font, color: String?
    /// Corner radius as a fraction of the frame height.
    let radius: Double?

    enum CodingKeys: String, CodingKey, CaseIterable {
        case kind, x, y, width, height, opacity, size, direction, centered, outline, font, color, radius
    }
    static let fields = Fields(CodingKeys.self)
    static let fullFrame = Look(kind: .video, x: 0, y: 0, width: 1, height: 1, opacity: 1, size: nil,
                                direction: nil, centered: nil, outline: nil, font: nil, color: nil, radius: nil)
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
    var speed: Double? = nil
    /// Seconds at the end of the layer that show the last frame.
    var hold: Double? = nil
    var zooms: [Zoom]? = nil

    enum CodingKeys: String, CodingKey, CaseIterable {
        case enabled, style, project, composition, text, file, font, highlight, keyframes, sourceStart, audio
        case start, end, fade, fadeOut, speed, hold, zooms
    }
    static let fields = Fields(CodingKeys.self, nested: [
        "keyframes": Keyframe.fields, "audio": AudioSettings.fields, "zooms": Zoom.fields])

    func check() throws {
        try require(style != nil || project != nil, "Layers need a style")
        try require(project == nil || file == nil, "Use project or file, not both")
        try checkSpeed(speed, hold: hold)
        guard let composition else { return }
        try require(project != nil, "composition requires project")
        // The value becomes a command argument and a file inside the project.
        try require(!composition.isEmpty && !composition.hasPrefix("-") && !composition.hasPrefix("/") &&
                    !composition.split(separator: "/").contains(".."), "Invalid composition: \(composition)")
    }

    func videoRange(duration: Double, available: Double) throws -> Range<Double> {
        let offset = sourceStart ?? 0
        let shown = (end ?? duration) - (start ?? 0)
        let length = (shown - (hold ?? 0)) * (speed ?? 1)
        try require(offset >= 0 && length > 0 && offset + length <= available + 0.000001,
                    "Video overlay exceeds source: \(project ?? file ?? ""). Use an earlier end, or hold to keep the last frame")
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
struct Recipe: Checked {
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
    var audioTracks: [AudioTrack]? = nil
    /// Fills everything that clips leave empty.
    var background: String? = nil
    let fps: Int?

    enum CodingKeys: String, CodingKey, CaseIterable {
        case mode, layout, fps, background, clips, audioTracks, styles, layers, audio, lut, focus, shots
        case followSpeakers, cropZoom, stabilization, pqLUT, convertSDR
    }
    static let fields = Fields(CodingKeys.self, nested: [
        "clips": Clip.fields, "audioTracks": AudioTrack.fields, "layers": Layer.fields,
        "audio": AudioSettings.fields, "shots": Shot.fields], notes: PauseRecipe.notes)

    func check() throws {
        try require(!clips.isEmpty, #"Empty timeline. For a plain background, add a clip such as {"duration": 5}"#)
        for clip in clips { try clip.check(mode: mode) }
        try require(layout != nil || clips.allSatisfy(\.isMovie), "Set layout to use pictures or plain backgrounds")
        try require(background == nil || mode == .sdr, "background needs sdr mode")
        try require(mode != .copy || (audioTracks ?? []).isEmpty, "Audio tracks require rendering")
        try require(mode != .copy || audio == nil, "Mixing requires rendering")
        if mode == .copy || mode == .audio {
            try require((layers ?? []).isEmpty && lut == nil && fps == nil && layout == nil && stabilization == nil, "Effects require rendering")
        }
        if stabilization != nil {
            guard clips.count == 1, let clip = clips.first else { throw Failure("Stabilization requires one complete source clip") }
            try require(clip.isMovie && (clip.start ?? 0) == 0 && clip.end == nil && clip.speed == nil && clip.hold == nil &&
                        clip.fit == nil && clip.zooms == nil, "Stabilization requires one complete source clip")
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
        // Splitting text takes about half a second for a large LUT. CubeRow reads
        // plain rows from the bytes. Every other line comes here.
        func read(_ text: Substring) throws {
            let fields = text.prefix(while: { $0 != "#" }).split(whereSeparator: { $0.isWhitespace })
            guard let tag = fields.first else { return }
            switch tag {
            case "TITLE": return
            case "LUT_3D_SIZE":
                guard fields.count == 2, size == 0, let d = Int(fields[1]), (2...65).contains(d)
                else { throw Failure("Invalid LUT size") }
                size = d
                values.reserveCapacity(4*size*size*size)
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
        var input = input
        try input.withUTF8 { bytes in
            var row = CubeRow(bytes: bytes)
            while row.start < bytes.count {
                if values.count < 4*size*size*size, let color = row.color() {
                    values.append(color.x)
                    values.append(color.y)
                    values.append(color.z)
                    values.append(1)
                } else {
                    let text = String(decoding: row.skip(), as: UTF8.self)
                    for line in text.split(whereSeparator: { $0.isNewline }) { try read(line) }
                }
            }
        }
        try require(size > 0 && values.count == 4*size*size*size, "Incomplete LUT")
        n = size
        data = values.withUnsafeBytes { Data($0) }
    }
}

struct Shot: Codable {
    let time, center: Double
    let pan: Bool?

    enum CodingKeys: String, CodingKey, CaseIterable { case time, center, pan }
    static let fields = Fields(CodingKeys.self)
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
