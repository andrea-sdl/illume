import AVFoundation

struct Pause: Codable {
    let start, end, cutStart, cutEnd, outputTime: Double
}

extension AudioLevels {
    func pauses(duration: Double, fps: Int, threshold: Double, minimum: Double,
                retain: Double) throws -> [Pause] {
        try require(fps > 0 && (-120...0).contains(threshold) && retain >= 0.1 &&
                    minimum > retain && minimum.isFinite, "Invalid silence settings")
        var result = [Pause]()
        var quietStart: Double?
        var removed = 0.0
        let rate = Double(fps)
        for (i, level) in db.enumerated() {
            let time = Double(i)*Self.step
            if level < threshold {
                if quietStart == nil { quietStart = time }
                continue
            }
            guard let start = quietStart else { continue }
            quietStart = nil
            // Leave intros, endings and short hesitations alone. Cut only
            // whole frames from the middle, retaining both sides of the gap.
            guard start >= 1.5 && time < duration - 1.5 && time-start+1e-8 >= minimum else { continue }
            let a = ceil((start + retain/2)*rate - 1e-8)/rate
            let b = floor((time - retain/2)*rate + 1e-8)/rate
            guard b > a else { continue }
            result.append(Pause(start: start, end: time, cutStart: a, cutEnd: b, outputTime: a-removed))
            removed += b-a
        }
        return result
    }
}

struct PauseRecipe: Encodable {
    /// Rendering ignores these. The review player reads `pauses` to show the cuts.
    static let notes: Set<String> = ["pauses", "thresholdDB", "minimumSeconds", "retainedSeconds"]
    struct Fades: Encodable { let keyframes: [VolumeKey] }
    let mode: String
    let fps: Int
    let clips: [Clip]
    let audio: Fades
    let pauses: [Pause]
    let thresholdDB, minimumSeconds, retainedSeconds: Double
}

public func planPauses(_ source: URL, to output: URL, threshold: Double = -50,
                       minimum: Double = 1, retain: Double = 0.66) async throws -> Int {
    try require(source.deletingLastPathComponent().standardizedFileURL == output.deletingLastPathComponent().standardizedFileURL,
                "Save the pause recipe next to the source movie")
    let asset = AVURLAsset(url: source)
    guard let audio = try await selectAudio(asset, preferStereo: true),
          let video = try await asset.loadTracks(withMediaType: .video).first else {
        throw Failure("Pause detection needs audio and video")
    }
    let duration = try await asset.load(.duration).seconds
    let rate = try await video.load(.nominalFrameRate)
    let fps = Int(rate.rounded())
    try require((1...120).contains(fps), "Unknown source frame rate")
    let levels = try AudioLevels.read(asset, track: audio)
    let candidates = try levels.pauses(duration: duration, fps: fps, threshold: threshold,
                                   minimum: minimum, retain: retain)
    let pauses = try await CutMatcher(asset: asset, fps: fps).matched(candidates, retain: retain)
    var clips = [Clip]()
    var keys = [VolumeKey]()
    var start = 0.0
    for pause in pauses {
        clips.append(Clip(file: source.lastPathComponent, start: start, end: pause.cutStart))
        start = pause.cutEnd
        keys.append(VolumeKey(time: pause.outputTime - 0.012, volume: 1))
        keys.append(VolumeKey(time: pause.outputTime, volume: 0))
        keys.append(VolumeKey(time: pause.outputTime + 0.012, volume: 1))
    }
    clips.append(Clip(file: source.lastPathComponent, start: start, end: nil))
    var mode = "sdr"
    let tf = try await transfer(video)
    if tf == AVVideoTransferFunction_ITU_R_2100_HLG { mode = "hlg" }
    if tf == AVVideoTransferFunction_SMPTE_ST_2084_PQ { mode = "pq" }
    let recipe = PauseRecipe(mode: mode, fps: fps, clips: clips, audio: .init(keyframes: keys),
                             pauses: pauses, thresholdDB: threshold, minimumSeconds: minimum,
                             retainedSeconds: retain)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    try encoder.encode(recipe).write(to: output, options: .withoutOverwriting)
    return pauses.count
}

