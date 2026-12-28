import AVFoundation
import CoreMedia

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

private struct SidechainKey: Hashable {
    let thresholdDB, hold: Double
}

private struct RampEvent {
    let time: Double
    let delta: Int
}

func mergeRanges(_ ranges: [Range<Double>]) -> [Range<Double>] {
    guard !ranges.isEmpty else { return [] }
    let sorted = ranges.sorted { $0.lowerBound < $1.lowerBound }
    var merged = [Range<Double>]()
    merged.reserveCapacity(sorted.count)
    var current = sorted[0]
    for range in sorted.dropFirst() {
        if range.lowerBound <= current.upperBound {
            if range.upperBound > current.upperBound {
                current = current.lowerBound..<range.upperBound
            }
        } else {
            merged.append(current)
            current = range
        }
    }
    merged.append(current)
    return merged
}

private func mergedActiveRanges(sidechain: [AudioLevels], threshold: Double, hold: Double) -> [Range<Double>] {
    if sidechain.count == 1 {
        return sidechain[0].activeRanges(threshold: threshold, hold: hold)
    }
    return mergeRanges(sidechain.flatMap { $0.activeRanges(threshold: threshold, hold: hold) })
}

private func partitionPoint<C: RandomAccessCollection>(_ items: C, where predicate: (C.Element) -> Bool) -> C.Index {
    var low = items.startIndex
    var high = items.endIndex
    while low < high {
        let mid = items.index(low, offsetBy: items.distance(from: low, to: high) / 2)
        if predicate(items[mid]) {
            low = items.index(after: mid)
        } else {
            high = mid
        }
    }
    return low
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
        let ranges: [Range<Double>]
        if let duck = settings.ducking {
            ranges = mergedActiveRanges(sidechain: sidechain, threshold: duck.thresholdDB, hold: duck.hold)
        } else {
            ranges = []
        }
        return parameters(mergedRanges: ranges)
    }

    /// Builds exact piecewise-linear volume ramps, subdividing at 100 Hz only where
    /// two or more non-constant factors (keyframes, fade-in, fade-out, ducking) overlap.
    func parameters(mergedRanges: [Range<Double>]) -> AVAudioMixInputParameters {
        let parameters = AVMutableAudioMixInputParameters(track: track)
        let duck = settings.ducking
        let activeRanges: ArraySlice<Range<Double>>
        if let duck, !mergedRanges.isEmpty {
            let minUpper = start - duck.release
            let maxLower = start + duration + duck.attack
            let first = partitionPoint(mergedRanges) { $0.upperBound <= minUpper }
            let last = partitionPoint(mergedRanges) { $0.lowerBound < maxLower }
            activeRanges = first < last ? mergedRanges[first..<last] : mergedRanges[0..<0]
        } else {
            activeRanges = mergedRanges[0..<0]
        }

        guard duration > 0 else {
            let tick = Int64((start * 60000).rounded())
            let t = Double(tick) / 60000
            let gain = settings.gain(at: 0, duration: duration)
            let duckGain = duck.map { $0.gain(at: t, ranges: Array(activeRanges)) } ?? 1
            parameters.setVolume(Float(gain * duckGain), at: CMTime(value: tick, timescale: 60000))
            return parameters
        }

        var events = [RampEvent]()
        let keys = settings.keyframes ?? []
        events.reserveCapacity(6 + keys.count * 2 + activeRanges.count * 4)
        events.append(RampEvent(time: 0, delta: 0))
        events.append(RampEvent(time: duration, delta: 0))

        @inline(__always)
        func addRamp(_ lo: Double, _ hi: Double) {
            let l = max(0, lo)
            let r = min(duration, hi)
            if l < r {
                events.append(RampEvent(time: l, delta: 1))
                events.append(RampEvent(time: r, delta: -1))
            }
        }

        if !keys.isEmpty {
            var prevTime = 0.0
            var prevVolume = settings.volume ?? 1
            for key in keys {
                if key.time > prevTime && key.volume != prevVolume {
                    addRamp(prevTime, key.time)
                }
                prevTime = key.time
                prevVolume = key.volume
            }
        }
        if let fadeIn = settings.fadeIn, fadeIn > 0 {
            addRamp(0, fadeIn)
        }
        if let fadeOut = settings.fadeOut, fadeOut > 0 {
            addRamp(duration - fadeOut, duration)
        }
        if let duck, duck.floor < 1, !activeRanges.isEmpty {
            let first = activeRanges[activeRanges.startIndex]
            addRamp(first.lowerBound - duck.attack - start, first.lowerBound - start)
            var index = activeRanges.startIndex
            var next = activeRanges.index(after: index)
            while next < activeRanges.endIndex {
                let b1 = activeRanges[index].upperBound
                let a2 = activeRanges[next].lowerBound
                if b1 + duck.release <= a2 - duck.attack {
                    addRamp(b1 - start, b1 + duck.release - start)
                    addRamp(a2 - duck.attack - start, a2 - start)
                } else {
                    let cross = min(a2, max(b1, b1 + (a2 - b1) * (duck.release / (duck.attack + duck.release))))
                    addRamp(b1 - start, cross - start)
                    addRamp(cross - start, a2 - start)
                }
                index = next
                next = activeRanges.index(after: index)
            }
            let last = activeRanges[index]
            addRamp(last.upperBound - start, last.upperBound + duck.release - start)
        }

        events.sort { $0.time < $1.time }
        var ticks = [Int64]()
        ticks.reserveCapacity(events.count)

        @inline(__always)
        func appendTick(_ localTime: Double) {
            let tick = Int64(((start + localTime) * 60000).rounded())
            if ticks.last != tick {
                ticks.append(tick)
            }
        }

        var activeCount = 0
        var eventIndex = 0
        while eventIndex < events.count {
            let x0 = events[eventIndex].time
            repeat {
                activeCount += events[eventIndex].delta
                eventIndex += 1
            } while eventIndex < events.count && events[eventIndex].time == x0
            appendTick(x0)
            if activeCount >= 2, eventIndex < events.count {
                let x1 = events[eventIndex].time
                let steps = Int(((x1 - x0) / 0.01).rounded(.down))
                if steps >= 1 {
                    for step in 1...steps {
                        let s = x0 + Double(step) * 0.01
                        if s < x1 { appendTick(s) }
                    }
                }
            }
        }

        let baseVolume = settings.volume ?? 1
        let fadeIn = settings.fadeIn
        let fadeOut = settings.fadeOut
        var keyIndex = 0
        var lastKeyVolume = baseVolume
        var lastKeyTime = 0.0
        var rangeIndex = activeRanges.startIndex

        var volumes = [Float]()
        volumes.reserveCapacity(ticks.count)
        for tick in ticks {
            let t = Double(tick) / 60000
            let local = max(0, min(duration, t - start))
            while keyIndex < keys.count && keys[keyIndex].time <= local {
                lastKeyVolume = keys[keyIndex].volume
                lastKeyTime = keys[keyIndex].time
                keyIndex += 1
            }
            var gain = lastKeyVolume
            if keyIndex < keys.count {
                let key = keys[keyIndex]
                gain += (key.volume - lastKeyVolume) * (local - lastKeyTime) / (key.time - lastKeyTime)
            }
            if let fadeIn, fadeIn > 0 { gain *= min(1, local / fadeIn) }
            if let fadeOut, fadeOut > 0 { gain *= min(1, max(0, duration - local) / fadeOut) }

            var duckGain = 1.0
            if let duck, duck.floor < 1, !activeRanges.isEmpty {
                while rangeIndex < activeRanges.endIndex && t > activeRanges[rangeIndex].upperBound {
                    rangeIndex = activeRanges.index(after: rangeIndex)
                }
                var factor = 1.0
                var inside = false
                if rangeIndex > activeRanges.startIndex {
                    let prev = activeRanges[activeRanges.index(before: rangeIndex)]
                    if t <= prev.upperBound + duck.release {
                        factor = min(factor, (t - prev.upperBound) / duck.release)
                    }
                }
                if rangeIndex < activeRanges.endIndex {
                    let curr = activeRanges[rangeIndex]
                    if t >= curr.lowerBound {
                        inside = true
                    } else if t >= curr.lowerBound - duck.attack {
                        factor = min(factor, (curr.lowerBound - t) / duck.attack)
                    }
                }
                duckGain = inside ? duck.floor : (duck.floor + factor * (1 - duck.floor))
            }
            volumes.append(Float(gain * duckGain))
        }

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
/// `main` has more than one track when clips with different audio formats play one after another.
/// `silent` still checks the settings, but measures no sound and returns no mix.
func makeAudioMix(_ asset: AVMutableComposition, main: [AVCompositionTrack], voices: [AVCompositionTrack] = [],
                  settings: AudioSettings?, overlays: [MixInput], duration: Double, silent: Bool = false) throws -> AVAudioMix? {
    guard settings != nil || !overlays.isEmpty else {
        guard main.count > 1, !silent else { return nil }
        // Without a mix, a video export writes every track by itself.
        let mix = AVMutableAudioMix()
        mix.inputParameters = main.map { AVMutableAudioMixInputParameters(track: $0) }
        return mix
    }
    var inputs = overlays
    if let settings {
        try require(!main.isEmpty, "Missing main audio")
        try require(settings.ducking == nil, "Set ducking on an overlay to follow the main audio")
        inputs += main.map { MixInput(track: $0, settings: settings, start: 0, duration: duration) }
    }
    let hasSidechain = !main.isEmpty || !voices.isEmpty
    for input in inputs { try input.check(hasSidechain: hasSidechain) }
    if silent { return nil }
    var levels = [AudioLevels]()
    if overlays.contains(where: { $0.settings.ducking != nil }) {
        if !main.isEmpty { levels.append(try AudioLevels.read(asset, tracks: main)) }
        levels += try voices.map { try AudioLevels.read(asset, voice: $0) }
    }
    let mix = AVMutableAudioMix()
    var cachedRanges = [SidechainKey: [Range<Double>]]()
    mix.inputParameters = inputs.map { input in
        guard let duck = input.settings.ducking else { return input.parameters(mergedRanges: []) }
        let key = SidechainKey(thresholdDB: duck.thresholdDB, hold: duck.hold)
        let ranges = cachedRanges[key] ?? {
            let computed = mergedActiveRanges(sidechain: levels, threshold: duck.thresholdDB, hold: duck.hold)
            cachedRanges[key] = computed
            return computed
        }()
        return input.parameters(mergedRanges: ranges)
    }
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
