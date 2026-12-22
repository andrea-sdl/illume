import AVFoundation
import AudioToolbox

/// Isolate speech with the voice model built into macOS.
/// The model cleans one channel better than two, so average them as centerVoices does.
/// The result covers the whole movie on its original time axis, so a clip can use it as its soundtrack.
public func isolateVoice(_ input: URL, to output: URL, strength: Double = 100) async throws {
    guard #available(macOS 15, *) else { throw Failure("Voice isolation needs macOS 15 or newer") }
    let fm = FileManager.default
    try require((0...100).contains(strength), "Expected a strength from 0 to 100")
    try require(output.pathExtension.lowercased() == "wav" && !fm.fileExists(atPath: output.path), "Expected new WAV file")

    let source = AVURLAsset(url: input, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
    guard let track = try await selectAudio(source, preferStereo: true),
          let description = try await track.load(.formatDescriptions).first,
          let rate = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee.mSampleRate,
          let stereo = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2),
          let mono = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)
    else { throw Failure("Expected audio to isolate") }
    let duration = try await source.load(.duration)
    let length = Int((duration.seconds * rate).rounded(.up))

    // The mix output renders the edited timeline and fills gaps with silence.
    let reader = try AVAssetReader(asset: source)
    let samples = AVAssetReaderAudioMixOutput(audioTracks: [track], audioSettings: [
        AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 2,
        AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
        AVLinearPCMIsNonInterleaved: true, AVLinearPCMIsBigEndianKey: false
    ])
    guard reader.canAdd(samples) else { throw Failure("Cannot read audio") }
    reader.add(samples)
    reader.timeRange = CMTimeRange(start: .zero, duration: duration)
    guard reader.startReading() else { throw reader.error ?? Failure("Audio reader failed") }

    let isolator = try VoiceIsolator(format: mono, strength: strength)
    let temp = output.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".wav")
    defer { try? fm.removeItem(at: temp) }
    let settings = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate,
                    AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 24] as [String: Any]
    do {
        let file = try AVAudioFile(forWriting: temp, settings: settings)
        // The effect delays its output. Drop that much from the start and feed the same amount of
        // silence at the end, so words stay in sync with the picture and the last one is complete.
        var delay = isolator.latency
        var written = 0

        func process(_ buffer: AVAudioPCMBuffer) throws {
            let result = try isolator.render(buffer)
            let skipped = min(delay, Int(result.frameLength))
            delay -= skipped
            let count = min(Int(result.frameLength) - skipped, length - written)
            guard count > 0 else { return }
            try file.write(from: centered(result, in: stereo, from: skipped, count: count))
            written += count
        }

        while let sample = samples.copyNextSampleBuffer() {
            try Task.checkCancellation()
            var offset = 0
            while offset < sample.numSamples {
                let count = min(sample.numSamples - offset, VoiceIsolator.blockSize)
                let buffer = try silence(stereo, frames: count)
                let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(
                    sample, at: Int32(offset), frameCount: Int32(count), into: buffer.mutableAudioBufferList)
                try require(status == noErr, "Cannot decode audio")
                try process(average(buffer, in: mono))
                offset += count
            }
        }
        guard reader.status == .completed, written > 0 else { throw reader.error ?? Failure("Incomplete audio") }
        while written < length {
            try Task.checkCancellation()
            try process(silence(mono, frames: VoiceIsolator.blockSize))
        }
    }
    try fm.moveItem(at: temp, to: output)
}

@available(macOS 15, *)
private final class VoiceIsolator {
    static let blockSize = 4096
    var latency: Int { Int((unit.latency * format.sampleRate).rounded()) }
    private let unit: AUAudioUnit
    private let format: AVAudioFormat
    private var position = 0

    init(format: AVAudioFormat, strength: Double) throws {
        self.format = format
        unit = try AUAudioUnit(componentDescription: AudioComponentDescription(
            componentType: kAudioUnitType_Effect, componentSubType: kAudioUnitSubType_AUSoundIsolation,
            componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0))
        try unit.inputBusses[0].setFormat(format)
        try unit.outputBusses[0].setFormat(format)
        unit.inputBusses[0].isEnabled = true
        unit.maximumFramesToRender = AUAudioFrameCount(Self.blockSize)
        func set(_ parameter: AudioUnitParameterID, to value: AUValue) throws {
            guard let match = unit.parameterTree?.parameter(withID: parameter, scope: kAudioUnitScope_Global, element: 0)
            else { throw Failure("Voice isolation is unavailable") }
            match.value = value
        }
        try set(AudioUnitParameterID(kAUSoundIsolationParam_SoundToIsolate),
                to: AUValue(kAUSoundIsolationSoundType_HighQualityVoice))
        try set(AudioUnitParameterID(kAUSoundIsolationParam_WetDryMixPercent), to: AUValue(strength))
        try unit.allocateRenderResources()
    }

    deinit { unit.deallocateRenderResources() }

    func render(_ input: AVAudioPCMBuffer) throws -> AVAudioPCMBuffer {
        let output = try silence(format, frames: Int(input.frameLength))
        var flags = AudioUnitRenderActionFlags()
        var time = AudioTimeStamp()
        time.mFlags = .sampleTimeValid
        time.mSampleTime = Double(position)
        let status = unit.renderBlock(&flags, &time, input.frameLength, 0, output.mutableAudioBufferList) { _, _, _, _, list in
            let source = UnsafeMutableAudioBufferListPointer(input.mutableAudioBufferList)
            let target = UnsafeMutableAudioBufferListPointer(list)
            for (from, index) in zip(source, target.indices) {
                if let data = target[index].mData, let samples = from.mData {
                    memcpy(data, samples, Int(from.mDataByteSize))
                } else {
                    target[index].mData = from.mData
                }
                target[index].mDataByteSize = from.mDataByteSize
            }
            return noErr
        }
        try require(status == noErr, "Voice isolation failed (\(status))")
        position += Int(input.frameLength)
        return output
    }
}

private func silence(_ format: AVAudioFormat, frames: Int) throws -> AVAudioPCMBuffer {
    guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
          let channels = buffer.floatChannelData else { throw Failure("Cannot allocate audio") }
    buffer.frameLength = AVAudioFrameCount(frames)
    for channel in 0..<Int(format.channelCount) { channels[channel].update(repeating: 0, count: frames) }
    return buffer
}

private func average(_ stereo: AVAudioPCMBuffer, in mono: AVAudioFormat) throws -> AVAudioPCMBuffer {
    let count = Int(stereo.frameLength)
    let result = try silence(mono, frames: count)
    guard let from = stereo.floatChannelData, let to = result.floatChannelData else { throw Failure("Cannot read audio") }
    for i in 0..<count { to[0][i] = (from[0][i] + from[1][i]) * 0.5 }
    return result
}

private func centered(_ mono: AVAudioPCMBuffer, in stereo: AVAudioFormat, from start: Int, count: Int) throws -> AVAudioPCMBuffer {
    let result = try silence(stereo, frames: count)
    guard let from = mono.floatChannelData, let to = result.floatChannelData else { throw Failure("Cannot read audio") }
    for channel in 0..<2 { to[channel].update(from: from[0] + start, count: count) }
    return result
}
