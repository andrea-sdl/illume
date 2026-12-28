import AVFoundation
import AppKit
import CoreImage
import CoreMedia
import ImageIO
import UniformTypeIdentifiers

/// Movies Illume makes for itself. Unused ones are deleted after 30 days.
private func mediaCache() throws -> URL {
    let folder = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        .appendingPathComponent("Illume/media")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder
}

/// The movies and sounds of one timeline. A file cut into many clips is opened once.
/// Each timeline has its own, so a file that changes is read again for the next one.
final class MediaLibrary {
    private let root: URL
    private var assets = [String: AVURLAsset]()

    init(root: URL) { self.root = root }

    func open(_ name: String) async throws -> AVURLAsset {
        if let asset = assets[name] { return asset }
        let asset = try await openMedia(name, root: root)
        assets[name] = asset
        return asset
    }
}

/// Opens a movie or sound named in a recipe.
private func openMedia(_ name: String, root: URL) async throws -> AVURLAsset {
    let file = root.appendingPathComponent(name)
    try require(FileManager.default.isReadableFile(atPath: file.path), "Cannot read \(name)")
    let asset = AVURLAsset(url: file, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
    do {
        _ = try await asset.load(.duration)
    } catch is CancellationError {
        throw CancellationError()
    } catch {
        let reason = (error as NSError).localizedFailureReason ?? error.localizedDescription
        throw Failure("Cannot open \(name). \(reason)")
    }
    return asset
}

/// AVFoundation needs a video track to run a timeline. This one stands in for
/// pictures and plain backgrounds, and its frames are never drawn.
func blankMovie() async throws -> AVURLAsset {
    let cache = try mediaCache()
    let movie = cache.appendingPathComponent("blank.mov")
    if !reuse(movie) {
        let temporary = cache.appendingPathComponent(UUID().uuidString + ".mov")
        defer { try? FileManager.default.removeItem(at: temporary) }
        let writer = try AVAssetWriter(outputURL: temporary, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 64,
            AVVideoColorPropertiesKey: [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                                        AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                                        AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2]])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: 64, kCVPixelBufferHeightKey as String: 64])
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? Failure("Cannot create a background") }
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<30 {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(1)) }
            var buffer: CVPixelBuffer?
            guard let pool = adaptor.pixelBufferPool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess,
                  let buffer, adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(frame), timescale: 30))
            else { throw writer.error ?? Failure("Cannot create a background") }
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: 1, timescale: 1))
        await writer.finishWriting()
        try require(writer.status == .completed, "Cannot create a background")
        // Another export may have finished the same movie first.
        do { try FileManager.default.moveItem(at: temporary, to: movie) } catch where reuse(movie) {}
    }
    return AVURLAsset(url: movie, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
}

/// A picture named in a recipe. Core Image decodes a whole PNG as soon as it opens one, which takes
/// about 0.1 seconds for a 4K screenshot, so a PNG waits until a frame shows it.
final class Picture: @unchecked Sendable {
    private let lock = NSLock()
    private var source: CGImageSource?
    private var loaded: CIImage?
    /// Whether the picture takes memory yet.
    var isLoaded: Bool { lock.withLock { loaded != nil } }

    init(_ name: String, root: URL) throws {
        let file = root.appendingPathComponent(name)
        // Read the bytes now. A source made from a URL maps the file, which breaks if its volume disconnects.
        if let opened = CGImageSourceCreateWithURL(file as CFURL, nil), CGImageSourceGetType(opened) == UTType.png.identifier as CFString,
           let bytes = try? Data(contentsOf: file), let source = CGImageSourceCreateWithData(bytes as CFData, nil),
           CGImageSourceCreateImageAtIndex(source, 0, nil) != nil {
            self.source = source
            return
        }
        guard let picture = CIImage(contentsOf: file, options: [.applyOrientationProperty: true])
        else { throw Failure("Cannot read picture \(name)") }
        loaded = picture.movedToOrigin()
    }

    /// AVFoundation may draw frames concurrently, so only the first one decodes.
    var image: CIImage {
        lock.withLock {
            if let source {
                loaded = CIImage(cgImageSource: source, index: 0, options: [.applyOrientationProperty: true]).movedToOrigin()
                self.source = nil
            }
            return loaded ?? CIImage.empty()
        }
    }
}

/// Adds part of a track at its new speed, then keeps the last frame for `hold` seconds.
/// Returns the time it takes on the timeline.
@discardableResult
func insert(_ range: CMTimeRange, of source: AVAssetTrack, into target: AVMutableCompositionTrack, at start: CMTime,
            speed: Double = 1, hold: Double = 0) throws -> CMTime {
    try target.insertTimeRange(range, of: source, at: start)
    var length = range.duration
    if speed != 1 {
        length = scaled(range.duration, by: speed)
        target.scaleTimeRange(CMTimeRange(start: start, duration: range.duration), toDuration: length)
    }
    guard hold > 0 else { return length }
    // Shorter than any frame, so it holds one picture.
    let moment = CMTime(value: 1, timescale: 600)
    let still = CMTime(seconds: hold, preferredTimescale: 60000)
    try target.insertTimeRange(CMTimeRange(start: range.end - moment, duration: moment), of: source, at: start + length)
    target.scaleTimeRange(CMTimeRange(start: start + length, duration: moment), toDuration: still)
    return length + still
}

