import Foundation
import MediaCore
import os
import MediaReaderCore

// Sequential Matroska demuxing for the playback engine: one frame at a time in file order, seeking via Cues,
// sharing EBML primitives with the reader.

public enum MKVDemuxError: Error, Sendable {
    case invalidData(String)
    case unsupported(String)
    case io(Int32)
    case interrupted

    /// The file could not be read, as opposed to holding bad data.
    var isReadFailure: Bool {
        switch self {
        case .io, .interrupted: true
        default: false
        }
    }
}

public struct MKVDemuxTrack: Sendable {
    public let number: Int
    public let type: MKVTrackType
    public let codecID: String
    /// IETF BCP 47 when present, else the legacy Language element.
    public let language: String?
    /// The legacy ISO 639-2 Language element alone (libavformat reports only this).
    public let legacyLanguage: String?
    public let name: String?
    public let isEnabled: Bool
    public let isDefault: Bool
    public let isForced: Bool
    public let isHearingImpaired: Bool
    public let pixelWidth: Int32
    public let pixelHeight: Int32
    public let codecPrivate: Data?
    /// The `dvcC`/`dvvC` payload from BlockAdditionMapping.
    public let dolbyVisionConfiguration: Data?
    public let defaultDurationNanoseconds: Int64?
    public let sampleRate: Double?
    /// SamplingFrequency and OutputSamplingFrequency as written; `sampleRate` is resolved.
    public let samplingFrequency: Double?
    public let outputSamplingFrequency: Double?
    public let channels: UInt32?
    public let bitDepth: UInt32?
    public let codecDelayNanoseconds: Int64?
    public let seekPreRollNanoseconds: Int64?
    /// Container colour merged with the AVC/HEVC configuration record (bitstream wins).
    public let videoMetadata: MKVVideoBitstreamMetadata?
}

/// Block frame: `prefix` + `payloadSize` bytes at `payloadOffset`; zlib tracks put the whole inflated frame
/// in `prefix` with size 0.
public struct MKVDemuxFrame: Sendable {
    public let trackNumber: Int
    /// Segment timestamp in nanoseconds, or nil for laced frames after the first without a default duration.
    public let timestampNanoseconds: Int64?
    public let durationNanoseconds: Int64?
    public let isKeyframe: Bool
    public let payloadOffset: Int64
    public let payloadSize: Int
    public let prefix: Data?
    /// The BlockGroup's BlockAdditions, on the block's first frame only.
    public var additions: [MKVBlockAddition] = []

    public var size: Int { payloadSize + (prefix?.count ?? 0) }
}

/// BlockMore: `id` is BlockAddID (default 1) mapped by BlockAdditionMapping; 4 is ITU-T T.35 metadata such as HDR10+.
public struct MKVBlockAddition: Sendable, Equatable {
    public let id: UInt64
    public let data: Data

    public init(id: UInt64, data: Data) {
        self.id = id
        self.data = data
    }
}

public struct MKVDemuxChapter: Sendable {
    public let uid: UInt64
    public let startNanoseconds: Int64
    public let title: String?
}

public struct MKVDemuxAttachment: Sendable {
    public let name: String
    public let mimeType: String
    public let data: Data
}

/// Sendable: one owner (`DemuxerActor`) calls every method except `requestAbort()`, `clearAbort()` and
/// `setReadDeadline(seconds:)` serially,
/// owning read position/cluster/lace state; those three touch only locked interruption state.
public final class MKVDemuxSession: @unchecked Sendable {
    enum ID {
        static let ebml: Int64 = 0x1A45DFA3
        static let segment: Int64 = 0x18538067
        static let seekHead: Int64 = 0x114D9B74
        static let seek: Int64 = 0x4DBB
        static let seekID: Int64 = 0x53AB
        static let seekPosition: Int64 = 0x53AC
        static let info: Int64 = 0x1549A966
        static let timestampScale: Int64 = 0x2AD7B1
        static let duration: Int64 = 0x4489
        static let title: Int64 = 0x7BA9
        static let tracks: Int64 = 0x1654AE6B
        static let trackEntry: Int64 = 0xAE
        static let cues: Int64 = 0x1C53BB6B
        static let cuePoint: Int64 = 0xBB
        static let cueTime: Int64 = 0xB3
        static let cueTrackPositions: Int64 = 0xB7
        static let cueTrack: Int64 = 0xF7
        static let cueClusterPosition: Int64 = 0xF1
        static let cueRelativePosition: Int64 = 0xF0
        static let chapters: Int64 = 0x1043A770
        static let editionEntry: Int64 = 0x45B9
        static let editionFlagDefault: Int64 = 0x45DB
        static let editionFlagOrdered: Int64 = 0x45DD
        static let chapterAtom: Int64 = 0xB6
        static let chapterUID: Int64 = 0x73C4
        static let chapterTimeStart: Int64 = 0x91
        static let chapterFlagHidden: Int64 = 0x98
        static let chapterDisplay: Int64 = 0x80
        static let chapString: Int64 = 0x85
        static let attachments: Int64 = 0x1941A469
        static let attachedFile: Int64 = 0x61A7
        static let fileName: Int64 = 0x466E
        static let fileMimeType: Int64 = 0x4660
        static let fileData: Int64 = 0x465C
        static let tags: Int64 = 0x1254C367
        static let tag: Int64 = 0x7373
        static let targets: Int64 = 0x63C0
        static let targetTypeValue: Int64 = 0x68CA
        static let tagUIDs: Set<Int64> = [0x63C5, 0x63C9, 0x63C4, 0x63C6] // Track, Edition, Chapter, Attachment
        static let simpleTag: Int64 = 0x67C8
        static let tagName: Int64 = 0x45A3
        static let tagString: Int64 = 0x4487
        static let cluster: Int64 = 0x1F43B675
        static let clusterTimestamp: Int64 = 0xE7
        static let simpleBlock: Int64 = 0xA3
        static let blockGroup: Int64 = 0xA0
        static let block: Int64 = 0xA1
        static let blockDuration: Int64 = 0x9B
        static let referenceBlock: Int64 = 0xFB
        static let blockAdditions: Int64 = 0x75A1
        static let blockMore: Int64 = 0xA6
        static let blockAddID: Int64 = 0xEE
        static let blockAdditional: Int64 = 0xA5

