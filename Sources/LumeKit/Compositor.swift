import AVFoundation
import CoreImage

/// Receives the main picture, the output, the request and the time on the finished timeline.
typealias Draw = @Sendable (CVPixelBuffer, CVPixelBuffer, AVAsynchronousVideoCompositionRequest, CMTime) throws -> Void

final class FrameInstruction: NSObject, AVVideoCompositionInstructionProtocol {
    let timeRange: CMTimeRange
    let enablePostProcessing = false
    let containsTweening = true
    let passthroughTrackID = kCMPersistentTrackID_Invalid
    let trackID: CMPersistentTrackID
    let overlays: [CMPersistentTrackID]
    /// Where a clip's sound goes on after its last picture, as phones often record it.
    let gaps: [CMTimeRange]
    var requiredSourceTrackIDs: [NSValue]? { ([trackID] + overlays).map { NSNumber(value: $0) } }
    /// Where this instruction's asset starts on the finished timeline.
    let offset: CMTime
    let draw: Draw

    init(track: AVAssetTrack, duration: CMTime, overlays: [CMPersistentTrackID], gaps: [CMTimeRange], offset: CMTime = .zero, draw: @escaping Draw) {
        timeRange = CMTimeRange(start: .zero, duration: duration)
        trackID = track.trackID
        self.gaps = gaps
        self.overlays = overlays
        self.offset = offset
        self.draw = draw
    }

    func hasNoPicture(at time: CMTime) -> Bool { gaps.contains { $0.containsTime(time) } }
}

// Keep the decoded transfer curve through compositing. The default CI filter
// compositor can clip HLG highlights even when the file carries correct tags.
// PQ LUTs need the original signal. Let AVFoundation continue normalizing
// mixed SDR sources in the standard compositor.
class SignalCompositor: Compositor {
    override var canConformColorOfSourceFrames: Bool { true }
}

// Footage stays in 10-bit 4:2:0. Offering a second format with alpha lets
// AVFoundation use it for the transparent tracks only.
private let transparentFormats: [String: any Sendable] = [
    kCVPixelBufferPixelFormatTypeKey as String: [kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                                                 kCVPixelFormatType_64RGBAHalf],
    kCVPixelBufferMetalCompatibilityKey as String: true
]
final class TransparentCompositor: Compositor {
    override var sourcePixelBufferAttributes: [String: any Sendable]? { transparentFormats }
}
final class TransparentSignalCompositor: SignalCompositor {
    override var sourcePixelBufferAttributes: [String: any Sendable]? { transparentFormats }
}

class Compositor: NSObject, AVVideoCompositing {
    var canConformColorOfSourceFrames: Bool { false }
    let supportsHDRSourceFrames = true
    let supportsWideColorSourceFrames = true
    let requiredPixelBufferAttributesForRenderContext: [String: any Sendable] = [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
        kCVPixelBufferMetalCompatibilityKey as String: true
    ]
    var sourcePixelBufferAttributes: [String: any Sendable]? { requiredPixelBufferAttributesForRenderContext }

    private var lastSource: CVPixelBuffer?

    func renderContextChanged(_ newRenderContext: AVVideoCompositionRenderContext) {}

    func startRequest(_ request: AVAsynchronousVideoCompositionRequest) {
        autoreleasepool {
            guard let instruction = request.videoCompositionInstruction as? FrameInstruction,
                  let source = source(for: request, instruction),
                  let output = request.renderContext.newPixelBuffer() else {
                request.finish(with: Failure("Missing frame or output buffer"))
                return
            }
            do {
                try instruction.draw(source, output, request, request.compositionTime + instruction.offset)
                request.finish(withComposedVideoFrame: output)
            } catch {
                request.finish(with: error)
            }
        }
    }

    /// Holds the last picture in a gap. Anywhere else, a missing picture is a mistake.
    private func source(for request: AVAsynchronousVideoCompositionRequest, _ instruction: FrameInstruction) -> CVPixelBuffer? {
        if let source = request.sourceFrame(byTrackID: instruction.trackID) {
            lastSource = source
            return source
        }
        return instruction.hasNoPicture(at: request.compositionTime) ? lastSource : nil
    }
}
