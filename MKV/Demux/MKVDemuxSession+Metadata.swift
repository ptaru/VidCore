import Foundation

// Chapters, Attachments and Tags parsed whole, apart from frame reading.
extension MKVDemuxSession {
    /// Chapters of the default edition (else first), skipping hidden atoms; ordered chapters are plain markers.
    static func parseChapters(_ data: Data) throws -> [MKVDemuxChapter] {
        let editions = try children(of: data).filter { $0.id == ID.editionEntry }.map { Data(data[$0.range]) }
        let chosen = try editions.first { edition in
            try children(of: edition).contains { $0.id == ID.editionFlagDefault && uint(edition, $0) == 1 }
        } ?? editions.first
        guard let edition = chosen else { return [] }
        var result: [MKVDemuxChapter] = []
        for atom in try children(of: edition) where atom.id == ID.chapterAtom {
            let payload = Data(edition[atom.range])
            var uid: UInt64 = UInt64(result.count + 1)
            var start: UInt64?
            var hidden = false
            var title: String?
            for child in try children(of: payload) {
                switch child.id {
                case ID.chapterUID: uid = uint(payload, child) ?? uid
                case ID.chapterTimeStart: start = uint(payload, child)
                case ID.chapterFlagHidden: hidden = uint(payload, child) == 1
                case ID.chapterDisplay where title == nil:
                    let display = Data(payload[child.range])
                    title = try children(of: display).first { $0.id == ID.chapString }.flatMap { string(display, $0) }
                default: break
                }
            }
            guard !hidden, let start, start <= UInt64(Int64.max) else { continue }
            result.append(MKVDemuxChapter(uid: uid, startNanoseconds: Int64(start), title: title))
        }
        return result.sorted { $0.startNanoseconds < $1.startNanoseconds }
    }

    static func parseAttachments(_ data: Data) throws -> [MKVDemuxAttachment] {
        try children(of: data).filter { $0.id == ID.attachedFile }.compactMap { file in
            let payload = Data(data[file.range])
            var name = ""
            var mime = ""
            var bytes: Data?
            for child in try children(of: payload) {
                switch child.id {
                case ID.fileName: name = string(payload, child) ?? ""
                case ID.fileMimeType: mime = string(payload, child) ?? ""
                case ID.fileData: bytes = Data(payload[child.range])
                default: break
                }
            }
            return bytes.map { MKVDemuxAttachment(name: name, mimeType: mime, data: $0) }
        }
    }

    /// Whole-file tags keyed by upper-cased TagName; per-track tags (e.g. mkvmerge statistics) are excluded.
    /// On duplicates the tag nearest TargetTypeValue 50 wins, then the first written. Reads the Tags element
    /// on demand (often after Clusters), so call from the session's serial owner; nested SimpleTags are ignored.
    public func readTags() throws -> [String: String] {
        guard let tagsOffset else { return [:] }
        let element = try Self.readElementHeader(file, at: tagsOffset)
        guard element.id == ID.tags, let size = element.size, size <= Int64(Self.metadataLimit) else { return [:] }
        return try Self.parseTags(file.read(at: element.dataStart, count: Int(size)))
    }

    static func parseTags(_ data: Data) throws -> [String: String] {
        var result: [String: (value: String, distance: UInt64)] = [:]
        for tag in try children(of: data) where tag.id == ID.tag {
            let payload = Data(data[tag.range])
            var targetType: UInt64 = 50
            var isWholeFile = true
            var simpleTags: [(String, String)] = []
            for child in try children(of: payload) {
                switch child.id {
                case ID.targets:
                    let targets = Data(payload[child.range])
                    for target in try children(of: targets) {
                        if target.id == ID.targetTypeValue, let value = uint(targets, target) {
                            targetType = value
                        } else if ID.tagUIDs.contains(target.id), uint(targets, target) != 0 {
                            isWholeFile = false
                        }
                    }
                case ID.simpleTag:
                    let simple = Data(payload[child.range])
                    var name: String?
                    var value: String?
                    for field in try children(of: simple) {
                        if field.id == ID.tagName { name = string(simple, field) }
                        else if field.id == ID.tagString { value = string(simple, field) }
                    }
                    if let name, !name.isEmpty, let value, !value.isEmpty { simpleTags.append((name.uppercased(), value)) }
                default: break
                }
            }
            guard isWholeFile else { continue }
            let distance = targetType > 50 ? targetType - 50 : 50 - targetType
            for (name, value) in simpleTags where (result[name]?.distance ?? .max) > distance {
                result[name] = (value, distance)
            }
        }
        return result.mapValues(\.value)
    }
}
