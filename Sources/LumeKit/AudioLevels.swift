import AVFoundation
import Accelerate

// Keep just the energy of each 20 ms window, in presentation time. Using
// all channels avoids reading out-of-phase stereo as silence.
struct AudioLevels {
    static let step = 0.02
    let db: [Double]

    static func read(_ asset: AVAsset, track: AVAssetTrack) throws -> AudioLevels {
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false
        ])
        guard reader.canAdd(output) else { throw Failure("Cannot decode audio levels") }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? Failure("Audio analysis failed") }
        var sums = [Double]()
        var counts = [Int]()
        while let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            guard let format = sample.formatDescription,
                  let desc = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
                  let data = sample.dataBuffer else { throw Failure("Missing PCM format or samples") }
            let channels = Int(desc.mChannelsPerFrame)
            let rate = desc.mSampleRate
            let start = sample.presentationTimeStamp.seconds
            let length = sample.numSamples * channels
            guard channels > 0, rate > 0, start.isFinite, length > 0 else { continue }
            var pcm = [Float](repeating: 0, count: length)
            let status = pcm.withUnsafeMutableBytes { bytes in
                CMBlockBufferCopyDataBytes(data, atOffset: 0, dataLength: bytes.count,
                                           destination: bytes.baseAddress!)
            }
            guard status == noErr else { throw Failure("Could not read PCM samples") }
            var frame = 0
            while frame < sample.numSamples {
                let index = max(0, Int(((start + Double(frame)/rate) / step + 1e-8).rounded(.down)))
                let next = Int(((Double(index + 1)*step - start)*rate).rounded())
                let end = min(sample.numSamples, max(frame + 1, next))
                while sums.count <= index { sums.append(0); counts.append(0) }
                let slice = pcm[(frame*channels)..<(end*channels)]
                sums[index] += Double(vDSP.sumOfSquares(slice))
                counts[index] += slice.count
                frame = end
            }
        }
        guard reader.status == .completed, !sums.isEmpty else {
            throw reader.error ?? Failure("Could not finish audio analysis")
        }
        let levels = zip(sums, counts).map { 10 * log10(max(1e-12, $0 / Double(max(1, $1)))) }
        return AudioLevels(db: levels)
    }

    func activeRanges(threshold: Double, hold: Double) -> [Range<Double>] {
        var ranges = [Range<Double>]()
        for (index, level) in db.enumerated() where level >= threshold {
            let time = Double(index) * Self.step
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
