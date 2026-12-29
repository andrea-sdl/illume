import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Dispatch
import Foundation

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
    let spec = try loadRecipe(path)
    try spec.check()
    try graphics.check(spec)
    let fm = FileManager.default
    let audioOnly = spec.mode == .audio
    var types = audioOnly ? ["m4a"] : ["mov"]
    if spec.mode == .sdr || spec.mode == .sdr2020 { types.append("mp4") }
    let ext = output.pathExtension.lowercased()
    try require(types.contains(ext), "\(spec.mode.rawValue) mode writes .\(types.joined(separator: " or .")) files")
    try require(!fm.fileExists(atPath: output.path), "\(output.lastPathComponent) already exists. Choose a new file name")
    let root = path.deletingLastPathComponent()
    try scope?.validate(spec, at: root)
    let timeline = try await prepare(spec, root: root, scope: scope, graphics: graphics, allowVideoRemux: true)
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
    if let remux = timeline.remuxVideo {
        try await remuxVideo(timeline, remux, to: tmp)
    } else if let composition, rendered.convertSDR == true || rendered.mode == .sdr2020 {
        try await writeMain10(asset, composition: composition, mix: mix, pq: rendered.mode == .pq, to: tmp)
        if rendered.mode == .sdr2020 { try Rec2020.finish(tmp) }
    } else {
        var repeated = false
        do { repeated = try await exportRepeating(timeline, root: root, to: tmp) } catch is Stalled {}
        if !repeated {
            try? fm.removeItem(at: tmp)
            try await encode(asset, preset: preset, to: tmp) { session in
                session.videoComposition = composition
                // In one pass the encoder tints a flat, dark background at the start. Two passes take
                // about twice as long, so footage keeps one.
                session.canPerformMultiplePassesOverSourceMediaData = timeline.segments.first?.isStill == true
                session.audioMix = mix
            }
        }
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

/// An export session that made no progress for a long time.
struct Stalled: Error {}

/// AVFoundation can wait forever. With `givesUp`, a session that makes no progress for `patience` seconds
/// throws `Stalled`. Without it, only a full disk counts, so a slow export is never stopped by mistake.
func encode(_ asset: AVAsset, preset: String, to file: URL, givesUp: Bool = false, patience: Double = 60,
            configure: (AVAssetExportSession) -> Void = { _ in }) async throws {
    guard let session = AVAssetExportSession(asset:asset,presetName:preset) else { throw Failure("Unsupported preset") }
    configure(session)
    let ext = file.pathExtension.lowercased()
    session.outputURL = file
    session.outputFileType = [ "m4a": .m4a, "mp4": .mp4 ][ext] ?? .mov
    // Lets a browser start playing an MP4 before it has the whole file.
    session.shouldOptimizeForNetworkUse = ext == "mp4"
    let running = RunningExport(session)
    let watch = Task {
        var progress: Float = -1, changed = ContinuousClock.now
        while true {
            try await Task.sleep(for: .seconds(1))
            if session.progress != progress {
                progress = session.progress
                changed = .now
            }
            guard changed.duration(to: .now) >= .seconds(patience) else { continue }
            if givesUp { return running.stop(Stalled()) }
            if isFull(file) { return running.stop(Failure("Export stopped because the disk is full")) }
        }
    }
    defer { watch.cancel() }
    try await withTaskCancellationHandler {
        try await running.finish()
    } onCancel: {
        session.cancelExport()
    }
    if let error = session.error { throw error }
    try require(session.status == .completed,"Export interrupted")
}

private func isFull(_ file: URL) -> Bool {
    let folder = URL(fileURLWithPath: file.deletingLastPathComponent().path)
    guard let free = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity else { return false }
    return free < 16_000_000
}

/// Waits for a session, or leaves it behind.
private final class RunningExport: @unchecked Sendable {
    private let session: AVAssetExportSession
    private let lock = NSLock()
    private var waiting: CheckedContinuation<Void, Error>?

    init(_ session: AVAssetExportSession) { self.session = session }

    func finish() async throws {
        try await withCheckedThrowingContinuation { continuation in
            lock.withLock { waiting = continuation }
            session.exportAsynchronously { self.resume(.success(())) }
        }
    }

    func stop(_ error: Error) {
        // Cancelling also ends the session, so report the reason first.
        resume(.failure(error))
        session.cancelExport()
    }

    private func resume(_ result: Result<Void, Error>) {
        let continuation = lock.withLock {
            defer { waiting = nil }
            return waiting
        }
        continuation?.resume(with: result)
    }
}

/// Whether HEVC clips play the same everywhere when their samples are joined as they are.
/// Each clip must be a whole file that starts on its own, and all files must share one format.
/// Any doubt means no, because a wrong yes shows broken frames in some players.
/// `thorough` also looks at every stored picture, which is worth the wait only for an export.
private func canCopyJoin(_ clips: [Clip], library: MediaLibrary, thorough: Bool) async throws -> Bool {
    var first: (video: CMFormatDescription, audio: CMFormatDescription?)?
    for clip in clips {
        try Task.checkCancellation()
        guard (clip.start ?? 0) == 0, clip.end == nil, clip.soundtrack == nil else { return false }
        let source = try await library.open(clip.file ?? "")
        guard let track = try await source.loadTracks(withMediaType: .video).first else { return false }
        let (formats, segments) = try await track.load(.formatDescriptions, .segments)
        let duration = try await source.load(.duration)
        guard formats.count == 1, let format = formats.first,
              segments.count == 1, let segment = segments.first, hasPlainTiming(track, in: segment, of: duration),
              try startsIndependently(track, of: source) else { return false }
        let audioFormats = try await selectAudio(source, preferStereo: false)?.load(.formatDescriptions) ?? []
        guard audioFormats.count <= 1 else { return false }
        let audio = audioFormats.first
        guard let first else {
            first = (format, audio)
            continue
        }
        guard CMFormatDescriptionEqual(format, otherFormatDescription: first.video),
              CMFormatDescriptionEqual(audio, otherFormatDescription: first.audio) else { return false }
    }
    guard thorough else { return true }
    return try await canCopyPictures(clips, library: library)
}

/// A trimmed or shifted file keeps frames outside its edit, and some players show them.
/// Those players also lose sync when sound goes on for a frame or more after the video.
private func hasPlainTiming(_ track: AVAssetTrack, in segment: AVAssetTrackSegment, of duration: CMTime) -> Bool {
    let (source, target) = (segment.timeMapping.source, segment.timeMapping.target)
    guard !segment.isEmpty, source.start == .zero, target == source,
          let last = track.makeSampleCursor(presentationTimeStamp: .positiveInfinity) else { return false }
    let frame = last.currentSampleDuration
    return last.presentationTimeStamp + frame <= source.end && duration - source.end < frame
}

/// Only an IDR picture resets the decoder. Files without this label can also fail to seek.
private func startsIndependently(_ track: AVAssetTrack, of source: AVAsset) throws -> Bool {
    let reader = try AVAssetReader(asset: source)
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
    guard reader.canAdd(output) else { return false }
    reader.add(output)
    guard reader.startReading() else { return false }
    defer { reader.cancelReading() }
    var sample = output.copyNextSampleBuffer()
    while let empty = sample, CMSampleBufferGetNumSamples(empty) == 0 { sample = output.copyNextSampleBuffer() }
    guard let sample, sample.presentationTimeStamp == .zero,
          let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]],
          let type = attachments.first?[kCMSampleAttachmentKey_HEVCSyncSampleNALUnitType] as? Int else { return false }
    let idrTypes = [19, 20]
    return idrTypes.contains(type)
}

