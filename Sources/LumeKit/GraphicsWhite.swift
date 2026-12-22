import Foundation

// Graphics are drawn in sRGB. On an HDR timeline, place their white at 203 nits,
// the reference level of ITU-R BT.2408: 58% of the PQ signal and 75% of HLG.
extension Cube {
    init?(whiteFor mode: Mode) {
        guard mode == .pq || mode == .hlg else { return nil }
        let size = 64
        let steps = (0..<size).map { index -> Double in
            let value = Double(index) / Double(size - 1)
            return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        var values = [Float]()
        values.reserveCapacity(4 * size * size * size)
        for blue in steps {
            for green in steps {
                for red in steps {
                    values += graphicsSignal(red, green, blue, mode: mode).map { Float($0) } + [1]
                }
            }
        }
        n = size
        data = values.withUnsafeBytes { Data($0) }
    }
}

/// Converts linear Rec.709 light, where 1 is graphics white, to a Rec.2020 HDR signal.
func graphicsSignal(_ red: Double, _ green: Double, _ blue: Double, mode: Mode) -> [Double] {
    let wide = [0.6274 * red + 0.3293 * green + 0.0433 * blue,
                0.0691 * red + 0.9195 * green + 0.0114 * blue,
                0.0164 * red + 0.0880 * green + 0.8956 * blue]
    if mode == .pq {
        return wide.map { light in
            let power = pow(light * 203 / 10000, 0.1593017578125)
            return pow((0.8359375 + 18.8515625 * power) / (1 + 18.6875 * power), 78.84375)
        }
    }
    // HLG stores scene light. Undo the system gamma of a 1000 nit display.
    let shown = wide.map { $0 * 0.203 }
    let luminance = 0.2627 * shown[0] + 0.6780 * shown[1] + 0.0593 * shown[2]
    let scale = luminance > 0 ? pow(luminance, 1 / 1.2 - 1) : 0
    return shown.map { light in
        let scene = min(1, light * scale)
        return scene <= 1 / 12.0 ? sqrt(3 * scene) : 0.17883277 * log(12 * scene - 0.28466892) + 0.55991073
    }
}
