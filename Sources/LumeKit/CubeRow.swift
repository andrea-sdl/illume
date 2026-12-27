/// Reads the plain rows of a .cube file, such as "0.25 0.5 1e-3", without making strings.
struct CubeRow {
    let bytes: UnsafeBufferPointer<UInt8>
    private(set) var start = 0

    init(bytes: UnsafeBufferPointer<UInt8>) { self.bytes = bytes }

    /// Moves past a row of three numbers. Returns nil and stays in place for any other line.
    mutating func color() -> SIMD3<Float>? {
        var index = start
        var color = SIMD3<Float>()
        for channel in 0..<3 {
            skipBlanks(&index)
            guard let value = number(&index), isBlank(index) || isEnd(index) else { return nil }
            color[channel] = value
        }
        skipBlanks(&index)
        guard isEnd(index) else { return nil }
        start = index + 1
        return color
    }

    /// Moves past the current line and returns its bytes.
    mutating func skip() -> Slice<UnsafeBufferPointer<UInt8>> {
        var index = start
        while !isEnd(index) { index += 1 }
        defer { start = index + 1 }
        return bytes[start..<index]
    }

    private func isEnd(_ index: Int) -> Bool {
        index >= bytes.count || bytes[index] == UInt8(ascii: "\n") || bytes[index] == UInt8(ascii: "\r")
    }

    private func isBlank(_ index: Int) -> Bool {
        index < bytes.count && (bytes[index] == UInt8(ascii: " ") || bytes[index] == UInt8(ascii: "\t"))
    }

    private func skipBlanks(_ index: inout Int) {
        while isBlank(index) { index += 1 }
    }

    private func digit(_ index: Int) -> UInt8? {
        guard index < bytes.count, (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(bytes[index]) else { return nil }
        return bytes[index] - UInt8(ascii: "0")
    }

    /// Moves past a sign and reports whether it was a minus.
    private func readMinus(_ index: inout Int) -> Bool {
        guard index < bytes.count else { return false }
        let negative = bytes[index] == UInt8(ascii: "-")
        if negative || bytes[index] == UInt8(ascii: "+") { index += 1 }
        return negative
    }

    /// Returns the same value as Float(String), or nil when exact arithmetic cannot promise it.
    private func number(_ index: inout Int) -> Float? {
        let negative = readMinus(&index)
        var whole = 0, digits = 0, power = 0
        while let next = digit(index) {
            whole = whole &* 10 &+ Int(next)
            digits += 1
            index += 1
        }
        guard digits > 0 else { return nil }
        if index < bytes.count, bytes[index] == UInt8(ascii: ".") {
            index += 1
            let first = index
            while let next = digit(index) {
                whole = whole &* 10 &+ Int(next)
                index += 1
            }
            guard index > first else { return nil }
            power = first - index
            digits -= power
        }
        if index < bytes.count, bytes[index] | 0x20 == UInt8(ascii: "e") {
            index += 1
            let small = readMinus(&index)
            let first = index
            var exponent = 0
            while let next = digit(index) {
                exponent = exponent &* 10 &+ Int(next)
                index += 1
            }
            guard (1...3).contains(index - first) else { return nil }
            power += small ? -exponent : exponent
        }
        // Up to 15 digits and 10^22 are exact in Double, so one operation rounds once.
        guard digits <= 15, abs(power) <= 22 else { return nil }
        let scale = Self.powersOfTen[abs(power)]
        let value = power < 0 ? Double(whole) / scale : Double(whole) * scale
        // Rounding again to Float is only wrong halfway between two of its values.
        guard value == 0 || (Double(Float.leastNormalMagnitude)...1e30).contains(value),
              value.bitPattern & 0x1FFF_FFFF != 0x1000_0000 else { return nil }
        return negative ? -Float(value) : Float(value)
    }

    private static let powersOfTen: [Double] = [
        1, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7, 1e8, 1e9, 1e10, 1e11,
        1e12, 1e13, 1e14, 1e15, 1e16, 1e17, 1e18, 1e19, 1e20, 1e21, 1e22
    ]
}
