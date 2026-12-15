import Foundation

// Reads just subtitle blocks from exact Cue positions, to index subtitle text without scanning the file.
extension MKVDemuxSession {
    /// True when Cues locate `track`'s blocks exactly; the first call re-parses Cues, so call from the session's serial owner.
    public func hasCuedBlocks(track: Int) -> Bool { cuedTextBlocks()[track]?.isEmpty == false }

    /// Exact Cue block positions of text subtitle tracks, parsed once and lazily so playback does not pay for it.
    func cuedTextBlocks() -> [Int: [(cluster: Int64, relative: Int64)]] {
        if let cuedTextBlockCache { return cuedTextBlockCache }
        let textTracks = Set(tracks.filter {
            $0.type == .subtitle && ($0.codecID.hasPrefix("S_TEXT/") || $0.codecID.hasPrefix("D_WEBVTT/"))
        }.map(\.number))
        var blocks: [Int: [(cluster: Int64, relative: Int64)]] = [:]
        if !textTracks.isEmpty, let cuesOffset, let element = try? Self.readElementHeader(file, at: cuesOffset),
           element.id == ID.cues, let size = element.size, size <= Int64(Self.metadataLimit),
           let payload = try? file.read(at: element.dataStart, count: Int(size)) {
            blocks = (try? Self.parseCuedBlocks(payload, segmentDataStart: segmentDataStart, tracks: textTracks)) ?? [:]
        }
        cuedTextBlockCache = blocks
        return blocks
    }

    /// `track`'s cued payloads in file order, inflated and with stripped headers restored, until `byteLimit` payload bytes;
    /// laced blocks contribute their first frame. Leaves the read position alone; call from the session's serial owner.
    /// Reads go through 64 KB windows since neighbouring subtitle blocks usually share one.
    public func cuedSubtitlePayloads(track: Int, byteLimit: Int) throws -> [Data] {
        guard let blocks = cuedTextBlocks()[track] else { return [] }
        var window = WindowedReader(file: file)
        var clusterDataStarts: [Int64: Int64] = [:]
        var payloads: [Data] = []
        var total = 0
        for block in blocks {
            if isAborted { throw MKVDemuxError.interrupted }
            let dataStart: Int64
            if let known = clusterDataStarts[block.cluster] {
                dataStart = known
            } else {
                guard let cluster = try window.header(at: block.cluster), cluster.id == ID.cluster else { continue }
                dataStart = cluster.dataStart
                clusterDataStarts[block.cluster] = dataStart
            }
            guard let element = try window.header(at: dataStart + block.relative), let size = element.size,
                  size <= 1 << 20 else { continue }
            var body = try window.read(at: element.dataStart, count: Int(size))
            if element.id == ID.blockGroup {
                guard let inner = try Self.children(of: body).first(where: { $0.id == ID.block }) else { continue }
                body = Data(body[inner.range])
            } else if element.id != ID.simpleBlock {
                continue
            }
            guard let payload = Self.firstFramePayload(of: body, track: track) else { continue }
            var frame = payload
            if zlibTracks.contains(track) {
                guard let inflated = try? MKVZlib.inflate(frame) else { continue }
                frame = inflated
            } else if let prefix = prefixes[track] {
                frame = prefix + frame
            }
            payloads.append(frame)
            total += frame.count
            if total >= byteLimit { break }
        }
        return payloads
    }

    /// A Block body's first frame when it belongs to `track`; lacing takes the first lace.
    static func firstFramePayload(of body: Data, track: Int) -> Data? {
        var reader = EBMLDataReader(data: body)
        guard let number = try? reader.readVINT(), Int(number.value) == track,
              reader.offset + 3 <= body.count else { return nil }
        let flags = body[body.startIndex + reader.offset + 2]
        reader.seek(to: reader.offset + 3)
        let lacing = Int((flags >> 1) & 0x03)
        guard lacing != 0 else { return Data(body[(body.startIndex + reader.offset)...]) }
        guard let sizes = try? laceSizes(&reader, lacing: lacing, total: body.count), let first = sizes.first,
              first >= 0, reader.offset + first <= body.count else { return nil }
        let start = body.startIndex + reader.offset
        return Data(body[start..<(start + first)])
    }

    static func parseCuedBlocks(_ data: Data, segmentDataStart: Int64, tracks: Set<Int>) throws
        -> [Int: [(cluster: Int64, relative: Int64)]]
    {
        guard !tracks.isEmpty else { return [:] }
        var result: [Int: [(cluster: Int64, relative: Int64)]] = [:]
        try data.withUnsafeBytes { bytes in
            try EBMLBufferWalker.forEachChild(in: bytes, 0..<bytes.count) { id, point in
                guard id == ID.cuePoint else { return }
                try EBMLBufferWalker.forEachChild(in: bytes, point) { id, child in
                    guard id == ID.cueTrackPositions else { return }
                    var track: Int?
                    var cluster: UInt64?
                    var relative: UInt64?
                    try EBMLBufferWalker.forEachChild(in: bytes, child) { id, field in
                        switch id {
                        case ID.cueTrack: track = EBMLBufferWalker.uint(bytes, field).map { Int(clamping: $0) }
                        case ID.cueClusterPosition: cluster = EBMLBufferWalker.uint(bytes, field)
                        case ID.cueRelativePosition: relative = EBMLBufferWalker.uint(bytes, field)
                        default: break
                        }
                    }
                    guard let track, tracks.contains(track), let cluster, let relative,
                          cluster <= UInt64(Int64.max / 2), relative <= UInt64(Int32.max) else { return }
                    result[track, default: []].append((segmentDataStart + Int64(cluster), Int64(relative)))
                }
            }
        }
        for key in result.keys {
            result[key]!.sort { ($0.cluster, $0.relative) < ($1.cluster, $1.relative) }
        }
        return result
    }
}

private struct WindowedReader {
    static let windowSize = 64 * 1024

    let file: MKVDemuxFile
    private var start: Int64 = -1
    private var bytes = Data()

    init(file: MKVDemuxFile) { self.file = file }

    mutating func read(at offset: Int64, count: Int) throws -> Data {
        guard offset >= 0, count >= 0, offset + Int64(count) <= file.size else {
            throw MKVDemuxError.invalidData("Read past the end of the file")
        }
        if count > Self.windowSize { return try file.read(at: offset, count: count) }
        if start < 0 || offset < start || offset + Int64(count) > start + Int64(bytes.count) {
            start = offset
            bytes = try file.read(at: offset, count: Int(min(Int64(Self.windowSize), file.size - offset)))
        }
        let from = bytes.startIndex + Int(offset - start)
        return Data(bytes[from..<(from + count)])
    }

    mutating func header(at offset: Int64) throws -> MKVDemuxSession.ElementHeader? {
        guard offset < file.size else { return nil }
        let head = try read(at: offset, count: Int(min(16, file.size - offset)))
        var reader = EBMLDataReader(data: head)
        guard let id = try? reader.readVINT(), let size = try? reader.readVINT() else { return nil }
        let unknown = EBMLIsUnknownSizedElement(value: size.value, length: size.length)
        return MKVDemuxSession.ElementHeader(id: id.rawID, size: unknown ? nil : size.value,
                                              dataStart: offset + Int64(reader.offset))
    }
}
