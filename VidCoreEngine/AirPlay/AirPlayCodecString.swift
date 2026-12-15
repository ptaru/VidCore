// Reads the RFC 6381 `CODECS` codec string from a fragmented MP4 init segment so copied streams advertise real profile/level.

import Foundation
import MediaCore

enum AirPlayCodecString {
    struct Parsed: Equatable {
        /// The `CODECS` entry, such as `hvc1.2.4.L153.B0`, `dvh1.05.06` or `mp4a.40.2`.
        let codec: String
        /// Dolby Vision profile and level from a `dvcC`/`dvvC` box, when present.
        let dolbyVision: (profile: Int, level: Int)?

        static func == (lhs: Parsed, rhs: Parsed) -> Bool {
            lhs.codec == rhs.codec && lhs.dolbyVision?.profile == rhs.dolbyVision?.profile
                && lhs.dolbyVision?.level == rhs.dolbyVision?.level
        }
    }

    /// Parses the first sample entry of `initSegment`; nil when it has none this knows.
    static func parse(initSegment data: Data) -> Parsed? {
        let bytes = [UInt8](data)
        guard let stsd = find(["moov", "trak", "mdia", "minf", "stbl", "stsd"], in: bytes, range: 0..<bytes.count),
              stsd.lowerBound + 8 <= stsd.upperBound,
              // Version, flags and entry count precede the entries.
              let entry = boxes(in: bytes, range: (stsd.lowerBound + 8)..<stsd.upperBound).first
        else { return nil }
        let body = entry.body
        switch entry.type {
        case "hvc1", "hev1", "dvh1", "dvhe", "avc1", "avc3":
            // VisualSampleEntry fields take 78 bytes before the child boxes.
            guard body.lowerBound + 78 <= body.upperBound else { return nil }
            let children = boxes(in: bytes, range: (body.lowerBound + 78)..<body.upperBound)
            let dolbyVision = children.first { $0.type == "dvcC" || $0.type == "dvvC" }
                .flatMap { dolbyVisionProfileLevel(bytes, $0.body) }
            if entry.type.hasPrefix("dv"), let dolbyVision {
                return Parsed(codec: String(format: "%@.%02d.%02d", entry.type, dolbyVision.profile, dolbyVision.level),
                              dolbyVision: dolbyVision)
            }
            if let hvcC = children.first(where: { $0.type == "hvcC" }),
               let codec = hevcCodec(entry.type, bytes, hvcC.body) {
                return Parsed(codec: codec, dolbyVision: dolbyVision)
            }
            if let avcC = children.first(where: { $0.type == "avcC" }), avcC.body.count >= 4 {
                let b = avcC.body.lowerBound
                return Parsed(codec: String(format: "%@.%02X%02X%02X", entry.type, bytes[b + 1], bytes[b + 2], bytes[b + 3]),
                              dolbyVision: nil)
            }
            return nil
        case "ac-3", "ec-3":
            return Parsed(codec: entry.type, dolbyVision: nil)
        case "mp4a":
            // AudioSampleEntry (version 0) fields take 28 bytes before the child boxes.
            guard body.lowerBound + 28 <= body.upperBound,
                  let esds = boxes(in: bytes, range: (body.lowerBound + 28)..<body.upperBound).first(where: { $0.type == "esds" }),
                  let aac = aacConfiguration(bytes, esds.body)
            else { return Parsed(codec: "mp4a.40.2", dolbyVision: nil) }
            // HE-AAC via backward-compatible extension keeps AAC-LC core type; CODECS names it HE-AAC (validator 535060).
            let explicitSBR = aac.objectType == 2 && AirPlayAACSignalling.parse(aac.config)?.explicitSBR == true
            return Parsed(codec: "mp4a.40.\(explicitSBR ? 5 : aac.objectType)", dolbyVision: nil)
        default:
            return nil
        }
    }

    /// `CODECS` entry for an `hvcC` (HEVC/`hvc1`) or `avcC` (H.264/`avc1`) record; nil if too short.
    static func videoCodec(extradata: Data, isHEVC: Bool) -> String? {
        let bytes = [UInt8](extradata)
        if isHEVC { return hevcCodec("hvc1", bytes, 0..<bytes.count) }
        guard bytes.count >= 4 else { return nil }
        return String(format: "avc1.%02X%02X%02X", bytes[1], bytes[2], bytes[3])
    }

    // MARK: - Boxes

    private struct Box {
        let type: String
        let body: Range<Int>
    }

