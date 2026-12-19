import Foundation

/// Per-frame HDR10+ (SMPTE ST 2094-40) luminance summary for window 0.
public struct HDR10PlusMetadata: Equatable, Sendable {
    /// Clamped peak luminance in cd/m² (100–10,000 nits).
    public let peakNits: Double
    /// Clamped average MaxRGB luminance in cd/m² (0–peakNits).
    public let averageNits: Double

    public init(peakNits: Double, averageNits: Double) {
        self.peakNits = peakNits
        self.averageNits = averageNits
    }
}

public struct HEVCInBandMetadata: Equatable, Sendable {
    /// Raw Dolby Vision RPU payload without the 2-byte HEVC NAL header (starts with `0x19`).
    public let dolbyVisionRPU: Data?
    /// Parsed HDR10+ (ST 2094-40) window-0 metadata, if present in a PREFIX/SUFFIX SEI NAL.
    public let hdr10Plus: HDR10PlusMetadata?

    public init(dolbyVisionRPU: Data? = nil, hdr10Plus: HDR10PlusMetadata? = nil) {
        self.dolbyVisionRPU = dolbyVisionRPU
        self.hdr10Plus = hdr10Plus
    }

    public var isEmpty: Bool {
        dolbyVisionRPU == nil && hdr10Plus == nil
    }

    /// Extracts Dolby Vision RPU and HDR10+ SEI metadata from a length-prefixed (`hvcC`) HEVC access unit.
    public static func extract(from accessUnit: Data, lengthSize: Int) -> HEVCInBandMetadata {
        let units = NALUnits.lengthPrefixed(accessUnit, lengthSize: lengthSize) { header in
            let nalType = NALCodec.hevc.type(of: header)
            return nalType == 62 || nalType == 39 || nalType == 40
        }
        guard !units.isEmpty else { return HEVCInBandMetadata() }

        var rpu: Data?
        var hdr10Plus: HDR10PlusMetadata?

        for nal in units {
            guard nal.count > 2 else { continue }
            let nalType = NALCodec.hevc.type(of: nal[nal.startIndex])
            if nalType == 62, rpu == nil {
                let payload = nal.dropFirst(2)
                if payload.first == 0x19 {
                    rpu = Data(payload)
                }
            } else if (nalType == 39 || nalType == 40), hdr10Plus == nil {
                let rbsp = RBSP.decode(Data(nal.dropFirst(2)))
                if let parsed = parseHDR10PlusFromSEIRBSP(rbsp) {
                    hdr10Plus = parsed
                }
            }
        }
        return HEVCInBandMetadata(dolbyVisionRPU: rpu, hdr10Plus: hdr10Plus)
    }

    /// Walks SEI messages in an unescaped RBSP and parses the first ST 2094-40 (HDR10+) payload.
    private static func parseHDR10PlusFromSEIRBSP(_ rbsp: Data) -> HDR10PlusMetadata? {
        rbsp.withUnsafeBytes { raw -> HDR10PlusMetadata? in
            let bytes = raw.bindMemory(to: UInt8.self)
            for (type, payload) in SEIMessages(rbsp: rbsp) where type == 4 && payload.count >= 10 {
                let start = payload.lowerBound - rbsp.startIndex
                let end = payload.upperBound - rbsp.startIndex
                // ITU-T T.35: country=0xB5, provider=0x003C, oriented=0x0001
                guard bytes[start] == 0xB5,
                      bytes[start + 1] == 0x00, bytes[start + 2] == 0x3C,
                      bytes[start + 3] == 0x00, bytes[start + 4] == 0x01,
                      bytes[start + 5] == 0x04, // application_identifier (ST 2094-40)
                      bytes[start + 6] <= 0x01 else { continue }
                let slice = UnsafeBufferPointer(rebasing: bytes[(start + 7)..<end])
                if let parsed = parseST2094App40(slice) { return parsed }
            }
            return nil
        }
    }

