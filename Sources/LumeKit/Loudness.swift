import Accelerate
import AVFoundation
import CoreAudio
import CoreMedia
import Foundation

/// Loudness of a stereo mix, measured as ITU-R BS.1770 describes.
public struct Loudness: Encodable, Sendable {
    /// Missing when the mix is silent.
    public let integratedLUFS: Double?
    public let truePeakDB: Double?
    public let seconds: Double

    public var json: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }
}

/// Measures a recipe's mix without exporting it, or the sound of a finished file.
public func measureLoudness(_ path: URL, scope: MediaScope? = nil, graphics access: GraphicsAccess = .denied) async throws -> Loudness {
    try scope?.validate(path)
    let asset: AVAsset
    var mix: AVAudioMix?
    if path.pathExtension.lowercased() == "json" {
        let recipe = try loadRecipe(path)
        try recipe.check()
        try access.check(recipe)
        let root = path.deletingLastPathComponent()
        try scope?.validate(recipe, at: root)
        let timeline = try await prepare(recipe, root: root, scope: scope, graphics: access, audioOnly: true)
        asset = timeline.asset
        mix = timeline.mix
    } else {
        asset = AVURLAsset(url: path)
    }
    return try await measureLoudness(asset: asset, mix: mix, name: path.lastPathComponent)
}

func measureLoudness(asset: AVAsset, mix: AVAudioMix?, name: String) async throws -> Loudness {
    let tracks = try await asset.loadTracks(withMediaType: .audio)
    try require(!tracks.isEmpty, "No audio in \(name)")
    let channels = 2
    let audioSettings: [String: Any] = [
        AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48000, AVNumberOfChannelsKey: channels,
        AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
        AVLinearPCMIsNonInterleaved: true, AVLinearPCMIsBigEndianKey: false]
    let output: AVAssetReaderOutput
    if mix == nil, tracks.count == 1, try await tracks[0].load(.preferredVolume) == 1 {
        output = AVAssetReaderTrackOutput(track: tracks[0], outputSettings: audioSettings)
    } else {
        let mixOutput = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: audioSettings)
        mixOutput.audioMix = mix
        output = mixOutput
    }
    output.alwaysCopiesSampleData = false
    let reader = try AVAssetReader(asset: asset)
    guard reader.canAdd(output) else { throw Failure("Cannot decode audio") }
    reader.add(output)
    guard reader.startReading() else { throw reader.error ?? Failure("Cannot decode audio") }
    var meter = LoudnessMeter(channels: channels)
    let bufferList = AudioBufferList.allocate(maximumBuffers: channels)
    let bufferListSize = AudioBufferList.sizeInBytes(maximumBuffers: channels)
    defer { free(bufferList.unsafeMutablePointer) }
    while let sample = output.copyNextSampleBuffer() {
        try Task.checkCancellation()
        let frameCount = sample.numSamples
        guard frameCount > 0, sample.dataBuffer != nil else { continue }
        var blockBuffer: CMBlockBuffer?
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sample,
            bufferListSizeNeededOut: nil,
            bufferListOut: bufferList.unsafeMutablePointer,
            bufferListSize: bufferListSize,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &blockBuffer
        )
        try require(status == noErr, "Could not read PCM samples")
        try meter.add(bufferList, frames: frameCount)
    }
    guard reader.status == .completed else { throw reader.error ?? Failure("Could not finish measuring") }
    return meter.result()
}

/// Measures ITU-R BS.1770 loudness and 4x oversampled true peak at 48 kHz.
struct LoudnessMeter {
    private static let taps = 12
    private static let carryCount = taps - 1
    private static let phase0Offset = taps / 2 - 1 // tap 5 is the Kronecker delta in phase 0
    private static let stepFrames = 4800
    private static let delayStride = 2 * 2 + 2 // 2 * sections + 2 for vDSP_biquadD

