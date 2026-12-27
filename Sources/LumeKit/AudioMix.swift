import AVFoundation

struct VolumeKey: Codable {
    let time, volume: Double

    enum CodingKeys: String, CodingKey, CaseIterable { case time, volume }
    static let fields = Fields(CodingKeys.self)
}

struct Ducking: Decodable {
    let thresholdDB, floor, attack, hold, release: Double

    enum CodingKeys: String, CodingKey, CaseIterable { case thresholdDB, floor, attack, hold, release }
    static let fields = Fields(CodingKeys.self)

    func check() throws {
        try require((-120...0).contains(thresholdDB) && (0...1).contains(floor) &&
                    attack > 0 && hold >= 0 && release > 0, "Invalid ducking settings")
    }

    func gain(at time: Double, ranges: [Range<Double>]) -> Double {
        var factor = 1.0
        for range in ranges {
            if time < range.lowerBound - attack { break }
            if time > range.upperBound + release { continue }
            if time < range.lowerBound {
                factor = min(factor, (range.lowerBound-time)/attack)
            } else if time > range.upperBound {
                factor = min(factor, (time-range.upperBound)/release)
            } else {
                return floor
            }
        }
        return floor + factor*(1-floor)
    }
}

struct AudioSettings: Decodable {
    let volume, fadeIn, fadeOut: Double?
    let keyframes: [VolumeKey]?
    let ducking: Ducking?

    enum CodingKeys: String, CodingKey, CaseIterable { case volume, fadeIn, fadeOut, keyframes, ducking }
    static let fields = Fields(CodingKeys.self, nested: ["keyframes": VolumeKey.fields, "ducking": Ducking.fields])

    func check(duration: Double) throws {
        try require((0...1).contains(volume ?? 1) && (fadeIn ?? 0) >= 0 && (fadeOut ?? 0) >= 0 &&
                    (fadeIn ?? 0) + (fadeOut ?? 0) <= duration + 1e-6, "Invalid volume or audio fade")
        var previous = -1.0
        for key in keyframes ?? [] {
            try require(key.time >= 0 && key.time <= duration && key.time > previous &&
                        (0...1).contains(key.volume), "Invalid volume keyframe")
            previous = key.time
        }
        try ducking?.check()
    }

    func gain(at time: Double, duration: Double) -> Double {
        var value = volume ?? 1
        var last = 0.0
        for key in keyframes ?? [] {
            if time < key.time {
                value += (key.volume-value)*(time-last)/(key.time-last)
                break
            }
            value = key.volume
            last = key.time
        }
        if let fadeIn, fadeIn > 0 { value *= min(1, time/fadeIn) }
        if let fadeOut, fadeOut > 0 { value *= min(1, max(0, duration-time)/fadeOut) }
        return value
    }
}

struct MixInput {
    let track: AVCompositionTrack
    let settings: AudioSettings
    let start, duration: Double

    func check(hasSidechain: Bool) throws {
        try settings.check(duration: duration)
        try require(settings.ducking == nil || hasSidechain, "Ducking needs clips with sound or an audio track with \"voice\": true")
    }

    func parameters(sidechain: [AudioLevels]) -> AVAudioMixInputParameters {
        let parameters = AVMutableAudioMixInputParameters(track: track)
        let duck = settings.ducking
        var ranges = [Range<Double>]()
        if let duck {
            ranges = sidechain.flatMap { $0.activeRanges(threshold: duck.thresholdDB, hold: duck.hold) }.filter {
                $0.upperBound + duck.release > start && $0.lowerBound - duck.attack < start + duration
            }.sorted { $0.lowerBound < $1.lowerBound }
        }
        // Split ramps at exact authored times and sample the product of
        // overlapping fades, volume automation and sidechain gain at 100 Hz.
        var times = [0.0, duration, settings.fadeIn ?? 0, duration - (settings.fadeOut ?? 0)]
        times += (settings.keyframes ?? []).map(\.time)
        if duck != nil || settings.keyframes != nil {
            times += stride(from: 0.0, to: duration, by: 0.01)
        }
        let ticks = Set(times.map { Int64(((start+$0)*60000).rounded()) }).sorted()
        func level(_ tick: Int64) -> Float {
            let t = Double(tick)/60000
            let gain = settings.gain(at: max(0, min(duration, t-start)), duration: duration)
            return Float(gain * (duck?.gain(at: t, ranges: ranges) ?? 1))
        }
        let volumes = ticks.map(level)
        // Set the first volume before the ramps, because it would erase one that starts at the same time.
        parameters.setVolume(volumes[0], at: CMTime(value: ticks[0], timescale: 60000))
        // AVFoundation walks past every earlier ramp to add one, so add the last ramp first.
        // In playing order, an hour of ducked music can take more than a minute.
        for index in ticks.indices.dropFirst().reversed() where volumes[index-1] != volumes[index] {
            let range = CMTimeRange(start: CMTime(value: ticks[index-1], timescale: 60000),
                                    end: CMTime(value: ticks[index], timescale: 60000))
            parameters.setVolumeRamp(fromStartVolume: volumes[index-1], toEndVolume: volumes[index], timeRange: range)
        }
        return parameters
    }
}