        /// Level-1 elements; one of these ends an unknown-sized Cluster.
        static let topLevel: Set<Int64> = [seekHead, info, tracks, cues, chapters, attachments, tags, cluster]
    }

    /// Largest metadata element read whole (Tracks, Cues, Chapters, Attachments).
    static let metadataLimit = 256 * 1024 * 1024

    public let url: URL
    public let tracks: [MKVDemuxTrack]
    public let chapters: [MKVDemuxChapter]
    public let attachments: [MKVDemuxAttachment]
    public let timestampScale: Int64
    public let durationNanoseconds: Int64?
    /// The Segment Info Title, when the muxer wrote one.
    public let title: String?
    /// Offset of the Tags element, read on demand by `readTags()`.
    let tagsOffset: Int64?
    /// Earliest timestamp of the first video or audio frames.
    public private(set) var firstTimestampNanoseconds: Int64 = 0

    let file: MKVDemuxFile
    let segmentDataStart: Int64
    let segmentEnd: Int64
    let firstClusterOffset: Int64
    /// Cue times in nanoseconds with absolute cluster offsets, sorted by time per track; from Cues or `clusterIndex()` on first use.
    var cueStore: [Int: [(time: Int64, cluster: Int64)]]?
    /// True when the file has no usable Cues and the index comes from a cluster scan.
    public let isIndexedByScan: Bool
    let prefixes: [Int: Data]
    let zlibTracks: Set<Int>
    private let defaultDurations: [Int: Int64]
    let subtitleTracks: Set<Int>
    let cuesOffset: Int64?
    /// Text subtitle blocks located exactly by Cues, per track; parsed lazily by `cuedTextBlocks()` on the serial owner.
    var cuedTextBlockCache: [Int: [CuedSubtitleBlockLocation]]?
    let videoTracks: Set<Int>

    private let abortLock = OSAllocatedUnfairLock(initialState: false)

    // Read state, owned by the serial caller.
    var position: Int64
    private var clusterEnd: Int64?
    private var clusterOffset: Int64 = 0
    var observedKeyframes: [Int: [(time: Int64, cluster: Int64)]] = [:]
    /// Per video track, whether Cues list every keyframe: false on a missing read, true on a listed read or scan finding none missing.
    var cuesListEveryKeyframe: [Int: Bool] = [:]
    private var clusterUnknownSize = false
    private var clusterTimestamp: Int64 = 0
    private var pending: [MKVDemuxFrame] = []
    private var pendingIndex = 0
    var skipTrack: Int?
    var skipBefore: Int64 = 0

