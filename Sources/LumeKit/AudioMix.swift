import AVFoundation

struct VolumeKey: Codable {
    let time, volume: Double
}

struct Ducking: Decodable {
    let thresholdDB, floor, attack, hold, release: Double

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

    func parameters(sidechain: AudioLevels?) throws -> AVAudioMixInputParameters {
        try settings.check(duration: duration)
        let parameters = AVMutableAudioMixInputParameters(track: track)
        let duck = settings.ducking
        var ranges = [Range<Double>]()
        if let duck {
            guard let sidechain else { throw Failure("Ducking requires main audio") }
            ranges = sidechain.activeRanges(threshold: duck.thresholdDB, hold: duck.hold).filter {
                $0.upperBound + duck.release > start && $0.lowerBound - duck.attack < start + duration
            }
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
        var previous = ticks[0]
        var value = level(previous)
        parameters.setVolume(value, at: CMTime(value: previous, timescale: 60000))
        for tick in ticks.dropFirst() {
            let next = level(tick)
            if value != next {
                let range = CMTimeRange(start: CMTime(value: previous, timescale: 60000),
                                        end: CMTime(value: tick, timescale: 60000))
                parameters.setVolumeRamp(fromStartVolume: value, toEndVolume: next, timeRange: range)
            }
            previous = tick
            value = next
        }
        return parameters
    }
}

func makeAudioMix(_ asset: AVMutableComposition, main: AVCompositionTrack?,
                  settings: AudioSettings?, overlays: [MixInput], duration: Double) throws -> AVAudioMix? {
    guard settings != nil || !overlays.isEmpty else { return nil }
    var inputs = overlays
    if let settings {
        guard let main else { throw Failure("Missing main audio") }
        try require(settings.ducking == nil, "Set ducking on an overlay to follow the main audio")
        inputs.append(MixInput(track: main, settings: settings, start: 0, duration: duration))
    }
    var levels: AudioLevels?
    if let main, overlays.contains(where: { $0.settings.ducking != nil }) {
        levels = try AudioLevels.read(asset, track: main)
    }
    let mix = AVMutableAudioMix()
    mix.inputParameters = try inputs.map { try $0.parameters(sidechain: levels) }
    return mix
}
