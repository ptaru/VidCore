import Foundation
import OSLog

/// Parses unpublished cluster records. No track-builder or canonical-publication ownership.
struct EBMLClusterExecutor {
    let execution: EBMLSampleExecutionContext
    private var timecodeScale: UInt64 { execution.timecodeScale }
    private var streamingClusterBufferSize: Int { execution.streamingBufferSize }
    private var trackInfoByTrackNumber: [Int: EBMLClusterTrackInfo] { execution.trackInfo }
    private var clusterMetadataCache: EBMLClusterMetadataCache { execution.clusterMetadataCache }
    private typealias ID = EBMLSampleElementID
    private func checkCancelled() throws { try execution.checkCancellation() }

    @concurrent
    func parseBufferedCluster(
        reader: EBMLReader,
        size: Int,
        appendSample: @escaping (Int, MKVSampleModel) -> Void
    ) async throws {
        let clusterAbsoluteStart = reader.offset
        let clusterData = try await reader.byteSource.readData(length: size, from: reader.offset, context: execution.indexingContext)
        reader.seek(to: reader.offset + Int64(size))
        try await parseClusterData(clusterData, absoluteStart: clusterAbsoluteStart, appendSample: appendSample)
    }

    @concurrent
    func parseClusterData(_ data: Data, absoluteStart: Int64,
                          appendSample: (Int, MKVSampleModel) -> Void) async throws {
        let reader = EBMLStreamingRangeReader(data: data, start: absoluteStart)
        var timestamp: UInt64 = 0
        try await parseClusterStreaming(clusterContentEnd: absoluteStart + Int64(data.count), reader: reader,
            currentClusterTimecode: &timestamp, sliced: false,
            trackInfoByTrackNumber: trackInfoByTrackNumber, appendSample: appendSample)
    }

    @concurrent
    func parseClusterDescriptor(
        _ descriptor: ClusterDescriptor,
        byteSource: MKVByteSource
    ) async throws -> [Int: [MKVSampleModel]] {
        // Reader, timestamp and records survive a work slice; a checkpoint releases the lane without
        // re-reading or publishing a partial unit.
        let context = execution.indexingContext
        let canonical: Bool
        if case .canonicalRangeProbe = context?.intent { canonical = true } else { canonical = false }
        let cacheKey = EBMLClusterMetadataCache.Key(fileName: byteSource.fileName, fileLength: byteSource.fileLength,
            descriptor: descriptor, timecodeScale: timecodeScale,
            tracks: trackInfoByTrackNumber.map { number, info in
                EBMLClusterMetadataCache.Track(number: number, type: info.type.rawValue, isAAC: info.isAAC,
                    frameDuration: info.frameDuration, sampleRate: info.sampleRate, samplesPerFrame: info.samplesPerFrame,
                    codec: info.codec, alacFrameLength: info.alacFrameLength)
            }.sorted { $0.number < $1.number })
        let ownerID: UUID
        acquire: while true {
            try context?.checkCancellation()
            try Task.checkCancellation()
            switch await clusterMetadataCache.beginOrWait(for: cacheKey, context: context) {
            case let .hit(cached):
                try context?.checkCancellation()
                try Task.checkCancellation()
                if MKVIndexingLog.detailed { MKVIndexingLog.seek.debug("cluster metadata reused operation=\(context?.operationID ?? "uncorrelated", privacy: .public) offset=\(descriptor.elementOffset) records=\(cached.values.reduce(0) { $0 + $1.count })") }
                return cached
            case let .owner(id):
                ownerID = id
                break acquire
            case .retry:
                continue
            }
        }
        do {
            // One task owns this byte window across awaits and CPU slices; source callbacks own only their
            // read result, never mutate it.
            let reader = EBMLStreamingRangeReader(byteSource: byteSource, start: descriptor.payloadOffset,
                                                  length: descriptor.payloadSize, bufferSize: streamingClusterBufferSize, context: context)
            var timestamp: UInt64 = 0
            var sliceCount = 0
            let started = MKVIndexingLog.diagnosticDate
            var perTrackSamples: [Int: [MKVSampleModel]] = [:]
            repeat {
                try context?.checkCancellation()
                try await parseClusterStreaming(clusterContentEnd: descriptor.payloadOffset + Int64(descriptor.payloadSize),
                    reader: reader, currentClusterTimecode: &timestamp, sliced: true,
                    trackInfoByTrackNumber: trackInfoByTrackNumber,
                    appendSample: { track, sample in perTrackSamples[track, default: []].append(sample) })
                sliceCount += 1
                if reader.absoluteOffset < descriptor.payloadOffset + Int64(descriptor.payloadSize) {
                    if canonical { try await context?.reconstructionCheckpoint() }
                    await Task.yield()
                }
            } while reader.absoluteOffset < descriptor.payloadOffset + Int64(descriptor.payloadSize)
            try context?.checkCancellation()
            clusterMetadataCache.complete(perTrackSamples, for: cacheKey, owner: ownerID)
            if MKVIndexingLog.detailed { MKVIndexingLog.seek.debug("cluster metadata operation=\(context?.operationID ?? "uncorrelated", privacy: .public) offset=\(descriptor.elementOffset) actualReadBytes=\(reader.requestedBytes) readCount=\(reader.readCount) readWaitMs=\(Double(reader.readWaitNanoseconds) / 1_000_000) slices=\(sliceCount) elapsedMs=\(Date().timeIntervalSince(started) * 1000)") }
            return perTrackSamples
        } catch {
            clusterMetadataCache.fail(for: cacheKey, owner: ownerID)
            throw error
        }
    }