/// Adds sound at its new speed without changing its pitch. AVFoundation starts everything
/// after a stretched section slightly late, so this stretches the sound into a file of the
/// exact length and adds that at normal speed.
/// When `silent` is true, scales the track in place without decoding or writing a stretched file.
/// Returns where the timeline's sound comes from.
@discardableResult
func insertSound(_ range: CMTimeRange, of track: AVAssetTrack, from source: AVURLAsset, into target: AVMutableCompositionTrack,
                 at start: CMTime, speed: Double, silent: Bool = false) async throws -> SoundSource {
    if speed == 1 || silent {
        try insert(range, of: track, into: target, at: start, speed: speed)
        return try await SoundSource(track, of: source)
    }
    let sound = try await stretched(range, of: track, from: source, speed: speed, cache: mediaCache())
    guard let ready = try await sound.loadTracks(withMediaType: .audio).first else { throw Failure("Cannot change the speed of sound") }
    try await target.insertTimeRange(ready.load(.timeRange), of: ready, at: start)
    return try await SoundSource(ready, of: sound)
}

/// Where the sound of a clip comes from. A track is only valid while its asset is, so keep the asset.
struct SoundSource {
    let asset: AVAsset
    let track: AVAssetTrack
    let format: AudioStreamBasicDescription?

    init(_ track: AVAssetTrack, of asset: AVAsset) async throws {
        self.asset = asset
        self.track = track
        let formats = try await track.load(.formatDescriptions)
        format = formats.count == 1 ? CMAudioFormatDescriptionGetStreamBasicDescription(formats[0])?.pointee : nil
    }
}

/// The same file has different URLs when one is relative, so compare paths.
func soundKey(_ url: URL) -> String { url.standardizedFileURL.path }