struct RemuxVideo {
    let format: CMFormatDescription
    let transform: CGAffineTransform
    /// Keeps the exact times of the first clip. AVFoundation would round them to 1/600 of a second.
    let timescale: CMTimeScale
}

/// Whether a video recipe has no visual edits and can remux compressed video samples
/// directly while mixing and AAC-encoding audio. Every clip must be a whole, plain-timed
/// H.264 or HEVC file starting on a sync sample, sharing one format and transform.
private func remuxableVideo(_ spec: Recipe, originalMode: Mode, library: MediaLibrary) async throws -> RemuxVideo? {
    // Only for video render modes where audio is edited or files are joined. A single file with
    // no edits is encoded, to convert or shrink it. A .copy join that downgraded to re-encoding
    // must stay on the re-encode path.
    guard originalMode != .copy, [.sdr, .hlg, .pq].contains(spec.mode) else { return nil }
    let hasAudioEdit = spec.audio != nil || !(spec.audioTracks ?? []).isEmpty || spec.clips.contains { $0.soundtrack != nil }
    guard hasAudioEdit || spec.clips.count > 1 else { return nil }
    // Zero visual edits at the recipe level.
    guard spec.layout == nil, spec.focus == nil, spec.stabilization == nil, spec.cropZoom == nil,
          spec.shots == nil, spec.followSpeakers != true, spec.lut == nil, spec.pqLUT == nil,
          spec.convertSDR != true, spec.fps == nil, spec.background == nil,
          (spec.layers ?? []).allSatisfy({ $0.enabled == false }) else { return nil }
    var first: RemuxVideo?
    for clip in spec.clips {
        try Task.checkCancellation()
        // Zero visual edits at the clip level; whole-file clips only.
        guard clip.isMovie, (clip.start ?? 0) == 0, clip.end == nil,
              (clip.speed ?? 1) == 1, (clip.hold ?? 0) == 0,
              clip.fit == nil, (clip.zooms ?? []).isEmpty else { return nil }
        let source = try await library.open(clip.file ?? "")
        guard let track = try await source.loadTracks(withMediaType: .video).first else { return nil }
        let (formats, segments, transform) = try await track.load(.formatDescriptions, .segments, .preferredTransform)
        let timescale = try await track.load(.naturalTimeScale)
        guard formats.count == 1, let format = formats.first else { return nil }
        let codec = CMFormatDescriptionGetMediaSubType(format)
        guard codec == kCMVideoCodecType_H264 || codec == kCMVideoCodecType_HEVC else { return nil }
        // A plain sdr join promises H.264.
        if !hasAudioEdit && spec.mode == .sdr && codec == kCMVideoCodecType_HEVC { return nil }
        // Never bypass HDR -> SDR tone mapping.
        let tf = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String
        if spec.mode == .sdr && isHDR(tf) { return nil }
        // Rendering converts wide color to the Rec.709 that sdr promises.
        let primaries = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_ColorPrimaries) as? String
        if spec.mode == .sdr, let primaries, primaries != AVVideoColorPrimaries_ITU_R_709_2 { return nil }
        guard isOrdinary(format), segments.count == 1, let segment = segments.first,
              showsEveryFrame(of: track, segment) else { return nil }
        guard let first else {
            first = RemuxVideo(format: format, transform: transform, timescale: timescale)
            continue
        }
        guard hasSamePictureFormat(format, first.format), transform == first.transform else { return nil }
    }
    guard let first, try await canCopyPictures(spec.clips, library: library) else { return nil }
    return first
}

