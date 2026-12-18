import AVFoundation

func transfer(_ track: AVAssetTrack) async throws -> String? {
    guard let desc = try await track.load(.formatDescriptions).first else { return nil }
    return CMFormatDescriptionGetExtension(desc,extensionKey:kCMFormatDescriptionExtension_TransferFunction) as? String
}
func isHDR(_ t: String?) -> Bool {
    t == AVVideoTransferFunction_ITU_R_2100_HLG || t == AVVideoTransferFunction_SMPTE_ST_2084_PQ
}
func selectAudio(_ source: AVAsset, preferStereo: Bool) async throws -> AVAssetTrack? {
    let audioTracks = try await source.loadTracks(withMediaType: .audio)
    var selected = audioTracks.first
    if preferStereo {
        // Prefer the stereo AAC mix over the iPhone spatial audio track for social delivery.
        for candidate in audioTracks {
            if let format = try await candidate.load(.formatDescriptions).first,
               CMFormatDescriptionGetMediaSubType(format) == kAudioFormatMPEG4AAC,
               CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee.mChannelsPerFrame == 2 {
                selected = candidate
                break
            }
        }
    }
    return selected
}

public func export(_ path: URL, to output: URL) async throws -> Double {
    var spec: Recipe = try load(path)
    try spec.check()
    let fm = FileManager.default
    let audioOnly = spec.mode == .audio
    let ext = audioOnly ? "m4a" : "mov"
    try require(output.pathExtension.lowercased() == ext && !fm.fileExists(atPath:output.path), "Expected new .\(ext) file")
    let root = path.deletingLastPathComponent()
    let asset = AVMutableComposition()
    guard let audio = asset.addMutableTrack(withMediaType:.audio,preferredTrackID:kCMPersistentTrackID_Invalid)
    else { throw Failure("No audio track") }
    let video = audioOnly ? nil : asset.addMutableTrack(withMediaType:.video,preferredTrackID:kCMPersistentTrackID_Invalid)
    try require(audioOnly || video != nil,"No video track")
    var cursor = CMTime.zero, canvas = CGSize.zero, hasAudio = false
    var firstTransfer: String?
    for clip in spec.clips {
        let source = AVURLAsset(url:root.appendingPathComponent(clip.file),options:[AVURLAssetPreferPreciseDurationAndTimingKey:true])
        let duration = try await source.load(.duration)
        let bounds = try clip.bounds(duration.seconds)
        let start = CMTime(seconds:bounds.lowerBound,preferredTimescale:60000)
        let end = clip.end == nil ? duration : CMTime(seconds:bounds.upperBound,preferredTimescale:60000)
        let range = CMTimeRange(start:start,end:end)
        if let video {
            guard let track = try await source.loadTracks(withMediaType:.video).first else { throw Failure("No video: \(clip.file)") }
            let transform = try await track.load(.preferredTransform)
            let size = try await track.load(.naturalSize)
            let rect = CGRect(origin:.zero,size:size).applying(transform).standardized
            let tf = try await transfer(track)
            if cursor == .zero {
                canvas = rect.size
                video.preferredTransform = transform
                firstTransfer = tf
                if spec.mode == .copy && spec.clips.count > 1,
                   let format = try await track.load(.formatDescriptions).first,
                   CMFormatDescriptionGetMediaSubType(format) == kCMVideoCodecType_HEVC {
                    // Open GOPs can reference frames outside the edit list.
                    spec.mode = .sdr
                    if tf == AVVideoTransferFunction_ITU_R_2100_HLG { spec.mode = .hlg }
                    if tf == AVVideoTransferFunction_SMPTE_ST_2084_PQ { spec.mode = .pq }
                    FileHandle.standardError.write(Data("lume: Re-encoding HEVC join for frame-accurate cuts.\n".utf8))
                }
            }
            try require(canvas == rect.size && video.preferredTransform == transform && tf == firstTransfer,"Normalize geometry, rotation and transfer before joining")
            switch spec.mode {
            case .pq: try require(tf == AVVideoTransferFunction_SMPTE_ST_2084_PQ,"Expected PQ")
            case .hlg: try require(tf == AVVideoTransferFunction_ITU_R_2100_HLG,"Expected HLG")
            default: break
            }
            try video.insertTimeRange(range,of:track,at:cursor)
        }
        let selected = try await selectAudio(source, preferStereo: spec.layout != nil || spec.audio != nil)
        if let track = selected {
            let available = try await track.load(.timeRange)
            let overlap = CMTimeRangeGetIntersection(range,otherRange:available)
            if overlap.isValid && !overlap.isEmpty {
                try audio.insertTimeRange(overlap,of:track,at:cursor + (overlap.start-start))
                hasAudio = true
            } else if audioOnly { throw Failure("No audio in cut") }
        } else if audioOnly { throw Failure("Missing audio: \(clip.file)") }
        cursor = cursor + range.duration
    }
    if !hasAudio { asset.removeTrack(audio) }
    canvas = spec.outputSize(canvas)
    let preset: String
    switch spec.mode {
    case .copy: preset = AVAssetExportPresetPassthrough
    case .audio: preset = AVAssetExportPresetAppleM4A
    case .sdr: preset = AVAssetExportPresetHighestQuality
    case .pq, .hlg: preset = AVAssetExportPresetHEVCHighestQuality
    }
    var composition: AVVideoComposition?
    var overlays = [MixInput]()
    if !audioOnly && spec.mode != .copy {
        (composition, overlays) = try await render(asset, spec, root, canvas, toneMap: spec.mode == .sdr && isHDR(firstTransfer))
    }
    guard let session = AVAssetExportSession(asset:asset,presetName:preset) else { throw Failure("Unsupported preset") }
    session.videoComposition = composition
    session.audioMix = try makeAudioMix(asset, main: hasAudio ? audio : nil, settings: spec.audio,
                                        overlays: overlays, duration: cursor.seconds)
    let tmp = output.deletingLastPathComponent().appendingPathComponent(UUID().uuidString+"."+ext)
    defer { try? fm.removeItem(at:tmp) }
    session.outputURL = tmp
    session.outputFileType = audioOnly ? .m4a : .mov
    await session.export()
    if let error = session.error { throw error }
    try require(session.status == .completed,"Export interrupted")
    let result = AVURLAsset(url:tmp)
    let seconds = try await result.load(.duration).seconds
    try require(abs(seconds-cursor.seconds) < 0.12 && seconds > 0,"Unexpected output duration")
    if !audioOnly {
        guard let t = try await result.loadTracks(withMediaType:.video).first else { throw Failure("Missing output video") }
        let tf = try await transfer(t)
        if isHDR(firstTransfer) && spec.mode != .sdr { try require(tf == firstTransfer,"HDR transfer lost") }
        if spec.mode == .sdr { try require(!isHDR(tf),"Unexpected HDR") }
        let size = try await t.load(.naturalSize)
        let matrix = try await t.load(.preferredTransform)
        try require(CGRect(origin:.zero,size:size).applying(matrix).standardized.size == canvas,"Unexpected output dimensions")
    }
    if hasAudio || !overlays.isEmpty {
        let tracks = try await result.loadTracks(withMediaType:.audio)
        try require(!tracks.isEmpty,"Lost audio")
    }
    try fm.moveItem(at:tmp,to:output)
    return seconds
}
