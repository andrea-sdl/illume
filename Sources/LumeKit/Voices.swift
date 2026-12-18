import AVFoundation

// For two microphones recorded on opposite channels. Keep the gain bounded
// and preserve the original time axis for subsequent source-relative cuts.
public func centerVoices(_ input: URL, to output: URL) async throws {
    let source = AVURLAsset(url: input)
    guard let track = try await selectAudio(source, preferStereo: true),
          let format = try await track.load(.formatDescriptions).first,
          let info = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
          info.mChannelsPerFrame == 2,
          let stereo = AVAudioFormat(standardFormatWithSampleRate: info.mSampleRate, channels: 2)
    else { throw Failure("Expected stereo microphones") }
    let fm = FileManager.default
    try require(output.pathExtension.lowercased() == "wav" && !fm.fileExists(atPath: output.path), "Expected new WAV file")
    let temp = output.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".wav")
    defer { try? fm.removeItem(at: temp) }
    let reader = try AVAssetReader(asset: source)
    let samples = AVAssetReaderTrackOutput(track: track, outputSettings: [
        AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32,
        AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false
    ])
    guard reader.canAdd(samples) else { throw Failure("Cannot read microphones") }
    reader.add(samples)
    guard reader.startReading() else { throw reader.error ?? Failure("Audio reader failed") }
    let settings = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: info.mSampleRate,
                    AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 24] as [String: Any]
    do {
        let file = try AVAudioFile(forWriting: temp, settings: settings)
        var written = 0
        while let sample = samples.copyNextSampleBuffer() {
            try Task.checkCancellation()
            let count = sample.numSamples
            guard count > 0 else { continue }
            let start = sample.presentationTimeStamp.seconds * info.mSampleRate
            guard start.isFinite, abs(start) < 1e12 else { throw Failure("Invalid audio timestamp") }
            let skip = max(0, written - Int(start.rounded()))
            if skip >= count { continue }
            guard start <= Double(written + 1) else { throw Failure("Gap in microphones at sample \(written), next sample \(start)") }
            guard let data = sample.dataBuffer,
                  let buffer = AVAudioPCMBuffer(pcmFormat: stereo, frameCapacity: AVAudioFrameCount(count)),
                  let channels = buffer.floatChannelData else { throw Failure("Invalid stereo samples") }
            var frames = [Float](repeating: 0, count: count * 2)
            let status = frames.withUnsafeMutableBytes { bytes in
                CMBlockBufferCopyDataBytes(data, atOffset: 0, dataLength: bytes.count, destination: bytes.baseAddress!)
            }
            try require(status == noErr, "Cannot decode microphones")
            buffer.frameLength = AVAudioFrameCount(count - skip)
            for i in skip..<count {
                let value = (frames[2*i] + frames[2*i+1]) * 0.5
                channels[0][i - skip] = value
                channels[1][i - skip] = value
            }
            try file.write(from: buffer)
            written += count - skip
        }
        try require(reader.status == .completed && written > 0, "Incomplete microphone recording")
    }
    try fm.moveItem(at: temp, to: output)
}
