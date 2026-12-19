import Foundation

/// Captured structural inputs; parsing does not mutate provider or track state.
struct EBMLCuesParser {
    let segmentOffset: Int64
    let timecodeScale: UInt64
    let trackNumbers: [Int]
    let execution: EBMLSampleExecutionContext
    private enum ID: Int64 {
        case cuePoint = 0xBB
        case cueTime = 0xB3
        case cueTrackPositions = 0xB7
        case cueTrack = 0xF7
        case cueClusterPosition = 0xF1
        case clusterTimecode = 0xE7
    }
    private func checkCancelled() throws { try execution.checkCancellation() }
    private func finitePayloadSize(_ size: (value: Int64, length: Int, rawID: Int64), context: String) throws -> Int {
        try EBMLSampleExecutionContext.finitePayloadSize(size, context: context)
    }
    private func readRangeAsync(byteSource: MKVByteSource, offset: Int64, length: Int) async throws -> Data {
        try await execution.readRange(byteSource: byteSource, offset: offset, length: length)
    }
    private func checkedInt(from raw: UInt64, context: String) throws -> Int {
        guard raw <= UInt64(Int.max) else {
            throw MKVProviderError.invalidData("Integer overflow in \(context)")
        }
        return Int(raw)
    }

    private func checkedInt64(from raw: UInt64, context: String) throws -> Int64 {
        guard raw <= UInt64(Int64.max) else {
            throw MKVProviderError.invalidData("Integer overflow in \(context)")
        }
        return Int64(raw)
    }

    private func checkedAddInt64(_ lhs: Int64, _ rhs: Int64, context: String) throws -> Int64 {
        let (value, overflowed) = lhs.addingReportingOverflow(rhs)
        guard !overflowed else {
            throw MKVProviderError.invalidData("Integer overflow in \(context)")
        }
        return value
    }

    func parseCuesPayload(_ data: Data) throws -> CueIndex {
        var reader = EBMLDataReader(data: data)
        var cuePoints: [CuePoint] = []
        var clusterOffsets: Set<Int64> = []
        var trackNumbers: Set<Int> = []
        var firstCueTime: UInt64?
        var lastCueTime: UInt64?
        var parsedCuePointCount = 0

        while reader.offset < data.count {
            if (parsedCuePointCount & 0x3F) == 0 {
                try checkCancelled()
            }
            let idVINT = try reader.readVINT()
            let sizeVINT = try reader.readVINT()
            let size = try finitePayloadSize(sizeVINT, context: "Cues")
            let (dataEnd, dataEndOverflowed) = reader.offset.addingReportingOverflow(size)
            guard !dataEndOverflowed else {
                throw MKVProviderError.invalidData("Cues element size overflow")
            }
            guard dataEnd <= data.count else {
                throw MKVProviderError.invalidData("Cues element overran bounds")
            }
            guard idVINT.rawID == ID.cuePoint.rawValue else {
                reader.seek(to: dataEnd)
                continue
            }

            var cueTime: UInt64?
            var positions: [CueTrackPosition] = []
            while reader.offset < dataEnd {
                let pointID = try reader.readVINT()
                let pointSizeVINT = try reader.readVINT()
                let pointSize = try finitePayloadSize(pointSizeVINT, context: "CuePoint")
                let (pointEnd, pointEndOverflowed) = reader.offset.addingReportingOverflow(pointSize)
                guard !pointEndOverflowed else {
                    throw MKVProviderError.invalidData("CuePoint element size overflow")
                }
                guard pointEnd <= dataEnd else {
                    throw MKVProviderError.invalidData("CuePoint element overran bounds")
                }
                switch pointID.rawID {
                case ID.cueTime.rawValue:
                    cueTime = try reader.readUInt(size: pointSize)
                case ID.cueTrackPositions.rawValue:
                    if let trackPosition = try parseCueTrackPosition(
                        reader: &reader,
                        limit: pointEnd
                    ) {
                        positions.append(trackPosition)
                        clusterOffsets.insert(trackPosition.clusterOffsetAbsolute)
                        trackNumbers.insert(trackPosition.trackNumber)
                    } else {
                        reader.seek(to: pointEnd)
                    }
                default:
                    reader.seek(to: pointEnd)
                }
            }

            if let cueTime, !positions.isEmpty {
                cuePoints.append(CuePoint(cueTime: cueTime, trackPositions: positions))
                firstCueTime = min(firstCueTime ?? cueTime, cueTime)
                lastCueTime = max(lastCueTime ?? cueTime, cueTime)
                parsedCuePointCount += 1
            }
        }

        try checkCancelled()
        let orderedOffsets = clusterOffsets.sorted()
        let spanSeconds: Double
        if let firstCueTime, let lastCueTime, lastCueTime >= firstCueTime {
            spanSeconds = Double(lastCueTime - firstCueTime) * Double(timecodeScale) / 1_000_000_000.0
        } else {
            spanSeconds = 0
        }
        return CueIndex(
            cuePoints: cuePoints,
            uniqueClusterOffsets: orderedOffsets,
            clusterOffsetsByTrackNumber: Self.buildClusterOffsetsByTrackNumber(from: cuePoints),
            timeSpanSeconds: spanSeconds,
            trackCoverage: trackNumbers.count,
            isSynthetic: false
        )
    }