    public init(url: URL) throws {
        self.url = url
        let file = try MKVDemuxFile(url: url)
        self.file = file

        var cursor: Int64 = 0
        let header = try Self.readElementHeader(file, at: cursor)
        guard header.id == ID.ebml, let headerSize = header.size else {
            throw MKVDemuxError.invalidData("Not an EBML file")
        }
        cursor = header.dataStart + headerSize

        let segment = try Self.readElementHeader(file, at: cursor)
        guard segment.id == ID.segment else { throw MKVDemuxError.invalidData("Missing Segment") }
        segmentDataStart = segment.dataStart
        let segmentEnd = segment.size.map { min(segment.dataStart + $0, file.size) } ?? file.size
        self.segmentEnd = segmentEnd

        var seekPositions: [Int64: [Int64]] = [:]
        var infoPayload: Data?
        var tracksPayload: Data?
        var cuesPayload: Data?
        var inlineCuesOffset: Int64?
        var chaptersPayload: Data?
        var attachmentsPayload: Data?
        var visitedSeekHeads: Set<Int64> = []
        var clusterOffset: Int64?
        var inlineTagsOffset: Int64?

        func readPayload(_ element: ElementHeader) throws -> Data {
            guard let size = element.size, size <= Int64(Self.metadataLimit) else {
                throw MKVDemuxError.unsupported("Metadata element too large or of unknown size")
            }
            return try file.read(at: element.dataStart, count: Int(size))
        }

        func parseSeekHead(at offset: Int64) throws {
            guard visitedSeekHeads.insert(offset).inserted else { return }
            let element = try Self.readElementHeader(file, at: offset)
            guard element.id == ID.seekHead else { return }
            for (id, position) in try Self.parseSeekHead(readPayload(element)) {
                let (absolute, overflow) = segment.dataStart.addingReportingOverflow(position)
                guard !overflow else { continue }
                seekPositions[id, default: []].append(absolute)
            }
        }

        cursor = segment.dataStart
        while cursor < segmentEnd {
            let element = try Self.readElementHeader(file, at: cursor)
            if element.id == ID.cluster {
                clusterOffset = cursor
                break
            }
            switch element.id {
            case ID.seekHead: try parseSeekHead(at: cursor)
            case ID.info: infoPayload = try readPayload(element)
            case ID.tracks: tracksPayload = try readPayload(element)
            case ID.cues:
                cuesPayload = try readPayload(element)
                inlineCuesOffset = cursor
            case ID.chapters: chaptersPayload = try readPayload(element)
            case ID.attachments: attachmentsPayload = try readPayload(element)
            case ID.tags: inlineTagsOffset = cursor
            default: break
            }
            guard let size = element.size else {
                throw MKVDemuxError.invalidData("Unknown-sized level-1 element before the first Cluster")
            }
            cursor = element.dataStart + size
        }
        guard let clusterOffset else { throw MKVDemuxError.invalidData("No Cluster found") }
        firstClusterOffset = clusterOffset

        // Follow the SeekHead to metadata written after the Clusters.
        for nested in seekPositions[ID.seekHead] ?? [] { try parseSeekHead(at: nested) }
        func seekElement(_ id: Int64) throws -> Data? {
            guard let offset = seekPositions[id]?.first, offset < segmentEnd else { return nil }
            let element = try Self.readElementHeader(file, at: offset)
            guard element.id == id else { return nil }
            return try readPayload(element)
        }
        if infoPayload == nil { infoPayload = try seekElement(ID.info) }
        if tracksPayload == nil { tracksPayload = try seekElement(ID.tracks) }
        if cuesPayload == nil { cuesPayload = try seekElement(ID.cues) }
        if chaptersPayload == nil { chaptersPayload = try? seekElement(ID.chapters) }
        if attachmentsPayload == nil { attachmentsPayload = try? seekElement(ID.attachments) }
        tagsOffset = inlineTagsOffset ?? seekPositions[ID.tags]?.first.flatMap { $0 < segmentEnd ? $0 : nil }

        var scale: Int64 = 1_000_000
        var durationTicks: Double?
        var title: String?
        if let infoPayload {
            for child in try Self.children(of: infoPayload) {
                if child.id == ID.timestampScale, let value = Self.uint(infoPayload, child), value > 0, value <= UInt64(Int64.max) {
                    scale = Int64(value)
                } else if child.id == ID.duration {
                    durationTicks = Self.float(infoPayload, child)
                } else if child.id == ID.title {
                    title = Self.string(infoPayload, child).flatMap { $0.isEmpty ? nil : $0 }
                }
            }
        }
        timestampScale = scale
        self.title = title
        durationNanoseconds = durationTicks.flatMap { ticks in
            let ns = ticks * Double(scale)
            return ns.isFinite && ns > 0 && ns < Double(Int64.max) ? Int64(ns) : nil
        }

        guard let tracksPayload else { throw MKVDemuxError.invalidData("Missing Tracks") }
        let declared = try Self.children(of: tracksPayload).filter { $0.id == ID.trackEntry }.count
        let descriptors: [EBMLTrackParser.TrackDescriptor]
        do {
            descriptors = try EBMLTrackParser(allowsZlibCompression: true).parseTracks(data: tracksPayload)
        } catch MKVProviderError.unsupported(let reason) {
            throw MKVDemuxError.unsupported(reason)
        } catch {
            throw MKVDemuxError.invalidData("Tracks: \(error)")
        }
        // A track the parser skipped (unsupported content encoding) would silently vanish.
        guard descriptors.count == declared else {
            throw MKVDemuxError.unsupported("A track uses an unsupported content encoding")
        }
        let resolver = BitstreamVideoMetadataResolver()
        tracks = descriptors.map { descriptor in
            let metadata = descriptor.trackType == .video
                ? resolver.codecPrivateMetadata(
                    codecID: descriptor.codecID, codecPrivate: descriptor.extradata,
                    containerFallback: descriptor.containerVideoMetadata) ?? descriptor.containerVideoMetadata
                : nil
            return MKVDemuxTrack(
                number: descriptor.trackNumber, type: descriptor.trackType, codecID: descriptor.codecID,
                language: descriptor.languageTag, legacyLanguage: descriptor.legacyLanguage, name: descriptor.title,
                isEnabled: descriptor.isEnabledTrack, isDefault: descriptor.isDefaultTrack,
                isForced: descriptor.isForcedTrack, isHearingImpaired: descriptor.isHearingImpairedTrack,
                pixelWidth: descriptor.width, pixelHeight: descriptor.height,
                codecPrivate: descriptor.extradata, dolbyVisionConfiguration: descriptor.dolbyVisionConfigurationData,
                defaultDurationNanoseconds: descriptor.frameDurationNanoseconds,
                sampleRate: descriptor.sampleRate, samplingFrequency: descriptor.samplingFrequency,
                outputSamplingFrequency: descriptor.outputSamplingFrequency,
                channels: descriptor.channels, bitDepth: descriptor.audioBitDepth,
                codecDelayNanoseconds: descriptor.codecDelaySeconds.map { Int64(min(($0 * 1e9).rounded(), Double(Self.timestampLimit))) },
                seekPreRollNanoseconds: descriptor.seekPreRollSeconds.map { Int64(min(($0 * 1e9).rounded(), Double(Self.timestampLimit))) },
                videoMetadata: metadata)
        }
        subtitleTracks = Set(descriptors.filter { $0.trackType == .subtitle }.map(\.trackNumber))
        videoTracks = Set(descriptors.filter { $0.trackType == .video }.map(\.trackNumber))
        prefixes = descriptors.reduce(into: [:]) { result, descriptor in
            if let header = descriptor.strippedHeader, !header.isEmpty { result[descriptor.trackNumber] = header }
        }
        zlibTracks = Set(descriptors.filter(\.isZlibCompressed).map(\.trackNumber))
        defaultDurations = descriptors.reduce(into: [:]) { result, descriptor in
            if let duration = descriptor.frameDurationNanoseconds, duration > 0 { result[descriptor.trackNumber] = duration }
        }

        // Without Cues (live recordings, truncated downloads) the first seek scans clusters.
        let parsedCues = try cuesPayload.map { try Self.parseCues($0, segmentDataStart: segment.dataStart, scale: scale) }
        if let parsedCues, !parsedCues.isEmpty {
            cueStore = parsedCues
            isIndexedByScan = false
        } else {
            cueStore = nil
            isIndexedByScan = true
        }

        cuesOffset = cuesPayload == nil ? nil : inlineCuesOffset ?? seekPositions[ID.cues]?.first
        chapters = chaptersPayload.map { (try? Self.parseChapters($0)) ?? [] } ?? []
        attachments = attachmentsPayload.map { (try? Self.parseAttachments($0)) ?? [] } ?? []

        position = clusterOffset
        firstTimestampNanoseconds = try scanFirstTimestamp()
        rewind()
    }