/// Whether the edit only moves the first picture to zero, as FFmpeg does for files with B-frames.
/// Such an edit may be rounded to a millisecond.
private func showsEveryFrame(of track: AVAssetTrack, _ segment: AVAssetTrackSegment) -> Bool {
    let (source, target) = (segment.timeMapping.source, segment.timeMapping.target)
    guard !segment.isEmpty, target.start == .zero, target.duration == source.duration,
          let first = track.makeSampleCursor(presentationTimeStamp: .negativeInfinity),
          let last = track.makeSampleCursor(presentationTimeStamp: .positiveInfinity) else { return false }
    let hidden = last.presentationTimeStamp + last.currentSampleDuration - source.end
    return first.presentationTimeStamp == source.start && hidden <= CMTime(value: 1, timescale: 1000)
}

/// MP4 files note their own bit rate next to the format. It does not change how pictures decode.
private func hasSamePictureFormat(_ one: CMFormatDescription, _ other: CMFormatDescription) -> Bool {
    let originals = [kCMFormatDescriptionExtension_VerbatimSampleDescription, kCMFormatDescriptionExtension_VerbatimISOSampleEntry]
    return CMFormatDescriptionEqualIgnoringExtensionKeys(one, otherFormatDescription: other,
        extensionKeysToIgnore: originals as CFArray, sampleDescriptionExtensionAtomKeysToIgnore: ["btrt"] as CFArray)
}

