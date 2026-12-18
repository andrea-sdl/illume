import AVFoundation
import Accelerate
import VideoToolbox
import Foundation

// Estimate small camera motions from a grid of textured luma patches.
// Coordinates are relative to the image center, with y increasing down.
struct Match {
    let x, y, dx, dy: Double
}

struct Motion: Codable {
    let time, x, y, angle: Double
}

func textured(_ old: [UInt8], x: Int, y: Int, width: Int) -> Bool {
    let origin = (y-6)*width+x-6
    var low = 255, high = 0
    for row in 0..<6 {
        for col in 0..<6 {
            let value = Int(old[origin+row*2*width+col*2])
            low = min(low, value)
            high = max(high, value)
        }
    }
    return high-low >= 9
}

enum Estimator: String {
    case baseline, motion, flow, hybrid, smooth

    var refinesPath: Bool { self == .hybrid || self == .smooth }
}

struct TrackingError: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

func makeBuffer(_ width: Int, _ height: Int, _ format: OSType) throws -> CVPixelBuffer {
    var buffer: CVPixelBuffer?
    let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
    let status = CVPixelBufferCreate(nil, width, height, format, attributes, &buffer)
    guard status == kCVReturnSuccess, let buffer else {
        throw TrackingError("Cannot create VideoToolbox buffer (\(status))")
    }
    return buffer
}

// Both processors consume the same grayscale thumbnail as the original tracker.
// Keep the long edge horizontal. The optical flow grid is landscape on this Mac.
struct AnalysisGrid {
    let width: Int
    let height: Int
    var transposed: Bool { height > width }
    var columns: Int { max(width, height) }
    var rows: Int { min(width, height) }

