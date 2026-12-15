import Foundation

public enum NALCodec: Sendable {
    case avc, hevc

    public var headerSize: Int { self == .avc ? 1 : 2 }

    /// `nal_unit_type` from the first header byte.
    public func type(of header: UInt8) -> Int {
        self == .avc ? Int(header & 0x1F) : Int(header >> 1 & 0x3F)
    }
}

public enum NALUnits {
    /// The NAL units of a length-prefixed sample, as in `avcC`/`hvcC` streams. Stops at the
    /// first length that is zero or overruns the data.
    public static func lengthPrefixed(_ data: Data, lengthSize: Int, where include: (UInt8) -> Bool = { _ in true }) -> [Data] {
        guard (1...4).contains(lengthSize) else { return [] }
        var units: [Data] = []
        data.withUnsafeBytes { bytes in
            var offset = 0
            while offset + lengthSize <= bytes.count {
                var length = 0
                for _ in 0..<lengthSize {
                    length = length << 8 | Int(bytes[offset])
                    offset += 1
                }
                guard length > 0, offset + length <= bytes.count else { break }
                if include(bytes[offset]) {
                    let start = data.startIndex + offset
                    units.append(data.subdata(in: start..<(start + length)))
                }
                offset += length
            }
        }
        return units
    }

    /// The NAL units of an Annex B byte stream, split at 3- and 4-byte start codes.
    public static func annexB(_ data: Data, where include: (UInt8) -> Bool = { _ in true }) -> [Data] {
        var units: [Data] = []
        data.withUnsafeBytes { bytes in
            var nalStart: Int?
            func append(until end: Int) {
                // NAL units end in a non-zero byte; zeros before a start code belong to it
                // (a 4-byte start code) or are trailing_zero_8bits.
                var end = end
                while let start = nalStart, end > start, bytes[end - 1] == 0 { end -= 1 }
                guard let start = nalStart, start < end, include(bytes[start]) else { return }
                units.append(data.subdata(in: (data.startIndex + start)..<(data.startIndex + end)))
            }
            var index = 0
            while index + 2 < bytes.count {
                guard bytes[index] == 0, bytes[index + 1] == 0, bytes[index + 2] == 1 else {
                    index += 1
                    continue
                }
                append(until: index)
                index += 3
                nalStart = index
            }
            append(until: bytes.count)
        }
        return units
    }

    public static func split(_ data: Data, lengthSize: Int, where include: (UInt8) -> Bool = { _ in true }) -> [Data] {
        if data.starts(with: [0, 0, 1]) || data.starts(with: [0, 0, 0, 1]) {
            return annexB(data, where: include)
        }
        return lengthPrefixed(data, lengthSize: lengthSize, where: include)
    }
}
