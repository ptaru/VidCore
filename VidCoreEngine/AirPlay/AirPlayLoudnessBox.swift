// `ludt` loudness box (ISO/IEC 14496-12 §12.2.7) for re-encoded AAC renditions (HLS spec items 2.19/2.23).
// The init segment is written before audio is decoded, so report the source's declared AC-3/E-AC-3 `dialnorm`
// (unchanged by re-encoding); undeclared sources get no box, as permitted.

import Foundation

enum AirPlayLoudnessBox {
    /// Program loudness in LKFS from an AC-3/E-AC-3 frame's `dialnorm`, or nil if not such a frame.
    static func dialogueNormalisation(_ frame: Data) -> Int? {
        let bytes = [UInt8](frame.prefix(16))
        guard bytes.count >= 8, bytes[0] == 0x0B, bytes[1] == 0x77 else { return nil }
        var bit = 16
        func read(_ count: Int) -> Int {
            var value = 0
            for _ in 0..<count {
                let index = bit >> 3
                let b = index < bytes.count ? Int((bytes[index] >> (7 - UInt8(bit & 7))) & 1) : 0
                value = (value << 1) | b
                bit += 1
            }
            return value
        }
        let bsid = Int(bytes[5] >> 3)
        let dialnorm: Int
        if bsid <= 10 {
            // AC-3: crc1, fscod, frmsizecod, bsid, bsmod, acmod, then mixing levels.
            bit = 40
            _ = read(5); _ = read(3)
            let acmod = read(3)
            if acmod & 1 != 0, acmod != 1 { _ = read(2) }
            if acmod & 4 != 0 { _ = read(2) }
            if acmod == 2 { _ = read(2) }
            _ = read(1)
            dialnorm = read(5)
        } else if bsid <= 16 {
            // E-AC-3: strmtyp, substreamid, frmsiz, fscod, fscod2/numblkscod, acmod, lfeon, bsid.
            _ = read(2); _ = read(3); _ = read(11); _ = read(2); _ = read(2); _ = read(3); _ = read(1); _ = read(5)
            dialnorm = read(5)
        } else {
            return nil
        }
        // A value of 0 is reserved and read as 31.
        return -(dialnorm == 0 ? 31 : dialnorm)
    }

    /// `ludt` box with one `tlou` box: source-reported unverified LKFS, no peak levels.
    static func box(programLoudness: Int) -> Data {
        // method_value for loudness: -57.75 LKFS plus a quarter per step.
        let value = UInt8(clamping: max(0, min(255, (programLoudness * 4) + 231)))
        var tlou = Data([0, 0, 0, 0]) // FullBox version 0, flags 0
        tlou += [0x00, 0x00] // reserved, downmix_ID 0, DRC_set_ID 0
        tlou += [0x00, 0x00, 0x00] // sample and true peak levels: not present
        tlou += [0x00] // measurement system and reliability for true peak: unknown
        tlou += [0x01] // measurement_count
        tlou += [0x01, value, 0x01] // program loudness, value, system unknown / reliability unverified
        return wrap("ludt", wrap("tlou", tlou))
    }

    /// `initSegment` with `box` in a `udta` box at the end of its only audio `trak`; nil if layout differs.
    static func inserting(_ box: Data, intoTrackOf initSegment: Data) -> Data? {
        let bytes = [UInt8](initSegment)
        guard let moov = child("moov", in: bytes, range: 0..<bytes.count),
              let trak = child("trak", in: bytes, range: (moov.lowerBound + 8)..<moov.upperBound)
        else { return nil }
        let udta = wrap("udta", box)
        var out = bytes
        out.insert(contentsOf: udta, at: trak.upperBound)
        for range in [trak, moov] {
            let size = UInt32(range.count + udta.count)
            out.replaceSubrange(range.lowerBound..<(range.lowerBound + 4), with: withUnsafeBytes(of: size.bigEndian, Array.init))
        }
        return Data(out)
    }

    private static func child(_ type: String, in bytes: [UInt8], range: Range<Int>) -> Range<Int>? {
        var offset = range.lowerBound
        while offset + 8 <= range.upperBound {
            let size = bytes[offset..<(offset + 4)].reduce(0) { ($0 << 8) | Int($1) }
            guard size >= 8, offset + size <= range.upperBound else { return nil }
            if String(decoding: bytes[(offset + 4)..<(offset + 8)], as: UTF8.self) == type {
                return offset..<(offset + size)
            }
            offset += size
        }
        return nil
    }

    private static func wrap(_ type: String, _ payload: Data) -> Data {
        var data = withUnsafeBytes(of: UInt32(payload.count + 8).bigEndian) { Data($0) }
        data += Data(type.utf8)
        return data + payload
    }
}
