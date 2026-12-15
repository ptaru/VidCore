import Foundation

/// SMPTE ST 2086 mastering display colour volume. Chromaticities are in 0.00002 units and
/// luminance in 0.0001 cd/m², as in SEI type 137, ISO `mdcv`, and Core Media
/// `MasteringDisplayColorVolume`, which carry the primaries in green, blue, red order.
public struct MasteringDisplayColorVolume: Equatable, Hashable, Sendable {
    public struct Chromaticity: Equatable, Hashable, Sendable {
        public var x: UInt16
        public var y: UInt16
        public init(x: UInt16, y: UInt16) {
            self.x = x
            self.y = y
        }

        /// From CIE 1931 coordinates, as Matroska stores them.
        public init(cieX x: Double, cieY y: Double) {
            self.init(x: Self.units(x), y: Self.units(y))
        }

        static func units(_ value: Double) -> UInt16 {
            UInt16(max(0, min(65_535, (value * 50_000).rounded())))
        }
    }

    public var red: Chromaticity
    public var green: Chromaticity
    public var blue: Chromaticity
    public var whitePoint: Chromaticity
    public var maxLuminance: UInt32
    public var minLuminance: UInt32

    public init(
        red: Chromaticity, green: Chromaticity, blue: Chromaticity, whitePoint: Chromaticity,
        maxLuminance: UInt32, minLuminance: UInt32
    ) {
        self.red = red
        self.green = green
        self.blue = blue
        self.whitePoint = whitePoint
        self.maxLuminance = maxLuminance
        self.minLuminance = minLuminance
    }

    /// From luminance in cd/m², as Matroska stores it.
    public init(
        red: Chromaticity, green: Chromaticity, blue: Chromaticity, whitePoint: Chromaticity,
        maxLuminanceNits: Double, minLuminanceNits: Double
    ) {
        func units(_ nits: Double) -> UInt32 { UInt32(max(0, min(Double(UInt32.max), (nits * 10_000).rounded()))) }
        self.init(
            red: red, green: green, blue: blue, whitePoint: whitePoint,
            maxLuminance: units(maxLuminanceNits), minLuminance: units(minLuminanceNits))
    }

    /// Parses the 24-byte SEI/`mdcv` payload. The SEI only recommends green, blue, red order,
    /// so primaries are assigned by coordinates: red has the largest x, green the largest y.
    public init?(payload: Data) {
        let bytes = [UInt8](payload)
        guard bytes.count >= 24 else { return nil }
        func u16(_ i: Int) -> UInt16 { UInt16(bytes[i]) << 8 | UInt16(bytes[i + 1]) }
        func u32(_ i: Int) -> UInt32 { UInt32(u16(i)) << 16 | UInt32(u16(i + 2)) }
        var primaries = (0..<3).map { Chromaticity(x: u16($0 * 4), y: u16($0 * 4 + 2)) }
        if let r = primaries.indices.max(by: { primaries[$0].x < primaries[$1].x }) {
            red = primaries.remove(at: r)
        } else {
            return nil
        }
        let g = primaries[0].y >= primaries[1].y ? 0 : 1
        green = primaries[g]
        blue = primaries[1 - g]
        whitePoint = Chromaticity(x: u16(12), y: u16(14))
        maxLuminance = u32(16)
        minLuminance = u32(20)
    }

    /// The 24-byte big-endian payload in green, blue, red order.
    public var payload: Data {
        var data = Data(capacity: 24)
        for c in [green, blue, red, whitePoint] {
            data.appendBigEndian(c.x)
            data.appendBigEndian(c.y)
        }
        data.appendBigEndian(maxLuminance)
        data.appendBigEndian(minLuminance)
        return data
    }
}

/// CTA-861.3 content light level: MaxCLL and MaxFALL in cd/m².
public struct ContentLightLevel: Equatable, Hashable, Sendable {
    public var maxCLL: UInt16
    public var maxFALL: UInt16

    public init(maxCLL: UInt16, maxFALL: UInt16) {
        self.maxCLL = maxCLL
        self.maxFALL = maxFALL
    }

    /// Parses the 4-byte SEI (payload type 144) or `clli` payload.
    public init?(payload: Data) {
        let bytes = [UInt8](payload)
        guard bytes.count >= 4 else { return nil }
        maxCLL = UInt16(bytes[0]) << 8 | UInt16(bytes[1])
        maxFALL = UInt16(bytes[2]) << 8 | UInt16(bytes[3])
    }

    public var payload: Data {
        var data = Data(capacity: 4)
        data.appendBigEndian(maxCLL)
        data.appendBigEndian(maxFALL)
        return data
    }
}

extension Data {
    mutating func appendBigEndian<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
    }
}
