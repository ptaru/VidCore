import Foundation
import MediaCore
import MediaReaderCore

struct ISOTrackFragmentDefaults: Sendable {
    let trackID: Int
    let sampleDescriptionIndex: Int
    let sampleDuration: Int64?
    let sampleSize: Int64?
    let sampleFlags: UInt32?
}

struct ISOBMFFMoovParseResult {
    var index: ISOBMFFIndex
    var fragmentDefaults: [Int: ISOTrackFragmentDefaults]
}

public enum ISOBMFFMoovParser {
    public static func parse(
        moovPayload: Data,
        fileName: String,
        majorBrand: String? = nil,
        topLevelContainsMoof: Bool = false
    ) throws -> ISOBMFFIndex {
        try parseDetailed(moovPayload: moovPayload, fileName: fileName, majorBrand: majorBrand,
                          topLevelContainsMoof: topLevelContainsMoof).index
    }

    static func parseDetailed(
        moovPayload: Data,
        fileName: String,
        majorBrand: String? = nil,
        topLevelContainsMoof: Bool = false,
        computePresentationDurations: Bool = true
    ) throws -> ISOBMFFMoovParseResult {
        let range = 0..<moovPayload.count
        let movieHeaderBox = try ISOBoxParser.firstChild(named: "mvhd", in: moovPayload, range: range)
        let movieHeader = try movieHeaderBox.map { try parseMovieHeader(data: moovPayload, box: $0) }
        let movieTimescale = movieHeader?.timescale ?? 1000
        var movieDuration = movieHeader?.durationSeconds
        var hasMvex = false
        var fragmentDefaults: [Int: ISOTrackFragmentDefaults] = [:]
        if let mvex = try ISOBoxParser.firstChild(named: "mvex", in: moovPayload, range: range) {
            hasMvex = true
            if let mehdBox = try ISOBoxParser.firstChild(named: "mehd", in: moovPayload, range: mvex.payloadRange),
               let mehd = try? parseMehd(data: moovPayload, box: mehdBox, movieTimescale: movieTimescale),
               movieDuration == nil || movieDuration == 0 {
                movieDuration = mehd
            }
            for trex in try ISOBoxParser.children(named: "trex", in: moovPayload, range: mvex.payloadRange) {
                let defaults = try parseTrex(data: moovPayload, box: trex)
                fragmentDefaults[defaults.trackID] = defaults
            }
        }

        let trackBoxes = try ISOBoxParser.children(named: "trak", in: moovPayload, range: range)
        var tracks: [ISOBMFFTrackIndex] = []
        tracks.reserveCapacity(trackBoxes.count)
        var skippedTrackError: Error?
        for (index, trak) in trackBoxes.enumerated() {
            do {
                tracks.append(try parseTrack(
                    data: moovPayload, trak: trak, index: index, movieTimescale: movieTimescale,
                    computePresentationDurations: computePresentationDurations))
            } catch {
                // Only playable tracks may fail the file; a malformed timecode or text track is dropped.
                if isMediaTrack(data: moovPayload, trak: trak) { throw error }
                skippedTrackError = error
            }
        }
        if tracks.isEmpty, let skippedTrackError { throw skippedTrackError }
        if movieDuration == nil || movieDuration == 0 {
            movieDuration = tracks.compactMap(\.durationSeconds).max()
        }
        let status: ISOBMFFFragmentsStatus
        if topLevelContainsMoof {
            status = .containsFragments
        } else if hasMvex {
            status = .canContainButDoesNotContainFragments
        } else {
            status = .couldNotContainFragments
        }
        return ISOBMFFMoovParseResult(
            index: ISOBMFFIndex(fileName: fileName, majorBrand: majorBrand,
                                movieTimescale: movieTimescale, durationSeconds: movieDuration,
                                fragmentsStatus: status, tracks: tracks),
            fragmentDefaults: fragmentDefaults
        )
    }