    private static func parseST2094App40(_ payload: UnsafeBufferPointer<UInt8>) -> HDR10PlusMetadata? {
        var reader = BitCursor(payload)
        guard let numWindows = reader.readBits(2), numWindows >= 1 else { return nil }

        // Skip explicit window geometry for additional windows (w = 1..<numWindows):
        // 4 x 16-bit corners + 2 x 16-bit ellipse center + 8-bit rotation_angle + 3 x 16-bit axes + 1-bit overlap_process_option = 153 bits.
        if numWindows > 1 {
            for _ in 1..<numWindows {
                guard reader.skipBits(16 * 4 + 16 + 16 + 8 + 16 * 3 + 1) else { return nil }
            }
        }

        // targeted_system_display_maximum_luminance (27) + actual_peak_luminance_flag (1)
        guard reader.skipBits(27), let hasTargetPeak = reader.readBits(1) else { return nil }
        if hasTargetPeak != 0 {
            guard let rows = reader.readBits(5), let cols = reader.readBits(5) else { return nil }
            guard reader.skipBits(Int(rows) * Int(cols) * 4) else { return nil }
        }

        // Window 0: maxscl[0..2] (3 x 17 bits) in units of 0.1 cd/m² (100,000 = 10,000 nits)
        var maxSclNits = 0.0
        for _ in 0..<3 {
            guard let v = reader.readBits(17) else { return nil }
            maxSclNits = max(maxSclNits, Double(v) / 10.0)
        }
        guard let avgRaw = reader.readBits(17) else { return nil }
        let avgRawNits = Double(avgRaw) / 10.0

        guard let numDist = reader.readBits(4) else { return nil }
        if maxSclNits <= 0.0, numDist > 0 {
            for _ in 0..<numDist {
                guard reader.skipBits(7), let p = reader.readBits(17) else { return nil }
                maxSclNits = max(maxSclNits, Double(p) / 10.0)
            }
        }

        let peakNits = min(max(maxSclNits, 100.0), 10000.0)
        let averageNits = avgRaw > 0 ? min(max(avgRawNits, 0.0), peakNits) : peakNits * 0.25
        return HDR10PlusMetadata(peakNits: peakNits, averageNits: averageNits)
    }
}

private struct BitCursor {
    private let bytes: UnsafeBufferPointer<UInt8>
    private var bitOffset: Int = 0

    init(_ bytes: UnsafeBufferPointer<UInt8>) {
        self.bytes = bytes
    }

    mutating func readBits(_ count: Int) -> UInt32? {
        guard count >= 0, count <= 32, bitOffset + count <= bytes.count * 8 else { return nil }
        var value: UInt32 = 0
        for _ in 0..<count {
            let byteIndex = bitOffset >> 3
            let bitIndex = 7 - (bitOffset & 7)
            value = (value << 1) | UInt32((bytes[byteIndex] >> bitIndex) & 1)
            bitOffset += 1
        }
        return value
    }

    mutating func skipBits(_ count: Int) -> Bool {
        guard count >= 0, bitOffset + count <= bytes.count * 8 else { return false }
        bitOffset += count
        return true
    }
}

/// Objective-C bridge for extracting in-band HEVC metadata from `FFmpegDecoder.mm`.
@objc(MCHEVCInBandMetadata)
public final class MCHEVCInBandMetadata: NSObject, Sendable {
    @objc public let dolbyVisionRPU: Data?
    @objc public let hasHDR10Plus: Bool
    @objc public let hdr10PlusPeakNits: Double
    @objc public let hdr10PlusAverageNits: Double

    private init(_ metadata: HEVCInBandMetadata) {
        self.dolbyVisionRPU = metadata.dolbyVisionRPU
        self.hasHDR10Plus = metadata.hdr10Plus != nil
        self.hdr10PlusPeakNits = metadata.hdr10Plus?.peakNits ?? 0
        self.hdr10PlusAverageNits = metadata.hdr10Plus?.averageNits ?? 0
    }

    /// Returns `nil` when the access unit carries neither Dolby Vision RPU nor HDR10+ SEI.
    @objc(extractFromAccessUnit:lengthSize:)
    public static func extract(fromAccessUnit data: Data, lengthSize: Int) -> MCHEVCInBandMetadata? {
        let metadata = HEVCInBandMetadata.extract(from: data, lengthSize: lengthSize)
        return metadata.isEmpty ? nil : MCHEVCInBandMetadata(metadata)
    }
}
