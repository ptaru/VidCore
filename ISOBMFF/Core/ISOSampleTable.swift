import Foundation
import MediaReaderCore
import os

public struct ISOEditListEntry: Sendable, Equatable {
    /// Movie-timescale duration of the edit segment; 0 when the file leaves it unspecified.
    public let segmentDuration: Int64
    /// Media-timescale start time, or -1 for an empty edit.
    public let mediaTime: Int64
    public let mediaRate: Double

    public init(segmentDuration: Int64, mediaTime: Int64, mediaRate: Double) {
        self.segmentDuration = segmentDuration
        self.mediaTime = mediaTime
        self.mediaRate = mediaRate
    }
}

public struct ISOChunkInfo: Sendable, Equatable {
    public let range: Range<Int64>
    public let sampleIndexInChunk: Int
    public let sampleCount: Int
    public let uniformSampleSizes: Bool
    public let uniformSampleDurations: Bool
}

public struct ISOSampleDependency: Sendable, Equatable {
    public let indicatesDependsOnOthers: Bool
    public let dependsOnOthers: Bool
    public let indicatesHasDependentSamples: Bool
    public let hasDependentSamples: Bool
    public let indicatesHasRedundantCoding: Bool
    public let hasRedundantCoding: Bool
    public let isDroppable: Bool

    public static let unknown = ISOSampleDependency(dependsOnBits: 0, isDependedOnBits: 0, redundantBits: 0)

    private init(dependsOnBits: UInt8, isDependedOnBits: UInt8, redundantBits: UInt8) {
        indicatesDependsOnOthers = dependsOnBits != 0
        dependsOnOthers = dependsOnBits == 1
        indicatesHasDependentSamples = isDependedOnBits != 0
        hasDependentSamples = isDependedOnBits == 1
        indicatesHasRedundantCoding = redundantBits != 0
        hasRedundantCoding = redundantBits == 1
        isDroppable = isDependedOnBits == 2
    }

    /// The two-bit fields packed as an `sdtp` byte, the form sample tables store.
    static func packed(sampleFlags flags: UInt32) -> Int64 { Int64((flags >> 20) & 0x3F) }

    init(sampleDescriptionByte byte: UInt8) {
        self.init(dependsOnBits: (byte >> 4) & 0x03,
                  isDependedOnBits: (byte >> 2) & 0x03,
                  redundantBits: byte & 0x03)
    }
}

public struct ISOSampleChunk: Sendable, Equatable {
    public let start: Int64
    public let length: Int64
    public let firstSample: Int
    public let sampleCount: Int
}

/// Sendable: presentation-order durations are computed at most once under the lock.
private final class PresentationDurations: Sendable {
    private let stored: OSAllocatedUnfairLock<ISORunColumn?>

    init(_ column: ISORunColumn?) { stored = OSAllocatedUnfairLock(initialState: column) }

    func column(of table: ISOSampleTable) -> ISORunColumn {
        stored.withLock { column in
            if let column { return column }
            let computed = ISOSampleTable.makePresentationDurations(
                durations: table.durations, compositionOffsets: table.compositionOffsets,
                decodeStarts: table.decodeStarts).column
            column = computed
            return computed
        }
    }
}

public struct ISOSampleTable: Sendable {
    public let timescale: Int
    public let durations: ISORunColumn
    /// Presentation-order durations in media-scale ticks; computed on first use, which sorts every sample.
    public var presentationDurations: ISORunColumn { presentation.column(of: self) }
    private let presentation: PresentationDurations
    public let compositionOffsets: ISORunColumn
    /// Decode start in media-timescale ticks for each sample.
    public let decodeStarts: ISORunColumn
    public let offsets: ISORunColumn
    public let sizes: ISORunColumn
    /// 1 for sync samples, else 0.
    public let syncFlags: ISORunColumn
    /// `sdtp`-packed dependency bits.
    public let dependencies: ISORunColumn
    public let chunks: [ISOSampleChunk]
    /// End of the presentation timeline in media-timescale ticks.
    public let presentationEndTicks: Int64
    /// Sum of presentation-order sample durations in media-timescale ticks.
    public let presentationDurationTicks: Int64
    /// Earliest presentation start in media-timescale ticks.
    let minimumPresentationTicks: Int64?