    // MARK: - Abort

    /// May be called from any thread: also ends a file read in progress.
    public func requestAbort() {
        abortLock.withLock { $0 = true }
        file.requestAbort()
    }

    public func clearAbort() {
        abortLock.withLock { $0 = false }
        file.clearAbort()
    }

    /// Bounds how long reads may wait from now (like libavformat's I/O timeout); 0 removes the bound. May be called from any thread.
    public func setReadDeadline(seconds: Double) { file.setDeadline(seconds: seconds) }
    var isAborted: Bool { abortLock.withLock { $0 } }

    // MARK: - Reading

    public func nextFrame() throws -> MKVDemuxFrame? {
        while true {
            if pendingIndex < pending.count {
                let frame = pending[pendingIndex]
                pendingIndex += 1
                if shouldSkip(frame) { continue }
                return frame
            }
            pending.removeAll(keepingCapacity: true)
            pendingIndex = 0
            if isAborted { throw MKVDemuxError.interrupted }
            guard try readNextBlock() else { return nil }
        }
    }

    /// Immutable storage for a video sample, independent of subsequent reads and seeks.
    public func videoPayload(of frame: MKVDemuxFrame, header: Data? = nil) throws -> Data {
        var prefix = header ?? Data()
        if let stripped = frame.prefix {
            if prefix.isEmpty { prefix = stripped } else { prefix.append(stripped) }
        }
        let data = try file.videoPayload(at: frame.payloadOffset, count: frame.payloadSize, prefix: prefix)
        MKVDemuxByteCounts.add(payload: Int64(frame.payloadSize))
        return data
    }

    /// `buffer` must hold `frame.size` bytes.
    public func readPayload(of frame: MKVDemuxFrame, into buffer: UnsafeMutableRawBufferPointer) throws {
        guard buffer.count >= frame.size else { throw MKVDemuxError.invalidData("Payload buffer too small") }
        var start = 0
        if let prefix = frame.prefix {
            prefix.withUnsafeBytes { buffer.baseAddress!.copyMemory(from: $0.baseAddress!, byteCount: prefix.count) }
            start = prefix.count
        }
        try file.read(at: frame.payloadOffset, into: UnsafeMutableRawBufferPointer(rebasing: buffer[start..<(start + frame.payloadSize)]))
        MKVDemuxByteCounts.add(payload: Int64(frame.payloadSize))
    }

