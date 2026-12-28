import AVFoundation
import VideoToolbox

// AVAssetExportSession can inherit the SDR intro's 8-bit profile. Explicitly
// request 10-bit samples at the compositor, reader and encoder boundaries.
func writeMain10(_ asset: AVComposition, composition: AVVideoComposition,
                 mix: AVAudioMix?, pq: Bool, to url: URL) async throws {
    let reader = try AVAssetReader(asset: asset)
    let writer = try AVAssetWriter(outputURL: url, fileType: url.pathExtension == "mp4" ? .mp4 : .mov)
    let video = AVAssetReaderVideoCompositionOutput(videoTracks: asset.tracks(withMediaType: .video),
        videoSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange])
    video.videoComposition = composition
    let size = composition.renderSize
    let transfer = pq ? AVVideoTransferFunction_SMPTE_ST_2084_PQ : kCVImageBufferTransferFunction_ITU_R_2020 as String
    let colors = [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
                  AVVideoTransferFunctionKey: transfer, AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020]
    let encoder = AVAssetWriterInput(mediaType: .video, outputSettings: [
        AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: Int(size.width), AVVideoHeightKey: Int(size.height),
        AVVideoColorPropertiesKey: colors, AVVideoCompressionPropertiesKey: [
            AVVideoProfileLevelKey: kVTProfileLevel_HEVC_Main10_AutoLevel as String,
            AVVideoAverageBitRateKey: Int(max(13_000_000, size.width * size.height * 6)),
            AVVideoMaxKeyFrameIntervalKey: 60
        ] as [String: Any]
    ])
    var pairs: [(AVAssetReaderOutput, AVAssetWriterInput)] = [(video,encoder)]
    let tracks = asset.tracks(withMediaType: .audio)
    if !tracks.isEmpty {
        let audio = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 2])
        audio.audioMix = mix
        let aac = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVNumberOfChannelsKey: 2,
            AVSampleRateKey: 48000, AVEncoderBitRateKey: 256000])
        pairs.append((audio,aac))
    }
    try await transcode(pairs, from: reader, to: writer, duration: asset.duration)
}

func transcode(_ streams: [(AVAssetReaderOutput, AVAssetWriterInput)], from reader: AVAssetReader,
               to writer: AVAssetWriter, duration: CMTime) async throws {
    var pairs = streams
    for (source,target) in pairs {
        guard reader.canAdd(source), writer.canAdd(target) else { throw Failure("Unsupported encoder configuration") }
        reader.add(source)
        writer.add(target)
    }
    guard writer.startWriting() else { throw writer.error ?? Failure("Cannot initialize encoder") }
    writer.startSession(atSourceTime: .zero)
    guard reader.startReading() else {
        writer.cancelWriting()
        throw reader.error ?? Failure("Cannot decode composition")
    }
    do {
        while !pairs.isEmpty {
            try Task.checkCancellation()
            guard writer.status == .writing else { throw writer.error ?? Failure("Encoder stopped") }
            var progressed = false
            for index in pairs.indices.reversed() {
                let (source,target) = pairs[index]
                guard target.isReadyForMoreMediaData else { continue }
                progressed = true
                try autoreleasepool {
                    guard let sample = source.copyNextSampleBuffer() else {
                        if let error = reader.error { throw error }
                        target.markAsFinished()
                        pairs.remove(at:index)
                        return
                    }
                    // An empty sample marks a gap. A copy would keep it, and nothing would show there.
                    if sample.numSamples == 0 && target.mediaType == .video { return }
                    guard target.append(sample) else { throw writer.error ?? Failure("Cannot encode sample") }
                }
            }
            if !progressed { try await Task.sleep(for: .milliseconds(2)) }
        }
        try require(reader.status == .completed, "Incomplete read")
        writer.endSession(atSourceTime: duration)
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? Failure("Incomplete write") }
    } catch {
        reader.cancelReading()
        writer.cancelWriting()
        throw error
    }
}