    // The two K-weighting filters and their 48 kHz values come from ITU-R BS.1770.
    // vDSP_biquad_CreateSetupD expects [b0, b1, b2, a1, a2] per cascaded section.
    private static let biquadCoefficients: [Double] = [
        1.53512485958697, -2.69169618940638, 1.19839281085285, -1.69065929318241, 0.73248077421585,
        1.0, -2.0, 1.0, -1.99004745483398, 0.99007225036621
    ]
    private static let biquadSetup: vDSP_biquad_SetupD = {
        guard let setup = vDSP_biquad_CreateSetupD(biquadCoefficients, 2) else {
            fatalError("Failed to create K-weighting biquad setup")
        }
        return setup
    }()

    /// Peaks between samples show up after resampling at four times the rate.
    /// Phase 0 is a Kronecker delta at tap 5; phases 1, 2, 3 are 12-tap Hann-windowed sinc kernels.
    private static let polyphaseKernels: [[Double]] = (1..<4).map { phase in
        let weights = (0..<taps).map { tap -> Double in
            let x = Double(tap - taps / 2 + 1) - Double(phase) / 4
            if x == 0 { return 1 }
            return sin(.pi * x) / (.pi * x) * (0.5 + 0.5 * cos(.pi * x / Double(taps / 2 + 1)))
        }
        let total = weights.reduce(0, +)
        return weights.map { $0 / total }
    }
    /// Evaluate phase 2 (midpoint 0.5-sample shift, largest inter-sample peak) first.
    private static let phaseOrder = [1, 0, 2]
    /// Exact L1 norm per non-zero phase kernel, padded by 1e-12 for FP rounding safety.
    private static let phaseL1: [Double] = polyphaseKernels.map { kernel in
        kernel.reduce(0.0) { $0 + abs($1) } * (1.0 + 1e-12)
    }
    private static let maxPhaseL1: Double = phaseL1.max() ?? 1.0

    let channels: Int
    private var delays: [Double]
    private var carries: [Double]
    private var sampleBuf = [Double]()
    private var workBuf = [Double]()
    private var peak = 0.0
    private var energy = 0.0
    private var steps = [Double]()
    private var frames = 0

    init(channels: Int = 2) {
        precondition(channels > 0, "LoudnessMeter requires at least one channel")
        self.channels = channels
        self.delays = [Double](repeating: 0, count: channels * Self.delayStride)
        self.carries = [Double](repeating: 0, count: channels * Self.carryCount)
    }