    private func parseCueTrackPosition(
        reader: inout EBMLDataReader,
        limit: Int
    ) throws -> CueTrackPosition? {
        var trackNumber: Int?
        var clusterPosition: Int64?
        var elementCount = 0

        while reader.offset < limit {
            if (elementCount & 0x0F) == 0 {
                try checkCancelled()
            }
            let idVINT = try reader.readVINT()
            let sizeVINT = try reader.readVINT()
            let size = try finitePayloadSize(sizeVINT, context: "CueTrackPositions")
            let (dataEnd, dataEndOverflowed) = reader.offset.addingReportingOverflow(size)
            guard !dataEndOverflowed else {
                throw MKVProviderError.invalidData("CueTrackPositions element size overflow")
            }
            guard dataEnd <= limit else {
                throw MKVProviderError.invalidData("CueTrackPositions element overran bounds")
            }
            switch idVINT.rawID {
            case ID.cueTrack.rawValue:
                trackNumber = try checkedInt(
                    from: reader.readUInt(size: size),
                    context: "Cue track number"
                )
            case ID.cueClusterPosition.rawValue:
                let rawClusterPosition = try checkedInt64(
                    from: reader.readUInt(size: size),
                    context: "Cue cluster position"
                )
                clusterPosition = try checkedAddInt64(
                    rawClusterPosition,
                    segmentOffset,
                    context: "Cue cluster absolute offset"
                )
            default:
                reader.seek(to: dataEnd)
            }
            elementCount += 1
        }

        guard let trackNumber, let clusterPosition else { return nil }
        return CueTrackPosition(trackNumber: trackNumber, clusterOffsetAbsolute: clusterPosition)
    }

    func synthesizeCueIndexFromClusterDescriptors(
        _ descriptors: [ClusterDescriptor],
        byteSource: MKVByteSource
    ) async throws -> CueIndex? {
        try checkCancelled()
        guard !descriptors.isEmpty else { return nil }
        let sortedTrackNumbers = trackNumbers.sorted()
        let cueTrackNumbers = sortedTrackNumbers.isEmpty ? [0] : sortedTrackNumbers
        var cuePoints: [CuePoint] = []
        cuePoints.reserveCapacity(descriptors.count)
        var uniqueClusterOffsets: [Int64] = []
        uniqueClusterOffsets.reserveCapacity(descriptors.count)

        for descriptor in descriptors {
            try checkCancelled()
            guard let cueTime = try await readClusterTimecode(
                descriptor: descriptor,
                byteSource: byteSource
            ) else {
                continue
            }
            let positions = cueTrackNumbers.map { trackNumber in
                CueTrackPosition(
                    trackNumber: trackNumber,
                    clusterOffsetAbsolute: descriptor.elementOffset
                )
            }
            cuePoints.append(CuePoint(cueTime: cueTime, trackPositions: positions))
            uniqueClusterOffsets.append(descriptor.elementOffset)
        }

        try checkCancelled()
        guard !cuePoints.isEmpty else { return nil }
        cuePoints.sort { lhs, rhs in
            if lhs.cueTime == rhs.cueTime {
                let lhsOffset = lhs.trackPositions.first?.clusterOffsetAbsolute ?? 0
                let rhsOffset = rhs.trackPositions.first?.clusterOffsetAbsolute ?? 0
                return lhsOffset < rhsOffset
            }
            return lhs.cueTime < rhs.cueTime
        }
        try checkCancelled()
        uniqueClusterOffsets = Array(Set(uniqueClusterOffsets)).sorted()

        let timeSpanSeconds: Double = {
            guard let first = cuePoints.first?.cueTime, let last = cuePoints.last?.cueTime, last >= first else {
                return 0
            }
            return Double(last - first) * Double(timecodeScale) / 1_000_000_000.0
        }()

        return CueIndex(
            cuePoints: cuePoints,
            uniqueClusterOffsets: uniqueClusterOffsets,
            clusterOffsetsByTrackNumber: Self.buildClusterOffsetsByTrackNumber(from: cuePoints),
            timeSpanSeconds: timeSpanSeconds,
            trackCoverage: cueTrackNumbers.count,
            isSynthetic: true
        )
    }

    private static func buildClusterOffsetsByTrackNumber(from cuePoints: [CuePoint]) -> [Int: [Int64]] {
        var setsByTrack: [Int: Set<Int64>] = [:]
        for cue in cuePoints {
            for pos in cue.trackPositions {
                setsByTrack[pos.trackNumber, default: []].insert(pos.clusterOffsetAbsolute)
            }
        }
        return setsByTrack.mapValues { $0.sorted() }
    }

    private func readClusterTimecode(
        descriptor: ClusterDescriptor,
        byteSource: MKVByteSource
    ) async throws -> UInt64? {
        let maxProbeBytes = 64 * 1024
        let probeBytes = min(descriptor.payloadSize, maxProbeBytes)
        guard probeBytes > 0 else { return nil }
        let clusterData = try await readRangeAsync(
            byteSource: byteSource,
            offset: descriptor.payloadOffset,
            length: probeBytes
        )
        var reader = EBMLDataReader(data: clusterData)
        while reader.offset < clusterData.count {
            try checkCancelled()
            let idVINT = try reader.readVINT()
            let sizeVINT = try reader.readVINT()
            if EBMLIsUnknownSizedElement(value: sizeVINT.value, length: sizeVINT.length) {
                return nil
            }
            guard sizeVINT.value >= 0, sizeVINT.value <= Int64(Int.max) else { return nil }
            let elementSize = Int(sizeVINT.value)
            let elementDataStart = reader.offset
            let elementDataEnd = elementDataStart + elementSize
            guard elementDataEnd <= clusterData.count else { return nil }
            if idVINT.rawID == ID.clusterTimecode.rawValue {
                guard elementSize >= 0, elementSize <= 8 else { return nil }
                return try reader.readUInt(size: elementSize)
            }
            reader.seek(to: elementDataEnd)
        }
        return nil
    }

}