    @concurrent
    func parseUnknownSizedClusterStreaming(
        clusterDataStart: Int64,
        byteSource: MKVByteSource,
        parentEnd: Int64? = nil,
        appendSample: (Int, MKVSampleModel) -> Void
    ) async throws -> Int64 {
        // An unknown-sized cluster ends with its parent Segment, not with whatever bytes follow it.
        let end = min(parentEnd ?? byteSource.fileLength, byteSource.fileLength)
        let tailLength = end - clusterDataStart
        guard tailLength > 0 else { return clusterDataStart }
        guard tailLength <= Int64(Int.max) else {
            throw MKVProviderError.invalidData("Unknown-sized cluster exceeds supported parse length")
        }
        let reader = EBMLStreamingRangeReader(byteSource: byteSource, start: clusterDataStart,
            length: Int(tailLength), bufferSize: streamingClusterBufferSize, context: execution.indexingContext)
        var timestamp: UInt64 = 0
        try await parseClusterStreaming(clusterContentEnd: nil, reader: reader, currentClusterTimecode: &timestamp,
            sliced: false, trackInfoByTrackNumber: trackInfoByTrackNumber, appendSample: appendSample,
            sourceEnd: end)
        try checkCancelled()
        return reader.absoluteOffset
    }

    private func parseClusterStreaming(
        clusterContentEnd: Int64?,
        reader: EBMLStreamingRangeReader,
        currentClusterTimecode: inout UInt64,
        sliced: Bool,
        trackInfoByTrackNumber: [Int: EBMLClusterTrackInfo],
        appendSample: (Int, MKVSampleModel) -> Void,
        sourceEnd: Int64? = nil
    ) async throws {
        let clusterEnd = clusterContentEnd ?? sourceEnd!
        let initialBytes = reader.requestedBytes
        let started = DispatchTime.now().uptimeNanoseconds
        var iterations = 0
        while reader.absoluteOffset < clusterEnd {
            if iterations & 0x3F == 0 { try checkCancelled() }
            iterations &+= 1
            let elementStart = reader.absoluteOffset
            let idVINT = try await reader.readVINT()
            if clusterContentEnd == nil, MKVDemuxSession.ID.topLevel.contains(idVINT.rawID) {
                try reader.seek(to: elementStart)
                break
            }
            let sizeVINT = try await reader.readVINT()
            guard !EBMLIsUnknownSizedElement(value: sizeVINT.value, length: sizeVINT.length) else {
                throw MKVProviderError.invalidData("Unknown-sized cluster child element")
            }
            let elementSize = Int64(sizeVINT.value)
            let elementDataStart = reader.absoluteOffset
            guard elementSize <= clusterEnd - elementDataStart else {
                throw MKVProviderError.invalidData("Cluster element overran cluster bounds")
            }
            let elementDataEnd = elementDataStart + elementSize

            switch idVINT.rawID {
            case ID.clusterTimecode.rawValue:
                guard elementSize <= 8 else { throw MKVProviderError.invalidData("Oversized cluster timestamp") }
                currentClusterTimecode = try await reader.readUInt(size: Int(elementSize))
            case ID.simpleBlock.rawValue:
                if let parsed = try await parseBlockPayloadStreaming(
                    reader: reader,
                    payloadEnd: elementDataEnd,
                    trackDefaultTimecode: currentClusterTimecode,
                    isSimpleBlock: true
                ) {
                    guard let info = trackInfoByTrackNumber[parsed.trackNumber] else { break }
                    try EBMLBlockParsingHelpers.appendSamples(
                        parsed: parsed,
                        info: info,
                        blockDurationTimecodeTicks: nil,
                        timecodeScale: timecodeScale,
                        referenceBlocks: [],
                        discardPaddingNanoseconds: nil,
                        packetDurations: parsed.packetDurations,
                        flacFrames: parsed.flacFrames,
                        appendSample: appendSample
                    )
                } else {
                    try reader.seek(to: elementDataEnd)
                }
            case ID.blockGroup.rawValue:
                try await parseBlockGroupStreaming(
                    reader: reader,
                    dataEnd: elementDataEnd,
                    clusterTimecode: currentClusterTimecode,
                    trackInfoByTrackNumber: trackInfoByTrackNumber,
                    appendSample: appendSample
                )
            case ID.block.rawValue:
                if let parsed = try await parseBlockPayloadStreaming(
                    reader: reader,
                    payloadEnd: elementDataEnd,
                    trackDefaultTimecode: currentClusterTimecode,
                    isSimpleBlock: false
                ) {
                    guard let info = trackInfoByTrackNumber[parsed.trackNumber] else { break }
                    try EBMLBlockParsingHelpers.appendSamples(
                        parsed: parsed,
                        info: info,
                        blockDurationTimecodeTicks: nil,
                        timecodeScale: timecodeScale,
                        referenceBlocks: [],
                        discardPaddingNanoseconds: nil,
                        packetDurations: parsed.packetDurations,
                        flacFrames: parsed.flacFrames,
                        appendSample: appendSample
                    )
                } else {
                    try reader.seek(to: elementDataEnd)
                }
            default:
                try reader.seek(to: elementDataEnd)
            }
            if sliced, reader.requestedBytes - initialBytes >= 2 * 1024 * 1024 ||
                DispatchTime.now().uptimeNanoseconds - started >= 8_000_000 { break }
        }
    }

