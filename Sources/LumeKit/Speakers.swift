import AVFoundation
import Vision

struct SpeakerSample {
    let center, opening: Double
}

private func detect(_ image: CGImage) throws -> [SpeakerSample?] {
    let request = VNDetectFaceLandmarksRequest()
    try VNImageRequestHandler(cgImage: image).perform([request])
    var row = [SpeakerSample?](repeating: nil, count: 2)
    for face in (request.results ?? []).sorted(by: { $0.boundingBox.width < $1.boundingBox.width }) {
        let x = face.boundingBox.midX
        guard x > 0.13, x < 0.88, let lips = face.landmarks?.innerLips?.normalizedPoints,
              lips.count > 3 else { continue }
        let bounds = lips.reduce(CGRect.null) { $0.union(CGRect(origin: $1, size: .zero)) }
        guard bounds.width > 0 else { continue }
        row[x > 0.5 ? 1 : 0] = SpeakerSample(center: x, opening: min(0.9, bounds.height / bounds.width))
    }
    return row
}

// Two seated speakers, one on each side. Sample the edited timeline so all
// positions are relative to playback, even when the reel joins several cuts.
func speakerPath(_ asset: AVAsset) async throws -> [Shot] {
    let generator = AVAssetImageGenerator(asset: asset)
    generator.appliesPreferredTrackTransform = true
    generator.maximumSize = CGSize(width: 960, height: 540)
    generator.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 20)
    generator.requestedTimeToleranceAfter = generator.requestedTimeToleranceBefore
    let duration = try await asset.load(.duration).seconds
    var rows = [[SpeakerSample?]]()
    for i in 0..<Int(ceil(duration * 5)) {
        try Task.checkCancellation()
        let frame = try await generator.image(at: CMTime(value: Int64(i), timescale: 5))
        rows.append(try detect(frame.image))
    }
    return try speakerShots(rows)
}

func speakerShots(_ rows: [[SpeakerSample?]]) throws -> [Shot] {
    guard rows.joined().contains(where: { $0 != nil }) else { throw Failure("No speaker found. Specify shots manually.") }
    let scores = rows.indices.map { i in
        let window = rows[max(0,i-1)...min(rows.count-1,i+1)]
        return [0,1].map { side -> Double in
            let values = window.compactMap { $0[side]?.opening }
            guard let high = values.max(), let low = values.min() else { return 0 }
            return values.reduce(0,+) / Double(values.count) + 1.2 * (high-low)
        }
    }
    var side = 0
    var lastChange = -6
    var shots = [Shot]()
    for i in stride(from: 0, to: rows.count, by: 2) {
        let window = scores[max(0,i-2)...min(rows.count-1,i+4)]
        let lead = window.reduce(0.0) { $0 + $1[1-side] - $1[side] } / Double(window.count)
        let change = i-lastChange >= 6 && lead > 0.15
        if change {
            side = 1-side
            lastChange = i
        }
        guard change || shots.isEmpty || Double(i)/5 - (shots.last?.time ?? 0) >= 0.799 else { continue }
        let positions = rows[max(0,i-2)...min(rows.count-1,i+2)].compactMap { $0[side]?.center }.sorted()
        var center = side == 0 ? 0.30 : 0.71
        if !change, let previous = shots.last { center = previous.center }
        if !positions.isEmpty { center = positions[positions.count/2] }
        shots.append(Shot(time: Double(i)/5, center: center, pan: !change && i > 0))
    }
    return shots
}
