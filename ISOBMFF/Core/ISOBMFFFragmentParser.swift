import Foundation
import MediaReaderCore

struct ISOFragmentTrackAccumulator: Sendable {
    private var durations = ISORunColumn.Builder()
    private var compositionOffsets = ISORunColumn.Builder()
    private var decodeStarts = ISORunColumn.Builder()
    private var offsets = ISORunColumn.Builder()
    private var sizes = ISORunColumn.Builder()
    private var syncFlags = ISORunColumn.Builder()
    private var dependencies = ISORunColumn.Builder()
    private var chunks: [ISOSampleChunk]
    private let timescale: Int
    private let computePresentationDurations: Bool
    var nextDecodeStart: Int64 = 0
    var sampleCount: Int { durations.count }

    init(table: ISOSampleTable, computePresentationDurations: Bool = true) throws {
        timescale = table.timescale
        self.computePresentationDurations = computePresentationDurations
        chunks = table.chunks
        durations.append(contentsOf: table.durations)
        compositionOffsets.append(contentsOf: table.compositionOffsets)
        decodeStarts.append(contentsOf: table.decodeStarts)
        offsets.append(contentsOf: table.offsets)
        sizes.append(contentsOf: table.sizes)
        syncFlags.append(contentsOf: table.syncFlags)
        dependencies.append(contentsOf: table.dependencies)
        if let start = table.decodeStarts.last, let duration = table.durations.last {
            nextDecodeStart = try ISOTicks.advance(start, by: duration)
        }
    }

    mutating func append(count: Int, duration: Int64, size: Int64, flags: UInt32, compositionOffset: Int64,
                         offset: Int64) throws -> Int64 {
        let end = try ISOTicks.advance(offset, by: size, count: count)
        let nextStart = try ISOTicks.advance(nextDecodeStart, by: duration, count: count)
        durations.append(duration, count: count)
        compositionOffsets.append(compositionOffset, count: count)
        decodeStarts.append(nextDecodeStart, step: duration, count: count)
        offsets.append(offset, step: size, count: count)
        sizes.append(size, count: count)
        syncFlags.append(flags & 0x00010000 == 0 ? 1 : 0, count: count)
        dependencies.append(ISOSampleDependency.packed(sampleFlags: flags), count: count)
        nextDecodeStart = nextStart
        return end
    }

    mutating func appendChunk(start: Int64, end: Int64, firstSample: Int) {
        guard sampleCount > firstSample else { return }
        chunks.append(ISOSampleChunk(start: start, length: end - start, firstSample: firstSample,
                                     sampleCount: sampleCount - firstSample))
    }

    func makeTable() throws -> ISOSampleTable {
        try ISOSampleTable(timescale: timescale, durations: durations.finish(),
                           compositionOffsets: compositionOffsets.finish(), offsets: offsets.finish(),
                           sizes: sizes.finish(), syncFlags: syncFlags.finish(),
                           decodeStarts: decodeStarts.finish(), dependencies: dependencies.finish(),
                           chunks: chunks, computePresentationDurations: computePresentationDurations)
    }
}