    /// Bounds per-sample sorting of reordered tracks; fragments can claim samples without storing bytes, so
    /// file size is no bound.
    static let maximumReorderedSamples = 20_000_000

    public var sampleCount: Int { offsets.count }

    public var isReordered: Bool { !compositionOffsets.isUniform }

    public func isSync(at index: Int) -> Bool { syncFlags[index] != 0 }

    public init(timescale: Int, durations: ISORunColumn, compositionOffsets: ISORunColumn,
                offsets: ISORunColumn, sizes: ISORunColumn, syncFlags: ISORunColumn,
                decodeStarts: ISORunColumn? = nil, dependencies: ISORunColumn? = nil,
                chunks: [ISOSampleChunk] = [], computePresentationDurations: Bool = true) throws {
        let count = offsets.count
        let starts = try decodeStarts ?? Self.makeDecodeStarts(durations: durations)
        let dependencies = dependencies ?? ISORunColumn(repeating: 0, count: count)
        guard [durations.count, compositionOffsets.count, sizes.count, syncFlags.count, starts.count,
               dependencies.count].allSatisfy({ $0 == count }) else {
            throw ISOBoxError.invalidBox("Sample table columns disagree")
        }
        self.timescale = timescale
        self.durations = durations
        self.compositionOffsets = compositionOffsets
        self.decodeStarts = starts
        self.offsets = offsets
        self.sizes = sizes
        self.syncFlags = syncFlags
        self.dependencies = dependencies
        self.chunks = chunks
        var end: Int64 = 0
        if compositionOffsets.isUniform {
            presentation = PresentationDurations(durations)
            presentationDurationTicks = durations.total
            minimumPresentationTicks = count > 0
                ? starts[0] + compositionOffsets[0] : nil
            // Decode starts only rise within a run, so the last sample of each run ends latest.
            starts.forEachRun(in: 0..<count) { range, _, _ in
                let last = range.upperBound - 1
                end = max(end, starts[last] + compositionOffsets[last] + durations[last])
                return true
            }
        } else if count > Self.maximumReorderedSamples {
            throw ISOBoxError.unsupported("Too many reordered samples")
        } else if computePresentationDurations {
            let calculated = Self.makePresentationDurations(
                durations: durations, compositionOffsets: compositionOffsets, decodeStarts: starts)
            presentation = PresentationDurations(calculated.column)
            presentationDurationTicks = calculated.column.total
            minimumPresentationTicks = calculated.minimum
            end = calculated.end
        } else {
            // Playback needs only per-sample decode timing; sorting for presentation order needlessly slows opening.
            presentation = PresentationDurations(nil)
            var minimum: Int64?
            for index in 0..<count {
                let start = starts[index] + compositionOffsets[index]
                if minimum == nil || start < minimum! { minimum = start }
                let sampleEnd = start + durations[index]
                if sampleEnd > end { end = sampleEnd }
            }
            minimumPresentationTicks = minimum
            presentationDurationTicks = max(0, end - (minimum ?? 0))
        }
        presentationEndTicks = end
    }

    static var empty: ISOSampleTable {
        get throws {
            try ISOSampleTable(timescale: 1, durations: [], compositionOffsets: [], offsets: [], sizes: [], syncFlags: [])
        }
    }

    private static func makeDecodeStarts(durations: ISORunColumn) throws -> ISORunColumn {
        var builder = ISORunColumn.Builder()
        var clock: Int64 = 0
        var failure: Error?
        durations.forEachRun(in: 0..<durations.count) { range, value, step in
            do {
                if step == 0 {
                    builder.append(clock, step: value, count: range.count)
                    clock = try ISOTicks.advance(clock, by: value, count: range.count)
                } else {
                    for index in 0..<range.count {
                        builder.append(clock)
                        clock = try ISOTicks.advance(clock, by: value + step * Int64(index))
                    }
                }
                return true
            } catch {
                failure = error
                return false
            }
        }
        if let failure { throw failure }
        return builder.finish()
    }