    /// Seeks to the latest keyframe at/before `nanoseconds` (see `refinedKeyframe`) and skips frames until
    /// it; returns its time.
    @discardableResult
    public func seek(toNanoseconds target: Int64, track: Int) throws -> Int64 {
        let nanoseconds = Self.clamped(target)
        var landing: (time: Int64, cluster: Int64)
        var skipsToKeyframe = true
        // Without Cues, bisect byte position instead of scanning every Cluster: a full scan can outlast the viewer on a network share.
        if isIndexedByScan, cueStore == nil, videoTracks.contains(track),
           let keyframe = try keyframeByBisection(track: track, toward: nanoseconds) {
            landing = keyframe
        } else if isIndexedByScan, cueStore == nil, let cluster = try bisectCluster(toNanoseconds: nanoseconds, track: track) {
            landing = (cluster.time, cluster.offset)
        } else {
            let cuesByTrack = try cueIndex()
            let cues = cuesByTrack[track] ?? cuesByTrack.values.max(by: { $0.count < $1.count }) ?? []
            guard let first = cues.first else { throw MKVDemuxError.unsupported("No cues for track \(track)") }
            landing = Self.latest(in: cues, atOrBefore: nanoseconds) ?? first
            skipsToKeyframe = cuesByTrack[track] != nil
        }
        if videoTracks.contains(track), !isIndexedByScan || cueStore != nil {
            landing = try refinedKeyframe(track: track, from: landing, toward: nanoseconds)
            skipsToKeyframe = true
        }
        file.reposition(to: landing.cluster)
        resetReadState(at: landing.cluster)
        if skipsToKeyframe {
            skipTrack = track
            skipBefore = landing.time
        }
        return landing.time
    }

    public func rewind() {
        resetReadState(at: firstClusterOffset)
    }

    /// Cue times for `track` in nanoseconds, ascending. Empty if a needed scan fails.
    public func cueTimes(track: Int) -> [Int64] {
        if isIndexedByScan, subtitleTracks.contains(track) { return [] }
        if videoTracks.contains(track) { return keyframeIndex(track: track).map(\.time) }
        return ((try? cueIndex())?[track])?.map(\.time) ?? []
    }

    /// The cluster scan leaves subtitle tracks out, so it is not run just to say so.
    public func hasCues(track: Int) -> Bool {
        if isIndexedByScan, subtitleTracks.contains(track) { return false }
        return (try? cueIndex())?[track] != nil
    }

    func cueIndex() throws -> [Int: [(time: Int64, cluster: Int64)]] {
        if let cueStore { return cueStore }
        let index = try clusterIndex()
        guard !index.isEmpty else { throw MKVDemuxError.invalidData("No seekable Clusters") }
        cueStore = index
        return index
    }

    func takePendingFrames() -> [MKVDemuxFrame] {
        defer {
            pending.removeAll(keepingCapacity: true)
            pendingIndex = 0
        }
        return Array(pending[pendingIndex...])
    }

    func resetReadState(at offset: Int64) {
        position = offset
        clusterEnd = nil
        clusterUnknownSize = false
        clusterTimestamp = 0
        pending.removeAll(keepingCapacity: true)
        pendingIndex = 0
        skipTrack = nil
    }

    /// After a seek (like libavformat), drops A/V until a keyframe at/after the cue; subtitles pass so cue
    /// display survives.
    private func shouldSkip(_ frame: MKVDemuxFrame) -> Bool {
        guard skipTrack != nil, !subtitleTracks.contains(frame.trackNumber) else { return false }
        if let time = frame.timestampNanoseconds, time < skipBefore { return true }
        if !frame.isKeyframe { return frame.trackNumber == skipTrack }
        skipTrack = nil
        return false
    }

    /// Reads until one block is queued; false at Segment end.
    func readNextBlock() throws -> Bool {
        while position < segmentEnd {
            if isAborted { throw MKVDemuxError.interrupted }
            // A truncated tail ends the stream; a failed or interrupted read must not look like one.
            guard let element = try Self.elementHeaderIfValid(file, at: position) else { return false }

            if let end = clusterEnd {
                let leavesCluster = position >= end || (clusterUnknownSize && ID.topLevel.contains(element.id))
                if leavesCluster {
                    clusterEnd = nil
                    continue
                }
                guard let size = element.size else {
                    throw MKVDemuxError.invalidData("Unknown-sized element inside a Cluster")
                }
                let next = element.dataStart + size
                guard next <= file.size else { return false } // A truncated tail ends the stream.
                switch element.id {
                case ID.clusterTimestamp:
                    clusterTimestamp = Self.clamped(Int64(clamping: try file.readUInt(at: element.dataStart, count: Int(size))))
                case ID.simpleBlock:
                    position = next
                    if try queueBlock(at: element.dataStart, size: size, duration: nil, keyframe: nil) { return true }
                    continue
                case ID.blockGroup:
                    position = next
                    if try queueBlockGroup(at: element.dataStart, size: size) { return true }
                    continue
                default:
                    break
                }
                position = next
                continue
            }

            if element.id == ID.cluster {
                clusterOffset = position
                clusterTimestamp = 0
                clusterUnknownSize = element.size == nil
                clusterEnd = element.size.map { element.dataStart + $0 } ?? segmentEnd
                position = element.dataStart
                continue
            }
            guard let size = element.size else { return false }
            position = element.dataStart + size
        }
        return false
    }