    private static func isMediaTrack(data: Data, trak: ISOBoxHeader) -> Bool {
        guard let mdia = try? ISOBoxParser.firstChild(named: "mdia", in: data, range: trak.payloadRange),
              let hdlr = try? ISOBoxParser.firstChild(named: "hdlr", in: data, range: mdia.payloadRange),
              let handler = try? parseHandlerType(data: data, box: hdlr) else { return false }
        return handler == "vide" || handler == "soun"
    }

    /// CoreMedia timescales are signed 32-bit.
    private static func checkedTimescale(_ value: UInt32) throws -> Int {
        guard value <= UInt32(Int32.max) else { throw ISOBoxError.invalidBox("Timescale out of range") }
        return Int(value)
    }

    private static func parseTrex(data: Data, box: ISOBoxHeader) throws -> ISOTrackFragmentDefaults {
        var reader = try ISOByteReader(data: data, range: box.payloadRange)
        _ = try reader.readFullBoxHeader()
        let trackID = Int(try reader.readUInt32())
        let descriptionIndex = Int(try reader.readUInt32())
        let sampleDuration = Int64(try reader.readUInt32())
        let sampleSize = Int64(try reader.readUInt32())
        let sampleFlags = try reader.readUInt32()
        guard trackID >= 1, descriptionIndex >= 1 else {
            throw ISOBoxError.invalidBox("Invalid trex box")
        }
        return ISOTrackFragmentDefaults(
            trackID: trackID, sampleDescriptionIndex: descriptionIndex,
            sampleDuration: sampleDuration > 0 ? sampleDuration : nil,
            sampleSize: sampleSize > 0 ? sampleSize : nil,
            sampleFlags: sampleFlags != 0 ? sampleFlags : nil
        )
    }

    private struct MovieHeader {
        let timescale: Int
        let durationSeconds: Double?
    }

    private static func parseMovieHeader(data: Data, box: ISOBoxHeader) throws -> MovieHeader {
        var reader = try ISOByteReader(data: data, range: box.payloadRange)
        let header = try reader.readFullBoxHeader()
        if header.version == 1 {
            try reader.skip(16)
        } else {
            try reader.skip(8)
        }
        let timescale = try checkedTimescale(reader.readUInt32())
        let duration: UInt64
        let unknownValue: UInt64
        if header.version == 1 {
            duration = try reader.readUInt64()
            unknownValue = UInt64.max
        } else {
            duration = UInt64(try reader.readUInt32())
            unknownValue = UInt64(UInt32.max)
        }
        let seconds: Double?
        if timescale > 0, duration > 0, duration != unknownValue {
            seconds = Double(duration) / Double(timescale)
        } else {
            seconds = nil
        }
        return MovieHeader(timescale: max(timescale, 1), durationSeconds: seconds)
    }

    private static func parseMehd(data: Data, box: ISOBoxHeader, movieTimescale: Int) throws -> Double? {
        var reader = try ISOByteReader(data: data, range: box.payloadRange)
        let header = try reader.readFullBoxHeader()
        let duration: UInt64 = header.version == 1 ? try reader.readUInt64() : UInt64(try reader.readUInt32())
        guard duration > 0, duration != UInt64(UInt32.max), duration != UInt64.max, movieTimescale > 0 else { return nil }
        return Double(duration) / Double(movieTimescale)
    }

    private struct TrackHeader {
        let trackID: Int
        let enabled: Bool
        let width: Double
        let height: Double
        let displayMatrix: [Int32]?
    }