/// Rendering also turns interlaced, stretched and professional formats into ones that play anywhere.
private func isOrdinary(_ format: CMFormatDescription) -> Bool {
    func value(_ key: CFString) -> Any? { CMFormatDescriptionGetExtension(format, extensionKey: key) }
    if let fields = value(kCMFormatDescriptionExtension_FieldCount) as? Int, fields != 1 { return false }
    if let shape = value(kCMFormatDescriptionExtension_PixelAspectRatio) as? [CFString: Int],
       shape[kCMFormatDescriptionKey_PixelAspectRatioHorizontalSpacing] != shape[kCMFormatDescriptionKey_PixelAspectRatioVerticalSpacing] { return false }
    guard CMFormatDescriptionGetMediaSubType(format) == kCMVideoCodecType_H264 else { return true }
    let atoms = value(kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any]
    guard let configuration = atoms?["avcC"] as? Data, configuration.count > 1 else { return false }
    let baseline: UInt8 = 66, main: UInt8 = 77, high: UInt8 = 100
    return [baseline, main, high].contains(configuration[configuration.startIndex + 1])
}

/// Looks at every stored picture without decoding it. Copying would keep damage that encoding
/// reports, pictures that players cannot seek to, and settings that spill into the next clip.
private func canCopyPictures(_ clips: [Clip], library: MediaLibrary) async throws -> Bool {
    for name in Set(clips.compactMap(\.file)) {
        let source = try await library.open(name)
        guard let track = try await source.loadTracks(withMediaType: .video).first,
              let format = try await track.load(.formatDescriptions).first else { return false }
        let reader = try AVAssetReader(asset: source)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return false }
        reader.add(output)
        guard reader.startReading() else { return false }
        defer { reader.cancelReading() }
        var isFirst = true
        while let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            if CMSampleBufferGetNumSamples(sample) == 0 { continue }
            guard let units = NALUnits(sample, format) else { return false }
            if units.hasParameterSets && clips.count > 1 { return false }
            if isFirst && !units.isIDR { return false }
            if units.isSync && !units.isIDR && !units.isLabelled { return false }
            isFirst = false
        }
        guard reader.status == .completed, !isFirst else { return false }
    }
    return true
}

/// The parts of one stored H.264 or HEVC picture.
private struct NALUnits {
    /// An IDR picture resets the decoder.
    private(set) var isIDR = false
    private(set) var hasParameterSets = false
    let isSync: Bool
    /// HEVC files can say what kind of picture a sync sample is. Without that, players
    /// cannot seek near one that is not an IDR.
    let isLabelled: Bool

    /// Nil when the parts do not add up to the picture, as in a damaged or incomplete file.
    init?(_ sample: CMSampleBuffer, _ format: CMFormatDescription) {
        guard CMSampleBufferGetNumSamples(sample) == 1, let data = CMSampleBufferGetDataBuffer(sample) else { return nil }
        let attachments = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]])?.first
        isSync = attachments?[kCMSampleAttachmentKey_NotSync] as? Bool != true
        isLabelled = attachments?[kCMSampleAttachmentKey_HEVCSyncSampleNALUnitType] != nil
        let isHEVC = CMFormatDescriptionGetMediaSubType(format) == kCMVideoCodecType_HEVC
        var lengthSize: Int32 = 0
        if isHEVC {
            CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, parameterSetIndex: 0, parameterSetPointerOut: nil,
                parameterSetSizeOut: nil, parameterSetCountOut: nil, nalUnitHeaderLengthOut: &lengthSize)
        } else {
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: 0, parameterSetPointerOut: nil,
                parameterSetSizeOut: nil, parameterSetCountOut: nil, nalUnitHeaderLengthOut: &lengthSize)
        }
        guard lengthSize == 4 else { return nil }
        let total = CMBlockBufferGetDataLength(data)
        var offset = 0, hasPicture = false
        var header = [UInt8](repeating: 0, count: 5)
        while offset < total {
            guard offset + header.count <= total,
                  CMBlockBufferCopyDataBytes(data, atOffset: offset, dataLength: header.count, destination: &header) == noErr else { return nil }
            let length = header.prefix(4).reduce(0) { $0 << 8 | Int($1) }
            let isForbidden = header[4] & 0x80 != 0
            guard length > 0, !isForbidden, offset + 4 + length <= total else { return nil }
            let type = isHEVC ? Int(header[4] >> 1) : Int(header[4] & 0x1F)
            hasPicture = hasPicture || (isHEVC ? (0...31).contains(type) : (1...5).contains(type))
            isIDR = isIDR || (isHEVC ? [19, 20].contains(type) : type == 5)
            hasParameterSets = hasParameterSets || (isHEVC ? (32...34).contains(type) : [7, 8].contains(type))
            offset += 4 + length
        }
        guard hasPicture else { return nil }
    }
}

