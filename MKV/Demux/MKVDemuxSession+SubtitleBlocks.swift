import Foundation

public struct MKVCuedSubtitleBlock: Sendable, Equatable {
    public let timestampNanoseconds: Int64
    public let durationNanoseconds: Int64?
    public let payload: Data

    public init(timestampNanoseconds: Int64, durationNanoseconds: Int64?, payload: Data) {
        self.timestampNanoseconds = timestampNanoseconds
        self.durationNanoseconds = durationNanoseconds
        self.payload = payload
    }
}

struct CuedSubtitleBlockLocation: Sendable {
    let cluster: Int64
    let relative: Int64
    let timestampNanoseconds: Int64
}

// Reads just subtitle blocks from exact Cue positions, to index subtitle text without scanning the file.
extension MKVDemuxSession {
    /// True when Cues locate `track`'s blocks exactly; the first call re-parses Cues, so call from the session's serial owner.
    public func hasCuedBlocks(track: Int) -> Bool { cuedTextBlocks()[track]?.isEmpty == false }

    /// Exact Cue block positions of subtitle tracks (text, PGS, VobSub), parsed once and lazily so playback does not pay for it.
    func cuedTextBlocks() -> [Int: [CuedSubtitleBlockLocation]] {
        if let cuedTextBlockCache { return cuedTextBlockCache }
        let searchableTracks = Set(tracks.filter {
            $0.type == .subtitle && (
                $0.codecID.hasPrefix("S_TEXT/")
                    || $0.codecID.hasPrefix("D_WEBVTT/")
                    || $0.codecID == "S_HDMV/PGS"
                    || $0.codecID == "S_VOBSUB"
            )
        }.map(\.number))
        var blocks: [Int: [CuedSubtitleBlockLocation]] = [:]
        if !searchableTracks.isEmpty, let cuesOffset, let element = try? Self.readElementHeader(file, at: cuesOffset),
           element.id == ID.cues, let size = element.size, size <= Int64(Self.metadataLimit),
           let payload = try? file.read(at: element.dataStart, count: Int(size)) {
            blocks = (try? Self.parseCuedBlocks(payload, segmentDataStart: segmentDataStart, scale: timestampScale, tracks: searchableTracks)) ?? [:]
        }
        cuedTextBlockCache = blocks
        return blocks
    }

    /// `track`'s cued payloads in file order, inflated and with stripped headers restored, until `byteLimit` payload bytes;
    /// laced blocks contribute their first frame. Leaves the read position alone; call from the session's serial owner.
    public func cuedSubtitlePayloads(track: Int, byteLimit: Int) throws -> [Data] {
        try cuedSubtitleBlocks(track: track, byteLimit: byteLimit).map(\.payload)
    }

    /// `track`'s cued blocks with cue timestamps and optional block durations in file order, until `byteLimit` payload bytes.
    /// Reads go through 64 KB windows since neighbouring subtitle blocks usually share one.
    public func cuedSubtitleBlocks(track: Int, byteLimit: Int = .max) throws -> [MKVCuedSubtitleBlock] {
        guard let blocks = cuedTextBlocks()[track] else { return [] }
        var window = WindowedReader(file: file)
        var clusterBounds: [Int64: (dataStart: Int64, end: Int64)] = [:]
        var result: [MKVCuedSubtitleBlock] = []
        var total = 0
        for block in blocks {
            if isAborted { throw MKVDemuxError.interrupted }
            guard let bounds = try clusterInfo(at: block.cluster, window: &window, cache: &clusterBounds),
                  let extracted = try extractSubtitleBlock(
                      at: bounds.dataStart + block.relative, track: track, window: &window
                  )
            else { continue }
            result.append(MKVCuedSubtitleBlock(
                timestampNanoseconds: block.timestampNanoseconds,
                durationNanoseconds: extracted.durationNanoseconds,
                payload: extracted.payload
            ))
            total += extracted.payload.count
            if total >= byteLimit { break }
        }
        return result
    }

