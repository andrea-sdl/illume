import AVFoundation

/// Loudness of a stereo mix, measured as ITU-R BS.1770 describes.
public struct Loudness: Encodable, Sendable {
    /// Missing when the mix is silent.
    public let integratedLUFS: Double?
    public let truePeakDB: Double?
    public let seconds: Double

    public var json: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }
}

/// Measures a recipe's mix without exporting it, or the sound of a finished file.
public func measureLoudness(_ path: URL, scope: MediaScope? = nil, graphics access: GraphicsAccess = .denied) async throws -> Loudness {
    try scope?.validate(path)
    let asset: AVAsset
    var mix: AVAudioMix?
    if path.pathExtension.lowercased() == "json" {
        let recipe = try loadRecipe(path)
        try recipe.check()
        try access.check(recipe)
        let root = path.deletingLastPathComponent()
        try scope?.validate(recipe, at: root)
        let timeline = try await prepare(recipe, root: root, scope: scope, graphics: access)
        asset = timeline.asset
        mix = timeline.mix
    } else {
        asset = AVURLAsset(url: path)
    }
    let tracks = try await asset.loadTracks(withMediaType: .audio)
    try require(!tracks.isEmpty, "No audio in \(path.lastPathComponent)")
    let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [
        AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 2,
        AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
        AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false])
    output.audioMix = mix
    let reader = try AVAssetReader(asset: asset)
    guard reader.canAdd(output) else { throw Failure("Cannot decode audio") }
    reader.add(output)
    guard reader.startReading() else { throw reader.error ?? Failure("Cannot decode audio") }
    var meter = LoudnessMeter()
    while let sample = output.copyNextSampleBuffer() {
        try Task.checkCancellation()
        guard let data = sample.dataBuffer else { continue }
        var pcm = [Float](repeating: 0, count: sample.numSamples * 2)
        let status = pcm.withUnsafeMutableBytes {
            CMBlockBufferCopyDataBytes(data, atOffset: 0, dataLength: min($0.count, data.dataLength), destination: $0.baseAddress!)
        }
        try require(status == noErr, "Could not read PCM samples")
        meter.add(pcm)
    }
    guard reader.status == .completed else { throw reader.error ?? Failure("Could not finish measuring") }
    return meter.result()
}

/// Takes interleaved stereo at 48 kHz.
struct LoudnessMeter {
    private struct Filter {
        let b0, b1, b2, a1, a2: Double
        var x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0

        mutating func next(_ x: Double) -> Double {
            let y = b0 * x + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
            (x2, x1, y2, y1) = (x1, x, y1, y)
            return y
        }
    }
    // The two filters and their 48 kHz values come from the recommendation.
    private static let shelf = Filter(b0: 1.53512485958697, b1: -2.69169618940638, b2: 1.19839281085285,
                                      a1: -1.69065929318241, a2: 0.73248077421585)
    private static let highPass = Filter(b0: 1, b1: -2, b2: 1, a1: -1.99004745483398, a2: 0.99007225036621)
    /// Peaks between samples show up after resampling at four times the rate.
    private static let taps = 12
    private static let phases: [[Double]] = (0..<4).map { phase in
        let weights = (0..<taps).map { tap -> Double in
            let x = Double(tap - taps / 2 + 1) - Double(phase) / 4
            if x == 0 { return 1 }
            return sin(.pi * x) / (.pi * x) * (0.5 + 0.5 * cos(.pi * x / Double(taps / 2 + 1)))
        }
        let total = weights.reduce(0, +)
        return weights.map { $0 / total }
    }

    private var filters = [(shelf, highPass), (shelf, highPass)]
    private var recent = [[Double]](repeating: [Double](repeating: 0, count: 2 * taps), count: 2)
    private var position = 0
    private var peak = 0.0
    private var energy = 0.0
    private var steps = [Double]()
    private var frames = 0
    private static let stepFrames = 4800

    mutating func add(_ samples: [Float]) {
        for frame in 0..<(samples.count / 2) {
            for channel in 0..<2 {
                let value = Double(samples[frame * 2 + channel])
                let weighted = filters[channel].1.next(filters[channel].0.next(value))
                energy += weighted * weighted
                // Written twice, so the latest samples are always next to each other.
                recent[channel][position] = value
                recent[channel][position + Self.taps] = value
                let oldest = (position + 1) % Self.taps
                for phase in 0..<4 {
                    var sum = 0.0
                    for tap in 0..<Self.taps { sum += Self.phases[phase][tap] * recent[channel][oldest + tap] }
                    peak = max(peak, abs(sum))
                }
            }
            position = (position + 1) % Self.taps
            frames += 1
            if frames % Self.stepFrames == 0 {
                steps.append(energy)
                energy = 0
            }
        }
    }

    func result() -> Loudness {
        // Blocks last 400 ms and start every 100 ms.
        var blocks = [Double]()
        if steps.count >= 4 {
            blocks = (0...(steps.count - 4)).map { steps[$0..<($0 + 4)].reduce(0, +) / Double(4 * Self.stepFrames) }
        }
        func level(_ power: Double) -> Double { -0.691 + 10 * log10(max(1e-12, power)) }
        func mean(_ values: [Double]) -> Double? { values.isEmpty ? nil : values.reduce(0, +) / Double(values.count) }
        let audible = blocks.filter { level($0) > -70 }
        let integrated = mean(audible).flatMap { average in mean(audible.filter { level($0) > level(average) - 10 }) }
        func rounded(_ value: Double) -> Double { (value * 10).rounded() / 10 }
        return Loudness(integratedLUFS: integrated.map { rounded(level($0)) },
                        truePeakDB: peak > 0 ? rounded(20 * log10(peak)) : nil,
                        seconds: (Double(frames) / 48).rounded() / 1000)
    }
}
