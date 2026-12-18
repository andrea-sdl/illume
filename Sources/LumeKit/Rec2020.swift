import Foundation

// Apple treats the BT.709 and BT.2020 SDR curves as equivalent and may
// signal code 1. For Main10 SDR deliveries we need code 14 in both the
// sample entry and the out-of-band HEVC sequence parameter set.
// Only operate on a fresh output of our own writer, never on a source.
enum Rec2020 {
    static func finish(_ url: URL) throws {
        let file = try FileHandle(forUpdating: url)
        defer { try? file.close() }
        let length = try file.seekToEnd()
        var offset: UInt64 = 0
        while offset + 8 <= length {
            try file.seek(toOffset: offset)
            let header = [UInt8](try file.read(upToCount: 16) ?? Data())
            guard header.count >= 8 else { break }
            var size = header[0..<4].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            if size == 1, header.count == 16 {
                size = header[8..<16].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            }
            guard size >= 8, size <= length - offset else { break }
            if String(decoding: header[4..<8], as: UTF8.self) == "moov" {
                try require(size <= 128 * 1024 * 1024, "Movie metadata too large")
                try file.seek(toOffset: offset)
                var bytes = [UInt8](try file.read(upToCount: Int(size)) ?? Data())
                try require(bytes.count == size, "Incomplete movie metadata")
                let count = try update(&bytes, in: 0..<bytes.count)
                try require(count == 1, "Expected one HEVC video entry")
                try file.seek(toOffset: offset)
                try file.write(contentsOf: Data(bytes))
                return
            }
            offset += size
        }
        throw Failure("Missing movie metadata")
    }

    private static func number(_ bytes: [UInt8], _ range: Range<Int>) -> Int {
        bytes[range].reduce(0) { $0 << 8 | Int($1) }
    }

    private static func update(_ bytes: inout [UInt8], in range: Range<Int>, video: Bool = false) throws -> Int {
        var i = range.lowerBound
        var entries = 0
        var color = false
        var config = false
        while i + 8 <= range.upperBound {
            let size = number(bytes, i..<i+4)
            let end = i + size
            try require(size >= 8 && end <= range.upperBound, "Invalid movie box")
            let kind = String(decoding: bytes[i+4..<i+8], as: UTF8.self)
            switch kind {
            case "moov","trak","mdia","minf","stbl","stsd","hvc1":
                var start = i + 8
                if kind == "stsd" { start += 8 }
                if kind == "hvc1" { start += 78 }
                try require(start <= end, "Truncated sample entry")
                entries += try update(&bytes, in: start..<end, video: kind == "hvc1")
            case "colr" where video:
                try require(size >= 18 && !color, "Invalid color record")
                let format = String(decoding: bytes[i+8..<i+12], as: UTF8.self)
                try require(["nclc","nclx"].contains(format) && number(bytes,i+12..<i+14) == 9 &&
                            [1,14].contains(number(bytes,i+14..<i+16)) && number(bytes,i+16..<i+18) == 9,
                            "Unexpected Rec.2020 color record")
                bytes[i+15] = 14
                color = true
            case "hvcC" where video:
                try require(!config, "Duplicate HEVC configuration")
                try updateConfig(&bytes, in: i+8..<end)
                config = true
            default: break
            }
            i = end
        }
        if video {
            try require(color && config, "Incomplete HEVC color configuration")
            return 1
        }
        return entries
    }

    static func updateConfig(_ bytes: inout [UInt8], in range: Range<Int>) throws {
        let start = range.lowerBound
        try require(range.count >= 23 && bytes[start] == 1 && bytes[start+17] & 7 == 2 &&
                    bytes[start+18] & 7 == 2, "Expected Main10 configuration")
        var cursor = start + 23
        var count = 0
        for _ in 0..<bytes[start+22] {
            try require(cursor+3 <= range.upperBound, "Truncated NAL array")
            let type = bytes[cursor] & 63
            let units = number(bytes,cursor+1..<cursor+3)
            cursor += 3
            for _ in 0..<units {
                try require(cursor+2 <= range.upperBound, "Missing NAL size")
                let size = number(bytes,cursor..<cursor+2)
                cursor += 2
                try require(size >= 2 && cursor+size <= range.upperBound, "Invalid NAL length")
                if type == 33 {
                    try require((bytes[cursor] >> 1) & 63 == 33, "Expected SPS")
                    try updateSignal(&bytes, in: cursor+2..<cursor+size)
                    count += 1
                }
                cursor += size
            }
        }
        try require(count == 1 && cursor == range.upperBound, "Unsupported HEVC configuration")
    }

    // Match the complete 30-bit VUI video_signal_type emitted by VideoToolbox
    // (present, unspecified format, limited range, color description, 9/1/9).
    // Only the transfer byte changes. No change to NAL sizes or escaping.
    static func updateSignal(_ bytes: inout [UInt8], in range: Range<Int>) throws {
        var bits: UInt32 = 0
        var matches = [Int]()
        for index in range {
            for bit in 0..<8 {
                bits = (bits << 1 | UInt32((bytes[index] >> (7-bit)) & 1)) & 0x3fff_ffff
                if bits == 0x35090109 || bits == 0x35090e09 {
                    matches.append(index*8 + bit - 15)
                }
            }
        }
        guard matches.count == 1, let start = matches.first else { throw Failure("Unrecognized HEVC color signal") }
        for i in 0..<8 {
            let mask = UInt8(1 << (7 - (start+i)%8))
            let index = (start+i)/8
            if (14 >> (7-i)) & 1 == 1 { bytes[index] |= mask }
            else { bytes[index] &= ~mask }
        }
    }
}
