import AVFoundation
import CoreImage

final class FrameInstruction: NSObject, AVVideoCompositionInstructionProtocol {
    let timeRange: CMTimeRange
    let enablePostProcessing = false
    let containsTweening = true
    let passthroughTrackID = kCMPersistentTrackID_Invalid
    private let sourceIDs: [CMPersistentTrackID]
    var requiredSourceTrackIDs: [NSValue]? { sourceIDs.map { NSNumber(value: $0) } }
    let trackID: CMPersistentTrackID
    let draw: @Sendable (CVPixelBuffer, CVPixelBuffer, AVAsynchronousVideoCompositionRequest) throws -> Void

    init(track: AVAssetTrack, duration: CMTime, overlays: [CMPersistentTrackID], draw: @escaping @Sendable (CVPixelBuffer, CVPixelBuffer, AVAsynchronousVideoCompositionRequest) throws -> Void) {
        timeRange = CMTimeRange(start: .zero, duration: duration)
        trackID = track.trackID
        sourceIDs = [track.trackID] + overlays
        self.draw = draw
    }
}

// Keep the decoded transfer curve through compositing. The default CI filter
// compositor can clip HLG highlights even when the file carries correct tags.
// PQ LUTs need the original signal. Let AVFoundation continue normalizing
// mixed SDR sources in the standard compositor.
final class SignalCompositor: Compositor {
    override var canConformColorOfSourceFrames: Bool { true }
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

    func renderContextChanged(_ newRenderContext: AVVideoCompositionRenderContext) {}

    func startRequest(_ request: AVAsynchronousVideoCompositionRequest) {
        autoreleasepool {
            guard let instruction = request.videoCompositionInstruction as? FrameInstruction,
                  let source = request.sourceFrame(byTrackID: instruction.trackID),
                  let output = request.renderContext.newPixelBuffer() else {
                request.finish(with: Failure("Missing frame or output buffer"))
                return
            }
            do {
                try instruction.draw(source, output, request)
                request.finish(withComposedVideoFrame: output)
            } catch {
                request.finish(with: error)
            }
        }
    }
}