    private static func parseTrack(data: Data, trak: ISOBoxHeader, index: Int,
                                   movieTimescale: Int,
                                   computePresentationDurations: Bool) throws -> ISOBMFFTrackIndex {
        let children = try ISOBoxParser.childBoxes(in: data, range: trak.payloadRange)
        func child(_ type: String) -> ISOBoxHeader? { children.first { $0.type == type } }
        guard let tkhdBox = child("tkhd"), let mdiaBox = child("mdia") else {
            throw ISOBoxError.invalidBox("Track missing tkhd or mdia")
        }
        let trackHeader = try parseTrackHeader(data: data, box: tkhdBox)
        let mediaChildren = try ISOBoxParser.childBoxes(in: data, range: mdiaBox.payloadRange)
        func mediaChild(_ type: String) -> ISOBoxHeader? { mediaChildren.first { $0.type == type } }
        guard let mdhdBox = mediaChild("mdhd"), let hdlrBox = mediaChild("hdlr"),
              let minfBox = mediaChild("minf") else {
            throw ISOBoxError.invalidBox("Track missing mdia children")
        }
        let mediaHeader = try parseMediaHeader(data: data, box: mdhdBox)
        let handlerType = try parseHandlerType(data: data, box: hdlrBox)
        let language = parseLanguage(data: data, mdiaPayload: mdiaBox.payloadRange, language: mediaHeader.language)
        guard let stblBox = try ISOBoxParser.firstChild(named: "stbl", in: data, range: minfBox.payloadRange) else {
            throw ISOBoxError.invalidBox("Track missing stbl")
        }
        let stblChildren = try ISOBoxParser.childBoxes(in: data, range: stblBox.payloadRange)
        guard let stsdBox = stblChildren.first(where: { $0.type == "stsd" }) else {
            throw ISOBoxError.invalidBox("Track missing stsd")
        }
        let (parsedEntry, maxDescriptionIndex) = try parseSampleEntry(
            data: data, stsdBox: stsdBox, handlerType: handlerType)
        let mediaTimescale = max(mediaHeader.timescale, 1)
        let sampleTable = try ISOSampleTable.parse(
            data: data, stblRange: stblBox.payloadRange, mediaTimescale: mediaTimescale,
            maxSampleDescriptionIndex: maxDescriptionIndex,
            computePresentationDurations: computePresentationDurations,
            minimumConstantSampleSize: parsedEntry.pcmBytesPerFrame)
        var editList: [ISOEditListEntry] = []
        if let edts = child("edts"),
           let elst = try ISOBoxParser.firstChild(named: "elst", in: data, range: edts.payloadRange) {
            editList = try parseEditList(data: data, box: elst)
        }
        let mediaType: MediaTrackType
        switch handlerType {
        case "vide": mediaType = .video
        case "soun": mediaType = .audio
        case "subt", "text", "sbtl": mediaType = .subtitle
        default: mediaType = .other
        }
        var resolvedVideoMetadata = parsedEntry.videoMetadata
        if parsedEntry.containerVideoMetadata?.cleanApertureWidth == nil {
            resolvedVideoMetadata?.cleanApertureWidth = nil
            resolvedVideoMetadata?.cleanApertureHeight = nil
            resolvedVideoMetadata?.cleanApertureHorizontalOffset = nil
            resolvedVideoMetadata?.cleanApertureVerticalOffset = nil
        }
        if resolvedVideoMetadata?.interlaced == nil {
            resolvedVideoMetadata?.interlaced = false
        }
        var width = parsedEntry.width
        var height = parsedEntry.height
        if mediaType == .video {
            if width <= 0, trackHeader.width > 0 { width = Int32(trackHeader.width.rounded()) }
            if height <= 0, trackHeader.height > 0 { height = Int32(trackHeader.height.rounded()) }
        }
        let totalSampleTicks = sampleTable.durations.total
        let sampleCount = sampleTable.durations.count
        let averageDuration = sampleCount > 0 ? Double(totalSampleTicks) / Double(sampleCount) : 0
        let frameDurationNanoseconds: Int64? = mediaType == .video && averageDuration > 0
            ? Int64((averageDuration / Double(mediaTimescale) * 1_000_000_000.0).rounded()) : nil
        let presentationDurationTicks = sampleTable.presentationDurationTicks
        let nominalFPS: Double? = sampleCount > 0 && presentationDurationTicks > 0
            ? Double(sampleCount) * Double(mediaTimescale) / Double(presentationDurationTicks) : nil
        let hasReordering = !sampleTable.compositionOffsets.isAllZero
        let reorderDepth = MediaReorderDepthParser.parse(codecID: parsedEntry.codec,
                                                         extradata: parsedEntry.extradata).maxReorderFrames
        var metadata = MediaTrackMetadata(language: language)
        if let videoMetadata = resolvedVideoMetadata {
            if let profileIDC = videoMetadata.profileIDC {
                metadata.profile = "profile_idc=\(profileIDC)"
            }
            if let bitDepth = videoMetadata.bitDepthLuma, let chroma = videoMetadata.chromaFormat {
                let chromaLabel: String
                switch chroma {
                case 0: chromaLabel = "400"
                case 1: chromaLabel = "420"
                case 2: chromaLabel = "422"
                case 3: chromaLabel = "444"
                default: chromaLabel = "unknown"
                }
                metadata.pixFmt = "yuv\(chromaLabel)p\(bitDepth)"
            }
        }
        var model = MediaTrackModel(
            index: index,
            type: mediaType,
            codec: parsedEntry.codec,
            width: width,
            height: height,
            extradata: parsedEntry.extradata,
            effectiveExtradata: parsedEntry.extradata,
            codecConfigSource: parsedEntry.extradata != nil ? MediaCodecConfigSource.containerOnly.rawValue : nil,
            dolbyVisionConfigurationData: parsedEntry.dolbyVisionConfigurationData,
            fourcc: parsedEntry.fourcc,
            timescale: mediaTimescale,
            nominalFPS: nominalFPS,
            frameDuration: frameDurationNanoseconds,
            sampleRate: parsedEntry.sampleRate,
            channels: parsedEntry.channels,
            audioBitDepth: parsedEntry.audioBitDepth,
            samplesPerFrame: parsedEntry.samplesPerFrame,
            codecDelay: nil,
            seekPreRoll: nil,
            videoMetadata: resolvedVideoMetadata,
            containerVideoMetadata: parsedEntry.containerVideoMetadata,
            maxReorderFrames: reorderDepth,
            isEnabledTrack: trackHeader.enabled,
            isDefaultTrack: true,
            metadata: metadata,
            samples: []
        )
        model.observedFrameReordering = hasReordering
        model.additionalSampleDescriptionAtoms = parsedEntry.additionalAtoms
        model.verbatimISOSampleEntry = parsedEntry.rawData
        var track = ISOBMFFTrackIndex(model: model, sampleTable: sampleTable, editList: editList,
                                      mediaTimescale: mediaTimescale, movieTimescale: movieTimescale,
                                      handlerType: handlerType, sampleEntryData: parsedEntry.rawData,
                                      durationSeconds: nil, trackID: trackHeader.trackID,
                                      displayMatrix: trackHeader.displayMatrix)
        if mediaType == .subtitle, let udta = child("udta") {
            applySubtitleUserData(data: data, udta: udta, to: &track)
        }
        if let tref = child("tref") {
            track.chapterTrackIDs = chapterReferences(data: data, tref: tref)
        }
        track.durationSeconds = track.resolvedDurationSeconds()
        return track
    }