enum ISOBMFFFragmentParser {
    /// Fragments of tracks without an accumulator are only measured, since a later `traf` may be positioned
    /// relative to their data.
    static func accumulate(
        moofPayload: Data,
        moofStart: Int64,
        trackDefaults: [Int: ISOTrackFragmentDefaults],
        accumulators: inout [Int: ISOFragmentTrackAccumulator]
    ) throws {
        let moofBoxes = try ISOBoxParser.childBoxes(in: moofPayload, range: 0..<moofPayload.count)
        var previousTrafDataEnd: Int64?
        for traf in moofBoxes where traf.type == "traf" {
            let children = try ISOBoxParser.childBoxes(in: moofPayload, range: traf.payloadRange)
            guard let tfhdBox = children.first(where: { $0.type == "tfhd" }) else {
                throw ISOBoxError.invalidBox("Track fragment missing tfhd")
            }
            var tfhdReader = try ISOByteReader(data: moofPayload, range: tfhdBox.payloadRange)
            let tfhdHeader = try tfhdReader.readFullBoxHeader()
            let flags = tfhdHeader.flags
            let trackID = Int(try tfhdReader.readUInt32())
            guard trackID >= 1 else { throw ISOBoxError.invalidBox("Invalid fragment track ID") }
            var explicitBaseOffset: Int64?
            var descriptionIndex: Int?
            var defaultDuration: Int64?
            var defaultSize: Int64?
            var defaultFlags: UInt32?
            if flags & 0x000001 != 0 {
                explicitBaseOffset = try ISOTicks.checked(tfhdReader.readUInt64())
            }
            if flags & 0x000002 != 0 { descriptionIndex = Int(try tfhdReader.readUInt32()) }
            if flags & 0x000008 != 0 {
                defaultDuration = Int64(try tfhdReader.readUInt32())
            }
            if flags & 0x000010 != 0 {
                let value = try tfhdReader.readUInt32()
                guard value <= UInt32(Int32.max) else { throw ISOBoxError.invalidBox("Invalid fragment default size") }
                defaultSize = Int64(value)
            }
            if flags & 0x000020 != 0 { defaultFlags = try tfhdReader.readUInt32() }

            let trex = trackDefaults[trackID]
            let resolvedDescriptionIndex = descriptionIndex ?? trex?.sampleDescriptionIndex ?? 1
            guard resolvedDescriptionIndex == 1 || accumulators[trackID] == nil else {
                throw ISOBoxError.unsupported("Multiple sample descriptions per track are not supported")
            }
            let resolvedDuration = defaultDuration ?? trex?.sampleDuration
            let resolvedSize = defaultSize ?? trex?.sampleSize
            let resolvedFlags = defaultFlags ?? trex?.sampleFlags ?? 0
            let baseDataOffset: Int64
            if let explicitBaseOffset {
                baseDataOffset = explicitBaseOffset
            } else if flags & 0x020000 != 0 {
                baseDataOffset = moofStart
            } else if let previousTrafDataEnd {
                baseDataOffset = previousTrafDataEnd
            } else {
                baseDataOffset = moofStart
            }

            // Taken out of the dictionary so that appending never copies the columns gathered so far.
            let removed = accumulators.removeValue(forKey: trackID)
            let isWanted = removed != nil
            var accumulator = try removed ?? ISOFragmentTrackAccumulator(table: .empty)
            if let tfdtBox = children.first(where: { $0.type == "tfdt" }) {
                var reader = try ISOByteReader(data: moofPayload, range: tfdtBox.payloadRange)
                let header = try reader.readFullBoxHeader()
                accumulator.nextDecodeStart = try ISOTicks.checked(
                    header.version == 1 ? reader.readUInt64() : UInt64(reader.readUInt32()))
            }

            var dataCursor: Int64?
            var lastDataEnd: Int64?
            for trunBox in children where trunBox.type == "trun" {
                var reader = try ISOByteReader(data: moofPayload, range: trunBox.payloadRange)
                let header = try reader.readFullBoxHeader()
                let trunFlags = header.flags
                let sampleCount = Int(try reader.readUInt32())
                let dataOffset: Int32? = trunFlags & 0x000001 != 0 ? try reader.readInt32() : nil
                let firstSampleFlags: UInt32? = trunFlags & 0x000004 != 0 ? try reader.readUInt32() : nil
                if let dataOffset {
                    dataCursor = baseDataOffset + Int64(dataOffset)
                } else if dataCursor == nil {
                    dataCursor = baseDataOffset
                }
                guard var cursor = dataCursor, cursor >= 0 else {
                    throw ISOBoxError.invalidBox("Invalid fragment data offset")
                }
                let chunkStart = cursor
                let firstSample = accumulator.sampleCount
                let hasDuration = trunFlags & 0x000100 != 0
                let hasSize = trunFlags & 0x000200 != 0
                let hasFlags = trunFlags & 0x000400 != 0
                let hasCompositionOffset = trunFlags & 0x000800 != 0
                let needsFields = isWanted && sampleCount > 0
                guard hasDuration || resolvedDuration != nil || !needsFields else {
                    throw ISOBoxError.invalidBox("Fragment sample has no duration")
                }
                guard hasSize || resolvedSize != nil || !needsFields else {
                    throw ISOBoxError.invalidBox("Fragment sample has no size")
                }
                let hasSampleFields = hasDuration || hasSize || hasFlags || hasCompositionOffset
                var remaining = sampleCount
                while remaining > 0 {
                    let isFirst = remaining == sampleCount
                    let duration = hasDuration ? Int64(try reader.readUInt32()) : resolvedDuration ?? 0
                    let size = hasSize ? Int64(try reader.readUInt32()) : resolvedSize ?? 0
                    guard size <= Int64(Int32.max) else { throw ISOBoxError.invalidBox("Fragment sample too large") }
                    var sampleFlags = hasFlags ? try reader.readUInt32() : resolvedFlags
                    if isFirst, let firstSampleFlags { sampleFlags = firstSampleFlags }
                    var compositionOffset: Int64 = 0
                    if hasCompositionOffset {
                        let raw = try reader.readUInt32()
                        compositionOffset = header.version == 0 ? Int64(raw) : Int64(Int32(bitPattern: raw))
                    }
                    // Without per-sample fields the rest of the run is identical, bar the first sample's flags.
                    let count = hasSampleFields || (isFirst && firstSampleFlags != nil) ? 1 : remaining
                    cursor = try accumulator.append(count: count, duration: duration, size: size, flags: sampleFlags,
                                                    compositionOffset: compositionOffset, offset: cursor)
                    remaining -= count
                }
                accumulator.appendChunk(start: chunkStart, end: cursor, firstSample: firstSample)
                dataCursor = cursor
                lastDataEnd = cursor
            }
            if isWanted { accumulators[trackID] = accumulator }
            if let lastDataEnd {
                previousTrafDataEnd = lastDataEnd
            }
        }
    }
}