    /// For PGS tracks, reads each cued display set (PCS, WDS, PDS, ODS, END segments) by walking forward
    /// from each cued block until an END segment (`0x80`), skipping unrelated video/audio payloads.
    public func cuedPGSDisplaySetBlocks(track: Int) throws -> [MKVCuedSubtitleBlock] {
        guard let blocks = cuedTextBlocks()[track] else { return [] }
        var window = WindowedReader(file: file)
        var clusterBounds: [Int64: (dataStart: Int64, end: Int64)] = [:]
        var result: [MKVCuedSubtitleBlock] = []
        for (index, block) in blocks.enumerated() {
            if isAborted { throw MKVDemuxError.interrupted }
            guard let bounds = try clusterInfo(at: block.cluster, window: &window, cache: &clusterBounds) else { continue }
            let nextBoundary: Int64 = if index + 1 < blocks.count, blocks[index + 1].cluster == block.cluster {
                bounds.dataStart + blocks[index + 1].relative
            } else {
                bounds.end
            }
            var cursor = bounds.dataStart + block.relative
            for _ in 0..<64 {
                if isAborted { throw MKVDemuxError.interrupted }
                guard cursor < nextBoundary,
                      let element = try window.header(at: cursor),
                      let size = element.size, size >= 0,
                      element.dataStart + size <= bounds.end
                else { break }
                if (element.id == ID.blockGroup || element.id == ID.simpleBlock),
                   let extracted = try extractSubtitleBlock(at: cursor, track: track, window: &window) {
                    result.append(MKVCuedSubtitleBlock(
                        timestampNanoseconds: block.timestampNanoseconds,
                        durationNanoseconds: extracted.durationNanoseconds,
                        payload: extracted.payload
                    ))
                    if extracted.payload.first == 0x80 { break }
                }
                cursor = element.dataStart + size
            }
        }
        return result
    }

    private func clusterInfo(
        at clusterOffset: Int64,
        window: inout WindowedReader,
        cache: inout [Int64: (dataStart: Int64, end: Int64)]
    ) throws -> (dataStart: Int64, end: Int64)? {
        if let known = cache[clusterOffset] { return known }
        guard let cluster = try window.header(at: clusterOffset), cluster.id == ID.cluster else { return nil }
        let end = cluster.size.map { min(file.size, cluster.dataStart + $0) } ?? file.size
        let info = (cluster.dataStart, end)
        cache[clusterOffset] = info
        return info
    }

    private func extractSubtitleBlock(
        at offset: Int64,
        track: Int,
        window: inout WindowedReader
    ) throws -> (payload: Data, durationNanoseconds: Int64?)? {
        guard let element = try window.header(at: offset), let size = element.size,
              size <= 1 << 20 else { return nil }
        var body = try window.read(at: element.dataStart, count: Int(size))
        var durationNanoseconds: Int64?
        if element.id == ID.blockGroup {
            let children = try Self.children(of: body)
            guard let inner = children.first(where: { $0.id == ID.block }) else { return nil }
            if let durChild = children.first(where: { $0.id == ID.blockDuration }),
               let durVal = Self.uint(body, durChild),
               durVal <= UInt64(Int64.max / max(1, timestampScale)) {
                durationNanoseconds = Int64(durVal) * timestampScale
            }
            body = Data(body[inner.range])
        } else if element.id != ID.simpleBlock {
            return nil
        }
        guard let payload = Self.firstFramePayload(of: body, track: track) else { return nil }
        var frame = payload
        if zlibTracks.contains(track) {
            guard let inflated = try? MKVZlib.inflate(frame) else { return nil }
            frame = inflated
        } else if let prefix = prefixes[track] {
            frame = prefix + frame
        }
        return (frame, durationNanoseconds)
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

    static func parseCuedBlocks(_ data: Data, segmentDataStart: Int64, scale: Int64, tracks: Set<Int>) throws
        -> [Int: [CuedSubtitleBlockLocation]]
    {
        guard !tracks.isEmpty else { return [:] }
        var result: [Int: [CuedSubtitleBlockLocation]] = [:]
        try data.withUnsafeBytes { bytes in
            var positions: [(track: Int, cluster: Int64, relative: Int64)] = []
            try EBMLBufferWalker.forEachChild(in: bytes, 0..<bytes.count) { id, point in
                guard id == ID.cuePoint else { return }
                var time: UInt64?
                positions.removeAll(keepingCapacity: true)
                try EBMLBufferWalker.forEachChild(in: bytes, point) { id, child in
                    if id == ID.cueTime {
                        time = EBMLBufferWalker.uint(bytes, child)
                    } else if id == ID.cueTrackPositions {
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
                        positions.append((track, segmentDataStart + Int64(cluster), Int64(relative)))
                    }
                }
                guard let time, time <= UInt64(Int64.max / max(1, scale)) else { return }
                let timestampNanoseconds = Int64(time) * scale
                for pos in positions {
                    result[pos.track, default: []].append(CuedSubtitleBlockLocation(
                        cluster: pos.cluster, relative: pos.relative, timestampNanoseconds: timestampNanoseconds))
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
