import Foundation
import Testing
@testable import MediaCore

@Suite("HEVC in-band metadata")
struct HEVCInBandMetadataTests {
    private func lengthPrefixedNAL(_ nal: Data) -> Data {
        var out = Data()
        var len = UInt32(nal.count).bigEndian
        out.append(Data(bytes: &len, count: 4))
        out.append(nal)
        return out
    }

    @Test("Extracts Dolby Vision RPU from UNSPEC62 NAL")
    func extractsDolbyVisionRPU() {
        // HEVC NAL type 62 -> (62 << 1) = 0x7C, second header byte 0x01
        let rpuPayload = Data([0x19, 0x08, 0x09, 0x0A, 0x0B])
        var nal = Data([0x7C, 0x01])
        nal.append(rpuPayload)
        let au = lengthPrefixedNAL(nal)

        let extracted = HEVCInBandMetadata.extract(from: au, lengthSize: 4)
        #expect(extracted.dolbyVisionRPU == rpuPayload)
        #expect(extracted.hdr10Plus == nil)
    }

    @Test("Extracts HDR10+ ST 2094-40 peak and average luminance from PREFIX_SEI")
    func extractsHDR10PlusSEI() {
        var bits: [UInt8] = []
        func appendBits(_ value: UInt32, count: Int) {
            for i in stride(from: count - 1, through: 0, by: -1) {
                bits.append(UInt8((value >> i) & 1))
            }
        }
        appendBits(1, count: 2)      // num_windows = 1
        appendBits(0, count: 27)     // target display max luminance
        appendBits(0, count: 1)      // target display actual peak flag
        appendBits(40000, count: 17) // maxscl[0] = 4000.0 nits
        appendBits(20000, count: 17) // maxscl[1] = 2000.0 nits
        appendBits(10000, count: 17) // maxscl[2] = 1000.0 nits
        appendBits(5000, count: 17)  // average_maxrgb = 500.0 nits
        appendBits(0, count: 4)      // num_distribution_maxrgb_percentiles = 0

        var app40 = Data()
        var current: UInt8 = 0
        for (i, b) in bits.enumerated() {
            current = (current << 1) | b
            if (i + 1) % 8 == 0 {
                app40.append(current)
                current = 0
            }
        }
        if bits.count % 8 != 0 {
            app40.append(current << (8 - (bits.count % 8)))
        }

        var t35 = Data([0xB5, 0x00, 0x3C, 0x00, 0x01, 0x04, 0x01])
        t35.append(app40)

        // PREFIX_SEI (NAL type 39 -> (39 << 1) = 0x4E, 0x01)
        // Ignore an empty message and a payload of type 128 before the HDR10+ payload.
        var sei = Data([0x4E, 0x01, 0x05, 0x00, 0x80, 0x01, 0x42, 0x04, UInt8(t35.count)])
        sei.append(t35)
        sei.append(0x80) // rbsp_trailing_bits

        let au = lengthPrefixedNAL(sei)
        let extracted = HEVCInBandMetadata.extract(from: au, lengthSize: 4)
        #expect(extracted.dolbyVisionRPU == nil)
        #expect(extracted.hdr10Plus?.peakNits == 4000.0)
        #expect(extracted.hdr10Plus?.averageNits == 500.0)
    }

    @Test("Returns empty for ordinary slice NAL")
    func ignoresOrdinarySlice() {
        // IDR_W_RADL (NAL type 19 -> (19 << 1) = 0x26, 0x01)
        let au = lengthPrefixedNAL(Data([0x26, 0x01, 0xAA, 0xBB, 0xCC]))
        let extracted = HEVCInBandMetadata.extract(from: au, lengthSize: 4)
        #expect(extracted.isEmpty)
        #expect(MCHEVCInBandMetadata.extract(fromAccessUnit: au, lengthSize: 4) == nil)
    }

    @Test("SEI framing yields ranges into a sliced RBSP")
    func walksExtendedSEIMessages() {
        let prefix = Data([0x55])
        let body = Data(repeating: 0xAA, count: 256)
        let data = prefix + Data([0xFF, 0xFF, 1, 0xFF, 1]) + body + Data([128, 0, 0x80])
        let rbsp = data.dropFirst()
        var messages = SEIMessages(rbsp: rbsp)
        let first = messages.next()
        #expect(first?.type == 511)
        #expect(first.map { rbsp[$0.payload] } == body)
        let empty = messages.next()
        #expect(empty?.type == 128)
        #expect(empty?.payload.isEmpty == true)
        #expect(messages.next() == nil)
    }

    @Test("SEI framing stops on a truncated type, size or payload", arguments: [
        [UInt8(0xFF)], [4, 0xFF], [4, 3, 0xAA, 0x80],
    ])
    func stopsOnTruncatedSEI(tail: [UInt8]) {
        var messages = SEIMessages(rbsp: Data([3, 1, 0x45] + tail))
        #expect(messages.next()?.type == 3)
        #expect(messages.next() == nil)
        #expect(messages.next() == nil)
    }
}