// Compare the last retained frame with the first frame after the edit.
// Moving both boundaries by the same number of frames preserves pacing.
struct CutMatcher {
    let asset: AVAsset
    let fps: Int

    private func frameGenerator() -> AVAssetImageGenerator {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 128, height: 128)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        return generator
    }

    // One image at a time decodes again from the previous keyframe for every
    // frame. One request for all of them, in order, decodes that stretch once.
    private func lumas(frames: Set<Int>) async throws -> [Int: [UInt8]] {
        let generator = frameGenerator()
        let frames = frames.sorted()
        let times = frames.map { CMTime(value: Int64($0), timescale: Int32(fps)) }
        var result = [Int: [UInt8]]()
        for await reply in generator.images(for: times) {
            guard case .success(let time, let image, _) = reply else { continue }
            result[Int((time.seconds*Double(fps)).rounded())] = try luma(image)
        }
        // A batch can fail on a frame held for long, as in a movie with a
        // variable frame rate. Asking for it alone works, or gives the error.
        for (frame, time) in zip(frames, times) where result[frame] == nil {
            result[frame] = try luma(try await generator.image(at: time).image)
        }
        return result
    }

    private func luma(_ image: CGImage) throws -> [UInt8] {
        let w = image.width
        let h = image.height
        var pixels = [UInt8](repeating: 0, count: w*h)
        try pixels.withUnsafeMutableBytes { bytes in
            guard let context = CGContext(data: bytes.baseAddress, width: w, height: h,
                                          bitsPerComponent: 8, bytesPerRow: w,
                                          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)
            else { throw Failure("Could not compare frames") }
            context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        // Ignore the bottom quarter, where captions can change independently.
        return Array(pixels.prefix(w*(h*3/4)))
    }

    static func difference(_ first: [UInt8], _ second: [UInt8]) -> Double {
        guard first.count == second.count && !first.isEmpty else { return 1 }
        var sum = 0
        for i in first.indices { sum += abs(Int(first[i])-Int(second[i])) }
        return Double(sum)/(255*Double(first.count))
    }

    private func bestShift(start: Int, end: Int, radius: Int) async throws -> (shift: Int, score: Double) {
        let offsets = -radius...radius
        let images = try await lumas(frames: Set(offsets.flatMap { [start + $0 - 1, end + $0] }))
        var best = Double.infinity
        var shift = 0
        for offset in offsets {
            guard let left = images[start + offset - 1], let right = images[end + offset]
            else { throw Failure("Could not compare frames") }
            let score = Self.difference(left, right)
            if score < best || (score == best && abs(offset) < abs(shift)) {
                best = score
                shift = offset
            }
        }
        return (shift, best)
    }

    func matched(_ candidates: [Pause], retain: Double) async throws -> [Pause] {
        let rate = Double(fps)
        let radius = Int(min(0.10, retain/8)*rate)
        let cuts = candidates.map { (start: Int(($0.cutStart*rate).rounded()), end: Int(($0.cutEnd*rate).rounded())) }
        let matches = try await withThrowingTaskGroup(of: (Int, (shift: Int, score: Double)).self) { group in
            var matches = [(shift: Int, score: Double)](repeating: (0, .infinity), count: cuts.count)
            for (i, cut) in cuts.enumerated() {
                // More at a time only queue up at the hardware decoder.
                if i >= 3, let (done, match) = try await group.next() { matches[done] = match }
                group.addTask {
                    (i, try await bestShift(start: cut.start, end: cut.end, radius: radius))
                }
            }
            for try await (done, match) in group { matches[done] = match }
            return matches
        }
        var removed = 0.0
        var edits = [Pause]()
        for (i, pause) in candidates.enumerated() where matches[i].score <= 0.10 {
            let a = Double(cuts[i].start + matches[i].shift)/rate
            let b = Double(cuts[i].end + matches[i].shift)/rate
            edits.append(Pause(start: pause.start, end: pause.end, cutStart: a, cutEnd: b, outputTime: a-removed))
            removed += b-a
        }
        return edits
    }
}
