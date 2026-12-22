import AVFoundation
import Metal
import CoreImage
import AppKit

private struct Overlay {
    let layer: Layer
    enum Content {
        case still(CIImage)
        case video(VideoLayer, CGRect, Double)
    }
    let content: Content
    let animation: Animation?
    var video: VideoLayer? {
        if case .video(let video, _, _) = content { return video }
        return nil
    }

    init(_ l: Layer, _ s: Look, _ canvas: CGSize, _ root: URL,
         asset: AVMutableComposition, duration: Double, mode: Mode) async throws {
        let length = (l.end ?? duration) - (l.start ?? 0)
        animation = try l.keyframes.map { try Animation($0, duration: length) }
        try require(l.audio == nil || s.kind == .video, "Layer audio requires video")
        try require(l.project == nil || s.kind == .video, "Graphics projects need a video style")
        try require(l.sourceStart == nil || s.kind == .video, "sourceStart requires video")
        layer = l
        let w = canvas.width, h = canvas.height
        let x = s.x ?? 0, y = s.y ?? 0, width = s.width ?? (1-x), height = s.height ?? (1-y)
        let opacity = s.opacity ?? 1
        try require(x >= 0 && y >= 0 && width > 0 && height > 0 && x+width <= 1.00001 && y+height <= 1.00001 && (0...1).contains(opacity), "Invalid box: \(l.style ?? "")")
        let box = CGRect(x: x*w, y: y*h, width: width*w, height: height*h)
        let hex = s.color ?? (s.kind == .gradient ? "000000" : "FFFFFF")
        guard hex.count == 6, let rgb = UInt32(hex,radix:16) else { throw Failure("Use RRGGBB") }
        let color = NSColor(srgbRed: CGFloat(rgb >> 16)/255, green: CGFloat((rgb >> 8)&255)/255, blue: CGFloat(rgb&255)/255, alpha: opacity)
        switch s.kind {
        case .gradient:
            var solid = CIVector(x:0,y:box.minY)
            var clear = CIVector(x:0,y:box.maxY)
            if s.direction == .right {
                solid = CIVector(x:box.maxX,y:0)
                clear = CIVector(x:box.minX,y:0)
            }
            guard let gradient = CIFilter(name:"CILinearGradient",parameters:[
                "inputPoint0": solid, "inputPoint1": clear,
                "inputColor0": CIColor(cgColor:color.cgColor),
                "inputColor1": CIColor(cgColor:color.withAlphaComponent(0).cgColor)
            ])?.outputImage else { throw Failure("Gradient failed") }
            content = .still(gradient.cropped(to:box))
        case .text:
            guard let text = l.text, !text.isEmpty else { throw Failure("Missing text") }
            let name = l.font ?? s.font ?? "HelveticaNeue-Bold"
            let size = (s.size ?? 0.06)*h
            try require(size > 0 && size <= h, "Invalid font size")
            let font: NSFont
            switch name {
            case "system-semibold":
                font = NSFont.systemFont(ofSize: size, weight: .semibold)
            case "system-serif":
                guard let descriptor = NSFont.systemFont(ofSize: size).fontDescriptor.withDesign(.serif),
                      let serif = NSFont(descriptor: descriptor, size: size) else { throw Failure("Missing serif font") }
                font = serif
            default:
                guard let named = NSFont(name: name, size: size) else { throw Failure("Invalid font: \(name)") }
                font = named
            }
            let label = NSMutableAttributedString(string:text,attributes:[.font:font,.foregroundColor:color])
            if let index = l.highlight {
                let words = text.split(whereSeparator: { $0.isWhitespace })
                guard words.indices.contains(index) else { throw Failure("Invalid highlight index") }
                let word = words[index]
                let gold = NSColor(srgbRed: 1, green: 208/255, blue: 100/255, alpha: opacity)
                label.addAttribute(.foregroundColor, value: gold, range: NSRange(word.startIndex..<word.endIndex, in: text))
            }
            guard let glyphs = CIFilter(name:"CIAttributedTextImageGenerator",parameters:["inputText":label,"inputScaleFactor":1])?.outputImage
            else { throw Failure("Text rasterization failed") }
            var title = glyphs
            if s.outline == true {
                // Expand behind the glyphs to keep the fill and punctuation intact.
                let radius = max(1, size * 0.075)
                let border = glyphs.applyingFilter("CIColorMatrix", parameters: [
                    "inputRVector": CIVector(x:0,y:0,z:0,w:0),
                    "inputGVector": CIVector(x:0,y:0,z:0,w:0),
                    "inputBVector": CIVector(x:0,y:0,z:0,w:0)
                ]).applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: radius])
                title = glyphs.composited(over: border).cropped(to: glyphs.extent.insetBy(dx: -radius, dy: -radius))
            }
            content = .still(Self.place(title,box,false,centered: s.centered == true))
        case .image:
            guard let path = l.file, let img = CIImage(contentsOf:root.appendingPathComponent(path),options:[.applyOrientationProperty:true])
            else { throw Failure("Image missing") }
            content = .still(Self.place(img,box,true).alphaScaled(opacity))
        case .video:
            let video = try await VideoLayer(l, in: asset, root: root, duration: duration, mode: mode)
            content = .video(video, box, opacity)
        }
    }
    static func place(_ img: CIImage, _ box: CGRect, _ grow: Bool, centered: Bool = false) -> CIImage {
        let r = img.extent
        var k = min(box.width/r.width,box.height/r.height)
        if !grow { k = min(1,k) }
        var left = box.minX
        if centered { left = box.midX - k*r.width/2 }
        return img.transformed(by:CGAffineTransform(a:k,b:0,c:0,d:k,tx:left-k*r.minX,ty:box.minY-k*r.minY))
    }
}
private extension CIImage {
    func alphaScaled(_ a: Double) -> CIImage {
        if a == 1 { return self }
        return applyingFilter("CIColorMatrix",parameters:["inputAVector":CIVector(x:0,y:0,z:0,w:a)])
    }
    // Browsers blend encoded colors, Core Image blends light. Follow the browser
    // for transparent videos, or shadows and soft edges change weight.
    func blended(over background: CIImage, in space: CGColorSpace) -> CIImage {
        guard let front = matchedFromWorkingSpace(to: space), let back = background.matchedFromWorkingSpace(to: space),
              let result = front.composited(over: back).matchedToWorkingSpace(from: space)
        else { return composited(over: background) }
        return result
    }
}
extension CIImage {
    func applying(_ cube: Cube) -> CIImage {
        applyingFilter("CIColorCube", parameters: ["inputCubeDimension": cube.n, "inputCubeData": cube.data])
    }
}
// CGColorSpace.itur_709 and itur_2020 encode with gamma 2.4, but macOS decodes
// frames carrying the matching SDR tags with gamma 1.96. Ask Core Video for the
// space it assigns to those tags, or exports come out lighter than their source.
func colorSpace(for mode: Mode) -> CGColorSpace? {
    switch mode {
    case .hlg: return CGColorSpace(name: CGColorSpace.itur_2100_HLG)
    case .pq: return CGColorSpace(name: CGColorSpace.itur_2100_PQ)
    default:
        let wide = mode == .sdr2020
        let tags: [CFString: CFString] = [
            kCVImageBufferColorPrimariesKey: wide ? kCVImageBufferColorPrimaries_ITU_R_2020 : kCVImageBufferColorPrimaries_ITU_R_709_2,
            kCVImageBufferTransferFunctionKey: wide ? kCVImageBufferTransferFunction_ITU_R_2020 : kCVImageBufferTransferFunction_ITU_R_709_2,
            kCVImageBufferYCbCrMatrixKey: wide ? kCVImageBufferYCbCrMatrix_ITU_R_2020 : kCVImageBufferYCbCrMatrix_ITU_R_709_2
        ]
        return CVImageBufferCreateColorSpaceFromAttachments(tags as CFDictionary)?.takeRetainedValue()
    }
}
extension Layer {
    /// Graphics projects fill the frame unless a style places them.
    func look(in styles: [String: Look]) throws -> Look {
        guard let style else { return .fullFrame }
        guard let look = styles[style] else { throw Failure("Unknown style: \(style)") }
        return look
    }
}
func render(_ asset: AVMutableComposition, _ spec: Recipe, _ root: URL, _ canvas: CGSize, toneMap: Bool) async throws -> (AVVideoComposition, [MixInput]) {
    guard let gpu = MTLCreateSystemDefaultDevice() else { throw Failure("Metal unavailable") }
    let sdr = spec.mode == .sdr
    guard let space = colorSpace(for: spec.mode),
          let linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB),
          let track = asset.tracks(withMediaType: .video).first else { throw Failure("Missing render configuration") }
    let mapper = try toneMap ? ToneMapper(size: track.naturalSize) : nil
    let centers: [Double] = try spec.focus.map { try load(root.appendingPathComponent($0)) } ?? [0.5]
    let focus = try FocusPath(centers)
    let shots = try await spec.followSpeakers == true ? speakerPath(asset) : spec.shots
    if let last = shots?.last {
        try require(last.time < asset.duration.seconds, "Shot outside timeline")
    }
    let stabilization: Stabilization? = try spec.stabilization.map { try load(root.appendingPathComponent($0)) }
    let display = CGRect(origin: .zero, size: track.naturalSize).applying(track.preferredTransform)
    try stabilization?.check(size: display.size, duration: asset.duration.seconds)
    let ctx = CIContext(mtlDevice: gpu, options: [
        .cacheIntermediates: false, .workingFormat: CIFormat.RGBAh,
        .workingColorSpace: sdr ? linear : space
    ])
    let styles: [String:Look] = try spec.styles.map { try load(root.appendingPathComponent($0)) } ?? [:]
    let duration = asset.duration.seconds
    var prepared = [Overlay]()
    var audio = [MixInput]()
    var trackIDs = [CMPersistentTrackID]()
    for layer in spec.layers ?? [] where layer.enabled != false {
        let look = try layer.look(in: styles)
        let a = layer.start ?? 0, b = layer.end ?? duration
        try require(a >= 0 && a < b && b <= duration+0.0001 && (layer.fade ?? 0) >= 0 && (layer.fadeOut ?? 0) >= 0, "Invalid overlay times")
        let overlay = try await Overlay(layer, look, canvas, root, asset: asset, duration: duration, mode: spec.mode)
        if case .video(let source, _, _) = overlay.content {
            trackIDs.append(source.id)
            if let input = source.audio { audio.append(input) }
        }
        prepared.append(overlay)
    }
    let overlays = prepared
    let cube = try (spec.lut ?? spec.pqLUT).map { try Cube(String(contentsOf:root.appendingPathComponent($0),encoding:.utf8)) }
    // AVFoundation measures y from the top, Core Image from the bottom.
    let flip = CGAffineTransform(scaleX: 1, y: -1)
    let transform = flip.concatenating(track.preferredTransform).concatenating(flip)
    let bounds = CGRect(origin: .zero, size: canvas)
    let video = AVMutableVideoComposition(propertiesOf: asset)
    // Keep AVFoundation from converting standard color before Illume places it in HDR.
    let signal = spec.mode == .sdr2020 || spec.convertSDR == true || overlays.contains { $0.video?.graded == true }
    if overlays.contains(where: { $0.video?.transparent == true }) {
        video.customVideoCompositorClass = signal ? TransparentSignalCompositor.self : TransparentCompositor.self
    } else {
        video.customVideoCompositorClass = signal ? SignalCompositor.self : Compositor.self
    }
    // Clips marked convertSDR already go through Core Image. Match their graphics.
    let managed = sdr || spec.mode == .sdr2020 || spec.convertSDR == true
    let white = managed ? nil : Cube(whiteFor: spec.mode)
    video.instructions = [FrameInstruction(track: track, duration: asset.duration, overlays: trackIDs) { source, output, request in
        let time = request.compositionTime.seconds
        var options: [CIImageOption: Any] = [:]
        if !sdr && spec.convertSDR != true { options[.colorSpace] = NSNull() }
        let buffer = try mapper?.convert(source) ?? source
        if toneMap { options[.colorSpace] = space }
        var frame = CIImage(cvPixelBuffer: buffer, options: options).transformed(by: transform)
        frame = frame.transformed(by: CGAffineTransform(translationX: -frame.extent.minX, y: -frame.extent.minY))
        let center = shots?.center(at: time) ?? focus.center(at: time)
        if let stabilization {
            let adjustment = stabilization.transform(at: time, canvas: canvas, focus: center)
            frame = frame.transformed(by: adjustment)
        } else if spec.layout != nil {
            let scale = max(canvas.width / frame.extent.width, canvas.height / frame.extent.height) * (spec.cropZoom ?? 1)
            let width = frame.extent.width * scale
            let left = min(max(0, width * center - canvas.width / 2), max(0, width - canvas.width))
            let bottom = (frame.extent.height * scale - canvas.height) / (spec.cropZoom == nil ? 2 : 1)
            frame = frame.transformed(by: CGAffineTransform(a: scale, b: 0, c: 0, d: scale, tx: -left, ty: -bottom))
        }
        if let cube {
            frame = frame.applying(cube)
        }
        for overlay in overlays {
            let a = overlay.layer.alpha(time,duration)
            guard a > 0 else { continue }
            var image: CIImage
            switch overlay.content {
            case .still(let still):
                image = still
            case .video(let video, let box, let opacity):
                image = Overlay.place(try video.frame(request, managed: managed, white: white), box, true).alphaScaled(opacity)
            }
            var alpha = a
            if let animation = overlay.animation {
                let pose = animation.pose(at: time - (overlay.layer.start ?? 0))
                image = image.transformed(by: pose.transform(in: canvas, around: image.extent))
                alpha *= pose.opacity
            }
            image = image.alphaScaled(alpha)
            if sdr && overlay.video?.transparent == true {
                frame = image.blended(over: frame, in: space)
            } else {
                frame = image.composited(over: frame)
            }
        }
        ctx.render(frame, to: output, bounds: bounds, colorSpace: space)
        // AVPlayer assumes gamma 2.4 for composited SDR frames without a color
        // space, so the review window would look darker than the export.
        if sdr || spec.mode == .sdr2020 {
            CVBufferSetAttachment(output, kCVImageBufferCGColorSpaceKey, space, .shouldPropagate)
        }
    }]
    video.renderSize = canvas
    video.sourceTrackIDForFrameTiming = kCMPersistentTrackID_Invalid
    if let fps = spec.fps { video.frameDuration = CMTime(value:1,timescale:Int32(fps)) }
    video.colorPrimaries = sdr ? AVVideoColorPrimaries_ITU_R_709_2 : AVVideoColorPrimaries_ITU_R_2020
    video.colorYCbCrMatrix = sdr ? AVVideoYCbCrMatrix_ITU_R_709_2 : AVVideoYCbCrMatrix_ITU_R_2020
    video.colorTransferFunction = sdr ? AVVideoTransferFunction_ITU_R_709_2 :
        (spec.mode == .hlg ? AVVideoTransferFunction_ITU_R_2100_HLG : AVVideoTransferFunction_SMPTE_ST_2084_PQ)
    if spec.mode == .sdr2020 {
        video.colorTransferFunction = kCVImageBufferTransferFunction_ITU_R_2020 as String
    }
    return (video, audio)
}