    func fill(_ buffer: CVPixelBuffer, with pixels: [UInt8]) throws {
        guard CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else {
            throw TrackingError("Cannot lock analysis input")
        }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let planar = CVPixelBufferIsPlanar(buffer)
        let base: UnsafeMutableRawPointer?
        let stride: Int
        if planar {
            base = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)
            stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
            guard let uv = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) else {
                throw TrackingError("Missing NV12 chroma")
            }
            memset(uv, 128, CVPixelBufferGetBytesPerRowOfPlane(buffer, 1) * CVPixelBufferGetHeightOfPlane(buffer, 1))
        } else {
            base = CVPixelBufferGetBaseAddress(buffer)
            stride = CVPixelBufferGetBytesPerRow(buffer)
        }
        guard let base else { throw TrackingError("Missing analysis pixels") }
        for y in 0..<rows {
            let row = base.advanced(by: y * stride)
            for x in 0..<columns {
                let index = transposed ? x * width + y : y * width + x
                let luma = pixels[index]
                if planar {
                    row.storeBytes(of: luma, toByteOffset: x, as: UInt8.self)
                } else {
                    let v = Float16(luma) / 255
                    row.storeBytes(of: SIMD4<Float16>(v,v,v,1), toByteOffset: x*8, as: SIMD4<Float16>.self)
                }
            }
        }
    }

    func matches(_ vectors: CVPixelBuffer, step: Int, factor: Double, previous: [UInt8]) throws -> [Match] {
        let w = CVPixelBufferGetWidth(vectors), h = CVPixelBufferGetHeight(vectors)
        guard CVPixelBufferGetPixelFormatType(vectors) == kCVPixelFormatType_TwoComponent16Half,
              abs(w*step-columns) < step, abs(h*step-rows) < step,
              CVPixelBufferLockBaseAddress(vectors, .readOnly) == kCVReturnSuccess else {
            throw TrackingError("Unsupported vector format or dimensions (\(w) × \(h))")
        }
        defer { CVPixelBufferUnlockBaseAddress(vectors, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(vectors) else { throw TrackingError("Missing vectors") }
        let rowBytes = CVPixelBufferGetBytesPerRow(vectors)
        var points = [Match]()
        for y in stride(from: 26, to: height-26, by: 24) {
            for x in stride(from: 26, to: width-26, by: 24) {
                guard textured(previous, x: x, y: y, width: width) else { continue }
                let column = (transposed ? y : x) / step
                let row = (transposed ? x : y) / step
                let pair = base.load(fromByteOffset: row * rowBytes + column * 4, as: SIMD2<Float16>.self)
                let dx = Double(transposed ? pair.y : pair.x) * factor
                let dy = Double(transposed ? pair.x : pair.y) * factor
                guard abs(dx) <= 8 && abs(dy) <= 8 else { continue }
                points.append(Match(x: Double(x-width/2), y: Double(y-height/2), dx: dx, dy: dy))
            }
        }
        return points
    }
}

protocol FrameTracker {
    func advance(_ pixels: [UInt8], previous: [UInt8]?, time: CMTime) async throws -> [Match]
}

@available(macOS 26, *)
final class BlockTracker: FrameTracker {
    let grid: AnalysisGrid
    let session: VTMotionEstimationSession
    var reference: CVReadOnlyPixelBuffer?

    init(_ grid: AnalysisGrid) throws {
        self.grid = grid
        session = try VTMotionEstimationSession(width: UInt32(grid.columns), height: UInt32(grid.rows),
                                                 motionVectorSize: .blockSize16x16, useMultiPassSearch: true)
    }

    func advance(_ pixels: [UInt8], previous: [UInt8]?, time: CMTime) async throws -> [Match] {
        let input = try makeBuffer(grid.columns, grid.rows, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        try grid.fill(input, with: pixels)
        let current = CVReadOnlyPixelBuffer(unsafeBuffer: input)
        defer { reference = current }
        guard let reference, let previous else { return [] }
        let result = try await session.motion(of: current, comparedTo: reference,
                                              flags: .currentBufferWillBeNextReferenceBuffer)
        // The block vectors point from the current frame to the reference.
        return try result.motionVector.withUnsafeBuffer {
            try grid.matches($0, step: 16, factor: -1, previous: previous)
        }
    }
}

@available(macOS 15.4, *)
final class FlowTracker: FrameTracker {
    let grid: AnalysisGrid
    let processor = VTFrameProcessor()
    let destination: VTFrameProcessorOpticalFlow
    let forward: CVPixelBuffer
    var reference: VTFrameProcessorFrame?

    init(_ grid: AnalysisGrid) throws {
        self.grid = grid
        guard let config = VTOpticalFlowConfiguration(frameWidth: grid.columns, frameHeight: grid.rows,
            qualityPrioritization: .normal, revision: .revision1),
            let w = config.destinationPixelBufferAttributes["Width"] as? Int,
            let h = config.destinationPixelBufferAttributes["Height"] as? Int else {
            throw TrackingError("Optical flow configuration unavailable")
        }
        forward = try makeBuffer(w,h,kCVPixelFormatType_TwoComponent16Half)
        let backward = try makeBuffer(w,h,kCVPixelFormatType_TwoComponent16Half)
        guard let flow = VTFrameProcessorOpticalFlow(forwardFlow: forward, backwardFlow: backward) else {
            throw TrackingError("Invalid optical flow buffers")
        }
        destination = flow
        try processor.startSession(configuration: config)
    }

    deinit { processor.endSession() }

    func frame(_ pixels: [UInt8], time: CMTime) throws -> VTFrameProcessorFrame {
        let input = try makeBuffer(grid.columns, grid.rows, kCVPixelFormatType_64RGBAHalf)
        try grid.fill(input, with: pixels)
        guard let current = VTFrameProcessorFrame(buffer: input, presentationTimeStamp: time) else {
            throw TrackingError("Cannot create optical flow input")
        }
        return current
    }

    func advance(_ pixels: [UInt8], previous: [UInt8]?, time: CMTime) async throws -> [Match] {
        let current = try frame(pixels, time: time)
        defer { reference = current }
        guard let reference, let previous else { return [] }
        return try await estimate(reference, current, previous, mode: .sequential)
    }

    func estimate(_ reference: VTFrameProcessorFrame, _ current: VTFrameProcessorFrame,
                  _ previous: [UInt8], mode: VTOpticalFlowParameters.SubmissionMode) async throws -> [Match] {
        guard let parameters = VTOpticalFlowParameters(sourceFrame: reference, nextFrame: current,
            submissionMode: mode, destinationOpticalFlow: destination) else {
            throw TrackingError("Invalid optical flow pair")
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            processor.process(parameters: parameters) { _, error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            }
        }
        // Revision 1 expresses forward displacement in quarter-resolution pixels.
        return try grid.matches(forward, step: 4, factor: 4, previous: previous)
    }
}

// A sparse pair must carry its own reference. Never use the last submitted
// frame as the reference when skipping frames between requests.
@available(macOS 15.4, *)
actor SparseFlow {
    let flow: FlowTracker

    init(grid: AnalysisGrid) throws {
        flow = try FlowTracker(grid)
    }

    func estimate(_ old: [UInt8], _ new: [UInt8], from: CMTime, to: CMTime) async throws -> [Match] {
        let first = try flow.frame(old, time: from)
        let second = try flow.frame(new, time: to)
        return try await flow.estimate(first, second, old, mode: .random)
    }
}

struct FrameMatches {
    let time: Double
    let center: Double
    var matches: [Match]
}

// Hold at most four frames while VideoToolbox works on the first pair.
// The decision depends only on the input, never on when the GPU finishes.
final class HybridTracker {
    let submit: ([UInt8], [UInt8], CMTime, CMTime) -> Task<[Match], Error>
    var pending: Task<[Match], Error>?
    var frames = [FrameMatches]()
    var requests = 0

    init(grid: AnalysisGrid) throws {
        guard #available(macOS 15.4, *) else { throw TrackingError("Hybrid requires macOS 15.4") }
        let worker = try SparseFlow(grid: grid)
        submit = { old, new, from, to in
            Task { try await worker.estimate(old, new, from: from, to: to) }
        }
    }

    func append(_ frame: FrameMatches, old: [UInt8], new: [UInt8], from: CMTime,
                to: CMTime, texturedCount: Int) async throws -> [FrameMatches] {
        if pending == nil {
            let weak = frame.matches.count < 24 || frame.matches.count * 4 < texturedCount * 3
            let fast = frame.matches.filter { abs($0.dx) >= 3 || abs($0.dy) >= 3 }.count
            guard weak || fast * 4 > frame.matches.count else { return [frame] }
            pending = submit(old, new, from, to)
            requests += 1
        }
        frames.append(frame)
        if frames.count < 4 { return [] }
        return try await flush()
    }

    func flush() async throws -> [FrameMatches] {
        guard let pending else { return [] }
        let refined = try await pending.value
        if refined.count >= 6 { frames[0].matches = refined }
        self.pending = nil
        let result = frames
        frames = []
        return result
    }
}

func makeTracker(_ estimator: Estimator, grid: AnalysisGrid) throws -> (any FrameTracker)? {
    switch estimator {
    case .baseline, .hybrid, .smooth: return nil
    case .motion:
        guard #available(macOS 26, *) else { throw TrackingError("Motion estimation requires macOS 26") }
        return try BlockTracker(grid)
    case .flow:
        guard #available(macOS 15.4, *) else { throw TrackingError("Optical flow requires macOS 15.4") }
        return try FlowTracker(grid)
    }
}

func track(_ old: [UInt8], _ new: [UInt8], width: Int, height: Int, texturedCount: inout Int) -> [Match] {
    var matches = [Match]()
    for y in stride(from: 26, to: height-26, by: 24) {
        for x in stride(from: 26, to: width-26, by: 24) {
            let origin = (y-6)*width+x-6
            guard textured(old, x: x, y: y, width: width) else { continue }
            texturedCount += 1
            func cost(_ dx: Int, _ dy: Int, limit: Int = Int.max) -> Int {
                let offset = dy*width+dx
                var sum = 0
                for row in 0..<6 {
                    if sum >= limit { return sum }
                    let start = origin+row*2*width
                    for col in 0..<6 {
                        let i = start+col*2
                        sum += abs(Int(old[i])-Int(new[i+offset]))
                    }
                }
                return sum
            }
            var bx = 0, by = 0, best = cost(0,0)
            // Search nearby offsets densely. Coarse grid jumps can lock on
            // to a different branch or edge, especially on walking footage.
            for dy in -7...7 {
                for dx in -7...7 {
                    let score = cost(dx,dy,limit: best) + abs(dx) + abs(dy)
                    if score < best {
                        bx = dx
                        by = dy
                        best = score
                    }
                }
            }
            best = cost(bx,by)
            if best > 360 { continue }
            func refine(_ minus: Int, _ plus: Int) -> Double {
                // Asymmetric neighbors can bias even an exact integer match.
                guard best != 0 else { return 0 }
                let curvature = minus + plus - 2*best
                guard curvature > 0 else { return 0 }
                return min(0.5,max(-0.5,Double(minus-plus)/(2*Double(curvature))))
            }
            let dx = Double(bx) + refine(cost(bx-1,by),cost(bx+1,by))
            let dy = Double(by) + refine(cost(bx,by-1),cost(bx,by+1))
            matches.append(Match(x: Double(x-width/2), y: Double(y-height/2), dx: dx, dy: dy))
        }
    }
    return matches
}

// Fit translation and roll. A moving subject should not pull the background
// estimate away from the largest group of consistent patches.
func fit(_ points: [Match]) -> (Double, Double, Double) {
    guard points.count >= 6 else { return (0,0,0) }
    var consensus = [Match]()
    for (i,p) in points.enumerated() {
        for stride in [1,3,7] {
            let q = points[(i*13+stride)%points.count]
            let x = q.x-p.x, y = q.y-p.y
            let length = x*x+y*y
            if length < 6400 { continue }
            let roll = (x*(q.dy-p.dy)-y*(q.dx-p.dx))/length
            if abs(roll) > 0.045 { continue }
            func agrees(_ m: Match) -> Bool {
                let a = m.dx-p.dx+roll*(m.y-p.y)
                let b = m.dy-p.dy-roll*(m.x-p.x)
                return a*a+b*b < 1.44
            }
            // Only allocate a group if it improves the consensus.
            var count = 0
            for point in points where agrees(point) { count += 1 }
            if count > consensus.count { consensus = points.filter(agrees) }
        }
    }
    guard consensus.count >= 5 else { return (0,0,0) }
    func mean(_ key: KeyPath<Match, Double>) -> Double {
        consensus.reduce(0) { $0 + $1[keyPath:key] } / Double(consensus.count)
    }
    let x = mean(\.x), y = mean(\.y), dx = mean(\.dx), dy = mean(\.dy)
    var numerator = 0.0, denominator = 0.0
    for m in consensus {
        let u = m.x-x, v = m.y-y
        numerator += u*(m.dy-dy)-v*(m.dx-dx)
        denominator += u*u+v*v
    }
    let roll = numerator / denominator
    return (dx+roll*y,dy-roll*x,roll)
}

func thumbnail(_ buffer: CVPixelBuffer, width: Int, height: Int) throws -> [UInt8] {
    guard CVPixelBufferLockBaseAddress(buffer,.readOnly) == kCVReturnSuccess else { throw CocoaError(.fileReadUnknown) }
    defer { CVPixelBufferUnlockBaseAddress(buffer,.readOnly) }
    var source = vImage_Buffer(data: CVPixelBufferGetBaseAddressOfPlane(buffer,0),
        height: UInt(CVPixelBufferGetHeightOfPlane(buffer,0)), width: UInt(CVPixelBufferGetWidthOfPlane(buffer,0)),
        rowBytes: CVPixelBufferGetBytesPerRowOfPlane(buffer,0))
    var bytes = [UInt8](repeating:0,count:width*height)
    try bytes.withUnsafeMutableBytes { pixels in
        var small = vImage_Buffer(data:pixels.baseAddress,height:UInt(height),width:UInt(width),rowBytes:width)
        guard vImageScale_Planar8(&source,&small,nil,0) == kvImageNoError else { throw CocoaError(.fileReadUnknown) }
    }
    return bytes
}

var arguments = CommandLine.arguments
var estimator = Estimator.baseline
if arguments.count >= 3 && arguments[arguments.count-2] == "--estimator" {
    guard let selected = Estimator(rawValue: arguments.removeLast()) else {
        throw TrackingError("Choose baseline, motion, flow, hybrid or smooth")
    }
    estimator = selected
    arguments.removeLast()
}
guard (2...4).contains(arguments.count) else {
    FileHandle.standardError.write(Data("Usage: illume-stabilize input.mov [focus.json [portrait.json]] [--estimator baseline|motion|flow|hybrid|smooth] > motion.json\n".utf8))
    exit(2)
}
let asset = AVURLAsset(url:URL(fileURLWithPath:arguments[1]))
guard let trackInfo = try await asset.loadTracks(withMediaType:.video).first else { throw CocoaError(.fileReadCorruptFile) }
let size = try await trackInfo.load(.naturalSize)
let orientation = try await trackInfo.load(.preferredTransform)
let display = CGRect(origin:.zero,size:size).applying(orientation)
var centers = [Double]()
if arguments.count >= 3 {
    let file = URL(fileURLWithPath: arguments[2])
    centers = try JSONDecoder().decode([Double].self, from: Data(contentsOf: file))
}
let scale = max(size.width,size.height)/480
let width = Int((size.width/scale).rounded()), height = Int((size.height/scale).rounded())
let grid = AnalysisGrid(width: width, height: height)
let tracker = try makeTracker(estimator, grid: grid)
let hybrid = estimator == .hybrid ? try HybridTracker(grid: grid) : nil
var previousTime = CMTime.invalid
let reader = try AVAssetReader(asset:asset)
let output = AVAssetReaderTrackOutput(track:trackInfo,outputSettings:[
    kCVPixelBufferPixelFormatTypeKey as String:kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
])
guard reader.canAdd(output), min(width,height)>48 else { throw CocoaError(.fileReadCorruptFile) }
reader.add(output)
guard reader.startReading() else { throw reader.error ?? CocoaError(.fileReadUnknown) }
var previous: [UInt8]?
var path = [Motion]()
var subject = [Motion]()
var faceOffsets = [Double]()
var faceX = 0.0, faceY = 0.0
var tx = 0.0, ty = 0.0, angle = 0.0
@MainActor
func integrate(_ frame: FrameMatches) {
    let center = frame.center
    let time = frame.time
    if !path.isEmpty {
        var matches = frame.matches
        if !centers.isEmpty {
            // Track the subject separately so the portrait crop can damp
            // facial movement without treating it as camera roll.
            var horizontal = [Double](), vertical = [Double]()
            matches.removeAll { patch in
                let location = CGSize(width:patch.x*scale,height:patch.y*scale).applying(orientation)
                let distance = abs(0.5 + location.width/display.width - center)
                if distance < 0.13 && location.height/display.height < 0.08 {
                    let delta = CGSize(width:patch.dx*scale,height:patch.dy*scale).applying(orientation)
                    horizontal.append(delta.width)
                    vertical.append(delta.height)
                }
                return distance < 0.21
            }
            if horizontal.count >= 4 {
                faceX += horizontal.sorted()[horizontal.count/2]
                faceY += vertical.sorted()[vertical.count/2]
            }
        }
        let (x,y,roll) = fit(matches)
        let shift = CGSize(width:x*scale,height:y*scale).applying(orientation)
        tx += shift.width
        ty += shift.height
        angle += min(0.005,max(-0.005,roll))
    }
    path.append(Motion(time:time,x:tx,y:ty,angle:angle))
    if estimator.refinesPath { faceOffsets.append((center-0.5)*display.width) }
    subject.append(Motion(time:time,x:faceX-center*display.width,y:faceY,angle:0))
}

while let sample = output.copyNextSampleBuffer() {
    guard let buffer = sample.imageBuffer else { continue }
    let current = try thumbnail(buffer,width:width,height:height)
    let time = max(0, sample.presentationTimeStamp.seconds)
    var center = 0.5
    if !centers.isEmpty {
        let position = min(time*5,Double(centers.count-1))
        let index = Int(position)
        let next = min(index+1,centers.count-1)
        center = centers[index] + (centers[next]-centers[index])*(position-Double(index))
    }
    let vectors = try await tracker?.advance(current, previous: previous, time: sample.presentationTimeStamp)
    var texturedCount = 0
    var matches = vectors ?? []
    if let previous, tracker == nil {
        matches = track(previous, current, width: width, height: height, texturedCount: &texturedCount)
    }
    let frame = FrameMatches(time: time, center: center, matches: matches)
    if let hybrid, let previous {
        let ready = try await hybrid.append(frame, old: previous, new: current,
            from: previousTime, to: sample.presentationTimeStamp, texturedCount: texturedCount)
        for item in ready { integrate(item) }
    } else {
        integrate(frame)
    }
    previousTime = sample.presentationTimeStamp
    previous = current
}
if let hybrid {
    for frame in try await hybrid.flush() { integrate(frame) }
    FileHandle.standardError.write(Data("Optical flow pairs: \(hybrid.requests) of \(path.count-1)\n".utf8))
}
if let error = reader.error { throw error }
guard path.count > 1 else { throw CocoaError(.fileReadCorruptFile) }
let sigma = 0.6
let radius = Int(ceil(3*sigma*Double(path.count)/max(0.1,path.last!.time)))
var corrections = [Motion]()
for (index,p) in path.enumerated() {
    var x = 0.0, y = 0.0, roll = 0.0, weight = 0.0
    for q in path[max(0,index-radius)...min(path.count-1,index+radius)] {
        let dt = (q.time-p.time)/sigma
        let w = exp(-0.5*dt*dt)
        x += (q.x-p.x)*w
        y += (q.y-p.y)*w
        roll += (q.angle-p.angle)*w
        weight += w
    }
    let limit = Double.pi/120
    let rotation = min(limit,max(-limit,roll/weight * 0.6))
    corrections.append(Motion(time:p.time,x:x/weight*0.5,y:y/weight*0.5,angle:rotation))
}
// Reduce single-pair noise when the estimator changes. Increase correction
// for small tremors while limiting extra travel during long camera pans.
func refinePath(_ path: [Motion], portrait: Bool) -> [Motion] {
    let knee = display.height / 60
    return path.indices.map { index in
        let p = path[index]
        let before = path[max(0, index-1)]
        let after = path[min(path.count-1, index+1)]
        func smooth(_ key: KeyPath<Motion, Double>) -> Double {
            let value = 0.7*p[keyPath: key] + 0.15*(before[keyPath: key] + after[keyPath: key])
            if portrait { return value * 1.14 }
            return value + 0.35*knee*tanh(value/knee)
        }
        var y = smooth(\.y)
        if portrait {
            // Rotate around the face rather than the center of the sensor.
            y -= sin(p.angle)*faceOffsets[index]
        }
        return Motion(time: p.time, x: smooth(\.x), y: y, angle: p.angle)
    }
}

struct Plan: Encodable {
    let width, height: Int
    let frames: [Motion]
}
if !centers.isEmpty {
    var portrait = [Motion]()
    for (index,p) in subject.enumerated() {
        var x = 0.0, y = 0.0, weight = 0.0
        for q in subject[max(0,index-radius)...min(subject.count-1,index+radius)] {
            let dt = (q.time-p.time)/0.22
            let w = exp(-0.5*dt*dt)
            x += (q.x-p.x)*w
            y += (q.y-p.y)*w
            weight += w
        }
        let camera = corrections[index]
        portrait.append(Motion(time:p.time, x:0.7*x/weight + 0.15*camera.x,
                               y:0.7*y/weight + 0.15*camera.y, angle:camera.angle))
    }
    if estimator.refinesPath { portrait = refinePath(portrait, portrait: true) }
    if arguments.count == 4 {
        let plan = Plan(width:Int(display.width),height:Int(display.height),frames:portrait)
        let url = URL(fileURLWithPath:arguments[3])
        try JSONEncoder().encode(plan).write(to:url,options:.withoutOverwriting)
    }
}
if estimator.refinesPath { corrections = refinePath(corrections, portrait: false) }
let plan = Plan(width:Int(display.width),height:Int(display.height),frames:corrections)
FileHandle.standardOutput.write(try JSONEncoder().encode(plan))