    /// A subtitle track's `udta`: its name, and DASH role `kind` boxes marking forced and caption tracks.
    private static func applySubtitleUserData(data: Data, udta: ISOBoxHeader, to track: inout ISOBMFFTrackIndex) {
        guard let boxes = try? ISOBoxParser.childBoxes(in: data, range: udta.payloadRange) else { return }
        for box in boxes {
            guard var reader = try? ISOByteReader(data: data, range: box.payloadRange),
                  let payload = try? reader.readRemainingData(), payload.count <= 4096 else { continue }
            if box.type == "name", let name = String(data: payload, encoding: .utf8), !name.isEmpty {
                track.model.metadata.title = name
            } else if box.type == "kind", payload.count > 4 {
                let parts = payload.dropFirst(4).split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
                guard parts.count >= 2, parts[0] == "urn:mpeg:dash:role:2011" else { continue }
                if parts[1] == "forced-subtitle" { track.model.isForcedTrack = true }
                if parts[1] == "caption" { track.model.isHearingImpairedTrack = true }
            }
        }
    }

    /// `tref/chap`: the tracks holding this track's chapter titles or pictures. A damaged one is ignored.
    private static func chapterReferences(data: Data, tref: ISOBoxHeader) -> [Int] {
        guard let chap = try? ISOBoxParser.firstChild(named: "chap", in: data, range: tref.payloadRange),
              var reader = try? ISOByteReader(data: data, range: chap.payloadRange) else { return [] }
        var result: [Int] = []
        while result.count < 64, let id = try? reader.readUInt32() { result.append(Int(id)) }
        return result
    }