    /// Adds interleaved 48 kHz samples (`frames * channels` floats).
    mutating func add(_ samples: [Float]) {
        let count = samples.count / channels
        guard count > 0 else { return }
        samples.withUnsafeBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return }
            addInterleaved(base, frames: count)
        }
    }

    mutating func add(_ buffers: UnsafeMutableAudioBufferListPointer, frames count: Int) throws {
        guard count > 0 else { return }
        if buffers.count == channels {
            let framesInStep = frames % Self.stepFrames
            let newSteps = (framesInStep + count) / Self.stepFrames
            let baseStepIndex = prepareSteps(newSteps: newSteps)
            ensureScratch(frames: count)
            for channel in 0..<channels {
                let buf = buffers[channel]
                try require(Int(buf.mNumberChannels) == 1, "Unexpected channel layout in PCM buffer")
                let available = min(count, Int(buf.mDataByteSize) / MemoryLayout<Float>.stride)
                sampleBuf.withUnsafeMutableBufferPointer { sBuf in
                    let dst = sBuf.baseAddress! + Self.carryCount
                    if available > 0, let raw = buf.mData {
                        vDSP_vspdp(raw.assumingMemoryBound(to: Float.self), 1, dst, 1, vDSP_Length(available))
                    }
                    if available < count {
                        for i in available..<count { dst[i] = 0 }
                    }
                }
                processChannel(channel, frames: count, framesInStep: framesInStep,
                               baseStepIndex: baseStepIndex, newSteps: newSteps)
            }
            frames += count
        } else if buffers.count == 1, Int(buffers[0].mNumberChannels) == channels {
            let buf = buffers[0]
            let available = min(count, Int(buf.mDataByteSize) / (MemoryLayout<Float>.stride * channels))
            if available == count, let raw = buf.mData {
                addInterleaved(raw.assumingMemoryBound(to: Float.self), frames: count)
            } else {
                let framesInStep = frames % Self.stepFrames
                let newSteps = (framesInStep + count) / Self.stepFrames
                let baseStepIndex = prepareSteps(newSteps: newSteps)
                ensureScratch(frames: count)
                let stride = vDSP_Stride(channels)
                for channel in 0..<channels {
                    sampleBuf.withUnsafeMutableBufferPointer { sBuf in
                        let dst = sBuf.baseAddress! + Self.carryCount
                        if available > 0, let raw = buf.mData {
                            let src = raw.assumingMemoryBound(to: Float.self) + channel
                            vDSP_vspdp(src, stride, dst, 1, vDSP_Length(available))
                        }
                        if available < count {
                            for i in available..<count { dst[i] = 0 }
                        }
                    }
                    processChannel(channel, frames: count, framesInStep: framesInStep,
                                   baseStepIndex: baseStepIndex, newSteps: newSteps)
                }
                frames += count
            }
        } else {
            throw Failure("Unexpected PCM buffer layout")
        }
    }

    private mutating func addInterleaved(_ base: UnsafePointer<Float>, frames count: Int) {
        let framesInStep = frames % Self.stepFrames
        let newSteps = (framesInStep + count) / Self.stepFrames
        let baseStepIndex = prepareSteps(newSteps: newSteps)
        ensureScratch(frames: count)
        let stride = vDSP_Stride(channels)
        let n = vDSP_Length(count)
        for channel in 0..<channels {
            sampleBuf.withUnsafeMutableBufferPointer { sBuf in
                let dst = sBuf.baseAddress! + Self.carryCount
                vDSP_vspdp(base + channel, stride, dst, 1, n)
            }
            processChannel(channel, frames: count, framesInStep: framesInStep,
                           baseStepIndex: baseStepIndex, newSteps: newSteps)
        }
        frames += count
    }

    private mutating func ensureScratch(frames count: Int) {
        let neededSamples = Self.carryCount + count
        if sampleBuf.count < neededSamples {
            sampleBuf = [Double](repeating: 0, count: neededSamples)
        }
        if workBuf.count < count {
            workBuf = [Double](repeating: 0, count: count)
        }
    }

    private mutating func prepareSteps(newSteps: Int) -> Int {
        let baseStepIndex = steps.count
        if newSteps > 0 {
            steps.append(energy)
            if newSteps > 1 {
                steps.append(contentsOf: repeatElement(0.0, count: newSteps - 1))
            }
            energy = 0.0
        }
        return baseStepIndex
    }

    private mutating func processChannel(_ channel: Int, frames count: Int,
                                         framesInStep: Int, baseStepIndex: Int, newSteps: Int) {
        let carryOffset = channel * Self.carryCount
        let delayOffset = channel * Self.delayStride
        let n = vDSP_Length(count)

        sampleBuf.withUnsafeMutableBufferPointer { sBuf in
            let sBase = sBuf.baseAddress!
            let inputPtr = sBase + Self.carryCount

            carries.withUnsafeBufferPointer { cBuf in
                sBase.update(from: cBuf.baseAddress! + carryOffset, count: Self.carryCount)
            }

            workBuf.withUnsafeMutableBufferPointer { wBuf in
                let wBase = wBuf.baseAddress!
                delays.withUnsafeMutableBufferPointer { dBuf in
                    vDSP_biquadD(Self.biquadSetup, dBuf.baseAddress! + delayOffset,
                                 inputPtr, 1, wBase, 1, n)
                }

                if newSteps == 0 {
                    var segEnergy = 0.0
                    vDSP_svesqD(wBase, 1, &segEnergy, n)
                    energy += segEnergy
                } else {
                    let firstLen = Self.stepFrames - framesInStep
                    var segEnergy = 0.0
                    vDSP_svesqD(wBase, 1, &segEnergy, vDSP_Length(firstLen))
                    steps[baseStepIndex] += segEnergy

                    var pos = firstLen
                    if newSteps > 1 {
                        for step in 1..<newSteps {
                            vDSP_svesqD(wBase + pos, 1, &segEnergy, vDSP_Length(Self.stepFrames))
                            steps[baseStepIndex + step] += segEnergy
                            pos += Self.stepFrames
                        }
                    }
                    let tailLen = count - pos
                    if tailLen > 0 {
                        vDSP_svesqD(wBase + pos, 1, &segEnergy, vDSP_Length(tailLen))
                        energy += segEnergy
                    }
                }

                // Phase 0 is a Kronecker delta at tap 5, spanning sBase[5 ..< 5 + count].
                var phase0Max = 0.0
                vDSP_maxmgvD(sBase + Self.phase0Offset, 1, &phase0Max, n)
                if phase0Max > peak { peak = phase0Max }

                // Exact max magnitude across sBase[0 ..< 11 + count] for L1-norm skip bound.
                var windowMax = phase0Max
                for i in 0..<Self.phase0Offset {
                    let value = abs(sBase[i])
                    if value > windowMax { windowMax = value }
                }
                for i in (Self.phase0Offset + count)..<(Self.carryCount + count) {
                    let value = abs(sBase[i])
                    if value > windowMax { windowMax = value }
                }

                if windowMax * Self.maxPhaseL1 > peak {
                    for phaseIndex in Self.phaseOrder {
                        guard windowMax * Self.phaseL1[phaseIndex] > peak else { continue }
                        Self.polyphaseKernels[phaseIndex].withUnsafeBufferPointer { kBuf in
                            vDSP_convD(sBase, 1, kBuf.baseAddress!, 1, wBase, 1, n, vDSP_Length(Self.taps))
                        }
                        var phaseMax = 0.0
                        vDSP_maxmgvD(wBase, 1, &phaseMax, n)
                        if phaseMax > peak { peak = phaseMax }
                    }
                }
            }

            carries.withUnsafeMutableBufferPointer { cBuf in
                (cBuf.baseAddress! + carryOffset).update(from: sBase + count, count: Self.carryCount)
            }
        }
    }

    func rawMeasurements() -> (integratedLUFS: Double?, truePeakDB: Double?, seconds: Double) {
        // Blocks last 400 ms and start every 100 ms.
        var blocks = [Double]()
        if steps.count >= 4 {
            blocks = (0...(steps.count - 4)).map { steps[$0..<($0 + 4)].reduce(0, +) / Double(4 * Self.stepFrames) }
        }
        func level(_ power: Double) -> Double { -0.691 + 10 * log10(max(1e-12, power)) }
        func mean(_ values: [Double]) -> Double? { values.isEmpty ? nil : values.reduce(0, +) / Double(values.count) }
        let audible = blocks.filter { level($0) > -70 }
        let integrated = mean(audible).flatMap { average in mean(audible.filter { level($0) > level(average) - 10 }) }
        return (integrated.map(level), peak > 0 ? 20 * log10(peak) : nil, Double(frames) / 48000)
    }

    func result() -> Loudness {
        let raw = rawMeasurements()
        func rounded(_ value: Double) -> Double { (value * 10).rounded() / 10 }
        return Loudness(integratedLUFS: raw.integratedLUFS.map(rounded),
                        truePeakDB: raw.truePeakDB.map(rounded),
                        seconds: (Double(frames) / 48).rounded() / 1000)
    }
}
