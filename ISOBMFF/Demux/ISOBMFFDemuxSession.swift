import Foundation
import MediaReaderCore

public struct ISOBMFFDemuxTrack: Sendable {
    /// Stream index, matching `model.index`.
    public let trackIndex: Int
    public let trackID: Int
    public let model: MediaTrackModel
    public let sampleTable: ISOSampleTable
    public let editList: [ISOEditListEntry]
    public let mediaTimescale: Int
    public let movieTimescale: Int
    public let handlerType: String
    public let durationSeconds: Double?
    /// The 3×3 `tkhd` display matrix when not identity.
    public let displayMatrix: [Int32]?
    /// Holds another track's chapters, so it is not played or emitted.
    public let isChapterTrack: Bool

    public var sampleCount: Int { sampleTable.sampleCount }
}

public struct ISOBMFFDemuxChapter: Sendable, Equatable {
    public let startSeconds: Double
    public let title: String?
}

public struct ISOBMFFDemuxFrame: Sendable, Equatable {
    /// Stream index, matching `model.index`.
    public let trackIndex: Int
    public let mediaTimescale: Int
    public let sampleIndex: Int
    /// 1, except for grouped PCM samples.
    public let sampleCount: Int
    /// Presentation and decode timestamps after edit-list mapping, relative to the session's playback origin.
    public let ptsTicks: Int64
    public let dtsTicks: Int64
    public let durationTicks: Int64
    public let isKeyframe: Bool
    public let payloadOffset: Int64
    public let payloadSize: Int
    /// Ticks at the start and end of the frame that the edit list leaves out.
    public let leadingTrimTicks: Int64
    public let trailingTrimTicks: Int64
    /// Outside the edit list's range: decode it, but present nothing.
    public let isDiscarded: Bool

    public var size: Int { payloadSize }
    public var presentationTime: Double { Double(ptsTicks) / Double(max(1, mediaTimescale)) }
    public var durationSeconds: Double { Double(durationTicks) / Double(max(1, mediaTimescale)) }
}

/// Sequential ISO demuxer: parses tables/fragments up front, emits samples in file order (time order when >1
/// s apart), seeks in compact tables.
/// Sendable: one owner (`DemuxerActor`) calls everything serially except the three abort/deadline methods,
/// which touch only locked interruption state.
public final class ISOBMFFDemuxSession: @unchecked Sendable {
    private static let maximumPCMGroupSamples = 1024
    /// Tracks closer together in time than this are read in file order, as libavformat does.
    private static let maximumInterleaveSkew = 1.0
    private static let maximumChapters = 1000
    /// Samples one ranged read may walk: hours of audio, and far more cues than any subtitle track.
    private static let maximumRangeSamples = 1_000_000

    public let tracks: [ISOBMFFDemuxTrack]
    public let majorBrand: String?
    public let containsFragments: Bool
    /// Whole-file tags with lowercase names, as libavformat reports them.
    public let metadata: [String: String]
    public let coverArtData: Data?
    public let chapters: [ISOBMFFDemuxChapter]
    /// Playback length, measured from `startTimeSeconds`.
    public let durationSeconds: Double
    /// Earliest presentation time across the video and audio tracks after edit-list mapping.
    public let startTimeSeconds: Double

    private let file: ISOBMFFDemuxFile
    private let trackPositions: [Int: Int]
    private let timings: [TrackTiming]
    /// Next sample index to read for each position in `tracks`; owned by the serial caller.
    private var nextSampleIndex: [Int]

    private struct TrackTiming {
        let shiftTicks: Int64
        let isPCM: Bool
        let keyframes: [Keyframe]
        let allSamplesAreKeyframes: Bool
        /// The edit list's presentation range in output ticks; nil where it sets no bound.
        let visibleStart: Int64?
        let visibleEnd: Int64?
    }

    private struct Keyframe {
        let ptsTicks: Int64
        let sampleIndex: Int
    }

    private struct RawTiming {
        let shiftTicks: Int64
        let streamStart: Double
        let end: Double
        /// The edit's first media time and length, in media ticks.
        var editStart: Int64? = nil
        var editLength: Int64? = nil
    }