    fileprivate static func makePresentationDurations(
        durations: ISORunColumn, compositionOffsets: ISORunColumn, decodeStarts: ISORunColumn
    ) -> (column: ISORunColumn, end: Int64, minimum: Int64?) {
        var minimum: Int64?
        var presentationStarts: [Int64] = []
        presentationStarts.reserveCapacity(decodeStarts.count)
        for index in 0..<decodeStarts.count {
            let start = decodeStarts[index] + compositionOffsets[index]
            presentationStarts.append(start)
            if minimum == nil || start < minimum! { minimum = start }
        }
        let order = presentationStarts.indices.sorted {
            let lhs = presentationStarts[$0]
            let rhs = presentationStarts[$1]
            return lhs == rhs ? $0 < $1 : lhs < rhs
        }
        var result = Array(durations)
        for (index, next) in zip(order, order.dropFirst()) {
            let delta = presentationStarts[next] - presentationStarts[index]
            if delta > 0 { result[index] = delta }
        }
        var end: Int64 = 0
        for index in 0..<result.count {
            end = max(end, presentationStarts[index] + result[index])
        }
        return (ISORunColumn(result), end, minimum)
    }

    public func chunkInfo(forSampleIndex index: Int) -> ISOChunkInfo? {
        guard index >= 0, index < sampleCount else { return nil }
        // Tables without explicit chunks treat each sample as its own.
        var chunk = ISOSampleChunk(start: offsets[index], length: sizes[index], firstSample: index, sampleCount: 1)
        if !chunks.isEmpty {
            var low = 0, high = chunks.count - 1
            while low < high {
                let mid = (low + high + 1) / 2
                if chunks[mid].firstSample <= index { low = mid } else { high = mid - 1 }
            }
            chunk = chunks[low]
        }
        let samples = chunk.firstSample..<(chunk.firstSample + chunk.sampleCount)
        guard samples.contains(index), samples.upperBound <= sampleCount else { return nil }
        return ISOChunkInfo(
            range: chunk.start..<(chunk.start + chunk.length),
            sampleIndexInChunk: index - chunk.firstSample,
            sampleCount: chunk.sampleCount,
            uniformSampleSizes: sizes.isUniform(in: samples),
            uniformSampleDurations: durations.isUniform(in: samples)
        )
    }

    public static func parse(
        data: Data,
        stblRange: Range<Int>,
        mediaTimescale: Int,
        maxSampleDescriptionIndex: Int = 1,
        computePresentationDurations: Bool = true,
        minimumConstantSampleSize: Int? = nil
    ) throws -> ISOSampleTable {
        guard mediaTimescale > 0 else { throw ISOBoxError.invalidBox("Invalid media timescale") }
        let boxes = try ISOBoxParser.childBoxes(in: data, range: stblRange)
        func box(_ type: String) -> ISOBoxHeader? { boxes.first { $0.type == type } }
        guard let sttsBox = box("stts"), let stszBox = box("stsz") ?? box("stz2"),
              let stscBox = box("stsc"), let stcoBox = box("stco") ?? box("co64") else {
            throw ISOBoxError.invalidBox("Missing required sample table box")
        }

        let durations = try parseSTTS(data: data, box: sttsBox)
        let sampleCount = durations.count
        if sampleCount == 0 {
            return try ISOSampleTable(timescale: mediaTimescale, durations: [], compositionOffsets: [],
                                      offsets: [], sizes: [], syncFlags: [])
        }
        var sizes = try parseSampleSizes(data: data, box: stszBox, expectedCount: sampleCount)
        if let minimum = minimumConstantSampleSize, sizes.isUniform, let size = sizes.first, size < Int64(minimum) {
            sizes = ISORunColumn(repeating: Int64(minimum), count: sampleCount)
        }
        let chunkOffsets: [Int64] = try parseChunkOffsets(data: data, box: stcoBox)
        let stsc = try parseSTSC(data: data, box: stscBox)
        guard stsc.allSatisfy({ $0.sampleDescriptionIndex <= max(1, maxSampleDescriptionIndex) }) else {
            throw ISOBoxError.unsupported("Multiple sample descriptions per track are not supported")
        }
        let layout = try computeSampleLayout(sampleCount: sampleCount, sizes: sizes,
                                             stsc: stsc, chunkOffsets: chunkOffsets)
        let compositionOffsets = try box("ctts").map {
            try parseCTTS(data: data, box: $0, expectedCount: sampleCount)
        } ?? ISORunColumn(repeating: 0, count: sampleCount)
        let syncFlags = try box("stss").map {
            try parseSTSS(data: data, box: $0, sampleCount: sampleCount)
        } ?? ISORunColumn(repeating: 1, count: sampleCount)
        let dependencies: ISORunColumn
        if computePresentationDurations, let sdtpBox = box("sdtp") {
            var reader = try ISOByteReader(data: data, range: sdtpBox.payloadRange)
            _ = try reader.readFullBoxHeader()
            // The leading-sample bits are not modelled.
            dependencies = ISORunColumn(try reader.readBytes(sampleCount).lazy.map { Int64($0 & 0x3F) })
        } else {
            dependencies = ISORunColumn(repeating: 0, count: sampleCount)
        }
        return try ISOSampleTable(timescale: mediaTimescale, durations: durations,
                                  compositionOffsets: compositionOffsets, offsets: layout.offsets,
                                  sizes: sizes, syncFlags: syncFlags,
                                  dependencies: dependencies, chunks: layout.chunks,
                                  computePresentationDurations: computePresentationDurations)
    }