    private func queueBlockGroup(at start: Int64, size: Int64) throws -> Bool {
        guard size <= 64 * 1024 * 1024 else { throw MKVDemuxError.invalidData("BlockGroup too large") }
        var cursor = start
        let end = start + size
        var block: (offset: Int64, size: Int64)?
        var duration: Int64?
        var hasReference = false
        var additions: [MKVBlockAddition] = []
        while cursor < end {
            let child = try Self.readElementHeader(file, at: cursor)
            guard let childSize = child.size else { throw MKVDemuxError.invalidData("Unknown-sized BlockGroup child") }
            switch child.id {
            case ID.block: block = (child.dataStart, childSize)
            case ID.blockDuration: duration = Int64(clamping: try file.readUInt(at: child.dataStart, count: Int(childSize)))
            case ID.referenceBlock: hasReference = true
            case ID.blockAdditions: additions = try readBlockAdditions(at: child.dataStart, size: childSize)
            default: break
            }
            cursor = child.dataStart + childSize
        }
        guard let block else { return false }
        let first = pending.count
        let queued = try queueBlock(at: block.offset, size: block.size, duration: duration, keyframe: !hasReference)
        if queued, !additions.isEmpty, first < pending.count { pending[first].additions = additions }
        return queued
    }

    /// BlockMore children of a BlockAdditions element; malformed or oversized entries are skipped, as libavformat does, rather than failing the block.
    private func readBlockAdditions(at start: Int64, size: Int64) throws -> [MKVBlockAddition] {
        guard size <= 1 << 20 else { return [] }
        let bytes = try file.read(at: start, count: Int(size))
        var additions: [MKVBlockAddition] = []
        var reader = EBMLDataReader(data: bytes)
        while reader.offset < bytes.count {
            guard let more = Self.childHeader(&reader, limit: bytes.count) else { break }
            let moreEnd = reader.offset + more.size
            if more.id == ID.blockMore {
                var id: UInt64 = 1
                var data: Data?
                while reader.offset < moreEnd {
                    guard let child = Self.childHeader(&reader, limit: moreEnd) else { break }
                    let range = reader.offset..<(reader.offset + child.size)
                    if child.id == ID.blockAddID, child.size <= 8 {
                        id = bytes[range].reduce(0) { $0 << 8 | UInt64($1) }
                    } else if child.id == ID.blockAdditional {
                        data = Data(bytes[range])
                    }
                    reader.seek(to: range.upperBound)
                }
                if let data { additions.append(MKVBlockAddition(id: id, data: data)) }
            }
            reader.seek(to: moreEnd)
        }
        return additions
    }

    /// A known-size element header inside an in-memory master that ends at `limit`.
    private static func childHeader(_ reader: inout EBMLDataReader, limit: Int) -> (id: Int64, size: Int)? {
        guard let id = try? reader.readVINT(), let size = try? reader.readVINT(),
              !EBMLIsUnknownSizedElement(value: size.value, length: size.length),
              size.value <= UInt64(limit - reader.offset) else { return nil }
        return (id.rawID, Int(size.value))
    }