    private static func parseTrackHeader(data: Data, box: ISOBoxHeader) throws -> TrackHeader {
        var reader = try ISOByteReader(data: data, range: box.payloadRange)
        let header = try reader.readFullBoxHeader()
        let enabled = (header.flags & 0x000001) != 0
        if header.version == 1 {
            try reader.skip(16)
        } else {
            try reader.skip(8)
        }
        let trackID = Int(try reader.readUInt32())
        try reader.skip(4)
        if header.version == 1 {
            try reader.skip(8)
        } else {
            try reader.skip(4)
        }
        try reader.skip(8) // reserved
        try reader.skip(8) // layer, alternate group, volume, reserved
        var matrix: [Int32] = []
        matrix.reserveCapacity(9)
        for _ in 0..<9 { matrix.append(try reader.readInt32()) }
        let identity: [Int32] = [0x0001_0000, 0, 0, 0, 0x0001_0000, 0, 0, 0, 0x4000_0000]
        let width = try reader.readFixed16_16()
        let height = try reader.readFixed16_16()
        return TrackHeader(trackID: trackID, enabled: enabled, width: width, height: height,
                           displayMatrix: matrix == identity ? nil : matrix)
    }

    private struct MediaHeader {
        let timescale: Int
        let language: String?
    }

    private static func parseMediaHeader(data: Data, box: ISOBoxHeader) throws -> MediaHeader {
        var reader = try ISOByteReader(data: data, range: box.payloadRange)
        let header = try reader.readFullBoxHeader()
        if header.version == 1 {
            try reader.skip(16)
        } else {
            try reader.skip(8)
        }
        let timescale = try checkedTimescale(reader.readUInt32())
        if header.version == 1 {
            try reader.skip(8)
        } else {
            try reader.skip(4)
        }
        let packedLanguage = try reader.readUInt16()
        var language: String?
        if packedLanguage & 0x8000 == 0, packedLanguage != 0, packedLanguage != 0x7FFF {
            let chars = [
                UInt8((packedLanguage >> 10) & 0x1F) + 0x60,
                UInt8((packedLanguage >> 5) & 0x1F) + 0x60,
                UInt8(packedLanguage & 0x1F) + 0x60
            ]
            if chars.allSatisfy({ $0 >= 0x61 && $0 <= 0x7A }),
               let code = String(bytes: chars, encoding: .ascii), code != "und" {
                language = code
            }
        }
        return MediaHeader(timescale: timescale, language: language)
    }