    public init(url: URL) throws {
        let file = try ISOBMFFDemuxFile(url: url)
        self.file = file
        let loaded = try Self.loadIndex(file: file)
        let chapterTrackIDs = Set(loaded.index.tracks.flatMap(\.chapterTrackIDs))
        let tracks = loaded.index.tracks.map { track in
            ISOBMFFDemuxTrack(
                trackIndex: track.model.index, trackID: track.trackID, model: track.model,
                sampleTable: track.sampleTable, editList: track.editList,
                mediaTimescale: track.mediaTimescale, movieTimescale: track.movieTimescale,
                handlerType: track.handlerType, durationSeconds: track.durationSeconds,
                displayMatrix: track.displayMatrix,
                isChapterTrack: chapterTrackIDs.contains(track.trackID))
        }
        self.tracks = tracks
        majorBrand = loaded.majorBrand
        containsFragments = loaded.containsFragments
        metadata = loaded.metadata
        coverArtData = loaded.coverArtData
        trackPositions = Dictionary(uniqueKeysWithValues: tracks.enumerated().map { ($1.trackIndex, $0) })

        let rawTimings = try tracks.map { try Self.rawTiming(for: $0) }
        let mediaPositions = tracks.indices.filter {
            (tracks[$0].model.type == .video || tracks[$0].model.type == .audio) && tracks[$0].sampleCount > 0
                && !tracks[$0].isChapterTrack
        }
        let originPositions = mediaPositions.isEmpty
            ? tracks.indices.filter { tracks[$0].sampleCount > 0 } : mediaPositions
        let origin = originPositions.map { rawTimings[$0].streamStart }.min() ?? 0
        let end = originPositions.map { rawTimings[$0].end }.max() ?? 0
        startTimeSeconds = origin
        durationSeconds = max(0, end - origin)

        var timings: [TrackTiming] = []
        timings.reserveCapacity(tracks.count)
        for (position, track) in tracks.enumerated() {
            let originTicks = try Self.ticks(origin, timescale: track.mediaTimescale, rounding: .toNearestOrAwayFromZero)
            let shift = try Self.subtracted(rawTimings[position].shiftTicks, originTicks)
            let isPCM = track.model.codec.hasPrefix("A_PCM/") || track.model.fourcc == "lpcm"
            let allSamplesAreKeyframes = track.model.type == .video
                && !track.sampleTable.syncFlags.isEmpty
                && track.sampleTable.syncFlags.isUniform && track.sampleTable.syncFlags.first != 0
            let keyframes = track.model.type == .video && !allSamplesAreKeyframes
                ? try Self.makeKeyframes(table: track.sampleTable, shiftTicks: shift) : []
            let raw = rawTimings[position]
            let visibleStart = try raw.editStart.map { try Self.added($0, shift) }
            var visibleEnd: Int64?
            if let visibleStart, let length = raw.editLength { visibleEnd = try Self.added(visibleStart, length) }
            timings.append(TrackTiming(
                shiftTicks: shift, isPCM: isPCM, keyframes: keyframes,
                allSamplesAreKeyframes: allSamplesAreKeyframes,
                visibleStart: visibleStart, visibleEnd: visibleEnd))
        }
        self.timings = timings
        nextSampleIndex = Array(repeating: 0, count: tracks.count)
        let trackChapters = tracks.indices.filter {
            tracks[$0].isChapterTrack && tracks[$0].model.type == .subtitle
        }.first.map { position in
            Self.readChapters(
                file: file, table: tracks[position].sampleTable, timescale: tracks[position].mediaTimescale,
                shiftTicks: timings[position].shiftTicks, origin: origin)
        } ?? []
        chapters = trackChapters.isEmpty ? loaded.chapters : trackChapters
        rewind()
    }