    /// Parses a (Simple)Block header and lacing, queueing frames; `keyframe` is nil for SimpleBlock (flags carry it).
    private func queueBlock(at start: Int64, size: Int64, duration: Int64?, keyframe: Bool?) throws -> Bool {
        let headerBytes = try file.read(at: start, count: Int(min(size, 4096)))
        var reader = EBMLDataReader(data: headerBytes)
        let trackVINT = try reader.readVINT()
        let track = Int(trackVINT.value)
        guard reader.offset + 3 <= headerBytes.count else { throw MKVDemuxError.invalidData("Short block header") }
        let relative = Int64(Int16(bitPattern: UInt16(headerBytes[reader.offset]) << 8 | UInt16(headerBytes[reader.offset + 1])))
        let flags = headerBytes[reader.offset + 2]
        reader.seek(to: reader.offset + 3)
        let isKeyframe = keyframe ?? (flags & 0x80 != 0)
        let lacing = Int((flags >> 1) & 0x03)

        let payloadEnd = start + size
        let sizes = try Self.laceSizes(&reader, lacing: lacing, total: Int(size))
        var offset = start + Int64(reader.offset)
        let timestamp = Self.nanoseconds(clusterTimestamp + relative, scale: timestampScale)
        if isKeyframe, videoTracks.contains(track) { recordKeyframe(track: track, time: timestamp, cluster: clusterOffset) }
        let blockDuration = duration.map { Self.nanoseconds($0, scale: timestampScale) }
        let defaultDuration = defaultDurations[track]
        let prefix = prefixes[track]
        let laced = sizes.count > 1
        for (index, frameSize) in sizes.enumerated() {
            guard frameSize >= 0, offset + Int64(frameSize) <= payloadEnd else {
                throw MKVDemuxError.invalidData("Lace overruns its block")
            }
            let frameTime: Int64? = index == 0 ? timestamp : defaultDuration.map {
                Self.clamped(timestamp + Self.nanoseconds(Int64(index), scale: $0))
            }
            let frameDuration: Int64? = laced
                ? (blockDuration.map { $0 / Int64(sizes.count) } ?? defaultDuration)
                : (blockDuration ?? defaultDuration)
            if zlibTracks.contains(track) {
                // Inflate here so callers see a plain payload; corrupt frames are dropped, as libavformat does.
                let compressed = try file.read(at: offset, count: frameSize)
                offset += Int64(frameSize)
                guard let inflated = try? MKVZlib.inflate(compressed) else { continue }
                pending.append(MKVDemuxFrame(
                    trackNumber: track, timestampNanoseconds: frameTime, durationNanoseconds: frameDuration,
                    isKeyframe: isKeyframe, payloadOffset: offset - Int64(frameSize), payloadSize: 0, prefix: inflated))
                continue
            } else {
                pending.append(MKVDemuxFrame(
                    trackNumber: track, timestampNanoseconds: frameTime, durationNanoseconds: frameDuration,
                    isKeyframe: isKeyframe, payloadOffset: offset, payloadSize: frameSize, prefix: prefix))
            }
            offset += Int64(frameSize)
        }
        return !sizes.isEmpty
    }

    /// Frame sizes from a lace header; leaves `reader` at the first frame.
    static func laceSizes(_ reader: inout EBMLDataReader, lacing: Int, total: Int) throws -> [Int] {
        if lacing == 0 { return [total - reader.offset] }
        let count = Int(try reader.readUInt(size: 1)) + 1
        var sizes: [Int] = []
        switch lacing {
        case 1: // Xiph
            for _ in 0..<(count - 1) {
                var value = 0
                while true {
                    let byte = Int(try reader.readUInt(size: 1))
                    value += byte
                    if byte < 255 { break }
                }
                sizes.append(value)
            }
        case 3: // EBML
            if count == 1 {
                let remaining = total - reader.offset
                guard remaining >= 0 else { throw MKVDemuxError.invalidData("Lace sizes overrun the block") }
                return [remaining]
            }
            let first = try reader.readVINT().value
            guard first >= 0, first <= Int64(Int.max) else {
                throw MKVDemuxError.invalidData("EBML lace size overflow")
            }
            var running = Int(first)
            sizes.append(running)
            for _ in 0..<(count - 2) {
                let delta = try reader.readVINT()
                let bias = (Int64(1) << (7 * delta.length - 1)) - 1
                let (next, overflow) = running.addingReportingOverflow(Int(delta.value - bias))
                guard !overflow, next >= 0 else {
                    throw MKVDemuxError.invalidData(overflow ? "EBML lace size overflow" : "Negative EBML lace size")
                }
                running = next
                sizes.append(running)
            }
        case 2: // Fixed
            let remaining = total - reader.offset
            guard remaining >= 0, remaining % count == 0 else { throw MKVDemuxError.invalidData("Uneven fixed lacing") }
            return Array(repeating: remaining / count, count: count)
        default:
            throw MKVDemuxError.invalidData("Unknown lacing")
        }
        var remaining = total - reader.offset
        guard remaining >= 0 else { throw MKVDemuxError.invalidData("Lace sizes overrun the block") }
        for size in sizes {
            guard size >= 0, size <= remaining else {
                throw MKVDemuxError.invalidData("Lace sizes overrun the block")
            }
            remaining -= size
        }
        sizes.append(remaining)
        return sizes
    }

    private func scanFirstTimestamp() throws -> Int64 {
        let media = Set(tracks.filter { $0.type == .video || $0.type == .audio }.map(\.number))
        var earliest: Int64?
        var seen: Set<Int> = []
        let limit = firstClusterOffset + 16 * 1024 * 1024
        while position < limit, seen.count < media.count, let frame = try nextFrame() {
            guard media.contains(frame.trackNumber), seen.insert(frame.trackNumber).inserted,
                  let time = frame.timestampNanoseconds else { continue }
            earliest = min(earliest ?? time, time)
        }
        return earliest ?? 0
    }

    // MARK: - Element parsing

    struct ElementHeader {
        let id: Int64
        let size: Int64?
        let dataStart: Int64
    }

    static func readElementHeader(_ file: MKVDemuxFile, at offset: Int64) throws -> ElementHeader {
        let bytes = try file.read(at: offset, count: Int(min(16, file.size - offset)))
        var reader = EBMLDataReader(data: bytes)
        let id = try reader.readVINT()
        let size = try reader.readVINT()
        let unknown = EBMLIsUnknownSizedElement(value: size.value, length: size.length)
        return ElementHeader(id: id.rawID, size: unknown ? nil : size.value, dataStart: offset + Int64(reader.offset))
    }