    private func parseBlockGroupStreaming(
        reader: EBMLStreamingRangeReader,
        dataEnd: Int64,
        clusterTimecode: UInt64,
        trackInfoByTrackNumber: [Int: EBMLClusterTrackInfo],
        appendSample: (Int, MKVSampleModel) -> Void
    ) async throws {
        var parsedBlock: ParsedBlockPayload?
        var blockDurationTimecodeTicks: UInt64?
        var referenceBlocks: [Int64] = []
        var discardPaddingNanoseconds: Int64?

        var iterations = 0
        while reader.absoluteOffset < dataEnd {
            if iterations & 0x3F == 0 { try checkCancelled() }
            iterations &+= 1
            let idVINT = try await reader.readVINT()
            let sizeVINT = try await reader.readVINT()
            guard !EBMLIsUnknownSizedElement(value: sizeVINT.value, length: sizeVINT.length) else {
                throw MKVProviderError.invalidData("Unknown-sized BlockGroup child element")
            }
            let elementSize = Int64(sizeVINT.value)
            let elementDataStart = reader.absoluteOffset
            guard elementSize <= dataEnd - elementDataStart else {
                throw MKVProviderError.invalidData("BlockGroup element overran block group bounds")
            }
            let elementDataEnd = elementDataStart + elementSize

            switch idVINT.rawID {
            case ID.block.rawValue:
                parsedBlock = try await parseBlockPayloadStreaming(
                    reader: reader,
                    payloadEnd: elementDataEnd,
                    trackDefaultTimecode: clusterTimecode,
                    isSimpleBlock: false
                )
            case ID.blockDuration.rawValue:
                guard elementSize <= 8 else { throw MKVProviderError.invalidData("Oversized block scalar") }
                blockDurationTimecodeTicks = try await reader.readUInt(size: Int(elementSize))
            case ID.referenceBlock.rawValue:
                guard elementSize <= 8 else { throw MKVProviderError.invalidData("Oversized block scalar") }
                referenceBlocks.append(try await reader.readInt(size: Int(elementSize)))
            case ID.discardPadding.rawValue:
                guard elementSize <= 8 else { throw MKVProviderError.invalidData("Oversized block scalar") }
                discardPaddingNanoseconds = try await reader.readInt(size: Int(elementSize))
            default:
                try reader.seek(to: elementDataEnd)
            }
        }

        guard let parsedBlock, let info = trackInfoByTrackNumber[parsedBlock.trackNumber] else {
            return
        }
        try EBMLBlockParsingHelpers.appendSamples(
            parsed: parsedBlock,
            info: info,
            blockDurationTimecodeTicks: blockDurationTimecodeTicks,
            timecodeScale: timecodeScale,
            referenceBlocks: referenceBlocks,
            discardPaddingNanoseconds: discardPaddingNanoseconds,
            packetDurations: parsedBlock.packetDurations,
            flacFrames: parsedBlock.flacFrames,
            appendSample: appendSample
        )
    }