    /// QuickTime text samples: a 16-bit length, then UTF-8 or UTF-16 with a byte order mark.
    private static func readChapters(
        file: ISOBMFFDemuxFile, table: ISOSampleTable, timescale: Int, shiftTicks: Int64, origin: Double
    ) -> [ISOBMFFDemuxChapter] {
        var chapters: [ISOBMFFDemuxChapter] = []
        for index in 0..<min(table.sampleCount, maximumChapters) {
            let size = table.sizes[index]
            guard size >= 2, size <= 65_538,
                  let data = try? file.read(at: table.offsets[index], count: Int(size)) else { continue }
            let length = min(Int(data[0]) << 8 | Int(data[1]), data.count - 2)
            let bytes = data.subdata(in: 2..<(2 + length))
            let isUTF16 = bytes.starts(with: [0xFE, 0xFF]) || bytes.starts(with: [0xFF, 0xFE])
            let title = String(data: bytes, encoding: isUTF16 ? .utf16 : .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let ticks = table.decodeStarts[index] + table.compositionOffsets[index] + shiftTicks
            chapters.append(ISOBMFFDemuxChapter(
                startSeconds: Double(ticks) / Double(max(1, timescale)) + origin,
                title: title?.isEmpty == false ? title : nil))
        }
        return chapters
    }

    // MARK: - Indexing

    private struct LoadedIndex {
        let index: ISOBMFFIndex
        let majorBrand: String?
        let containsFragments: Bool
        let metadata: [String: String]
        let coverArtData: Data?
        let chapters: [ISOBMFFDemuxChapter]
    }

    private static func loadIndex(file: ISOBMFFDemuxFile) throws -> LoadedIndex {
        do {
            return try loadIndexUnchecked(file: file)
        } catch let error as ISOBoxError {
            throw map(error)
        }
    }

    private static func loadIndexUnchecked(file: ISOBMFFDemuxFile) throws -> LoadedIndex {
        let fileLength = file.size
        guard fileLength >= 8 else { throw ISOBMFFDemuxError.invalidData("File is too short") }
        var offset: Int64 = 0
        var moovHeader: ISOBoxHeader?
        var moofHeaders: [ISOBoxHeader] = []
        var majorBrand: String?
        var minorVersion: UInt32?
        var compatibleBrands: String?
        while fileLength - offset >= Int64(ISOBoxParser.minimumHeaderSize) {
            let headerLength = Int(min(32, fileLength - offset))
            let headerData = try file.read(at: offset, count: headerLength)
            let header: ISOBoxHeader
            do {
                header = try ISOBoxParser.parseTopLevelHeader(
                    in: headerData, fileOffset: offset, fileLength: fileLength)
            } catch {
                // Trailing junk or a cut-off final box must not hide a movie whose tables were already found.
                guard moovHeader != nil else { throw error }
                break
            }
            switch header.type {
            case "ftyp":
                if header.size >= header.headerSize + 4 {
                    let length = Int(min(Int64(4096), Int64(header.size - header.headerSize)))
                    let brandData = try file.read(at: offset + Int64(header.headerSize), count: length)
                    let bytes = [UInt8](brandData)
                    if bytes.count >= 4 {
                        majorBrand = String(bytes: bytes[0..<4], encoding: .ascii)
                    }
                    if bytes.count >= 8 {
                        minorVersion = (UInt32(bytes[4]) << 24) | (UInt32(bytes[5]) << 16)
                            | (UInt32(bytes[6]) << 8) | UInt32(bytes[7])
                    }
                    if bytes.count > 8 {
                        var brands = ""
                        var cursor = 8
                        while cursor + 4 <= bytes.count {
                            brands += String(bytes: bytes[cursor..<(cursor + 4)], encoding: .ascii) ?? ""
                            cursor += 4
                        }
                        if !brands.isEmpty { compatibleBrands = brands }
                    }
                }
            case "moov":
                if moovHeader == nil { moovHeader = header }
            case "moof":
                moofHeaders.append(header)
            default:
                break
            }
            offset += Int64(header.size)
        }
        guard let moovHeader else {
            throw ISOBMFFDemuxError.invalidData("Missing moov box")
        }
        let payloadLength = Int64(moovHeader.size - moovHeader.headerSize)
        guard payloadLength >= 0, payloadLength <= 512 * 1024 * 1024 else {
            throw ISOBMFFDemuxError.unsupported("moov box exceeds supported size")
        }
        let payload = try file.read(
            at: Int64(moovHeader.start) + Int64(moovHeader.headerSize), count: Int(payloadLength))
        let parsed = try ISOBMFFMoovParser.parseDetailed(
            moovPayload: payload, fileName: file.fileName,
            majorBrand: majorBrand, topLevelContainsMoof: !moofHeaders.isEmpty,
            computePresentationDurations: false)
        var index = parsed.index
        if !moofHeaders.isEmpty {
            var accumulators = try ISOBMFFFragmentMerge.makeAccumulators(
                for: index, computePresentationDurations: false)
            for moof in moofHeaders {
                let length = moof.size - moof.headerSize
                guard length >= 0, length <= 64 * 1024 * 1024 else {
                    throw ISOBMFFDemuxError.unsupported("Fragment moof exceeds supported size")
                }
                let start = Int64(moof.start) + Int64(moof.headerSize)
                let moofPayload = try file.read(at: start, count: length)
                try ISOBMFFFragmentParser.accumulate(
                    moofPayload: moofPayload, moofStart: Int64(moof.start),
                    trackDefaults: parsed.fragmentDefaults, accumulators: &accumulators)
            }
            try ISOBMFFFragmentMerge.apply(accumulators, to: &index)
        }
        let metadata = ISOBMFFDemuxMetadata.parse(
            moovPayload: payload, majorBrand: majorBrand, minorVersion: minorVersion,
            compatibleBrands: compatibleBrands)
        return LoadedIndex(
            index: index, majorBrand: majorBrand, containsFragments: !moofHeaders.isEmpty,
            metadata: metadata.tags, coverArtData: metadata.coverArt, chapters: metadata.chapters)
    }

    private static func map(_ error: ISOBoxError) -> ISOBMFFDemuxError {
        switch error {
        case .truncated:
            return .invalidData("Truncated ISO box")
        case let .invalidBox(message):
            return .invalidData(message)
        case let .unsupported(message):
            return .unsupported(message)
        }
    }

    // MARK: - Timing

    private static func added(_ lhs: Int64, _ rhs: Int64) throws -> Int64 {
        let (value, overflow) = lhs.addingReportingOverflow(rhs)
        guard !overflow else { throw ISOBMFFDemuxError.invalidData("Timestamp overflow") }
        return value
    }

    private static func subtracted(_ lhs: Int64, _ rhs: Int64) throws -> Int64 {
        let (value, overflow) = lhs.subtractingReportingOverflow(rhs)
        guard !overflow else { throw ISOBMFFDemuxError.invalidData("Timestamp overflow") }
        return value
    }

    private static func scaledTicks(_ value: Int64, _ count: Int) throws -> Int64 {
        let (result, overflow) = value.multipliedReportingOverflow(by: Int64(count))
        guard !overflow else { throw ISOBMFFDemuxError.invalidData("Timestamp overflow") }
        return result
    }

    private static func resolvedEdits(for track: ISOBMFFDemuxTrack) -> [ISOEditSegment] {
        track.editList.enumerated().compactMap { position, entry in
            let start = entry.mediaTime < 0 ? nil : entry.mediaTime
            if entry.segmentDuration > 0 {
                return ISOEditSegment(mediaStart: start, duration: entry.segmentDuration, durationTimescale: track.movieTimescale)
            }
            guard position == track.editList.count - 1, let start,
                  track.sampleTable.presentationEndTicks > start else { return nil }
            return ISOEditSegment(mediaStart: start,
                                  duration: track.sampleTable.presentationEndTicks - start,
                                  durationTimescale: track.sampleTable.timescale)
        }
    }

    private static func rawTiming(for track: ISOBMFFDemuxTrack) throws -> RawTiming {
        let edits = resolvedEdits(for: track)
        let nonEmptyIndices = edits.indices.filter { edits[$0].mediaStart != nil }
        guard nonEmptyIndices.count <= 1 else {
            throw ISOBMFFDemuxError.unsupported("Multiple edit-list segments are left to libavformat")
        }
        if let editIndex = nonEmptyIndices.first, let mediaStart = edits[editIndex].mediaStart {
            var delay = 0.0
            for prior in edits[..<editIndex] {
                delay += Double(prior.duration) / Double(max(1, prior.durationTimescale))
            }
            let timescale = Double(max(1, track.mediaTimescale))
            let delayTicks = try Self.ticks(delay, timescale: track.mediaTimescale, rounding: .toNearestOrAwayFromZero)
            let shift = try subtracted(delayTicks, mediaStart)
            var editEnd = 0.0
            for edit in edits {
                editEnd += Double(edit.duration) / Double(max(1, edit.durationTimescale))
            }
            let edit = edits[editIndex]
            // A length taken from the media itself (left unspecified in the file) sets no end.
            let isStated = track.editList.last(where: { $0.mediaTime >= 0 }).map { $0.segmentDuration > 0 } ?? false
            let seconds = Double(edit.duration) / Double(max(1, edit.durationTimescale))
            let length = (seconds * timescale).rounded()
            return RawTiming(
                shiftTicks: shift, streamStart: delay, end: max(editEnd, delay), editStart: mediaStart,
                editLength: isStated && length < Double(ISOTicks.limit) ? Int64(length) : nil)
        }
        let timescale = Double(max(1, track.mediaTimescale))
        let startTicks = track.sampleTable.minimumPresentationTicks
        let start = startTicks.map { Double($0) / timescale } ?? 0
        let end = Double(track.sampleTable.presentationEndTicks) / timescale
        return RawTiming(shiftTicks: 0, streamStart: start, end: end)
    }

    private static func makeKeyframes(table: ISOSampleTable, shiftTicks: Int64) throws -> [Keyframe] {
        guard table.sampleCount > 0 else { return [] }
        var keyframes: [Keyframe] = []
        var failure: Error?
        table.syncFlags.forEachRun(in: 0..<table.sampleCount) { range, value, step in
            guard value != 0 || step != 0 else { return true }
            for index in range where table.syncFlags[index] != 0 {
                do {
                    // A fragment can claim billions of sync samples in a few bytes.
                    guard keyframes.count < ISOSampleTable.maximumReorderedSamples else {
                        throw ISOBMFFDemuxError.unsupported("Too many keyframes")
                    }
                    let rawPts = try added(table.decodeStarts[index], table.compositionOffsets[index])
                    let pts = try added(rawPts, shiftTicks)
                    keyframes.append(Keyframe(ptsTicks: pts, sampleIndex: index))
                } catch {
                    failure = error
                    return false
                }
            }
            return true
        }
        if let failure { throw failure }
        keyframes.sort {
            $0.ptsTicks == $1.ptsTicks ? $0.sampleIndex < $1.sampleIndex : $0.ptsTicks < $1.ptsTicks
        }
        return keyframes
    }

    // MARK: - Abort

    /// May be called from any thread: also ends a file read in progress.
    public func requestAbort() { file.requestAbort() }
    public func clearAbort() { file.clearAbort() }
    /// Bounds how long reads may wait from now; 0 removes the bound. May be called from any thread.
    public func setReadDeadline(seconds: Double) { file.setDeadline(seconds: seconds) }

    // MARK: - Reading

    public func nextFrame() throws -> ISOBMFFDemuxFrame? {
        while let position = nextPosition() {
            if let frame = try takeFrame(at: position) { return frame }
        }
        return nil
    }

    /// A track's samples showing between two elapsed times, without moving the read position.
    public func frames(trackIndex: Int, from start: Double, to end: Double) throws -> [ISOBMFFDemuxFrame] {
        let position = try trackPosition(for: trackIndex)
        let timescale = tracks[position].mediaTimescale
        let startTicks = try Self.ticks(start, timescale: timescale, rounding: .down)
        let endTicks = try Self.ticks(end, timescale: timescale, rounding: .up)
        let saved = nextSampleIndex[position]
        defer { nextSampleIndex[position] = saved }
        nextSampleIndex[position] = floorSampleIndex(at: position, targetTicks: startTicks)
        var result: [ISOBMFFDemuxFrame] = []
        let first = nextSampleIndex[position]
        while nextSampleIndex[position] < tracks[position].sampleCount {
            // Zero durations never pass `end`, and a fragment can claim billions of them.
            guard nextSampleIndex[position] - first < Self.maximumRangeSamples else {
                throw ISOBMFFDemuxError.unsupported("Too many samples in the range")
            }
            guard let frame = try takeFrame(at: position) else { continue }
            if frame.ptsTicks > endTicks { break }
            if frame.ptsTicks + frame.durationTicks > startTicks { result.append(frame) }
        }
        return result
    }

    /// File order, but time order for tracks more than a second apart, as libavformat chooses.
    private func nextPosition() -> Int? {
        var chosen: Int?
        var chosenOffset = Int64.max
        var chosenTime = 0.0
        for position in tracks.indices where !tracks[position].isChapterTrack {
            let index = nextSampleIndex[position]
            let table = tracks[position].sampleTable
            guard index < table.sampleCount else { continue }
            let offset = table.offsets[index]
            let time = Double(table.decodeStarts[index] + timings[position].shiftTicks)
                / Double(max(1, tracks[position].mediaTimescale))
            let isNear = abs(chosenTime - time) <= Self.maximumInterleaveSkew
            if chosen == nil || (isNear ? offset < chosenOffset : time < chosenTime) {
                chosen = position
                chosenOffset = offset
                chosenTime = time
            }
        }
        return chosen
    }

    /// The track's next packet, or nil after passing over audio the edit list leaves no use for.
    private func takeFrame(at position: Int) throws -> ISOBMFFDemuxFrame? {
        let track = tracks[position]
        let table = track.sampleTable
        let timing = timings[position]
        let start = nextSampleIndex[position]
        let chunk = timing.isPCM ? table.chunkInfo(forSampleIndex: start) : nil
        let count: Int
        if let chunk {
            count = max(1, min(Self.maximumPCMGroupSamples, chunk.sampleCount - chunk.sampleIndexInChunk))
        } else {
            count = 1
        }
        let durationTicks: Int64
        let payloadSize64: Int64
        if count > 1, let chunk, chunk.uniformSampleSizes, chunk.uniformSampleDurations {
            durationTicks = try Self.scaledTicks(table.durations[start], count)
            payloadSize64 = try Self.scaledTicks(table.sizes[start], count)
        } else {
            var duration = table.durations[start]
            var size = table.sizes[start]
            if count > 1 {
                for index in (start + 1)..<(start + count) {
                    duration = try Self.added(duration, table.durations[index])
                    size = try Self.added(size, table.sizes[index])
                }
            }
            durationTicks = duration
            payloadSize64 = size
        }
        guard payloadSize64 >= 0, let payloadSize = Int(exactly: payloadSize64) else {
            throw ISOBMFFDemuxError.invalidData("Sample too large")
        }
        let rawDts = table.decodeStarts[start]
        let rawPts = try Self.added(rawDts, table.compositionOffsets[start])
        var dts = try Self.added(rawDts, timing.shiftTicks)
        var pts = try Self.added(rawPts, timing.shiftTicks)
        let isAudio = track.model.type == .audio
        let end = try Self.added(pts, max(0, durationTicks))
        var shownDuration = durationTicks
        var leading: Int64 = 0
        var trailing: Int64 = 0
        var isDiscarded = false
        if isAudio {
            // Whole frames just before the start still prime the decoder; earlier or later ones are skipped.
            if let visibleStart = timing.visibleStart {
                let preroll = try Self.ticks(
                    audioPrerollSeconds(for: track), timescale: track.mediaTimescale, rounding: .up)
                if end <= visibleStart - preroll {
                    nextSampleIndex[position] += count
                    return nil
                }
                leading = max(0, min(durationTicks, visibleStart - pts))
            }
            if let visibleEnd = timing.visibleEnd {
                if pts >= visibleEnd {
                    nextSampleIndex[position] = table.sampleCount
                    return nil
                }
                trailing = max(0, min(durationTicks - leading, end - visibleEnd))
            }
            isDiscarded = durationTicks > 0 && leading + trailing >= durationTicks
        } else if track.model.type == .video {
            if let visibleStart = timing.visibleStart, pts < visibleStart { isDiscarded = true }
            if let visibleEnd = timing.visibleEnd, pts >= visibleEnd {
                isDiscarded = true
                // Nothing decoded this long after the end can still be a reference for a shown picture.
                if dts - visibleEnd > Int64(track.mediaTimescale) {
                    nextSampleIndex[position] = table.sampleCount
                    return nil
                }
            }
        }
        if track.model.type == .subtitle {
            // A cue is shortened to the edit; one wholly outside it is dropped.
            if let visibleStart = timing.visibleStart {
                if end <= visibleStart {
                    nextSampleIndex[position] += count
                    return nil
                }
                if pts < visibleStart {
                    pts = visibleStart
                    dts = max(dts, visibleStart)
                    shownDuration = end - visibleStart
                }
            }
            if let visibleEnd = timing.visibleEnd {
                if pts >= visibleEnd {
                    nextSampleIndex[position] = table.sampleCount
                    return nil
                }
                shownDuration = min(shownDuration, visibleEnd - pts)
            }
        }
        let frame = ISOBMFFDemuxFrame(
            trackIndex: track.trackIndex, mediaTimescale: track.mediaTimescale,
            sampleIndex: start, sampleCount: count, ptsTicks: pts, dtsTicks: dts,
            durationTicks: shownDuration, isKeyframe: table.isSync(at: start),
            payloadOffset: table.offsets[start], payloadSize: payloadSize,
            leadingTrimTicks: leading, trailingTrimTicks: trailing, isDiscarded: isDiscarded)
        nextSampleIndex[position] += count
        return frame
    }

    /// Immutable storage for a video sample, independent of subsequent reads and seeks.
    public func videoPayload(of frame: ISOBMFFDemuxFrame, header: Data? = nil) throws -> Data {
        let data = try file.videoPayload(
            at: frame.payloadOffset, count: frame.payloadSize, prefix: header ?? Data())
        ISOBMFFDemuxByteCounts.add(payload: Int64(frame.payloadSize))
        return data
    }

    /// `buffer` must hold `frame.size` bytes.
    public func readPayload(of frame: ISOBMFFDemuxFrame, into buffer: UnsafeMutableRawBufferPointer) throws {
        guard buffer.count >= frame.size else {
            throw ISOBMFFDemuxError.invalidData("Payload buffer too small")
        }
        guard frame.payloadSize > 0 else { return }
        try file.read(
            at: frame.payloadOffset,
            into: UnsafeMutableRawBufferPointer(rebasing: buffer[0..<frame.payloadSize]))
        ISOBMFFDemuxByteCounts.add(payload: Int64(frame.payloadSize))
    }

    /// Reads one stored sample by table position, for codec probing at open.
    public func readSamplePayload(trackIndex: Int, sampleIndex: Int) throws -> Data {
        let position = try trackPosition(for: trackIndex)
        let table = tracks[position].sampleTable
        guard sampleIndex >= 0, sampleIndex < table.sampleCount else {
            throw ISOBMFFDemuxError.invalidData("Sample index outside track")
        }
        let size64 = table.sizes[sampleIndex]
        guard size64 >= 0, let size = Int(exactly: size64) else {
            throw ISOBMFFDemuxError.invalidData("Sample too large")
        }
        let data = try file.read(at: table.offsets[sampleIndex], count: size)
        ISOBMFFDemuxByteCounts.add(payload: Int64(size))
        return data
    }

    // MARK: - Seeking

    /// Seeks to the latest keyframe (video) or sample (audio) at/before elapsed `seconds`; returns landing
    /// presentation time.
    @discardableResult
    public func seek(to seconds: Double, trackIndex: Int) throws -> Double {
        guard seconds.isFinite, abs(seconds) < Double(Int64.max) / 4 else {
            throw ISOBMFFDemuxError.invalidData("Invalid seek time")
        }
        let referencePosition = try trackPosition(for: trackIndex)
        let reference = tracks[referencePosition]
        let referenceTimescale = max(1, reference.mediaTimescale)
        let targetTicks = try Self.ticks(seconds, timescale: referenceTimescale, rounding: .down)
        let referenceStart = reference.model.type == .video
            ? keyframeIndex(at: referencePosition, targetTicks: targetTicks)
            : floorSampleIndex(at: referencePosition, targetTicks: targetTicks)
        nextSampleIndex[referencePosition] = referenceStart

        for position in tracks.indices where position != referencePosition {
            let track = tracks[position]
            guard track.sampleCount > 0 else {
                nextSampleIndex[position] = 0
                continue
            }
            let timescale = max(1, track.mediaTimescale)
            var target = seconds
            if track.model.type == .audio {
                target = max(0, seconds - audioPrerollSeconds(for: track))
            }
            let ticks = try Self.ticks(target, timescale: timescale, rounding: .down)
            nextSampleIndex[position] = floorSampleIndex(at: position, targetTicks: ticks)
        }
        if referenceStart < reference.sampleCount {
            file.reposition(to: reference.sampleTable.offsets[referenceStart])
        }
        return try presentationTime(at: referencePosition, sampleIndex: referenceStart)
    }

    /// Returns to the start of the movie, skipping media the edit list trims from the head.
    public func rewind() {
        for position in tracks.indices {
            let track = tracks[position]
            let timing = timings[position]
            guard let start = timing.visibleStart, track.sampleCount > 0 else {
                nextSampleIndex[position] = 0
                continue
            }
            if track.model.type == .video {
                nextSampleIndex[position] = keyframeIndex(at: position, targetTicks: start)
            } else {
                let preroll = Int64(audioPrerollSeconds(for: track) * Double(max(1, track.mediaTimescale)))
                nextSampleIndex[position] = floorSampleIndex(at: position, targetTicks: start - preroll)
            }
        }
    }

    /// First indexed video keyframe strictly after `seconds`, or nil.
    public func nextKeyframeTime(after seconds: Double, trackIndex: Int) -> Double? {
        guard seconds.isFinite,
              let position = try? trackPosition(for: trackIndex) else { return nil }
        let timescale = max(1, tracks[position].mediaTimescale)
        let scaled = (seconds + 0.001) * Double(timescale)
        guard scaled.isFinite, scaled >= Double(Int64.min) / 2, scaled <= Double(Int64.max) / 2 else {
            return nil
        }
        let threshold = Int64(scaled.rounded(.up))
        if timings[position].allSamplesAreKeyframes {
            let table = tracks[position].sampleTable
            let shift = timings[position].shiftTicks
            var nextPts: Int64?
            if table.compositionOffsets.isUniform {
                let cts = table.compositionOffsets.isEmpty ? 0 : table.compositionOffsets[0]
                var low = 0
                var high = table.sampleCount
                while low < high {
                    let middle = (low + high) / 2
                    if table.decodeStarts[middle] + cts + shift < threshold {
                        low = middle + 1
                    } else {
                        high = middle
                    }
                }
                if low < table.sampleCount { nextPts = table.decodeStarts[low] + cts + shift }
            } else {
                var index = 0
                while index < table.sampleCount {
                    let pts = table.decodeStarts[index] + table.compositionOffsets[index] + shift
                    if pts >= threshold, nextPts == nil || pts < nextPts! { nextPts = pts }
                    index += 1
                }
            }
            guard let nextPts else { return nil }
            let time = Double(nextPts) / Double(timescale)
            return time > seconds ? time : nil
        }
        let keyframes = timings[position].keyframes
        guard !keyframes.isEmpty else { return nil }
        var low = 0
        var high = keyframes.count
        while low < high {
            let middle = (low + high) / 2
            if keyframes[middle].ptsTicks < threshold { low = middle + 1 } else { high = middle }
        }
        guard low < keyframes.count else { return nil }
        let time = Double(keyframes[low].ptsTicks) / Double(timescale)
        return time > seconds ? time : nil
    }

    private func trackPosition(for trackIndex: Int) throws -> Int {
        guard let position = trackPositions[trackIndex] else {
            throw ISOBMFFDemuxError.invalidData("Unknown track \(trackIndex)")
        }
        return position
    }

    private func keyframeIndex(at position: Int, targetTicks: Int64) -> Int {
        let keyframes = timings[position].keyframes
        guard !timings[position].allSamplesAreKeyframes, !keyframes.isEmpty else {
            return floorSampleIndex(at: position, targetTicks: targetTicks)
        }
        var low = 0
        var high = keyframes.count
        while low < high {
            let middle = (low + high) / 2
            if keyframes[middle].ptsTicks <= targetTicks { low = middle + 1 } else { high = middle }
        }
        return low > 0 ? keyframes[low - 1].sampleIndex : keyframes[0].sampleIndex
    }

    private func floorSampleIndex(at position: Int, targetTicks: Int64) -> Int {
        let table = tracks[position].sampleTable
        guard table.sampleCount > 0 else { return 0 }
        let shift = timings[position].shiftTicks
        if table.compositionOffsets.isUniform {
            let cts = table.compositionOffsets[0]
            var low = 0
            var high = table.sampleCount
            while low < high {
                let middle = (low + high) / 2
                if table.decodeStarts[middle] + cts + shift <= targetTicks { low = middle + 1 } else { high = middle }
            }
            return min(max(0, low - 1), table.sampleCount - 1)
        }
        var result: Int?
        for index in 0..<table.sampleCount {
            let pts = table.decodeStarts[index] + table.compositionOffsets[index] + shift
            if pts <= targetTicks { result = index }
        }
        return result ?? 0
    }

    private func presentationTime(at position: Int, sampleIndex: Int) throws -> Double {
        let track = tracks[position]
        guard sampleIndex >= 0, sampleIndex < track.sampleCount else { return 0 }
        let table = track.sampleTable
        let rawPts = try Self.added(table.decodeStarts[sampleIndex], table.compositionOffsets[sampleIndex])
        let pts = try Self.added(rawPts, timings[position].shiftTicks)
        return Double(pts) / Double(max(1, track.mediaTimescale))
    }

    private func audioPrerollSeconds(for track: ISOBMFFDemuxTrack) -> Double {
        let declared = max(0, track.model.seekPreRoll ?? 0)
        let minimum = ["A_TRUEHD", "A_MLP"].contains(track.model.codec) ? 0.25 : 0.1
        return max(minimum, declared)
    }

    private static func ticks(
        _ seconds: Double, timescale: Int, rounding: FloatingPointRoundingRule
    ) throws -> Int64 {
        let scaled = seconds * Double(max(1, timescale))
        guard scaled.isFinite, scaled >= Double(Int64.min) / 2, scaled <= Double(Int64.max) / 2 else {
            throw ISOBMFFDemuxError.invalidData("Time out of range")
        }
        return Int64(scaled.rounded(rounding))
    }
}