/// Ducking follows the clips' sound and every audio track marked as a voice.
/// `silent` still checks the settings, but measures no sound and returns no mix.
func makeAudioMix(_ asset: AVMutableComposition, main: AVCompositionTrack?, voices: [AVCompositionTrack] = [],
                  settings: AudioSettings?, overlays: [MixInput], duration: Double, silent: Bool = false) throws -> AVAudioMix? {
    guard settings != nil || !overlays.isEmpty else { return nil }
    var inputs = overlays
    if let settings {
        guard let main else { throw Failure("Missing main audio") }
        try require(settings.ducking == nil, "Set ducking on an overlay to follow the main audio")
        inputs.append(MixInput(track: main, settings: settings, start: 0, duration: duration))
    }
    let sidechain = [main].compactMap { $0 } + voices
    for input in inputs { try input.check(hasSidechain: !sidechain.isEmpty) }
    if silent { return nil }
    var levels = [AudioLevels]()
    if overlays.contains(where: { $0.settings.ducking != nil }) {
        levels = try [main].compactMap { $0 }.map { try AudioLevels.read(asset, track: $0) } +
            voices.map { try AudioLevels.read(asset, voice: $0) }
    }
    let mix = AVMutableAudioMix()
    mix.inputParameters = inputs.map { $0.parameters(sidechain: levels) }
    return mix
}

/// Places the recipe's audio tracks and returns the ones that count as voices.
func addAudioTracks(_ tracks: [AudioTrack], to asset: AVMutableComposition, library: MediaLibrary,
                    duration: Double) async throws -> (inputs: [MixInput], voices: [AVCompositionTrack]) {
    var inputs = [MixInput]()
    var voices = [AVCompositionTrack]()
    for track in tracks {
        try Task.checkCancellation()
        let source = try await library.open(track.file)
        guard let sound = try await selectAudio(source, preferStereo: true) else { throw Failure("No audio: \(track.file)") }
        let available = try await sound.load(.timeRange)
        let start = track.start ?? 0, offset = track.sourceStart ?? 0
        let length = available.duration.seconds - offset
        try require(start >= 0 && start < duration && offset >= 0 && length > 0, "\(track.file) starts outside the timeline or its file")
        let end = track.end ?? min(duration, start + length)
        // Encoded files can end a few milliseconds early.
        try require(end > start && end <= duration + 0.0001 && end - start <= length + 0.05,
                    "\(track.file) cannot play until \(end). It has \((length * 1000).rounded() / 1000) seconds, and the timeline ends at \(duration)")
        guard let target = asset.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw Failure("Cannot create audio track") }
        let range = CMTimeRange(start: available.start + CMTime(seconds: offset, preferredTimescale: 60000),
                                duration: CMTime(seconds: min(length, end - start), preferredTimescale: 60000))
        try target.insertTimeRange(range, of: sound, at: CMTime(seconds: start, preferredTimescale: 60000))
        let settings = track.audio ?? AudioSettings(volume: nil, fadeIn: nil, fadeOut: nil, keyframes: nil, ducking: nil)
        inputs.append(MixInput(track: target, settings: settings, start: start, duration: end - start))
        if track.voice == true {
            try require(settings.ducking == nil, "A voice cannot have ducking: \(track.file)")
            voices.append(target)
        }
    }
    return (inputs, voices)
}