/// Copies the compressed pictures and encodes the sound as the timeline's preset does, so its
/// channels, sample rate and quality do not depend on whether the pictures were copied.
private func remuxVideo(_ timeline: Timeline, _ remux: RemuxVideo, to file: URL) async throws {
    guard let joined = timeline.asset.mutableCopy() as? AVMutableComposition,
          let sound = timeline.asset.mutableCopy() as? AVMutableComposition,
          let video = joined.tracks(withMediaType: .video).first else { throw Failure("Missing video track") }
    joined.tracks(withMediaType: .audio).forEach(joined.removeTrack)
    sound.tracks(withMediaType: .video).forEach(sound.removeTrack)
    let pictures = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: remux.format)
    pictures.transform = remux.transform
    pictures.mediaTimeScale = remux.timescale
    var streams: [(AVAssetReaderOutput, AVAssetWriterInput)] = [(AVAssetReaderTrackOutput(track: video, outputSettings: nil), pictures)]

    let encoded = file.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".mov")
    defer { try? FileManager.default.removeItem(at: encoded) }
    if !sound.tracks.isEmpty {
        try await encode(sound, preset: timeline.preset, to: encoded) { $0.audioMix = timeline.mix }
        let movie = AVURLAsset(url: encoded, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let source = try await movie.loadTracks(withMediaType: .audio).first,
              let audio = joined.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw Failure("Lost audio") }
        let (range, formats) = try await source.load(.timeRange, .formatDescriptions)
        try audio.insertTimeRange(range, of: source, at: range.start)
        streams.append((AVAssetReaderTrackOutput(track: audio, outputSettings: nil),
                        AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: formats.first)))
    }
    let isMP4 = file.pathExtension.lowercased() == "mp4"
    let writer = try AVAssetWriter(outputURL: file, fileType: isMP4 ? .mp4 : .mov)
    writer.shouldOptimizeForNetworkUse = isMP4
    try await transcode(streams, from: AVAssetReader(asset: joined), to: writer, duration: timeline.duration)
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
    let segments: [Segment]
    /// Every picture in clips and layers.
    let pictures: [Picture]
    let remuxVideo: RemuxVideo?
}

