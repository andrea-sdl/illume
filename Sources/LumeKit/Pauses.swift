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

private struct PauseRecipe: Encodable {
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
    let generator: AVAssetImageGenerator
    let fps: Int

    init(asset: AVAsset, fps: Int) {
        self.fps = fps
        generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 128, height: 128)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
    }

    private func luma(frame: Int) async throws -> [UInt8] {
        let t = CMTime(value: Int64(frame), timescale: Int32(fps))
        let image = try await generator.image(at: t).image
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

    func matched(_ candidates: [Pause], retain: Double) async throws -> [Pause] {
        let rate = Double(fps)
        let radius = Int(min(0.10, retain/8)*rate)
        var removed = 0.0
        var edits = [Pause]()
        for pause in candidates {
            let start = Int((pause.cutStart*rate).rounded())
            let end = Int((pause.cutEnd*rate).rounded())
            var best = Double.infinity
            var shift = 0
            for offset in -radius...radius {
                let left = try await luma(frame: start + offset - 1)
                let right = try await luma(frame: end + offset)
                let score = Self.difference(left, right)
                if score < best || (score == best && abs(offset) < abs(shift)) {
                    best = score
                    shift = offset
                }
            }
            guard best <= 0.10 else { continue }
            let a = Double(start+shift)/rate
            let b = Double(end+shift)/rate
            edits.append(Pause(start: pause.start, end: pause.end, cutStart: a, cutEnd: b, outputTime: a-removed))
            removed += b-a
        }
        return edits
    }
}
