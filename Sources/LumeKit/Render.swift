import AVFoundation
import Metal
import CoreImage
import AppKit

private struct Overlay {
    let layer: Layer
    enum Content {
        case still(CIImage)
        case picture(Picture, CGRect, Double)
        case video(VideoLayer, CGRect, Double)
    }
    let content: Content
    let animation: Animation?
    let radius: Double
    let centered: Bool
    var video: VideoLayer? {
        if case .video(let video, _, _) = content { return video }
        return nil
    }

    init(_ l: Layer, _ s: Look, _ canvas: CGSize, _ root: URL, _ library: MediaLibrary,
         asset: AVMutableComposition, duration: Double, mode: Mode, silent: Bool = false) async throws {
        let length = (l.end ?? duration) - (l.start ?? 0)
        animation = try l.keyframes.map { try Animation($0, duration: length) }
        try require(l.audio == nil || s.kind == .video, "Layer audio requires video")
        try require(l.project == nil || s.kind == .video, "Graphics projects need a video style")
        try require((l.sourceStart == nil && l.speed == nil && l.hold == nil) || s.kind == .video, "sourceStart, speed and hold require video")
        try require((l.zooms == nil && s.radius == nil) || s.kind == .video || s.kind == .image, "zooms and radius require an image or video")
        try require((0...1).contains(s.radius ?? 0), "Invalid radius: \(l.style ?? "")")
        try Zoom.check(l.zooms ?? [], duration: length)
        radius = (s.radius ?? 0) * canvas.height
        centered = s.centered == true
        layer = l
        let opacity = s.opacity ?? 1
        let box = try s.box(in: canvas, style: l.style)
        let color = try LumeKit.color(s.color ?? (s.kind == .gradient ? "000000" : "FFFFFF"), alpha: opacity)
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
            content = .still(try drawText(l, s, box: box, canvas: canvas, color: color).image)
        case .image:
            guard let path = l.file else { throw Failure("Image missing") }
            content = .picture(try Picture(path, root: root), box, opacity)
        case .video:
            let video = try await VideoLayer(l, in: asset, library: library, duration: duration, mode: mode, silent: silent)
            content = .video(video, box, opacity)
        }
    }
    /// Fits a picture in its box, then applies the zoom and the rounded corners.
    func show(_ picture: CIImage, in box: CGRect, at time: Double) -> CIImage {
        var image = Self.place(picture, box, true, centered: centered)
        if let zooms = layer.zooms, !zooms.isEmpty {
            let window = image.extent, source = picture.movedToOrigin()
            let view = zooms.view(at: time - (layer.start ?? 0), from: source.extent, picture: source.extent.size)
            image = source.transformed(by: mapping(view, onto: window)).cropped(to: window)
        }
        return image.rounded(radius)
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
/// Draws one line of text. Also returns the font size after shrinking it to fit the box.
func drawText(_ l: Layer, _ s: Look, box: CGRect, canvas: CGSize, color: NSColor) throws -> (image: CIImage, size: Double) {
    guard let text = l.text, !text.isEmpty else { throw Failure("Missing text") }
    let name = l.font ?? s.font ?? "HelveticaNeue-Bold"
    let size = (s.size ?? 0.06)*canvas.height
    try require(size > 0 && size <= canvas.height, "Invalid font size")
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
        let gold = NSColor(srgbRed: 1, green: 208/255, blue: 100/255, alpha: color.alphaComponent)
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
    let placed = Overlay.place(title, box, false, centered: s.centered == true)
    return (placed, size * min(1, placed.extent.height / title.extent.height))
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
extension Look {
    func box(in canvas: CGSize, style: String?) throws -> CGRect {
        let x = x ?? 0, y = y ?? 0, width = width ?? (1 - x), height = height ?? (1 - y)
        try require(x >= 0 && y >= 0 && width > 0 && height > 0 && x + width <= 1.00001 && y + height <= 1.00001 &&
                    (0...1).contains(opacity ?? 1), "Invalid box: \(style ?? "")")
        return CGRect(x: x * canvas.width, y: y * canvas.height, width: width * canvas.width, height: height * canvas.height)
    }
}

/// The same value as `AVVideoComposition(propertiesOf:)`: one frame at the highest rate of any
/// video track, or 30 fps when no rate is known. That initializer also builds an instruction for
/// every cut, which Illume replaces, in time that grows with the square of the number of cuts.
func naturalFrameDuration(of asset: AVComposition) -> CMTime {
    let rate = asset.tracks(withMediaType: .video).map(\.nominalFrameRate).max() ?? 0
    guard rate > 0 else { return CMTime(value: 1, timescale: 30) }
    return CMTime(value: Int64(90000 / Double(rate)), timescale: 90000)
}

func render(_ asset: AVMutableComposition, _ spec: Recipe, _ root: URL, _ canvas: CGSize, segments: [Segment], gaps: [CMTimeRange],
            library: MediaLibrary, sources: [String]?, silent: Bool = false) async throws
    -> (composition: AVVideoComposition, audio: [MixInput], pictures: [Picture]) {
    guard let gpu = MTLCreateSystemDefaultDevice() else { throw Failure("Metal unavailable") }
    let sdr = spec.mode == .sdr
    guard let space = colorSpace(for: spec.mode),
          let linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB),
          let track = asset.tracks(withMediaType: .video).first else { throw Failure("Missing render configuration") }
    let backdrop = CIImage(color: CIColor(cgColor: try color(spec.background ?? "000000").cgColor))
        .cropped(to: CGRect(origin: .zero, size: canvas))
    let centers: [Double] = try spec.focus.map { try load(root.appendingPathComponent($0)) } ?? [0.5]
    let focus = try FocusPath(centers)
    let shots = try await spec.followSpeakers == true ? speakerPath(asset, clips: spec.clips, root: root, sources: sources) : spec.shots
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
    let styles = try loadStyles(spec, root: root)
    let duration = asset.duration.seconds
    var prepared = [Overlay]()
    var audio = [MixInput]()
    var trackIDs = [CMPersistentTrackID]()
    var pictures = [Picture]()
    for layer in spec.layers ?? [] where layer.enabled != false {
        let look = try layer.look(in: styles)
        let a = layer.start ?? 0, b = layer.end ?? duration
        try require(a >= 0 && a < b && b <= duration+0.0001 && (layer.fade ?? 0) >= 0 && (layer.fadeOut ?? 0) >= 0, "Invalid overlay times")
        let overlay = try await Overlay(layer, look, canvas, root, library, asset: asset, duration: duration, mode: spec.mode, silent: silent)
        if case .video(let source, _, _) = overlay.content {
            trackIDs.append(source.id)
            if let input = source.audio { audio.append(input) }
        }
        if case .picture(let picture, _, _) = overlay.content { pictures.append(picture) }
        prepared.append(overlay)
    }
    let overlays = prepared
    let cube = try (spec.lut ?? spec.pqLUT).map { try Cube(String(contentsOf:root.appendingPathComponent($0),encoding:.utf8)) }
    let bounds = CGRect(origin: .zero, size: canvas)
    let video = AVMutableVideoComposition()
    // Keep AVFoundation from converting standard color before Illume places it in HDR.
    let graded = overlays.contains { $0.video?.graded == true }
    let signal = spec.mode == .sdr2020 || spec.convertSDR == true || graded
    if overlays.contains(where: { $0.video?.transparent == true }) {
        video.customVideoCompositorClass = signal ? TransparentSignalCompositor.self : TransparentCompositor.self
    } else {
        video.customVideoCompositorClass = signal ? SignalCompositor.self : Compositor.self
    }
    // Clips marked convertSDR already go through Core Image. Match their graphics.
    let managed = sdr || spec.mode == .sdr2020 || spec.convertSDR == true
    let white = managed || !graded ? nil : Cube(whiteFor: spec.mode)
    @Sendable func place(_ picture: CIImage, _ segment: Segment, at time: Double) -> CIImage {
        let size = picture.extent.size
        let center = shots?.center(at: time) ?? focus.center(at: time)
        var placement = CGAffineTransform.identity
        if let stabilization {
            placement = stabilization.transform(at: time, canvas: canvas, focus: center)
        } else if segment.contain {
            let scale = min(canvas.width / size.width, canvas.height / size.height)
            placement = CGAffineTransform(a: scale, b: 0, c: 0, d: scale, tx: (canvas.width - size.width * scale) / 2,
                                          ty: (canvas.height - size.height * scale) / 2)
        } else if spec.layout != nil {
            let scale = max(canvas.width / size.width, canvas.height / size.height) * (spec.cropZoom ?? 1)
            let width = size.width * scale
            let left = min(max(0, width * center - canvas.width / 2), max(0, width - canvas.width))
            let bottom = (size.height * scale - canvas.height) / (spec.cropZoom == nil ? 2 : 1)
            placement = CGAffineTransform(a: scale, b: 0, c: 0, d: scale, tx: -left, ty: -bottom)
        }
        if !segment.zooms.isEmpty {
            let view = bounds.applying(placement.inverted())
            placement = mapping(segment.zooms.view(at: time - segment.start.seconds, from: view, picture: size), onto: bounds)
        }
        return picture.transformed(by: placement)
    }
    video.instructions = [FrameInstruction(track: track, duration: asset.duration, overlays: trackIDs, gaps: gaps) { source, output, request in
        let time = request.compositionTime.seconds
        let segment = segments.current(at: request.compositionTime)
        var frame: CIImage?
        switch segment.content {
        case .movie(let orientation, let mapper):
            var options: [CIImageOption: Any] = [:]
            if !sdr && spec.convertSDR != true { options[.colorSpace] = NSNull() }
            if mapper != nil { options[.colorSpace] = space }
            let buffer = try mapper?.convert(source) ?? source
            frame = CIImage(cvPixelBuffer: buffer, options: options).transformed(by: orientation).movedToOrigin()
        case .picture(let picture): frame = picture.image
        case .blank: break
        }
        if let picture = frame { frame = place(picture, segment, at: time) }
        if let cube { frame = frame?.applying(cube) }
        // Movies that fill the frame hide the background, so leave their pixels alone.
        var result = frame ?? backdrop
        if case .movie = segment.content, !segment.contain {} else { result = result.composited(over: backdrop) }
        for overlay in overlays {
            let a = overlay.layer.alpha(time,duration)
            guard a > 0 else { continue }
            var image: CIImage
            switch overlay.content {
            case .still(let still):
                image = still
            case .picture(let picture, let box, let opacity):
                image = overlay.show(picture.image, in: box, at: time).alphaScaled(opacity)
            case .video(let video, let box, let opacity):
                image = overlay.show(try video.frame(request, managed: managed, white: white), in: box, at: time).alphaScaled(opacity)
            }
            var alpha = a
            if let animation = overlay.animation {
                let pose = animation.pose(at: time - (overlay.layer.start ?? 0))
                image = image.transformed(by: pose.transform(in: canvas, around: image.extent))
                alpha *= pose.opacity
            }
            image = image.alphaScaled(alpha)
            if sdr && overlay.video?.transparent == true {
                result = image.blended(over: result, in: space)
            } else {
                result = image.composited(over: result)
            }
        }
        ctx.render(result, to: output, bounds: bounds, colorSpace: space)
        // AVPlayer assumes gamma 2.4 for composited SDR frames without a color
        // space, so the review window would look darker than the export.
        if sdr || spec.mode == .sdr2020 {
            CVBufferSetAttachment(output, kCVImageBufferCGColorSpaceKey, space, .shouldPropagate)
        }
    }]
    video.renderSize = canvas
    video.sourceTrackIDForFrameTiming = kCMPersistentTrackID_Invalid
    if let fps = spec.fps {
        video.frameDuration = CMTime(value:1,timescale:Int32(fps))
    } else if spec.clips.contains(where: { !$0.isMovie || $0.speed != nil || $0.hold != nil }) {
        // The timeline's own rate would follow stretched frames.
        video.frameDuration = CMTime(value: 1, timescale: 30)
    } else {
        video.frameDuration = naturalFrameDuration(of: asset)
    }
    video.colorPrimaries = sdr ? AVVideoColorPrimaries_ITU_R_709_2 : AVVideoColorPrimaries_ITU_R_2020
    video.colorYCbCrMatrix = sdr ? AVVideoYCbCrMatrix_ITU_R_709_2 : AVVideoYCbCrMatrix_ITU_R_2020
    video.colorTransferFunction = sdr ? AVVideoTransferFunction_ITU_R_709_2 :
        (spec.mode == .hlg ? AVVideoTransferFunction_ITU_R_2100_HLG : AVVideoTransferFunction_SMPTE_ST_2084_PQ)
    if spec.mode == .sdr2020 {
        video.colorTransferFunction = kCVImageBufferTransferFunction_ITU_R_2020 as String
    }
    return (video, audio, pictures)
}