    private static func readUInt32(_ bytes: [UInt8], _ at: Int) -> Int {
        Int(bytes[at]) << 24 | Int(bytes[at + 1]) << 16 | Int(bytes[at + 2]) << 8 | Int(bytes[at + 3])
    }

    private static func boxes(in bytes: [UInt8], range: Range<Int>) -> [Box] {
        var result: [Box] = []
        var position = range.lowerBound
        while position + 8 <= range.upperBound {
            let size = readUInt32(bytes, position)
            guard size >= 8, position + size <= range.upperBound else { break }
            let type = String(decoding: bytes[(position + 4)..<(position + 8)], as: UTF8.self)
            result.append(Box(type: type, body: (position + 8)..<(position + size)))
            position += size
        }
        return result
    }

    private static func find(_ path: [String], in bytes: [UInt8], range: Range<Int>) -> Range<Int>? {
        guard let first = path.first else { return range }
        guard let box = boxes(in: bytes, range: range).first(where: { $0.type == first }) else { return nil }
        return find(Array(path.dropFirst()), in: bytes, range: box.body)
    }

    // MARK: - Codec records

    /// `hvc1.<profile>.<compatibility>.<tier><level>.<constraints>` from an `hvcC` body.
    private static func hevcCodec(_ type: String, _ bytes: [UInt8], _ body: Range<Int>) -> String? {
        guard body.count >= 13 else { return nil }
        let b = body.lowerBound
        let space = Int(bytes[b + 1] >> 6)
        let tier = (bytes[b + 1] >> 5) & 1
        let profile = Int(bytes[b + 1] & 0x1F)
        var compatibility = UInt32(readUInt32(bytes, b + 2))
        // The flags are written in reverse bit order.
        var reversed: UInt32 = 0
        for _ in 0..<32 {
            reversed = reversed << 1 | (compatibility & 1)
            compatibility >>= 1
        }
        let level = Int(bytes[b + 12])
        var constraints = Array(bytes[(b + 6)..<(b + 12)])
        while let last = constraints.last, last == 0 { constraints.removeLast() }
        let spacePrefix = ["", "A", "B", "C"][space]
        var codec = "\(type == "dvh1" || type == "dvhe" ? "hvc1" : type).\(spacePrefix)\(profile)."
            + String(reversed, radix: 16, uppercase: true) + ".\(tier == 1 ? "H" : "L")\(level)"
        for byte in constraints { codec += String(format: ".%02X", byte) }
        return codec
    }

    private static func dolbyVisionProfileLevel(_ bytes: [UInt8], _ body: Range<Int>) -> (profile: Int, level: Int)? {
        guard body.count >= 4 else { return nil }
        let b = body.lowerBound
        return DolbyVisionConfiguration.profileAndLevel(profileByte: bytes[b + 2], levelByte: bytes[b + 3])
    }

    /// Audio object type and AudioSpecificConfig from an `esds` body's decoder-specific information.
    private static func aacConfiguration(_ bytes: [UInt8], _ body: Range<Int>) -> (objectType: Int, config: Data)? {
        var position = body.lowerBound + 4 // version and flags
        func descriptor(at position: Int) -> (tag: UInt8, payload: Int, length: Int)? {
            guard position < body.upperBound else { return nil }
            var length = 0
            var cursor = position + 1
            for _ in 0..<4 {
                guard cursor < body.upperBound else { return nil }
                let byte = bytes[cursor]
                cursor += 1
                length = length << 7 | Int(byte & 0x7F)
                if byte & 0x80 == 0 { break }
            }
            return (bytes[position], cursor, length)
        }
        guard let es = descriptor(at: position), es.tag == 0x03 else { return nil }
        position = es.payload + 2
        guard position < body.upperBound else { return nil }
        let flags = bytes[position]
        position += 1
        if flags & 0x80 != 0 { position += 2 }
        if flags & 0x40 != 0, position < body.upperBound { position += 1 + Int(bytes[position]) }
        if flags & 0x20 != 0 { position += 2 }
        guard let config = descriptor(at: position), config.tag == 0x04,
              let specific = descriptor(at: config.payload + 13), specific.tag == 0x05,
              specific.payload < body.upperBound
        else { return nil }
        let specificConfig = Data(bytes[specific.payload..<min(body.upperBound, specific.payload + specific.length)])
        let objectType = Int(bytes[specific.payload] >> 3)
        if objectType == 31, specific.payload + 1 < body.upperBound {
            return (32 + Int((bytes[specific.payload] & 0x07) << 3 | bytes[specific.payload + 1] >> 5), specificConfig)
        }
        return (objectType, specificConfig)
    }
}