/// Puts the sound of the clips on one track for each audio format, at the same times. When the format
/// changes inside a track, AVFoundation waits up to a third of a second, sometimes forever, and plays
/// volume ramps late. Inserting `track` itself instead of its sources would keep the waits.
/// Returns only `track` when all the sound has one format, or when moving it could change it.
func separateFormats(of track: AVMutableCompositionTrack, in asset: AVMutableComposition,
                     sources: [String: SoundSource]) throws -> [AVMutableCompositionTrack] {
    var groups = [(format: AudioStreamBasicDescription, sounds: [(source: AVAssetTrack, times: CMTimeMapping)])]()
    for segment in track.segments where !segment.isEmpty {
        let times = segment.timeMapping
        // Other sample rates are converted, which moves the sound by a millisecond when it starts after a gap.
        guard let url = segment.sourceURL, let source = sources[soundKey(url)], source.track.trackID == segment.sourceTrackID,
              let format = source.format, format.mSampleRate == 48000, format.mChannelsPerFrame <= 2,
              times.source.duration == times.target.duration else { return [track] }
        if let index = groups.firstIndex(where: { sameFormat($0.format, format) }) {
            groups[index].sounds.append((source.track, times))
        } else {
            groups.append((format, [(source.track, times)]))
        }
    }
    guard groups.count > 1 else { return [track] }
    let separate = try groups.map { group in
        guard let target = asset.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw Failure("Cannot create audio track") }
        for sound in group.sounds {
            try target.insertTimeRange(sound.times.source, of: sound.source, at: sound.times.target.start)
        }
        return target
    }
    asset.removeTrack(track)
    return separate
}
private func sameFormat(_ a: AudioStreamBasicDescription, _ b: AudioStreamBasicDescription) -> Bool {
    a.mFormatID == b.mFormatID && a.mFormatFlags == b.mFormatFlags && a.mChannelsPerFrame == b.mChannelsPerFrame
        && a.mBitsPerChannel == b.mBitsPerChannel && a.mFramesPerPacket == b.mFramesPerPacket
}
private func stretched(_ range: CMTimeRange, of track: AVAssetTrack, from source: AVURLAsset, speed: Double, cache: URL) async throws -> AVURLAsset {
    let info = try source.url.resolvingSymlinksInPath().resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
    let key = digest(["sound 3", source.url.path, String(info.fileSize ?? 0), String(info.contentModificationDate?.timeIntervalSince1970 ?? 0),
                      String(track.trackID), String(range.start.seconds), String(range.duration.seconds), String(speed)])
    let file = cache.appendingPathComponent(key + ".caf")
    if !reuse(file) {
        let composition = AVMutableComposition()
        guard let copy = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw Failure("No audio track") }
        // The stretcher drops out briefly when it starts, so let it start on silence.
        let lead = CMTime(value: 1, timescale: 2)
        copy.insertEmptyTimeRange(CMTimeRange(start: .zero, duration: lead))
        try copy.insertTimeRange(range, of: track, at: lead)
        let length = scaled(range.duration, by: speed)
        copy.scaleTimeRange(CMTimeRange(start: .zero, duration: lead + range.duration), toDuration: scaled(lead, by: speed) + length)
        let output = AVAssetReaderAudioMixOutput(audioTracks: [copy], audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false])
        output.audioTimePitchAlgorithm = .timeDomain
        let reader = try AVAssetReader(asset: composition)
        guard reader.canAdd(output) else { throw Failure("Cannot decode audio") }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? Failure("Cannot decode audio") }
        let temporary = cache.appendingPathComponent(UUID().uuidString + ".caf")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try write(output, skipping: Int((lead.seconds / speed * 48000).rounded()), frames: Int((length.seconds * 48000).rounded()), to: temporary)
        guard reader.status != .failed else { throw reader.error ?? Failure("Cannot decode audio") }
        reader.cancelReading()
        _ = try FileManager.default.replaceItemAt(file, withItemAt: temporary)
        removeOldMovies(in: cache)
    }
    return AVURLAsset(url: file, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
}
/// Writes exactly this many frames. Extra sound is dropped and missing sound is silent.
private func write(_ output: AVAssetReaderOutput, skipping lead: Int, frames: Int, to file: URL) throws {
    guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 2, interleaved: true)
    else { throw Failure("Cannot decode audio") }
    // Not Apple Lossless: AVFoundation sometimes stops forever when it mixes several of those files with music.
    let target = try AVAudioFile(forWriting: file, settings: [
        AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 2,
        AVLinearPCMBitDepthKey: 24, AVLinearPCMIsFloatKey: false], commonFormat: .pcmFormatFloat32, interleaved: true)
    var skip = lead, left = frames
    func add(_ count: Int, fill: (UnsafeMutableRawBufferPointer) throws -> Void) throws {
        guard count > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)),
              let samples = buffer.floatChannelData?[0] else { return }
        buffer.frameLength = AVAudioFrameCount(count)
        try fill(UnsafeMutableRawBufferPointer(start: samples, count: count * 8))
        try target.write(from: buffer)
        left -= count
    }
    while left > 0, let sample = output.copyNextSampleBuffer() {
        try Task.checkCancellation()
        guard let data = sample.dataBuffer else { continue }
        let count = data.dataLength / 8, dropped = min(skip, count)
        skip -= dropped
        try add(min(left, count - dropped)) { bytes in
            try require(CMBlockBufferCopyDataBytes(data, atOffset: dropped * 8, dataLength: bytes.count, destination: bytes.baseAddress!) == noErr,
                        "Could not read PCM samples")
        }
    }
    while left > 0 {
        try add(min(left, 48000)) { bytes in _ = bytes.initializeMemory(as: UInt8.self, repeating: 0) }
    }
}

func scaled(_ time: CMTime, by speed: Double) -> CMTime {
    if speed == 1 { return time }
    return CMTime(seconds: time.seconds / speed, preferredTimescale: 60000)
}

/// AVFoundation measures y from the top, Core Image from the bottom.
func coreImageTransform(_ transform: CGAffineTransform) -> CGAffineTransform {
    let flip = CGAffineTransform(scaleX: 1, y: -1)
    return flip.concatenating(transform).concatenating(flip)
}
func color(_ hex: String, alpha: Double = 1) throws -> NSColor {
    guard hex.count == 6, let rgb = UInt32(hex, radix: 16) else { throw Failure("Use RRGGBB for colors, not \(hex)") }
    return NSColor(srgbRed: CGFloat(rgb >> 16)/255, green: CGFloat((rgb >> 8)&255)/255, blue: CGFloat(rgb&255)/255, alpha: alpha)
}

extension CIImage {
    func movedToOrigin() -> CIImage {
        transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
    }
    func rounded(_ radius: Double) -> CIImage {
        let limit = min(extent.width, extent.height) / 2
        guard radius > 0, let mask = CIFilter(name: "CIRoundedRectangleGenerator", parameters: [
            kCIInputExtentKey: CIVector(cgRect: extent), kCIInputRadiusKey: min(radius, limit),
            kCIInputColorKey: CIColor.white])?.outputImage else { return self }
        return applyingFilter("CISourceInCompositing", parameters: [kCIInputBackgroundImageKey: mask])
    }
}

/// One clip on the finished timeline.
struct Segment {
    enum Content {
        case movie(CGAffineTransform, ToneMapper?)
        case picture(Picture)
        case blank
    }
    let content: Content
    let start: CMTime
    let contain: Bool
    let zooms: [Zoom]
    var isStill: Bool {
        if case .movie = content { return false }
        return true
    }
    var picture: Picture? {
        if case .picture(let picture) = content { return picture }
        return nil
    }
}
extension [Segment] {
    func current(at time: CMTime) -> Segment { last { $0.start <= time } ?? self[0] }
}