    private func parseBlockPayloadStreaming(
        reader: EBMLStreamingRangeReader,
        payloadEnd: Int64,
        trackDefaultTimecode: UInt64,
        isSimpleBlock: Bool
    ) async throws -> ParsedBlockPayload? {
        let trackNumVINT = try await reader.readVINT(endingAt: payloadEnd)
        guard payloadEnd - reader.absoluteOffset >= 3 else { throw MKVProviderError.invalidData("Truncated block header") }
        let timecode = Int16(bitPattern: UInt16(try await reader.readUInt(size: 2)))
        guard reader.absoluteOffset < payloadEnd else {
            throw MKVProviderError.invalidData("Truncated block payload")
        }
        let flags = try await reader.readByte()

        let lacing = Int((flags & 0x06) >> 1)
        let frameSizes = try await EBMLBlockParsingHelpers.splitFrameSizesStreaming(
            reader: reader,
            payloadEnd: payloadEnd,
            lacingMode: lacing
        )
        guard !frameSizes.isEmpty else {
            try reader.seek(to: payloadEnd)
            return nil
        }

        let firstFrameDataOffset = reader.absoluteOffset
        var payloadBytes: Int64 = 0
        for size in frameSizes {
            guard size >= 0, Int64(size) <= payloadEnd - firstFrameDataOffset - payloadBytes else {
                throw MKVProviderError.invalidData("Block frame sizes overran block bounds")
            }
            payloadBytes += Int64(size)
        }
        if payloadBytes > payloadEnd - firstFrameDataOffset {
            throw MKVProviderError.invalidData("Block frame sizes overran block bounds")
        }
        // Each laced frame owns its duration evidence; it cannot borrow the first packet's TOC or syncframe header.
        var packetDurations: [Double?] = []
        var flacFrames: [EBMLBlockParsingHelpers.FLACFrame?] = []
        if let info = trackInfoByTrackNumber[Int(trackNumVINT.value)],
           let codec = info.codec, let headerSize = Self.durationHeaderSizes[codec],
           codec == "A_OPUS" || codec == "A_FLAC" || (codec == "A_ALAC" ? info.alacFrameLength != nil :
               (info.frameDuration ?? 0) <= 0 &&
               (info.samplesPerFrame == nil || MKVAudioFormatPolicy.isMP3(codecID: codec))) {
            let prefix = info.strippedHeader ?? Data()
            var offset = firstFrameDataOffset
            for size in frameSizes {
                let (packetSize, overflow) = size.addingReportingOverflow(prefix.count)
                guard !overflow else { throw MKVProviderError.invalidData("Restored packet size overflows") }

                // Header stripping can cover all or part of any syncframe header.
                func readHeader(at position: Int, count: Int) async throws -> UInt64 {
                    let prefixBytes = prefix.dropFirst(position).prefix(count)
                    let prefixValue = prefixBytes.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
                    let storedCount = count - prefixBytes.count
                    guard storedCount > 0 else { return prefixValue }
                    try reader.seek(to: offset + Int64(max(0, position - prefix.count)))
                    return (prefixValue << (8 * storedCount)) | (try await reader.readUInt(size: storedCount))
                }

                let count = min(headerSize, packetSize)
                switch codec {
                case "A_OPUS":
                    let header = try await readHeader(at: 0, count: count)
                    packetDurations.append(try EBMLBlockParsingHelpers.opusDuration(header: header, count: count))
                case "A_EAC3":
                    packetDurations.append(try await EBMLBlockParsingHelpers.eac3Duration(
                        packetSize: packetSize, sampleRate: info.sampleRate
                    ) { position in
                        try checkCancelled()
                        return try await readHeader(at: position, count: headerSize)
                    })
                case "A_ALAC":
                    let header = try await readHeader(at: 0, count: count)
                    packetDurations.append(EBMLBlockParsingHelpers.alacDuration(
                        header: header, count: count, frameLength: info.alacFrameLength, sampleRate: info.sampleRate))
                case "A_FLAC":
                    let prefixBytes = prefix.prefix(count)
                    try reader.seek(to: offset)
                    let stored = try await reader.readData(size: count - prefixBytes.count)
                    flacFrames.append(EBMLBlockParsingHelpers.flacFrame(
                        header: prefixBytes + stored, sampleRate: info.sampleRate))
                default: // MPEG Layer III
                    let header = try await readHeader(at: 0, count: count)
                    packetDurations.append(EBMLBlockParsingHelpers.mp3Duration(
                        header: header, packetSize: packetSize, sampleRate: info.sampleRate))
                }
                offset += Int64(size)
            }
        }
        try reader.seek(to: firstFrameDataOffset + payloadBytes)

        guard let clusterTimecode = Int64(exactly: trackDefaultTimecode) else {
            throw MKVProviderError.invalidData("Cluster timestamp overflows signed timecode")
        }
        let (absoluteTimecode, overflow) = clusterTimecode.addingReportingOverflow(Int64(timecode))
        guard !overflow else { throw MKVProviderError.invalidData("Block timestamp overflow") }
        let basePTS = secondsFromTimecode(absoluteTimecode)
        return ParsedBlockPayload(
            trackNumber: Int(trackNumVINT.value),
            basePTS: basePTS,
            flags: flags,
            isSimpleBlock: isSimpleBlock,
            frameSizes: frameSizes,
            firstFrameDataOffset: firstFrameDataOffset,
            packetDurations: packetDurations,
            flacFrames: flacFrames
        )
    }

    private static let durationHeaderSizes = ["A_OPUS": 2, "A_EAC3": 6, "A_FLAC": 16, "A_ALAC": 7, "A_MPEG/L3": 4, "A_MP3": 4]

    private func secondsFromTimecode(_ absoluteTimecode: Int64) -> Double {
        Double(absoluteTimecode) * Double(timecodeScale) / 1_000_000_000.0
    }
}