    /// Nil when the bytes there are not an element header; a failed or interrupted read throws.
    static func elementHeaderIfValid(_ file: MKVDemuxFile, at offset: Int64) throws -> ElementHeader? {
        do {
            return try readElementHeader(file, at: offset)
        } catch let error as MKVDemuxError where error.isReadFailure {
            throw error
        } catch {
            return nil
        }
    }

    /// Timestamps stay within ±this, so differences and small sums of any two cannot overflow.
    static let timestampLimit = Int64.max / 4

    /// `ticks` in nanoseconds, held within `timestampLimit`.
    static func nanoseconds(_ ticks: Int64, scale: Int64) -> Int64 {
        let (value, overflow) = ticks.multipliedReportingOverflow(by: scale)
        if overflow { return ticks < 0 ? -timestampLimit : timestampLimit }
        return clamped(value)
    }

    static func clamped(_ nanoseconds: Int64) -> Int64 { min(max(nanoseconds, -timestampLimit), timestampLimit) }

    struct Child {
        let id: Int64
        let range: Range<Int>
    }

    static func children(of data: Data) throws -> [Child] {
        var reader = EBMLDataReader(data: data)
        var result: [Child] = []
        while reader.offset < data.count {
            let id = try reader.readVINT()
            let size = try reader.readVINT()
            guard !EBMLIsUnknownSizedElement(value: size.value, length: size.length),
                  size.value >= 0, reader.offset + Int(size.value) <= data.count else {
                throw MKVDemuxError.invalidData("Child element overruns its parent")
            }
            let start = reader.offset
            result.append(Child(id: id.rawID, range: start..<(start + Int(size.value))))
            reader.seek(to: start + Int(size.value))
        }
        return result
    }

    static func uint(_ data: Data, _ child: Child) -> UInt64? {
        guard child.range.count <= 8 else { return nil }
        return data[child.range].reduce(0) { $0 << 8 | UInt64($1) }
    }

    static func float(_ data: Data, _ child: Child) -> Double? {
        guard let bits = uint(data, child) else { return nil }
        switch child.range.count {
        case 4: return Double(Float(bitPattern: UInt32(bits)))
        case 8: return Double(bitPattern: bits)
        default: return nil
        }
    }

    static func string(_ data: Data, _ child: Child) -> String? {
        let bytes = data[child.range].prefix { $0 != 0 }
        return String(data: Data(bytes), encoding: .utf8)
    }

    private static func parseSeekHead(_ data: Data) throws -> [(Int64, Int64)] {
        try children(of: data).filter { $0.id == ID.seek }.compactMap { seek in
            let payload = Data(data[seek.range])
            var id: Int64?
            var position: Int64?
            for child in try children(of: payload) {
                if child.id == ID.seekID {
                    id = payload[child.range].reduce(0) { $0 << 8 | Int64($1) }
                } else if child.id == ID.seekPosition, let value = uint(payload, child), value <= UInt64(Int64.max) {
                    position = Int64(value)
                }
            }
            guard let id, let position else { return nil }
            return (id, position)
        }
    }

    private static func parseCues(_ data: Data, segmentDataStart: Int64, scale: Int64) throws -> [Int: [(time: Int64, cluster: Int64)]] {
        var result: [Int: [(time: Int64, cluster: Int64)]] = [:]
        try data.withUnsafeBytes { bytes in
            var positions: [(track: Int, cluster: Int64)] = []
            try EBMLBufferWalker.forEachChild(in: bytes, 0..<bytes.count) { id, point in
                guard id == ID.cuePoint else { return }
                var time: UInt64?
                positions.removeAll(keepingCapacity: true)
                try EBMLBufferWalker.forEachChild(in: bytes, point) { id, child in
                    if id == ID.cueTime {
                        time = EBMLBufferWalker.uint(bytes, child)
                    } else if id == ID.cueTrackPositions {
                        var track: Int?
                        var cluster: Int64?
                        try EBMLBufferWalker.forEachChild(in: bytes, child) { id, field in
                            if id == ID.cueTrack, let value = EBMLBufferWalker.uint(bytes, field) {
                                track = Int(clamping: value)
                            } else if id == ID.cueClusterPosition, let value = EBMLBufferWalker.uint(bytes, field),
                                      value <= UInt64(Int64.max) {
                                cluster = Int64(value)
                            }
                        }
                        if let track, let cluster {
                            let (absolute, overflow) = segmentDataStart.addingReportingOverflow(cluster)
                            if !overflow {
                                positions.append((track, absolute))
                            }
                        }
                    }
                }
                guard let time, time <= UInt64(Int64.max / scale) else { return }
                for (track, cluster) in positions {
                    result[track, default: []].append((clamped(Int64(time) * scale), cluster))
                }
            }
        }
        // Cues are written in time order; sort only when a muxer did not.
        for (key, entries) in result where zip(entries, entries.dropFirst()).contains(where: { $0.time > $1.time }) {
            result[key] = entries.sorted { $0.time < $1.time }
        }
        return result
    }
}