    private static func readU16(_ raw: UnsafeRawBufferPointer, _ offset: Int, _ limit: Int) throws -> UInt16 {
        guard offset >= 0, offset <= limit - 2 else { throw ISOBoxError.truncated }
        return UInt16(bigEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt16.self))
    }

    private static func readU32(_ raw: UnsafeRawBufferPointer, _ offset: Int, _ limit: Int) throws -> UInt32 {
        guard offset >= 0, offset <= limit - 4 else { throw ISOBoxError.truncated }
        return UInt32(bigEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
    }

    private static func readU64(_ raw: UnsafeRawBufferPointer, _ offset: Int, _ limit: Int) throws -> UInt64 {
        guard offset >= 0, offset <= limit - 8 else { throw ISOBoxError.truncated }
        return UInt64(bigEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt64.self))
    }

    private static func parseSTSS(data: Data, box: ISOBoxHeader, sampleCount: Int) throws -> ISORunColumn {
        try data.withUnsafeBytes { raw in
            let start = box.payloadRange.lowerBound
            let limit = box.payloadRange.upperBound
            let entryCount = Int(try readU32(raw, start + 4, limit))
            guard entryCount <= sampleCount else { throw ISOBoxError.invalidBox("stss exceeds sample count") }
            guard entryCount <= (limit - start - 8) / 4 else { throw ISOBoxError.truncated }
            var numbers: [Int] = []
            numbers.reserveCapacity(entryCount)
            var cursor = start + 8
            var index = 0
            while index < entryCount {
                let number = Int(try readU32(raw, cursor, limit))
                guard number >= 1, number <= sampleCount else {
                    throw ISOBoxError.invalidBox("Invalid stss sample number")
                }
                numbers.append(number)
                cursor += 4
                index += 1
            }
            var builder = ISORunColumn.Builder()
            for number in numbers.sorted() where number > builder.count {
                builder.append(0, count: number - 1 - builder.count)
                builder.append(1)
            }
            builder.append(0, count: sampleCount - builder.count)
            return builder.finish()
        }
    }

    private static func parseSTTS(data: Data, box: ISOBoxHeader) throws -> ISORunColumn {
        try data.withUnsafeBytes { raw in
            let start = box.payloadRange.lowerBound
            let limit = box.payloadRange.upperBound
            guard start <= limit - 8 else { throw ISOBoxError.truncated }
            let entryCount = Int(try readU32(raw, start + 4, limit))
            guard entryCount <= (limit - start - 8) / 8 else { throw ISOBoxError.truncated }
            var durations = ISORunColumn.Builder()
            var cursor = start + 8
            var index = 0
            while index < entryCount {
                let count = Int(try readU32(raw, cursor, limit))
                let duration = Int64(try readU32(raw, cursor + 4, limit))
                cursor += 8
                // Zero is legal: writers use it for a final sample of unknown length.
                durations.append(duration, count: count)
                index += 1
            }
            return durations.finish()
        }
    }

    private static func parseCTTS(data: Data, box: ISOBoxHeader, expectedCount: Int) throws -> ISORunColumn {
        try data.withUnsafeBytes { raw in
            let start = box.payloadRange.lowerBound
            let limit = box.payloadRange.upperBound
            guard start <= limit - 8 else { throw ISOBoxError.truncated }
            let entryCount = Int(try readU32(raw, start + 4, limit))
            guard entryCount <= (limit - start - 8) / 8 else { throw ISOBoxError.truncated }
            let cursorEnd = start + 8
            if entryCount > expectedCount / 4 {
                var values: [Int64] = []
                values.reserveCapacity(expectedCount)
                var cursor = cursorEnd
                var written = 0
                var index = 0
                while index < entryCount {
                    let count = Int(try readU32(raw, cursor, limit))
                    let offset = Int64(Int32(bitPattern: try readU32(raw, cursor + 4, limit)))
                    cursor += 8
                    guard count <= expectedCount - written else {
                        throw ISOBoxError.invalidBox("ctts count mismatch")
                    }
                    // QuickTime writes signed negative offsets in version 0 too; libavformat reads it as
                    // signed for both versions.
                    if count == 1 {
                        values.append(offset)
                    } else if count > 1 {
                        var remaining = count
                        while remaining > 0 {
                            values.append(offset)
                            remaining -= 1
                        }
                    }
                    written += count
                    index += 1
                }
                if written < expectedCount {
                    var remaining = expectedCount - written
                    while remaining > 0 {
                        values.append(0)
                        remaining -= 1
                    }
                }
                return ISORunColumn(denseValues: values)
            }
            var offsets = ISORunColumn.Builder()
            var cursor = cursorEnd
            var written = 0
            var index = 0
            while index < entryCount {
                let count = Int(try readU32(raw, cursor, limit))
                let offset = Int64(Int32(bitPattern: try readU32(raw, cursor + 4, limit)))
                cursor += 8
                guard count <= expectedCount - written else {
                    throw ISOBoxError.invalidBox("ctts count mismatch")
                }
                offsets.append(offset, count: count)
                written += count
                index += 1
            }
            offsets.append(0, count: expectedCount - written)
            return offsets.finish()
        }
    }

    private static func parseSampleSizes(data: Data, box: ISOBoxHeader, expectedCount: Int) throws -> ISORunColumn {
        try data.withUnsafeBytes { raw in
            let start = box.payloadRange.lowerBound
            let limit = box.payloadRange.upperBound
            guard start <= limit - 8 else { throw ISOBoxError.truncated }
            var cursor = start + 4
            var fieldSize = 32
            var constantSize: UInt32 = 0
            if box.type == "stsz" {
                constantSize = try readU32(raw, cursor, limit)
                cursor += 4
            } else {
                // stz2: compact sample sizes (3 reserved bytes then the field size).
                guard cursor <= limit - 8 else { throw ISOBoxError.truncated }
                fieldSize = Int(raw[cursor + 3])
                cursor += 4
            }
            let sampleCount = Int(try readU32(raw, cursor, limit))
            cursor += 4
            guard sampleCount == expectedCount else {
                throw ISOBoxError.invalidBox("\(box.type) count mismatch")
            }
            if constantSize != 0 {
                guard constantSize <= UInt32(Int32.max) else {
                    throw ISOBoxError.invalidBox("Sample size too large")
                }
                return ISORunColumn(repeating: Int64(constantSize), count: sampleCount)
            }
            // Capacity is reserved only once the box is known to hold that many entries.
            var values: [Int64] = []
            switch fieldSize {
            case 4:
                let byteCount = (sampleCount + 1) / 2
                guard byteCount <= limit - cursor else { throw ISOBoxError.truncated }
                values.reserveCapacity(sampleCount)
                var index = 0
                while index < byteCount {
                    let byte = raw[cursor + index]
                    values.append(Int64(byte >> 4))
                    if index * 2 + 1 < sampleCount { values.append(Int64(byte & 0x0F)) }
                    index += 1
                }
            case 8:
                guard sampleCount <= limit - cursor else { throw ISOBoxError.truncated }
                values.reserveCapacity(sampleCount)
                var index = 0
                while index < sampleCount {
                    values.append(Int64(raw[cursor + index]))
                    index += 1
                }
            case 16:
                guard sampleCount <= (limit - cursor) / 2 else { throw ISOBoxError.truncated }
                values.reserveCapacity(sampleCount)
                var offset = cursor
                var index = 0
                while index < sampleCount {
                    values.append(Int64(try readU16(raw, offset, limit)))
                    offset += 2
                    index += 1
                }
            case 32:
                guard sampleCount <= (limit - cursor) / 4 else { throw ISOBoxError.truncated }
                values.reserveCapacity(sampleCount)
                var offset = cursor
                var index = 0
                while index < sampleCount {
                    let size = try readU32(raw, offset, limit)
                    guard size <= UInt32(Int32.max) else { throw ISOBoxError.invalidBox("Sample size too large") }
                    values.append(Int64(size))
                    offset += 4
                    index += 1
                }
            default:
                throw ISOBoxError.invalidBox("Unsupported stz2 field size")
            }
            return ISORunColumn(denseValues: values)
        }
    }

    private static func parseChunkOffsets(data: Data, box: ISOBoxHeader) throws -> [Int64] {
        try data.withUnsafeBytes { raw in
            let start = box.payloadRange.lowerBound
            let limit = box.payloadRange.upperBound
            guard start <= limit - 8 else { throw ISOBoxError.truncated }
            let entryCount = Int(try readU32(raw, start + 4, limit))
            let width = box.type == "co64" ? 8 : 4
            guard entryCount <= (limit - start - 8) / width else { throw ISOBoxError.truncated }
            var offsets: [Int64] = []
            offsets.reserveCapacity(entryCount)
            var cursor = start + 8
            var index = 0
            while index < entryCount {
                if width == 8 {
                    offsets.append(try ISOTicks.checked(readU64(raw, cursor, limit)))
                } else {
                    offsets.append(Int64(try readU32(raw, cursor, limit)))
                }
                cursor += width
                index += 1
            }
            return offsets
        }
    }

    private struct STSCEntry {
        let firstChunk: Int
        let samplesPerChunk: Int
        let sampleDescriptionIndex: Int
    }

    private static func parseSTSC(data: Data, box: ISOBoxHeader) throws -> [STSCEntry] {
        try data.withUnsafeBytes { raw in
            let start = box.payloadRange.lowerBound
            let limit = box.payloadRange.upperBound
            guard start <= limit - 8 else { throw ISOBoxError.truncated }
            let entryCount = Int(try readU32(raw, start + 4, limit))
            guard entryCount <= (limit - start - 8) / 12 else { throw ISOBoxError.truncated }
            var entries: [STSCEntry] = []
            entries.reserveCapacity(entryCount)
            var cursor = start + 8
            var index = 0
            var previousFirstChunk = 0
            while index < entryCount {
                let firstChunk = Int(try readU32(raw, cursor, limit))
                let samplesPerChunk = Int(try readU32(raw, cursor + 4, limit))
                let descriptionIndex = Int(try readU32(raw, cursor + 8, limit))
                cursor += 12
                guard firstChunk >= 1, samplesPerChunk >= 0, descriptionIndex >= 1 else {
                    throw ISOBoxError.invalidBox("Invalid stsc entry")
                }
                if firstChunk <= previousFirstChunk {
                    throw ISOBoxError.invalidBox("stsc entries are not ordered")
                }
                previousFirstChunk = firstChunk
                entries.append(STSCEntry(firstChunk: firstChunk, samplesPerChunk: samplesPerChunk,
                                         sampleDescriptionIndex: descriptionIndex))
                index += 1
            }
            return entries
        }
    }

    private static func computeSampleLayout(
        sampleCount: Int, sizes: ISORunColumn, stsc: [STSCEntry], chunkOffsets: [Int64]
    ) throws -> (offsets: ISORunColumn, chunks: [ISOSampleChunk]) {
        guard !stsc.isEmpty else { throw ISOBoxError.invalidBox("Empty stsc") }
        var chunks: [ISOSampleChunk] = []
        chunks.reserveCapacity(chunkOffsets.count)
        let constantSize = sizes.isUniform ? sizes.first : nil
        if let constantSize {
            var offsets = ISORunColumn.Builder()
            var stscIndex = 0
            var samplesPerChunk = stsc[0].samplesPerChunk
            var nextStscChunk = stsc.count > 1 ? stsc[1].firstChunk : Int.max
            var chunkIndex = 0
            while chunkIndex < chunkOffsets.count {
                let chunkStart = chunkOffsets[chunkIndex]
                while stscIndex + 1 < stsc.count, nextStscChunk <= chunkIndex + 1 {
                    stscIndex += 1
                    samplesPerChunk = stsc[stscIndex].samplesPerChunk
                    nextStscChunk = stscIndex + 1 < stsc.count ? stsc[stscIndex + 1].firstChunk : Int.max
                }
                let firstSample = offsets.count
                guard firstSample <= sampleCount - samplesPerChunk else {
                    throw ISOBoxError.invalidBox("Chunk sample count exceeds sample count")
                }
                if samplesPerChunk > 0 {
                    let end = try ISOTicks.advance(chunkStart, by: constantSize, count: samplesPerChunk)
                    offsets.append(chunkStart, step: constantSize, count: samplesPerChunk)
                    chunks.append(ISOSampleChunk(start: chunkStart, length: end - chunkStart,
                                                 firstSample: firstSample, sampleCount: samplesPerChunk))
                }
                chunkIndex += 1
            }
            guard offsets.count == sampleCount else {
                throw ISOBoxError.invalidBox("Chunk table does not cover all samples")
            }
            return (offsets.finish(), chunks)
        }
        var offsets: [Int64] = []
        offsets.reserveCapacity(sampleCount)
        var stscIndex = 0
        var samplesPerChunk = stsc[0].samplesPerChunk
        var nextStscChunk = stsc.count > 1 ? stsc[1].firstChunk : Int.max
        var chunkIndex = 0
        while chunkIndex < chunkOffsets.count {
            let chunkStart = chunkOffsets[chunkIndex]
            while stscIndex + 1 < stsc.count, nextStscChunk <= chunkIndex + 1 {
                stscIndex += 1
                samplesPerChunk = stsc[stscIndex].samplesPerChunk
                nextStscChunk = stscIndex + 1 < stsc.count ? stsc[stscIndex + 1].firstChunk : Int.max
            }
            let firstSample = offsets.count
            guard firstSample <= sampleCount - samplesPerChunk else {
                throw ISOBoxError.invalidBox("Chunk sample count exceeds sample count")
            }
            if samplesPerChunk > 0 {
                var end = chunkStart
                let lastSample = firstSample + samplesPerChunk
                var sampleIndex = firstSample
                while sampleIndex < lastSample {
                    offsets.append(end)
                    let (next, overflow) = end.addingReportingOverflow(sizes[sampleIndex])
                    guard !overflow, next >= 0, next <= ISOTicks.limit else {
                        throw ISOBoxError.invalidBox("Sample table value out of range")
                    }
                    end = next
                    sampleIndex += 1
                }
                chunks.append(ISOSampleChunk(start: chunkStart, length: end - chunkStart,
                                             firstSample: firstSample, sampleCount: samplesPerChunk))
            }
            chunkIndex += 1
        }
        guard offsets.count == sampleCount else {
            throw ISOBoxError.invalidBox("Chunk table does not cover all samples")
        }
        return (ISORunColumn(denseValues: offsets), chunks)
    }

    // MARK: - Canonical media samples

    /// Canonical media-timeline records; edit lists are separate track edits, not applied to timestamps.
    public func canonicalSamples() throws -> [MediaSample] {
        try canonicalSamples(range: 0..<sampleCount)
    }

    /// Canonical records for a slice; successor links point to the next sample in the track when it exists.
    public func canonicalSamples(range: Range<Int>) throws -> [MediaSample] {
        guard range.lowerBound >= 0, range.upperBound <= sampleCount,
              range.lowerBound <= range.upperBound else {
            throw ISOBoxError.invalidBox("Sample range outside table")
        }
        guard !range.isEmpty else { return [] }
        let timescaleD = Double(timescale)
        let presentation = presentationDurations
        var samples: [MediaSample] = []
        samples.reserveCapacity(range.count)
        for index in range {
            let durationTicks = durations[index]
            let cts = compositionOffsets[index]
            let dtsTicks = decodeStarts[index]
            let ptsTicks = dtsTicks + cts
            let mediaPTS = Double(ptsTicks) / timescaleD
            let mediaDTS = Double(dtsTicks) / timescaleD
            let durationSeconds = Double(durationTicks) / timescaleD
            guard mediaPTS.isFinite, mediaDTS.isFinite, durationSeconds.isFinite else {
                throw ISOBoxError.invalidBox("Invalid sample timing")
            }
            var sample = MediaSample(
                pts: mediaPTS,
                dts: mediaDTS,
                duration: durationSeconds,
                offset: offsets[index],
                size: Int(sizes[index]),
                keyframe: isSync(at: index)
            )
            let dependency = ISOSampleDependency(sampleDescriptionByte: UInt8(dependencies[index]))
            sample.hasCanonicalTiming = true
            sample.decodeOrdinal = Int64(index)
            sample.indicatesDependsOnOthers = dependency.indicatesDependsOnOthers
            sample.dependsOnOthersOverride = dependency.dependsOnOthers
            sample.indicatesHasDependentSamples = dependency.indicatesHasDependentSamples
            sample.hasDependentSamplesOverride = dependency.hasDependentSamples
            sample.indicatesHasRedundantCoding = dependency.indicatesHasRedundantCoding
            sample.hasRedundantCodingOverride = dependency.hasRedundantCoding
            sample.isDroppable = dependency.isDroppable
            sample.presentationDurationSeconds = Double(presentation[index]) / timescaleD
            if index + 1 < sampleCount {
                sample.nextDecodeOffset = offsets[index + 1]
                sample.nextDecodeTimestamp = Double(decodeStarts[index + 1]) / timescaleD
            } else {
                sample.nextDecodeOffset = nil
                sample.nextDecodeTimestamp = nil
            }
            samples.append(sample)
        }
        return samples
    }

    // MARK: - Window selection

    /// Bounded window around the media-timeline anchor, always clamped to the track.
    public func windowRange(
        targetSeconds: Double?,
        timeline: MediaSampleCoverageTimeline,
        continuationDirection: SeekContinuationDirection?,
        anchorIndex: Int?,
        maxSamples: Int
    ) -> Range<Int> {
        let count = sampleCount
        guard count > 0 else { return 0..<0 }
        let limit = max(1, min(maxSamples, count))
        if count <= limit { return 0..<count }
        let oppositeContext = min(128, max(1, limit / 8))

        if let direction = continuationDirection, let anchorIndex,
           anchorIndex >= 0, anchorIndex < count {
            if direction == .forward {
                let lower = max(0, min(anchorIndex - oppositeContext, count - limit))
                return lower..<(lower + limit)
            }
            let upper = min(count, max(anchorIndex + oppositeContext + 1, limit))
            let lower = max(0, upper - limit)
            return lower..<upper
        }

        guard let targetSeconds else { return 0..<limit }
        if !targetSeconds.isFinite {
            if targetSeconds > 0 { return (count - limit)..<count }
            return 0..<limit
        }
        let mediaTicks = targetSeconds * Double(timescale)
        guard mediaTicks.isFinite else { return 0..<limit }
        if mediaTicks <= Double(decodeStarts[0]) { return 0..<limit }
        if mediaTicks >= Double(decodeStarts[count - 1]) { return (count - limit)..<count }
        var low = 0
        var high = count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if Double(decodeStarts[mid]) <= mediaTicks { low = mid } else { high = mid - 1 }
        }
        let half = limit / 2
        let lower = max(0, min(low - half, count - limit))
        return lower..<(lower + limit)
    }
}
