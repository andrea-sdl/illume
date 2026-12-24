import Foundation

struct Keyframe: Decodable {
    let time: Double
    let x, y, scale, opacity: Double?
    enum Easing: String, Decodable { case linear, smooth }
    let easing: Easing?

    enum CodingKeys: String, CodingKey, CaseIterable { case time, x, y, scale, opacity, easing }
    static let fields = Fields(CodingKeys.self)
}

struct Pose {
    var x = 0.0, y = 0.0, scale = 1.0, opacity = 1.0

    func transform(in canvas: CGSize, around rect: CGRect) -> CGAffineTransform {
        CGAffineTransform(a: scale, b: 0, c: 0, d: scale,
                          tx: x * canvas.width + (1 - scale) * rect.midX,
                          ty: y * canvas.height + (1 - scale) * rect.midY)
    }
}

struct Animation {
    private struct Stop {
        let time: Double
        let pose: Pose
        let easing: Keyframe.Easing
    }
    private var stops = [Stop]()

    init(_ keys: [Keyframe], duration: Double) throws {
        try require(!keys.isEmpty, "Empty keyframes")
        var pose = Pose()
        for key in keys {
            try require(key.time >= 0 && key.time <= duration + 0.000001,
                        "Keyframe outside layer")
            if let last = stops.last {
                try require(key.time > last.time, "Keyframe times must increase")
            } else if key.time > 0 {
                stops.append(Stop(time: 0, pose: pose, easing: .linear))
            }
            pose.x = key.x ?? pose.x
            pose.y = key.y ?? pose.y
            pose.scale = key.scale ?? pose.scale
            pose.opacity = key.opacity ?? pose.opacity
            try require(pose.scale > 0 && (0...1).contains(pose.opacity),
                        "Invalid keyframe scale or opacity")
            stops.append(Stop(time: key.time, pose: pose, easing: key.easing ?? .linear))
        }
    }

    func pose(at time: Double) -> Pose {
        var previous = stops[0]
        if time <= previous.time { return previous.pose }
        for next in stops.dropFirst() {
            if time < next.time {
                var t = (time - previous.time) / (next.time - previous.time)
                if next.easing == .smooth { t = t * t * (3 - 2 * t) }
                func mix(_ field: KeyPath<Pose, Double>) -> Double {
                    let a = previous.pose[keyPath: field]
                    return a + (next.pose[keyPath: field] - a) * t
                }
                return Pose(x: mix(\.x), y: mix(\.y), scale: mix(\.scale), opacity: mix(\.opacity))
            }
            previous = next
        }
        return previous.pose
    }
}
