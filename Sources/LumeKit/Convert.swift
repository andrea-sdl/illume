import AVFoundation
import VideoToolbox

/// Fits a movie inside 16:9 (or 9:16 when upright) without enlarging it.
func fittedSize(_ source: CGSize, shortSide: Int) -> CGSize {
    let short = Double(shortSide), long = short * 16 / 9
    let scale = min(1, short / min(source.width, source.height), long / max(source.width, source.height))
    // The HEVC encoder stores 4:2:0 color, so both sides must be even.
    func even(_ side: Double) -> Double { max(2, (side * scale / 2).rounded() * 2) }
    return CGSize(width: even(source.width), height: even(source.height))
}

/// Re-encodes a movie as HEVC. `shortSide` is 720 for 720p.
public func convert(_ input: URL, to output: URL, shortSide: Int, quality: Double) async throws -> Double {
    try require(shortSide >= 16, "Invalid size")
    try require(quality > 0 && quality <= 1, "Quality must be above 0 and at most 1")
    let fm = FileManager.default
    let ext = output.pathExtension.lowercased()
    try require(["mp4", "mov"].contains(ext) && !fm.fileExists(atPath: output.path), "Expected new .mp4 or .mov file")

    let source = AVURLAsset(url: input, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
    let duration = try await source.load(.duration)
    guard let track = try await source.loadTracks(withMediaType: .video).first,
          let format = try await track.load(.formatDescriptions).first else { throw Failure("No video: \(input.lastPathComponent)") }
    let size = fittedSize(try await track.load(.naturalSize), shortSide: shortSide)
    let sourceTransfer = try await transfer(track)
    // At the same quality, 10-bit files are much larger. Use it only when the source needs it.
    let depth = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_BitsPerComponent) as? Int
    let tenBit = isHDR(sourceTransfer) || (depth ?? 8) > 8
    var pixels = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    var profile = kVTProfileLevel_HEVC_Main_AutoLevel
    if tenBit {
        pixels = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        profile = kVTProfileLevel_HEVC_Main10_AutoLevel
    }

    let temporary = output.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).\(ext)")
    defer { try? fm.removeItem(at: temporary) }
    let reader = try AVAssetReader(asset: source)
    let writer = try AVAssetWriter(outputURL: temporary, fileType: ext == "mp4" ? .mp4 : .mov)
    writer.shouldOptimizeForNetworkUse = true
    writer.metadata = try await source.load(.metadata)

    let decoder = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: pixels])
    decoder.alwaysCopiesSampleData = false
    let encoder = AVAssetWriterInput(mediaType: .video, outputSettings: [
        AVVideoCodecKey: AVVideoCodecType.hevc,
        AVVideoWidthKey: Int(size.width), AVVideoHeightKey: Int(size.height),
        AVVideoScalingModeKey: AVVideoScalingModeResize,
        AVVideoCompressionPropertiesKey: [
            AVVideoProfileLevelKey: profile as String,
            kVTCompressionPropertyKey_Quality as String: quality
        ] as [String: Any]
    ])
    encoder.transform = try await track.load(.preferredTransform)
    var pairs: [(AVAssetReaderOutput, AVAssetWriterInput)] = [(decoder, encoder)]

    let sound = try await selectAudio(source, preferStereo: true)
    if let sound {
        let soundFormat = try await sound.load(.formatDescriptions).first
        if let soundFormat, CMFormatDescriptionGetMediaSubType(soundFormat) == kAudioFormatMPEG4AAC {
            pairs.append((AVAssetReaderTrackOutput(track: sound, outputSettings: nil),
                          AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: soundFormat)))
        } else {
            pairs.append((AVAssetReaderAudioMixOutput(audioTracks: [sound], audioSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 2
            ]), AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVNumberOfChannelsKey: 2,
                AVSampleRateKey: 48000, AVEncoderBitRateKey: 160000
            ])))
        }
    }
    try await transcode(pairs, from: reader, to: writer, duration: duration)

    let result = AVURLAsset(url: temporary)
    let seconds = try await result.load(.duration).seconds
    try require(seconds > 0 && abs(seconds - duration.seconds) < 0.25, "Unexpected output duration")
    guard let converted = try await result.loadTracks(withMediaType: .video).first else { throw Failure("Missing output video") }
    try require(try await converted.load(.naturalSize) == size, "Unexpected output dimensions")
    if isHDR(sourceTransfer) {
        try require(try await transfer(converted) == sourceTransfer, "HDR transfer lost")
    }
    if sound != nil {
        try require(!(try await result.loadTracks(withMediaType: .audio)).isEmpty, "Lost audio")
    }
    try Task.checkCancellation()
    try fm.moveItem(at: temporary, to: output)
    return seconds
}