    private static func parseLanguage(data: Data, mdiaPayload: Range<Int>, language: String?) -> String? {
        guard let elngBox = try? ISOBoxParser.firstChild(named: "elng", in: data, range: mdiaPayload) else {
            return language
        }
        guard var elngReader = try? ISOByteReader(data: data, range: elngBox.payloadRange),
              let payload = try? elngReader.readRemainingData(), payload.count >= 4 else { return language }
        guard var reader = try? ISOByteReader(data: payload),
              (try? reader.readFullBoxHeader()) != nil else { return language }
        guard let bytes = try? reader.readRemainingData() else { return language }
        let trimmed = bytes.split(separator: 0, maxSplits: 1, omittingEmptySubsequences: true).first.map(Data.init) ?? Data()
        guard let text = String(data: trimmed, encoding: .utf8), !text.isEmpty else { return language }
        return text
    }

    private static func parseHandlerType(data: Data, box: ISOBoxHeader) throws -> String {
        var reader = try ISOByteReader(data: data, range: box.payloadRange)
        _ = try reader.readFullBoxHeader()
        try reader.skip(4)
        return try reader.readFourCC()
    }

    private static func parseSampleEntry(
        data: Data, stsdBox: ISOBoxHeader, handlerType: String
    ) throws -> (ParsedSampleEntry, Int) {
        var reader = try ISOByteReader(data: data, range: stsdBox.payloadRange)
        _ = try reader.readFullBoxHeader()
        let entryCount = Int(try reader.readUInt32())
        guard entryCount >= 1, entryCount <= 1024 else { throw ISOBoxError.invalidBox("Invalid stsd entry count") }
        var position = reader.currentOffset
        var first: ParsedSampleEntry?
        var allSame = true
        for _ in 0..<entryCount {
            let entryHeader = try ISOBoxParser.parseHeader(in: data, start: position, limit: stsdBox.end)
            let parsed = try ISOSampleEntryParser.parse(data: data, entry: entryHeader, handlerType: handlerType)
            if let existing = first {
                if existing.rawData != parsed.rawData || existing.codec != parsed.codec
                    || existing.fourcc != parsed.fourcc {
                    allSame = false
                }
            } else {
                first = parsed
            }
            position = entryHeader.end
        }
        guard let first else { throw ISOBoxError.invalidBox("Empty stsd") }
        return (first, allSame ? entryCount : 1)
    }

    private static func parseEditList(data: Data, box: ISOBoxHeader) throws -> [ISOEditListEntry] {
        var reader = try ISOByteReader(data: data, range: box.payloadRange)
        let header = try reader.readFullBoxHeader()
        let entryCount = Int(try reader.readUInt32())
        guard entryCount >= 0, entryCount <= 100_000 else { throw ISOBoxError.invalidBox("Invalid elst entry count") }
        var entries: [ISOEditListEntry] = []
        var total: Int64 = 0
        entries.reserveCapacity(entryCount)
        for _ in 0..<entryCount {
            let segmentDuration: Int64
            let mediaTime: Int64
            // All ones means "unknown", which is handled like an unspecified (zero) duration.
            if header.version == 1 {
                let duration = try reader.readUInt64()
                segmentDuration = duration == .max ? 0 : try ISOTicks.checked(duration)
                mediaTime = try reader.readInt64()
                guard mediaTime <= ISOTicks.limit else { throw ISOBoxError.invalidBox("Invalid edit media time") }
            } else {
                let duration = try reader.readUInt32()
                segmentDuration = duration == .max ? 0 : Int64(duration)
                mediaTime = Int64(try reader.readInt32())
            }
            total = try ISOTicks.advance(total, by: segmentDuration)
            let rateInteger = Int16(bitPattern: try reader.readUInt16())
            let rateFraction = Int16(bitPattern: try reader.readUInt16())
            let rate = Double(rateInteger) + Double(rateFraction) / 65536.0
            if mediaTime >= 0, rate != 1 {
                throw ISOBoxError.unsupported("Edit list media rates other than 1 are not supported")
            }
            entries.append(ISOEditListEntry(segmentDuration: segmentDuration, mediaTime: mediaTime, mediaRate: rate))
        }
        return entries
    }
}
