import Foundation
import MediaReaderCore

struct ISOBMFFDemuxMetadata {
    let tags: [String: String]
    let coverArt: Data?
    let chapters: [ISOBMFFDemuxChapter]

    static func parse(moovPayload: Data, majorBrand: String?, minorVersion: UInt32?,
                      compatibleBrands: String?) -> ISOBMFFDemuxMetadata {
        var tags: [String: String] = [:]
        if let majorBrand, !majorBrand.isEmpty { tags["major_brand"] = majorBrand }
        if let minorVersion { tags["minor_version"] = String(minorVersion) }
        if let compatibleBrands, !compatibleBrands.isEmpty { tags["compatible_brands"] = compatibleBrands }
        var coverArt: Data?
        var chapters: [ISOBMFFDemuxChapter] = []
        let range = 0..<moovPayload.count
        guard let udta = try? ISOBoxParser.firstChild(named: "udta", in: moovPayload, range: range) else {
            return ISOBMFFDemuxMetadata(tags: tags, coverArt: nil, chapters: [])
        }
        if let chpl = try? ISOBoxParser.firstChild(named: "chpl", in: moovPayload, range: udta.payloadRange) {
            chapters = parseChapters(in: moovPayload, box: chpl)
        }
        guard let meta = try? ISOBoxParser.firstChild(named: "meta", in: moovPayload, range: udta.payloadRange),
              let ilst = findIlst(in: moovPayload, meta: meta) else {
            return ISOBMFFDemuxMetadata(tags: tags, coverArt: nil, chapters: chapters)
        }
        guard let items = try? ISOBoxParser.childBoxes(in: moovPayload, range: ilst.payloadRange) else {
            return ISOBMFFDemuxMetadata(tags: tags, coverArt: nil, chapters: chapters)
        }
        for item in items {
            guard let dataBox = try? ISOBoxParser.firstChild(
                named: "data", in: moovPayload, range: item.payloadRange) else { continue }
            guard var reader = try? ISOByteReader(data: moovPayload, range: dataBox.payloadRange),
                  let typeIndicator = try? reader.readUInt32(),
                  (try? reader.skip(4)) != nil,
                  let payload = try? reader.readRemainingData() else { continue }
            if item.type == "covr" {
                if coverArt == nil, !payload.isEmpty { coverArt = payload }
                continue
            }
            if item.type == "trkn" || item.type == "disk" {
                if let position = decodePosition(payload) { tags[item.type == "trkn" ? "track" : "disc"] = position }
                continue
            }
            guard let key = tagNames[item.type], let text = decodeText(payload, typeIndicator: typeIndicator),
                  !text.isEmpty else { continue }
            tags[key] = text
        }
        return ISOBMFFDemuxMetadata(tags: tags, coverArt: coverArt, chapters: chapters)
    }

    private static func parseChapters(in data: Data, box: ISOBoxHeader) -> [ISOBMFFDemuxChapter] {
        guard var reader = try? ISOByteReader(data: data, range: box.payloadRange),
              let header = try? reader.readFullBoxHeader(), header.version == 1,
              (try? reader.skip(4)) != nil,
              let count = try? reader.readUInt8() else { return [] }
        var chapters: [ISOBMFFDemuxChapter] = []
        chapters.reserveCapacity(Int(count))
        for _ in 0..<count {
            guard let start = try? reader.readUInt64(),
                  let length = try? reader.readUInt8(),
                  let title = try? reader.readData(Int(length)) else { break }
            let text = String(data: title, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
            chapters.append(ISOBMFFDemuxChapter(
                startSeconds: Double(start) / 10_000_000.0,
                title: text?.isEmpty == false ? text : nil))
        }
        return chapters
    }

    private static func findIlst(in data: Data, meta: ISOBoxHeader) -> ISOBoxHeader? {
        if let ilst = try? ISOBoxParser.firstChild(named: "ilst", in: data, range: meta.payloadRange) {
            return ilst
        }
        // ISO `meta` is a full box; QuickTime's older form has no version/flags prefix.
        let range = meta.payloadRange
        guard range.count >= 4 else { return nil }
        return try? ISOBoxParser.firstChild(
            named: "ilst", in: data, range: (range.lowerBound + 4)..<range.upperBound)
    }

    private static func decodeText(_ data: Data, typeIndicator: UInt32) -> String? {
        var text: String?
        if typeIndicator == 2 {
            text = String(data: data, encoding: .utf16BigEndian)
        } else {
            text = String(data: data, encoding: .utf8)
        }
        guard let text else { return nil }
        return text.trimmingCharacters(in: CharacterSet(charactersIn: "\0"))
    }

    /// `trkn`/`disk`: two reserved bytes then big-endian number and total; formatted as libavformat does
    /// ("3/12" or "3").
    private static func decodePosition(_ data: Data) -> String? {
        let bytes = [UInt8](data.prefix(6))
        guard bytes.count == 6 else { return nil }
        let number = Int(bytes[2]) << 8 | Int(bytes[3]), total = Int(bytes[4]) << 8 | Int(bytes[5])
        guard number > 0 else { return nil }
        return total > 0 ? "\(number)/\(total)" : String(number)
    }

    private static let tagNames: [String: String] = [
        "\u{00A9}nam": "title",
        "\u{00A9}ART": "artist",
        "\u{00A9}alb": "album",
        "\u{00A9}day": "date",
        "\u{00A9}too": "encoder",
        "\u{00A9}gen": "genre",
        "\u{00A9}cmt": "comment",
        "\u{00A9}wrt": "composer",
        "\u{00A9}grp": "grouping",
        "\u{00A9}lyr": "lyrics",
        "aART": "album_artist",
        "cprt": "copyright",
        "desc": "description",
        "tvsh": "show",
        "tven": "episode_id",
        "tvsn": "season_number",
        "tves": "episode_sort",
    ]
}