/// `silent` leaves out the audio mix and skips stretching sound. The sound stays on the timeline,
/// because it can set its length.
/// `audioOnly` skips video tracks and rendering, keeping only audio tracks and mix.
func prepare(_ recipe: Recipe, root: URL, scope: MediaScope?,
             graphics: GraphicsAccess, silent: Bool = false, audioOnly: Bool = false,
             allowVideoRemux: Bool = false) async throws -> Timeline {
    var spec = recipe
    let originalMode = spec.mode
    let modeAudio = spec.mode == .audio
    let skipVideo = modeAudio || audioOnly
    let asset = AVMutableComposition()
    guard let audio = asset.addMutableTrack(withMediaType:.audio,preferredTrackID:kCMPersistentTrackID_Invalid)
    else { throw Failure("No audio track") }
    let video = skipVideo ? nil : asset.addMutableTrack(withMediaType:.video,preferredTrackID:kCMPersistentTrackID_Invalid)
    try require(skipVideo || video != nil,"No video track")
    var cursor = CMTime.zero, canvas = CGSize.zero, hasAudio = false
    var firstTransfer: String?
    var segments = [Segment]()
    var soundSources = [String: SoundSource]()
    var gaps = [CMTimeRange]()
    // Read before the movies open, to notice one that changes while Illume works.
    var sources = !skipVideo && spec.followSpeakers == true ? sourceStates(spec.clips, root: root) : nil
    // Clips on an SDR timeline can differ, because each one is placed on the frame by itself.
    let flexible = spec.mode == .sdr
    let library = MediaLibrary(root: root)
    for clip in spec.clips {
        try Task.checkCancellation()
        let clipStart = cursor
        func add(_ content: Segment.Content) {
            segments.append(Segment(content: content, start: clipStart, contain: clip.fit == .contain, zooms: clip.zooms ?? []))
        }
        if !clip.isMovie, let seconds = clip.duration {
            let length = CMTime(seconds: seconds, preferredTimescale: 60000)
            if let video {
                // A track is only valid while its asset is, so keep the asset.
                let blank = try await blankMovie()
                guard let track = try await blank.loadTracks(withMediaType: .video).first else { throw Failure("Missing background") }
                let whole = try await track.load(.timeRange)
                try video.insertTimeRange(whole, of: track, at: cursor)
                video.scaleTimeRange(CMTimeRange(start: cursor, duration: whole.duration), toDuration: length)
                add(try clip.file.map { .picture(try Picture($0, root: root)) } ?? .blank)
                try Zoom.check(clip.zooms ?? [], duration: seconds)
            }
            cursor = cursor + length
            continue
        }
        let name = clip.file ?? ""
        let speed = clip.speed ?? 1
        let source = try await library.open(name)
        let duration = try await source.load(.duration)
        let bounds = try clip.bounds(duration.seconds)
        let start = CMTime(seconds:bounds.lowerBound,preferredTimescale:60000)
        let end = clip.end == nil ? duration : CMTime(seconds:bounds.upperBound,preferredTimescale:60000)
        let range = CMTimeRange(start:start,end:end)
        if let video {
            guard let track = try await source.loadTracks(withMediaType:.video).first else { throw Failure("No video: \(name)") }
            // Its picture is in another file, which can change unnoticed.
            if sources != nil, try await !track.load(.isSelfContained) { sources = nil }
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
            if canvas == .zero {
                canvas = rect.size
                video.preferredTransform = transform
                firstTransfer = tf
                if spec.mode == .copy && spec.clips.count > 1,
                   let format = try await track.load(.formatDescriptions).first,
                   CMFormatDescriptionGetMediaSubType(format) == kCMVideoCodecType_HEVC,
                   try await !canCopyJoin(spec.clips, library: library, thorough: allowVideoRemux) {
                    // Open GOPs can reference frames outside the edit list.
                    spec.mode = .sdr
                    if tf == AVVideoTransferFunction_ITU_R_2100_HLG { spec.mode = .hlg }
                    if tf == AVVideoTransferFunction_SMPTE_ST_2084_PQ { spec.mode = .pq }
                    FileHandle.standardError.write(Data("illume: Re-encoding HEVC join for frame-accurate cuts.\n".utf8))
                }
            }
            if flexible {
                try require(canvas == rect.size || spec.layout != nil, "Clips have different sizes. Set layout to join them")
            } else {
                try require(canvas == rect.size && video.preferredTransform == transform && tf == firstTransfer,"Normalize geometry, rotation and transfer before joining")
            }
            add(.movie(coreImageTransform(transform), spec.mode == .sdr && isHDR(tf) ? try ToneMapper(size: size) : nil))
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
            cursor = cursor + (try insert(range, of: track, into: video, at: cursor, speed: speed, hold: clip.hold ?? 0))
            let pictureEnd = try await clipStart + scaled(track.load(.timeRange).end - start, by: speed)
            if clipStart < pictureEnd && pictureEnd < cursor { gaps.append(CMTimeRange(start: pictureEnd, end: cursor)) }
            try Zoom.check(clip.zooms ?? [], duration: (cursor - clipStart).seconds)
        } else {
            let hold = clip.hold ?? 0
            cursor = cursor + scaled(range.duration, by: speed)
            if hold > 0 { cursor = cursor + CMTime(seconds: hold, preferredTimescale: 60000) }
        }
        var sound = source
        if let soundtrack = clip.soundtrack { sound = try await library.open(soundtrack) }
        let selected = try await selectAudio(sound, preferStereo: spec.layout != nil || spec.audio != nil)
        if let track = selected {
            let available = try await track.load(.timeRange)
            let overlap = CMTimeRangeGetIntersection(range,otherRange:available)
            if clip.soundtrack != nil {
                try require(overlap.isValid && overlap.duration.seconds >= range.duration.seconds - 0.02,
                            "Replacement audio does not cover cut")
            }
            if overlap.isValid && !overlap.isEmpty {
                let played = try await insertSound(overlap, of: track, from: sound, into: audio,
                                                   at: clipStart + scaled(overlap.start-start, by: speed), speed: speed, silent: silent)
                if let file = played.asset as? AVURLAsset { soundSources[soundKey(file.url)] = played }
                hasAudio = true
            } else if modeAudio { throw Failure("No audio in cut") }
        } else if modeAudio || clip.soundtrack != nil { throw Failure("Missing audio: \(name)") }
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
    var pictures = segments.compactMap(\.picture)
    let remux = allowVideoRemux ? try await remuxableVideo(spec, originalMode: originalMode, library: library) : nil
    if remux != nil {
        if spec.styles != nil { _ = try loadStyles(spec, root: root) }
    } else if !skipVideo && spec.mode != .copy {
        try await spec.renderGraphics(root: root, duration: cursor.seconds, access: graphics)
        let rendered = try await render(asset, spec, root, canvas, segments: segments, gaps: gaps, library: library, sources: sources, silent: silent)
        composition = rendered.composition
        overlays = rendered.audio
        pictures += rendered.pictures
    } else if audioOnly && !modeAudio && spec.mode != .copy {
        let hasUnmutedLayers = (spec.layers ?? []).contains { $0.enabled != false && $0.audio != nil }
        if hasUnmutedLayers {
            let styles = try loadStyles(spec, root: root)
            let duration = cursor.seconds
            for layer in spec.layers ?? [] where layer.enabled != false && layer.audio != nil {
                let look = try layer.look(in: styles)
                try require(look.kind == .video, "Layer audio requires video")
            }
            try await spec.renderGraphics(root: root, duration: duration, access: graphics, audioOnly: true)
            for layer in spec.layers ?? [] where layer.enabled != false && layer.audio != nil {
                try Task.checkCancellation()
                let a = layer.start ?? 0, b = layer.end ?? duration
                try require(a >= 0 && a < b && b <= duration + 0.0001 && (layer.fade ?? 0) >= 0 && (layer.fadeOut ?? 0) >= 0,
                            "Invalid overlay times")
                if let input = try await VideoLayer.addAudio(layer, to: asset, library: library, duration: duration, silent: silent) {
                    overlays.append(input)
                }
            }
        }
    }
    let added = try await addAudioTracks(spec.audioTracks ?? [], to: asset, library: library, duration: cursor.seconds)
    overlays += added.inputs
    var mainAudio = hasAudio ? [audio] : []
    // An export of this sound alone is mono when the first clip is. A second track would make it stereo.
    let firstSound = audio.segments.first { !$0.isEmpty }?.sourceURL
    let startsInMono = firstSound.flatMap { soundSources[soundKey($0)]?.format }?.mChannelsPerFrame == 1
    let keepsChannels = audioOnly || !overlays.isEmpty || !startsInMono
    if hasAudio && !silent && spec.mode != .copy && keepsChannels {
        mainAudio = try separateFormats(of: audio, in: asset, sources: soundSources)
    }
    let mix = try makeAudioMix(asset, main: mainAudio, voices: added.voices, settings: spec.audio,
                               overlays: overlays, duration: cursor.seconds, silent: silent)
    return Timeline(recipe: spec, asset: asset, composition: composition, mix: mix,
                    duration: cursor, canvas: canvas, preset: preset, firstTransfer: firstTransfer,
                    hasAudio: hasAudio || !overlays.isEmpty, segments: segments, pictures: pictures,
                    remuxVideo: remux)
}
