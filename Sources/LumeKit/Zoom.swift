import CoreGraphics

/// Moves the view to part of a picture. The sides are fractions of the picture
/// from its top left corner. Without them, the view returns to the start.
struct Zoom: Codable {
    let time: Double
    let left, top, width, height: Double?
    /// How long the move takes, in seconds.
    let move: Double?

    enum CodingKeys: String, CodingKey, CaseIterable { case time, left, top, width, height, move }
    static let fields = Fields(CodingKeys.self)

    var moveLength: Double { move ?? 0.5 }

    var area: CGRect? {
        guard let left, let top, let width, let height else { return nil }
        return CGRect(x: left, y: top, width: width, height: height)
    }

    static func check(_ zooms: [Zoom], duration: Double) throws {
        var free = 0.0
        for zoom in zooms {
            let sides = [zoom.left, zoom.top, zoom.width, zoom.height].compactMap { $0 }
            try require(sides.isEmpty || sides.count == 4, "A zoom needs left, top, width and height, or none of them")
            if let area = zoom.area {
                try require(area.minX >= 0 && area.minY >= 0 && (zoom.width ?? 0) > 0 && (zoom.height ?? 0) > 0 &&
                            area.maxX <= 1.00001 && area.maxY <= 1.00001, "A zoom must stay inside the picture, from 0 to 1")
            }
            try require(zoom.moveLength >= 0 && zoom.time >= 0 && zoom.time < duration, "Zoom outside its clip or layer")
            try require(zoom.time >= free - 0.000001, "A zoom starts before the previous one has finished moving")
            free = zoom.time + zoom.moveLength
        }
    }
}

extension [Zoom] {
    /// The visible part of a picture, in pixels from its bottom left. `start` sets the shape.
    func view(at time: Double, from start: CGRect, picture: CGSize) -> CGRect {
        var view = start
        for zoom in self where zoom.time <= time {
            let target = zoom.area.map { fit($0, start: start, picture: picture) } ?? start
            var progress = 1.0
            if zoom.moveLength > 0 { progress = Swift.min(1, (time - zoom.time) / zoom.moveLength) }
            progress = progress * progress * (3 - 2 * progress)
            func mix(_ a: Double, _ b: Double) -> Double { a + (b - a) * progress }
            view = CGRect(x: mix(view.minX, target.minX), y: mix(view.minY, target.minY),
                          width: mix(view.width, target.width), height: mix(view.height, target.height))
        }
        return view
    }

    /// The smallest view that shows the whole area without leaving the picture.
    private func fit(_ area: CGRect, start: CGRect, picture: CGSize) -> CGRect {
        let shape = start.width / start.height
        let width = Swift.min(start.width, Swift.max(area.width * picture.width, area.height * picture.height * shape))
        let height = width / shape
        func position(_ center: Double, _ length: Double, _ limit: Double) -> Double {
            guard length < limit else { return (limit - length) / 2 }
            return Swift.min(limit - length, Swift.max(0, center - length / 2))
        }
        return CGRect(x: position(area.midX * picture.width, width, picture.width),
                      y: position((1 - area.midY) * picture.height, height, picture.height),
                      width: width, height: height)
    }
}

/// Maps one rectangle onto another of the same shape.
func mapping(_ source: CGRect, onto target: CGRect) -> CGAffineTransform {
    let scale = target.width / source.width
    return CGAffineTransform(a: scale, b: 0, c: 0, d: scale,
                             tx: target.minX - source.minX * scale, ty: target.minY - source.minY * scale)
}
