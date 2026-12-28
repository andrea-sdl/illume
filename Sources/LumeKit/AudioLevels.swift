import AVFoundation
import Accelerate
import CoreMedia

// Keep just the energy of each 20 ms window, in presentation time. Using
// all channels avoids reading out-of-phase stereo as silence.
struct AudioLevels {
    static let step = 0.02
    static let silenceDB = -120.0
    /// Starting 20 ms window index of `levels`; earlier windows are `silenceDB`.
    let offset: Int
    let levels: [Double]

    init(db: [Double], offset: Int = 0) {
        self.offset = offset
        self.levels = db
    }

    var db: [Double] {
        offset == 0 ? levels : [Double](repeating: Self.silenceDB, count: offset) + levels
    }

    /// Reads a voice by itself, from just before it starts. A video can have a voice track for each line, and
    /// reading them on the timeline decodes all the silence before each one and opens every other track again.
    static func read(_ asset: AVAsset, voice track: AVCompositionTrack) throws -> AudioLevels {
        let alone = AVMutableComposition()
        guard let sound = track.segments.last, track.segments.dropLast().allSatisfy(\.isEmpty),
              let copy = alone.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { return try read(asset, track: track) }
        let range = sound.timeMapping.target
        try copy.insertTimeRange(range, of: track, at: range.start)
        // A whole second is also the start of a 20 ms window and of a sample, so the levels match the timeline.
        let second = CMTime(value: Int64(range.start.seconds), timescale: 1)
        return try read(alone, track: copy, from: second)
    }

    static func read(_ asset: AVAsset, track: AVAssetTrack, from start: CMTime = .zero) throws -> AudioLevels {
        try read(asset, tracks: [track], from: start)
    }

    /// Measures tracks that play one after another as one sound.
    static func read(_ asset: AVAsset, tracks: [AVAssetTrack], from start: CMTime = .zero) throws -> AudioLevels {
        let reader = try AVAssetReader(asset: asset)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false
        ]
        let output: AVAssetReaderOutput
        if tracks.count == 1 {
            output = AVAssetReaderTrackOutput(track: tracks[0], outputSettings: settings)
        } else {
            output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: settings)
        }
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw Failure("Cannot decode audio levels") }
        reader.add(output)
        reader.timeRange = CMTimeRange(start: start, duration: .positiveInfinity)
        guard reader.startReading() else { throw reader.error ?? Failure("Audio analysis failed") }
        defer {
            if reader.status == .reading { reader.cancelReading() }
        }
        var base: Int?
        var sums = [Double]()
        var counts = [Int]()
        var scratch = [Float]()
        let maxGap = 10_000_000
        while let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            guard let format = sample.formatDescription,
                  let desc = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
                  let data = sample.dataBuffer else { throw Failure("Missing PCM format or samples") }
            let channels = Int(desc.mChannelsPerFrame)
            let rate = desc.mSampleRate
            let pts = sample.presentationTimeStamp.seconds
            let sampleCount = sample.numSamples
            let length = sampleCount * channels
            guard channels > 0, rate > 0, pts.isFinite, length > 0 else { continue }
            func accumulate(_ floats: UnsafePointer<Float>) throws {
                var frame = 0
                while frame < sampleCount {
                    let bucket = ((pts + Double(frame) / rate) / step + 1e-8).rounded(.down)
                    guard bucket.isFinite, bucket < Double(Int.max / 2) else {
                        throw Failure("Could not finish audio analysis")
                    }
                    let index = max(0, Int(bucket))
                    let next = Int(((Double(index + 1) * step - pts) * rate).rounded())
                    let end = min(sampleCount, max(frame + 1, next))
                    let startOffset: Int
                    if let existing = base {
                        if index < existing {
                            let prefix = existing - index
                            guard prefix <= maxGap else { throw Failure("Could not finish audio analysis") }
                            sums.insert(contentsOf: repeatElement(0, count: prefix), at: 0)
                            counts.insert(contentsOf: repeatElement(0, count: prefix), at: 0)
                            base = index
                            startOffset = index
                        } else {
                            startOffset = existing
                        }
                    } else {
                        base = index
                        startOffset = index
                    }
                    let local = index - startOffset
                    if local == sums.count {
                        sums.append(0)
                        counts.append(0)
                    } else if local > sums.count {
                        let extra = local + 1 - sums.count
                        guard extra <= maxGap else { throw Failure("Could not finish audio analysis") }
                        sums.append(contentsOf: repeatElement(0, count: extra))
                        counts.append(contentsOf: repeatElement(0, count: extra))
                    }
                    let count = (end - frame) * channels
                    var energy: Float = 0
                    vDSP_svesq(floats.advanced(by: frame * channels), 1, &energy, vDSP_Length(count))
                    sums[local] += Double(energy)
                    counts[local] += count
                    frame = end
                }
            }
            let byteCount = length * MemoryLayout<Float>.stride
            var lengthAtOffset = 0
            var rawPointer: UnsafeMutablePointer<CChar>?
            let pointerStatus = CMBlockBufferGetDataPointer(
                data, atOffset: 0, lengthAtOffsetOut: &lengthAtOffset,
                totalLengthOut: nil, dataPointerOut: &rawPointer
            )
            if pointerStatus == kCMBlockBufferNoErr, let rawPointer,
               lengthAtOffset >= byteCount,
               Int(bitPattern: rawPointer) % MemoryLayout<Float>.alignment == 0 {
                try withExtendedLifetime(data) {
                    try rawPointer.withMemoryRebound(to: Float.self, capacity: length) { floats in
                        try accumulate(floats)
                    }
                }
            } else {
                if scratch.count < length { scratch = [Float](repeating: 0, count: length) }
                let copyStatus = scratch.withUnsafeMutableBytes { bytes in
                    CMBlockBufferCopyDataBytes(data, atOffset: 0, dataLength: byteCount,
                                               destination: bytes.baseAddress!)
                }
                guard copyStatus == noErr else { throw Failure("Could not read PCM samples") }
                try scratch.withUnsafeBufferPointer { buffer in
                    guard let baseAddress = buffer.baseAddress else { throw Failure("Could not read PCM samples") }
                    try accumulate(baseAddress)
                }
            }
        }
        guard reader.status == .completed, let offset = base, !sums.isEmpty else {
            throw reader.error ?? Failure("Could not finish audio analysis")
        }
        let levels = (0..<sums.count).map { index -> Double in
            let count = counts[index]
            guard count > 0 else { return Self.silenceDB }
            let mean = sums[index] / Double(count)
            return mean > 1e-12 ? 10 * log10(mean) : Self.silenceDB
        }
        return AudioLevels(db: levels, offset: offset)
    }

    func activeRanges(threshold: Double, hold: Double) -> [Range<Double>] {
        var ranges = [Range<Double>]()
        if offset > 0 && threshold <= Self.silenceDB && hold >= 0 {
            ranges.append(0..<(Double(offset) * Self.step + hold))
        }
        for (index, level) in levels.enumerated() where level >= threshold {
            let time = Double(offset + index) * Self.step
            let end = time + Self.step + hold
            if let last = ranges.last, time <= last.upperBound + 1e-8 {
                ranges[ranges.count-1] = last.lowerBound..<end
            } else {
                ranges.append(time..<end)
            }
        }
        return ranges
    }
}
