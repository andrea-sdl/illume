import AVFoundation

func transfer(_ track: AVAssetTrack) async throws -> String? {
    guard let desc = try await track.load(.formatDescriptions).first else { return nil }
    return CMFormatDescriptionGetExtension(desc,extensionKey:kCMFormatDescriptionExtension_TransferFunction) as? String
}
func videoLength(_ movie: URL) async throws -> Double {
    let asset = AVURLAsset(url: movie, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
    guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw Failure("The graphics tool wrote no video") }
    return try await track.load(.timeRange).duration.seconds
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

public func export(_ path: URL, to output: URL, scope: MediaScope? = nil,
                   graphics: GraphicsAccess = .denied) async throws -> Double {
    try scope?.validate(path)
    try scope?.validate(output, output: true)
    let spec: Recipe = try load(path)
    try spec.check()
    try graphics.check(spec)
    let fm = FileManager.default
    let audioOnly = spec.mode == .audio
    var ext = audioOnly ? "m4a" : "mov"
    if spec.mode == .sdr2020 && output.pathExtension.lowercased() == "mp4" { ext = "mp4" }
    try require(output.pathExtension.lowercased() == ext && !fm.fileExists(atPath:output.path), "Expected new .\(ext) file")
    let root = path.deletingLastPathComponent()
    try scope?.validate(spec, at: root)
    let timeline = try await prepare(spec, root: root, scope: scope, graphics: graphics)
    let asset = timeline.asset
    let composition = timeline.composition
    let mix = timeline.mix
    let cursor = timeline.duration
    let canvas = timeline.canvas
    let preset = timeline.preset
    let firstTransfer = timeline.firstTransfer
    let rendered = timeline.recipe
    let tmp = output.deletingLastPathComponent().appendingPathComponent(UUID().uuidString+"."+ext)
    defer { try? fm.removeItem(at:tmp) }
    if let composition, rendered.convertSDR == true || rendered.mode == .sdr2020 {
        try await writeMain10(asset, composition: composition, mix: mix, pq: rendered.mode == .pq, to: tmp)
        if rendered.mode == .sdr2020 { try Rec2020.finish(tmp) }
    } else {
        guard let session = AVAssetExportSession(asset:asset,presetName:preset) else { throw Failure("Unsupported preset") }
        session.videoComposition = composition
        session.audioMix = mix
        session.outputURL = tmp
        session.outputFileType = audioOnly ? .m4a : .mov
        await withTaskCancellationHandler {
            await session.export()
        } onCancel: {
            session.cancelExport()
        }
        if let error = session.error { throw error }
        try require(session.status == .completed,"Export interrupted")
    }
    let result = AVURLAsset(url:tmp)
    let seconds = try await result.load(.duration).seconds
    try require(abs(seconds-cursor.seconds) < 0.12 && seconds > 0,"Unexpected output duration")
    if !audioOnly {
        guard let t = try await result.loadTracks(withMediaType:.video).first else { throw Failure("Missing output video") }
        let tf = try await transfer(t)
        if isHDR(firstTransfer) && rendered.mode != .sdr && rendered.mode != .sdr2020 { try require(tf == firstTransfer,"HDR transfer lost") }
        if rendered.mode == .sdr2020 {
            try require(!isHDR(tf), "Unexpected HDR transfer")
        }
        if rendered.convertSDR == true { try require(tf == AVVideoTransferFunction_SMPTE_ST_2084_PQ, "Missing PQ transfer") }
        if rendered.mode == .sdr { try require(!isHDR(tf),"Unexpected HDR") }
        let size = try await t.load(.naturalSize)
        let matrix = try await t.load(.preferredTransform)
        try require(CGRect(origin:.zero,size:size).applying(matrix).standardized.size == canvas,"Unexpected output dimensions")
    }
    if timeline.hasAudio {
        let tracks = try await result.loadTracks(withMediaType:.audio)
        try require(!tracks.isEmpty,"Lost audio")
    }
    try Task.checkCancellation()
    try fm.moveItem(at:tmp,to:output)
    return seconds
}

struct Timeline {
    let recipe: Recipe
    let asset: AVComposition
    let composition: AVVideoComposition?
    let mix: AVAudioMix?
    let duration: CMTime
    let canvas: CGSize
    let preset: String
    let firstTransfer: String?
    let hasAudio: Bool
}

func prepare(_ recipe: Recipe, root: URL, scope: MediaScope?,
             graphics: GraphicsAccess) async throws -> Timeline {
    var spec = recipe
    let audioOnly = spec.mode == .audio
    let asset = AVMutableComposition()
    guard let audio = asset.addMutableTrack(withMediaType:.audio,preferredTrackID:kCMPersistentTrackID_Invalid)
    else { throw Failure("No audio track") }
    let video = audioOnly ? nil : asset.addMutableTrack(withMediaType:.video,preferredTrackID:kCMPersistentTrackID_Invalid)
    try require(audioOnly || video != nil,"No video track")
    var cursor = CMTime.zero, canvas = CGSize.zero, hasAudio = false
    var firstTransfer: String?
    for clip in spec.clips {
        try Task.checkCancellation()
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
            if spec.mode == .sdr2020 {
                guard let format = try await track.load(.formatDescriptions).first,
                      CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_ColorPrimaries) as? String == AVVideoColorPrimaries_ITU_R_2020,
                      CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_YCbCrMatrix) as? String == AVVideoYCbCrMatrix_ITU_R_2020
                else { throw Failure("Expected Rec.2020 primaries and matrix") }
            }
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
                    FileHandle.standardError.write(Data("illume: Re-encoding HEVC join for frame-accurate cuts.\n".utf8))
                }
            }
            try require(canvas == rect.size && video.preferredTransform == transform && tf == firstTransfer,"Normalize geometry, rotation and transfer before joining")
            switch spec.mode {
            case .sdr2020:
                if spec.pqLUT != nil {
                    try require(tf == AVVideoTransferFunction_SMPTE_ST_2084_PQ, "PQ LUT requires PQ input")
                } else {
                    try require(tf == kCVImageBufferTransferFunction_ITU_R_2020 as String || tf == AVVideoTransferFunction_ITU_R_709_2, "Expected SDR Rec.2020")
                }
            case .pq:
                if spec.convertSDR == true {
                    try require(tf == AVVideoTransferFunction_ITU_R_709_2, "Expected SDR intro")
                } else {
                    try require(tf == AVVideoTransferFunction_SMPTE_ST_2084_PQ, "Expected PQ")
                }
            case .hlg: try require(tf == AVVideoTransferFunction_ITU_R_2100_HLG,"Expected HLG")
            default: break
            }
            try video.insertTimeRange(range,of:track,at:cursor)
        }
        let sound = clip.soundtrack.map { AVURLAsset(url: root.appendingPathComponent($0)) } ?? source
        let selected = try await selectAudio(sound, preferStereo: spec.layout != nil || spec.audio != nil)
        if let track = selected {
            let available = try await track.load(.timeRange)
            let overlap = CMTimeRangeGetIntersection(range,otherRange:available)
            if clip.soundtrack != nil {
                try require(overlap.isValid && overlap.duration.seconds >= range.duration.seconds - 0.02,
                            "Replacement audio does not cover cut")
            }
            if overlap.isValid && !overlap.isEmpty {
                try audio.insertTimeRange(overlap,of:track,at:cursor + (overlap.start-start))
                hasAudio = true
            } else if audioOnly { throw Failure("No audio in cut") }
        } else if audioOnly || clip.soundtrack != nil { throw Failure("Missing audio: \(clip.file)") }
        cursor = cursor + range.duration
        if scope != nil { try require(cursor.seconds <= 14400, "MCP timeline exceeds four hours") }
    }
    if !hasAudio { asset.removeTrack(audio) }
    canvas = spec.outputSize(canvas)
    let preset: String
    switch spec.mode {
    case .copy: preset = AVAssetExportPresetPassthrough
    case .audio: preset = AVAssetExportPresetAppleM4A
    case .sdr: preset = AVAssetExportPresetHighestQuality
    case .pq, .hlg, .sdr2020: preset = AVAssetExportPresetHEVCHighestQuality
    }
    var composition: AVVideoComposition?
    var overlays = [MixInput]()
    if !audioOnly && spec.mode != .copy {
        try await spec.renderGraphics(root: root, duration: cursor.seconds, access: graphics)
        (composition, overlays) = try await render(asset, spec, root, canvas, toneMap: spec.mode == .sdr && isHDR(firstTransfer))
    }
    let mix = try makeAudioMix(asset, main: hasAudio ? audio : nil, settings: spec.audio,
                               overlays: overlays, duration: cursor.seconds)
    return Timeline(recipe: spec, asset: asset, composition: composition, mix: mix,
                    duration: cursor, canvas: canvas, preset: preset, firstTransfer: firstTransfer,
                    hasAudio: hasAudio || !overlays.isEmpty)
}
