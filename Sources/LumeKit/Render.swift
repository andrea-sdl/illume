import AVFoundation
import Metal
import CoreImage
import AppKit

private struct Overlay {
    let layer: Layer
    let image: CIImage
    init(_ l: Layer, _ s: Look, _ canvas: CGSize, _ root: URL) throws {
        layer = l
        let w = canvas.width, h = canvas.height
        let x = s.x ?? 0, y = s.y ?? 0, width = s.width ?? (1-x), height = s.height ?? (1-y)
        let opacity = s.opacity ?? 1
        try require(x >= 0 && y >= 0 && width > 0 && height > 0 && x+width <= 1.00001 && y+height <= 1.00001 && (0...1).contains(opacity), "Invalid box: \(l.style)")
        let box = CGRect(x: x*w, y: y*h, width: width*w, height: height*h)
        let hex = s.color ?? (s.kind == .gradient ? "000000" : "FFFFFF")
        guard hex.count == 6, let rgb = UInt32(hex,radix:16) else { throw Failure("Use RRGGBB") }
        let color = NSColor(srgbRed: CGFloat(rgb >> 16)/255, green: CGFloat((rgb >> 8)&255)/255, blue: CGFloat(rgb&255)/255, alpha: opacity)
        switch s.kind {
        case .gradient:
            guard let gradient = CIFilter(name:"CILinearGradient",parameters:[
                "inputPoint0": CIVector(x:0,y:box.minY), "inputPoint1": CIVector(x:0,y:box.maxY),
                "inputColor0": CIColor(cgColor:color.cgColor),
                "inputColor1": CIColor(cgColor:color.withAlphaComponent(0).cgColor)
            ])?.outputImage else { throw Failure("Gradient failed") }
            image = gradient.cropped(to:box)
        case .text:
            guard let text = l.text, !text.isEmpty else { throw Failure("Missing text") }
            let name = l.font ?? s.font ?? "HelveticaNeue-Bold"
            let size = (s.size ?? 0.06)*h
            guard size > 0, size <= h, let font = NSFont(name:name,size:size) else { throw Failure("Invalid font or size: \(name)") }
            let label = NSAttributedString(string:text,attributes:[.font:font,.foregroundColor:color])
            guard let glyphs = CIFilter(name:"CIAttributedTextImageGenerator",parameters:["inputText":label,"inputScaleFactor":1])?.outputImage
            else { throw Failure("Text rasterization failed") }
            image = Self.place(glyphs,box,false)
        case .image:
            guard let path = l.file, let img = CIImage(contentsOf:root.appendingPathComponent(path),options:[.applyOrientationProperty:true])
            else { throw Failure("Image missing") }
            image = Self.place(img,box,true).alphaScaled(opacity)
        }
    }
    static func place(_ img: CIImage, _ box: CGRect, _ grow: Bool) -> CIImage {
        let r = img.extent
        var k = min(box.width/r.width,box.height/r.height)
        if !grow { k = min(1,k) }
        return img.transformed(by:CGAffineTransform(a:k,b:0,c:0,d:k,tx:box.minX-k*r.minX,ty:box.minY-k*r.minY))
    }
}
private extension CIImage {
    func alphaScaled(_ a: Double) -> CIImage {
        if a == 1 { return self }
        return applyingFilter("CIColorMatrix",parameters:["inputAVector":CIVector(x:0,y:0,z:0,w:a)])
    }
}
func render(_ asset: AVComposition, _ spec: Recipe, _ root: URL, _ canvas: CGSize) throws -> AVVideoComposition {
    guard let gpu = MTLCreateSystemDefaultDevice() else { throw Failure("Metal unavailable") }
    let ctx = CIContext(mtlDevice:gpu,options:[.cacheIntermediates:false,
        .workingFormat:CIFormat.RGBAh, .workingColorSpace:CGColorSpace(name:CGColorSpace.extendedLinearSRGB)!])
    let styles: [String:Look] = try spec.styles.map { try load(root.appendingPathComponent($0)) } ?? [:]
    let duration = asset.duration.seconds
    let overlays = try (spec.layers ?? []).map { layer -> Overlay in
        guard let look = styles[layer.style] else { throw Failure("Unknown style: \(layer.style)") }
        let a = layer.start ?? 0, b = layer.end ?? duration
        try require(a >= 0 && a < b && b <= duration+0.0001 && (layer.fade ?? 0) >= 0, "Invalid overlay times")
        return try Overlay(layer,look,canvas,root)
    }
    let cube = try spec.lut.map { try Cube(String(contentsOf:root.appendingPathComponent($0),encoding:.utf8)) }
    let video = AVMutableVideoComposition(asset:asset,applyingCIFiltersWithHandler: { request in
        autoreleasepool {
            var frame = request.sourceImage
            let extent = frame.extent
            if let cube {
                frame = frame.applyingFilter("CIColorCube",parameters:["inputCubeDimension":cube.n,"inputCubeData":cube.data])
            }
            for overlay in overlays {
                let a = overlay.layer.alpha(request.compositionTime.seconds,duration)
                if a > 0 { frame = overlay.image.alphaScaled(a).composited(over:frame) }
            }
            request.finish(with:frame.cropped(to:extent),context:ctx)
        }
    })
    video.renderSize = canvas
    if let fps = spec.fps { video.frameDuration = CMTime(value:1,timescale:Int32(fps)) }
    let sdr = spec.mode == .sdr
    video.colorPrimaries = sdr ? AVVideoColorPrimaries_ITU_R_709_2 : AVVideoColorPrimaries_ITU_R_2020
    video.colorYCbCrMatrix = sdr ? AVVideoYCbCrMatrix_ITU_R_709_2 : AVVideoYCbCrMatrix_ITU_R_2020
    video.colorTransferFunction = sdr ? AVVideoTransferFunction_ITU_R_709_2 :
        (spec.mode == .hlg ? AVVideoTransferFunction_ITU_R_2100_HLG : AVVideoTransferFunction_SMPTE_ST_2084_PQ)
    return video
}
