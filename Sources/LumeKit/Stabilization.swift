import Foundation

struct Stabilization: Decodable {
    struct Correction: Decodable {
        let time, x, y, angle: Double
    }

    let width, height: Double
    let frames: [Correction]

    func check(size: CGSize, duration: Double) throws {
        try require(size.width == width && size.height == height && min(width, height) >= 96,
                    "Stabilization dimensions differ from input")
        guard let first = frames.first, let last = frames.last else { throw Failure("Empty stabilization path") }
        try require(abs(first.time) < 0.1 && abs(last.time-duration) < 0.15,
                    "Stabilization timing differs from input")
        try require(zip(frames,frames.dropFirst()).allSatisfy { $0.time < $1.time },
                    "Stabilization times must increase")
        try require(frames.allSatisfy { abs($0.angle) <= .pi/120 + 0.000001 },
                    "Stabilization tilt exceeds 1.5 degrees")
    }

    // Use the source frame active at the output timestamp, including variable frame rates.
    func correction(at time: Double) -> Correction {
        var low = 0
        var high = frames.count
        while low < high {
            let mid = (low + high) / 2
            if frames[mid].time <= time { low = mid + 1 }
            else { high = mid }
        }
        return frames[max(0,low-1)]
    }

    func transform(at time: Double, canvas: CGSize, focus: Double) -> CGAffineTransform {
        let motion = correction(at: time)
        let zoom = 1.10 * max(canvas.width/width, canvas.height/height)
        let cropWidth = 2 * (canvas.width/zoom/2).rounded()
        let cropHeight = 2 * (canvas.height/zoom/2).rounded()
        // Reserve room for the corners of the rotated crop and interpolation.
        let marginX = ceil(height * abs(sin(motion.angle))/2) + 3
        let marginY = ceil(width * abs(sin(motion.angle))/2) + 3
        let left = min(width-cropWidth-marginX, max(marginX, width*focus-cropWidth/2-motion.x))
        let top = min(height-cropHeight-marginY, max(marginY, (height-cropHeight)/2-motion.y))
        // Camera and crop coordinates start at the top. Core Image starts at the bottom.
        return CGAffineTransform(translationX: -width/2, y: -height/2)
            .concatenating(CGAffineTransform(rotationAngle: -motion.angle))
            .concatenating(CGAffineTransform(translationX: width/2-left, y: top+cropHeight-height/2))
            .concatenating(CGAffineTransform(scaleX: canvas.width/cropWidth, y: canvas.height/cropHeight))
    }
}
