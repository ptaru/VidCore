import CoreGraphics
import Foundation
import ISOBMFF
import MediaCore
import MediaReaderCore
import os

/// ISOBMFF demuxing via ISOBMFFDemuxSession, shaped like FFmpegDemuxer. Sendable: setup reads,
/// then DemuxerActor only; only the locked abort flag is cross-thread.
final class ISOBMFFDemuxer: MediaDemuxing, Sendable {
    private static let logger = Logger(subsystem: "uk.tarun.vidcore", category: "ISOBMFFDemuxer")
    private static let nanosecondsPerSecond = 1_000_000_000.0

    private struct Stream: Sendable {
        let index: Int32
        let track: ISOBMFFDemuxTrack
        let codecID: Int32
        var extradata: Data?
        var sampleRate: Int32 = 0
        var channels: Int32 = 0
        var jointObjectCoding = false
        var dtsHDMasterAudio = false
        var trueHDAtmos = false
        /// From libavcodec's parser, for tracks whose container states no interlacing.
        var probedInterlaced: Bool?
    }

    private struct Selection: Sendable {
        var audioStreamIndex: Int32 = -1
        var subtitleStreamIndex: Int32 = -1
        var secondarySubtitleStreamIndex: Int32 = -1
        var isClosed = false
    }

    private let session: ISOBMFFDemuxSession
    private let streams: [Int32: Stream]
    private let streamIndexByTrack: [Int: Int32]
    private let fileSize: Int64
    private let durationSeconds: Double
    private let nominalFrameRate: Double
    private let selection: OSAllocatedUnfairLock<Selection>

    let videoStreamIndex: Int32
    var discTitles: [DiscTitleDescriptor] { [] }
    var selectedTitleID: String? { nil }
    var supportsDiscMenu: Bool { false }
    var didSynthesizeExtradata: Bool { false }
    let timeBaseNum: Int32
    let timeBaseDen: Int32

    private var audioStreamIndex: Int32 { selection.withLock { $0.audioStreamIndex } }

    /// Throws for unsupported cases libavformat should handle: unmapped codecs, non-text subtitles, edit lists.
    init(url: URL, videoStreamIndex requested: Int32) throws {
        let session = try ISOBMFFDemuxSession(url: url)
        self.session = session
        fileSize = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        durationSeconds = max(0, session.durationSeconds)

        var streams: [Int32: Stream] = [:]
        var streamIndexByTrack: [Int: Int32] = [:]
        for track in session.tracks {
            let model = track.model
            if model.type == .other || track.isChapterTrack { continue }
            if model.type == .subtitle, track.sampleCount == 0 { continue }
            let index = Int32(track.trackIndex)
            var stream = try Self.makeStream(track: track, index: index)
            stream.sampleRate = model.sampleRate.map { Int32(clamping: Int($0.rounded())) } ?? 0
            stream.channels = model.channels.map { Int32(clamping: $0) } ?? 0
            streams[index] = stream
            streamIndexByTrack[track.trackIndex] = index
        }

        // Read opening samples for probes; first video sample also completes hvcC/MPEG-2 extradata and field order.
        var firstVideoPackets: [Int32: Data] = [:]
        var probeAudioPackets: [Int32: [Data]] = [:]
        for index in streams.keys.sorted() {
            guard var stream = streams[index], stream.track.model.type != .subtitle else { continue }
            let table = stream.track.sampleTable
            guard table.sampleCount > 0 else { continue }
            if stream.track.model.type == .video {
                let size = table.sizes[0]
                if size > 0, size <= 16 << 20 {
                    firstVideoPackets[index] = try session.readSamplePayload(
                        trackIndex: stream.track.trackIndex, sampleIndex: 0)
                }
                if stream.track.model.codec == "V_MPEGH/ISO/HEVC",
                   MatroskaCodecSetup.hevcConfigurationLacksParameterSets(
                       codecID: stream.track.model.codec, extradata: stream.extradata) {
                    guard let packet = firstVideoPackets[index], let header = stream.extradata,
                          let completed = MatroskaCodecSetup.hevcConfiguration(
                              header, addingParameterSetsFrom: packet) else {
                        throw ISOBMFFDemuxError.unsupported(
                            "HEVC without parameter sets in hvcC or its first packet")
                    }
                    stream.extradata = completed
                }
                if stream.track.model.codec == "V_MPEG2", stream.extradata == nil {
                    if let packet = firstVideoPackets[index],
                       let extradata = MatroskaCodecSetup.mpeg2SequenceExtradata(fromPacket: packet) {
                        stream.extradata = extradata
                    }
                }
                streams[index] = stream
            } else if stream.track.model.type == .audio {
                if stream.track.model.codec.hasPrefix("A_PCM/") { continue }
                var packets: [Data] = []
                var bytes = 0
                var sawSample = false
                // TrueHD access units are 40 samples, so its probe needs more of them.
                let probeCount = ["A_TRUEHD", "A_MLP"].contains(stream.track.model.codec) ? 128 : 16
                for sampleIndex in 0..<min(probeCount, table.sampleCount) {
                    let size = table.sizes[sampleIndex]
                    guard size > 0, size <= (1 << 20) - bytes else { break }
                    sawSample = true
                    let data = try session.readSamplePayload(
                        trackIndex: stream.track.trackIndex, sampleIndex: sampleIndex)
                    packets.append(data)
                    bytes += data.count
                }
                if sawSample {
                    probeAudioPackets[index] = packets
                }
            }
        }

        for index in streams.keys.sorted() {
            guard var stream = streams[index] else { continue }
            if stream.track.model.type == .video {
                if let packet = firstVideoPackets[index], stream.track.model.videoMetadata?.interlaced != true {
                    if let probed = MatroskaCodecParameters.probeVideoInterlaced(
                        forCodecID: stream.codecID, extradata: stream.extradata, packet: packet) {
                        stream.probedInterlaced = probed.boolValue
                        streams[index] = stream
                    }
                }
            } else if stream.track.model.type == .audio, !stream.track.model.codec.hasPrefix("A_PCM/") {
                let packets = probeAudioPackets[index] ?? []
                let probe = MatroskaCodecParameters.probeAudioCodecID(
                    stream.codecID, extradata: stream.extradata, sampleRate: stream.sampleRate,
                    channels: stream.channels, packets: packets)
                stream.sampleRate = probe["sampleRate"]?.int32Value ?? stream.sampleRate
                stream.channels = probe["channels"]?.int32Value ?? stream.channels
                stream.jointObjectCoding = probe["jointObjectCoding"]?.boolValue ?? false
                stream.dtsHDMasterAudio = probe["dtsHDMasterAudio"]?.boolValue ?? false
                stream.trueHDAtmos = probe["trueHDAtmos"]?.boolValue ?? false
                streams[index] = stream
            }
        }
        self.streams = streams
        self.streamIndexByTrack = streamIndexByTrack

        let ordered = streams.values.sorted { $0.index < $1.index }
        let videos = ordered.filter { $0.track.model.type == .video }
        guard requested < 0 || streams[requested]?.track.model.type == .video else {
            throw ISOBMFFDemuxError.invalidData("Invalid video track")
        }
        let videoIndex = requested >= 0 ? requested
            : (videos.first { $0.track.model.isEnabledTrack } ?? videos.first)?.index ?? -1
        let audios = ordered.filter { $0.track.model.type == .audio }
        // libavformat flags every enabled audio track default; first wins.
        let enabledAudios = audios.filter { $0.track.model.isEnabledTrack }
        let audioIndex = enabledAudios.first?.index ?? audios.first?.index ?? -1
        videoStreamIndex = videoIndex
        // Same default/first-wins rule for subtitles.
        let subtitleIndex = ordered.first {
            $0.track.model.type == .subtitle && $0.track.model.isEnabledTrack
        }?.index ?? -1
        selection = OSAllocatedUnfairLock(initialState: Selection(
            audioStreamIndex: audioIndex, subtitleStreamIndex: subtitleIndex))
        guard videoIndex >= 0 || audioIndex >= 0 else {
            throw ISOBMFFDemuxError.invalidData("No video or audio stream found")
        }

        if let video = streams[videoIndex] {
            let model = video.track.model
            if let fps = model.nominalFPS, fps > 0 {
                nominalFrameRate = fps
            } else if let frameDuration = model.frameDuration, frameDuration > 0 {
                nominalFrameRate = Self.nanosecondsPerSecond / Double(frameDuration)
            } else {
                nominalFrameRate = 0
            }
            let timescale = Int32(max(1, video.track.mediaTimescale))
            timeBaseNum = 1
            timeBaseDen = timescale
        } else {
            nominalFrameRate = 0
            timeBaseNum = 1
            timeBaseDen = 1
        }
    }

    private static func makeStream(track: ISOBMFFDemuxTrack, index: Int32) throws -> Stream {
        let model = track.model
        if model.type == .subtitle {
            // Timed text: libavcodec reads the sample entry past its box header and reference index.
            guard ["tx3g", "text"].contains(model.codec) else {
                throw ISOBMFFDemuxError.unsupported("\(model.codec) subtitles are left to libavformat")
            }
            let entry = model.verbatimISOSampleEntry
            return Stream(
                index: index, track: track,
                codecID: MatroskaCodecParameters.codecID(
                    forMatroskaCodec: "S_TEXT/TX3G", bitDepth: 0, codecPrivate: nil),
                extradata: entry.flatMap { $0.count > 16 ? Data($0.dropFirst(16)) : nil })
        }
        let codecID = MatroskaCodecParameters.codecID(
            forMatroskaCodec: model.codec, bitDepth: Int32(clamping: model.audioBitDepth ?? 0),
            codecPrivate: model.extradata)
        guard codecID != 0 else {
            throw ISOBMFFDemuxError.unsupported("Codec \(model.codec) is left to libavformat")
        }
        var extradata = MatroskaCodecParameters.extradata(
            forMatroskaCodec: model.codec, codecPrivate: model.extradata)
        if model.type == .video {
            switch model.codec {
            case "V_MPEG4/ISO/AVC":
                guard let extra = extradata, extra.count >= 7 else {
                    throw ISOBMFFDemuxError.unsupported("AVC without an avcC header")
                }
            case "V_MPEGH/ISO/HEVC":
                guard let extra = extradata, extra.count >= 23 else {
                    throw ISOBMFFDemuxError.unsupported("HEVC without an hvcC header")
                }
            case "V_AV1":
                guard let extra = extradata, extra.count >= 4 else {
                    throw ISOBMFFDemuxError.unsupported("AV1 without an av1C record")
                }
            case "V_VP9":
                guard let extra = extradata, extra.count >= 12 else {
                    throw ISOBMFFDemuxError.unsupported("VP9 without a vpcC record")
                }
            default:
                break
            }
            guard model.width > 0, model.height > 0 else {
                throw ISOBMFFDemuxError.unsupported("Video track has no dimensions")
            }
        } else if model.type == .audio {
            if model.codec.hasPrefix("A_AAC"), (model.extradata?.count ?? 0) < 2 {
                guard let config = MatroskaCodecSetup.aacAudioSpecificConfig(
                    codecID: model.codec, samplingFrequency: model.sampleRate, outputSamplingFrequency: nil,
                    channels: model.channels) else {
                    throw ISOBMFFDemuxError.unsupported("AAC without an AudioSpecificConfig or sampling frequency")
                }
                extradata = config
            } else if model.codec == "A_OPUS" {
                guard let extra = extradata, extra.count >= 19, extra.starts(with: Data("OpusHead".utf8)) else {
                    throw ISOBMFFDemuxError.unsupported("Opus without an OpusHead header")
                }
            } else if model.codec == "A_ALAC" {
                guard let extra = extradata, extra.count >= 36 else {
                    throw ISOBMFFDemuxError.unsupported("ALAC without an alac atom")
                }
            } else if model.codec == "A_FLAC" {
                guard let extra = extradata, extra.count > 8 else {
                    throw ISOBMFFDemuxError.unsupported("FLAC without a stream header")
                }
            }
        }
        return Stream(index: index, track: track, codecID: codecID, extradata: extradata)
    }

    // MARK: - Metadata

    var indexDescription: String {
        session.containsFragments ? "Fragments" : "Sample table"
    }

    static func describe(_ error: any Error) -> String {
        switch error {
        case ISOBMFFDemuxError.unsupported(let reason): return reason
        case ISOBMFFDemuxError.invalidData(let reason): return "Invalid data: \(reason)"
        case ISOBMFFDemuxError.io(let code): return "Read error: \(String(cString: strerror(code)))"
        case ISOBMFFDemuxError.interrupted: return "Interrupted"
        default: return String(describing: error)
        }
    }

    func streamIndicesByTransportPID() -> [NSNumber: NSNumber] { [:] }

    func getVideoInfo() -> FFmpegDemuxerVideoInfo? { makeVideoInfo() }

    private func makeVideoInfo() -> FFmpegDemuxerVideoInfo {
        let info = FFmpegDemuxerVideoInfo()
        info.displayTransform = .identity
        info.formatName = "QuickTime / MOV"
        info.duration = durationSeconds
        if durationSeconds > 0, fileSize > 0 {
            info.containerBitRate = Int64(exactly: (Double(fileSize) * 8 / durationSeconds).rounded(.towardZero)) ?? 0
        }
        if let stream = streams[videoStreamIndex] {
            let model = stream.track.model
            let colour = colourParameters(of: stream)
            let metadata = model.videoMetadata
            if let matrix = stream.track.displayMatrix {
                info.displayTransform = Self.displayTransform(from: matrix)
            }
            info.width = model.width
            info.height = model.height
            info.codecName = MatroskaCodecParameters.decoderName(forCodecID: stream.codecID)
            info.colorPrimaries = colour.primaries
            info.colorTransfer = colour.transfer
            info.colorSpace = colour.space
            info.colorRange = colour.range
            info.chromaLocation = colour.chromaLocation
            info.bitsPerComponent = colour.bitDepth
            info.isInterlaced = metadata?.interlaced == true || stream.probedInterlaced == true
            info.frameRate = nominalFrameRate > 0 ? nominalFrameRate : 30
            info.sampleAspectRatioNum = colour.sarNum
            info.sampleAspectRatioDen = colour.sarDen
            if let record = doviRecord(of: stream) {
                info.isDolbyVision = true
                info.doviProfile = record.profile
                info.doviCompatibilityID = record.compatibility
            }
            if let light = metadata?.contentLight {
                info.maxContentLightLevel = light.maxCLL
                info.maxFrameAverageLightLevel = light.maxFALL
            }
            if let display = metadata?.masteringDisplay {
                info.masteringDisplayMaxLuminance = Double(display.maxLuminance) / 10_000
                info.masteringDisplayMinLuminance = Double(display.minLuminance) / 10_000
            }
        } else {
            info.codecName = "none"
        }
        if let audio = streams[audioStreamIndex] {
            info.audioCodecName = MatroskaCodecParameters.decoderName(forCodecID: audio.codecID)
            info.audioSampleRate = audio.sampleRate
            info.audioChannels = audio.channels
        }
        return info
    }

    private static func displayTransform(from matrix: [Int32]) -> CGAffineTransform {
        guard matrix.count == 9 else { return .identity }
        let a = Double(matrix[0]) / 65536.0
        let b = Double(matrix[1]) / 65536.0
        let c = Double(matrix[3]) / 65536.0
        let d = Double(matrix[4]) / 65536.0
        let w = Double(matrix[8]) / 1_073_741_824.0
        guard matrix[2] == 0, matrix[5] == 0, w != 0, a * d != b * c else { return .identity }
        return CGAffineTransform(a: a / w, b: b / w, c: c / w, d: d / w, tx: 0, ty: 0)
    }

    func getVideoTracks() -> [FFmpegVideoTrackInfo] {
        streams.values.filter { $0.track.model.type == .video }.sorted { $0.index < $1.index }.map { stream in
            let info = FFmpegVideoTrackInfo()
            info.streamIndex = stream.index
            info.title = stream.track.model.metadata.title
            info.codecName = MatroskaCodecParameters.name(forCodecID: stream.codecID)
            info.width = stream.track.model.width
            info.height = stream.track.model.height
            if let record = doviRecord(of: stream) {
                info.doviProfile = record.profile
                info.doviCompatibilityID = record.compatibility
            }
            return info
        }
    }

    func getChapters() -> [FFmpegChapterInfo] {
        session.chapters.map { chapter in
            let info = FFmpegChapterInfo()
            info.chapterID = 0
            info.startTime = max(0, chapter.startSeconds - session.startTimeSeconds)
            info.title = chapter.title
            return info
        }
    }

    func getFontAttachments() -> [FFmpegFontAttachment] { [] }

    func getContainerMetadata() -> [String: String] {
        Dictionary(uniqueKeysWithValues: session.metadata.map { ($0.key.uppercased(), $0.value) })
    }

    func extractCoverImage() -> Data? { session.coverArtData }

    // MARK: - Decoder configuration

    private static func bridged(_ config: [String: Any]) -> [String: Any] {
        config.mapValues { value in
            switch value {
            case let number as Int32: NSNumber(value: number)
            case let number as Int64: NSNumber(value: number)
            case let number as Int: NSNumber(value: number)
            case let number as Double: NSNumber(value: number)
            case let flag as Bool: NSNumber(value: flag)
            default: value
            }
        }
    }

    func getDecoderConfig() -> [String: Any]? {
        var config: [String: Any] = [:]
        if let stream = streams[videoStreamIndex] {
            let model = stream.track.model
            let colour = colourParameters(of: stream)
            config["videoCodecId"] = stream.codecID
            config["width"] = model.width
            config["height"] = model.height
            config["pixelFormat"] = colour.pixelFormat
            config["videoTimeBaseNum"] = 1
            config["videoTimeBaseDen"] = Int32(max(1, stream.track.mediaTimescale))
            if let extradata = stream.extradata { config["videoExtradata"] = extradata }
            config["colorPrimaries"] = colour.primaries
            config["colorTransfer"] = colour.transfer
            config["colorSpace"] = colour.space
            config["colorRange"] = colour.range
            config["chromaLocation"] = colour.chromaLocation
            config["sampleAspectRatioNum"] = colour.sarNum
            config["sampleAspectRatioDen"] = colour.sarDen
            if let record = doviRecord(of: stream) {
                config["dolbyVisionConfig"] = record.data
                config["isDolbyVision"] = true
                config["doviProfile"] = Int32(record.profile)
            }
            if nominalFrameRate > 0 { config["frameRate"] = nominalFrameRate }
        }
        if let audio = getAudioDecoderConfig(forStream: audioStreamIndex) {
            config.merge(audio) { current, _ in current }
        }
        if let subtitle = getSubtitleDecoderConfig(forStream: selectedSubtitleStreamIndex()) {
            config.merge(subtitle) { current, _ in current }
        }
        if durationSeconds > 0 { config["duration"] = durationSeconds }
        return Self.bridged(config)
    }

    func getAudioDecoderConfig(forStream streamIndex: Int32) -> [String: Any]? {
        guard let stream = streams[streamIndex], stream.track.model.type == .audio else { return nil }
        var config: [String: Any] = [
            "audioCodecId": stream.codecID,
            "audioCodecName": MatroskaCodecParameters.name(forCodecID: stream.codecID),
            "audioDTSHDMA": stream.dtsHDMasterAudio,
            "audioTrueHDAtmos": stream.trueHDAtmos,
            "audioSampleRate": stream.sampleRate,
            "audioChannels": stream.channels,
            "audioTimeBaseNum": 1,
            "audioTimeBaseDen": Int32(max(1, stream.track.mediaTimescale)),
            "audioStreamIndex": stream.index,
        ]
        if let extradata = stream.extradata { config["audioExtradata"] = extradata }
        return Self.bridged(config)
    }

    func getSubtitleDecoderConfig(forStream streamIndex: Int32) -> [String: Any]? {
        guard let stream = streams[streamIndex], stream.track.model.type == .subtitle else { return nil }
        var config: [String: Any] = [
            "subtitleCodecId": stream.codecID,
            "subtitleStreamIndex": stream.index,
            "subtitleWidth": Int32(0),
            "subtitleHeight": Int32(0),
            "subtitleTimeBaseNum": 1,
            "subtitleTimeBaseDen": Int32(max(1, stream.track.mediaTimescale)),
        ]
        if let extradata = stream.extradata { config["subtitleExtradata"] = extradata }
        return Self.bridged(config)
    }

    private struct ColourParameters {
        var primaries: Int32 = 2
        var transfer: Int32 = 2
        var space: Int32 = 2
        var range: Int32 = 0
        var chromaLocation: Int32 = 0
        var bitDepth: Int32 = 8
        var pixelFormat: Int32 = -1
        var sarNum: Int32 = 0
        var sarDen: Int32 = 1
    }

    /// libavcodec's view: H.273 codes (2 = unspecified), AVColorRange, AVChromaLocation and AVPixelFormat.
    private func colourParameters(of stream: Stream) -> ColourParameters {
        var result = ColourParameters()
        let model = stream.track.model
        let metadata = model.videoMetadata
        if let code = metadata?.colorPrimariesCode { result.primaries = Int32(code) }
        if let code = metadata?.transferCharacteristicsCode { result.transfer = Int32(code) }
        if let code = metadata?.matrixCoefficientsCode { result.space = Int32(code) }
        if let full = metadata?.fullRange { result.range = full ? 2 : 1 }

        var depth = metadata?.bitDepthLuma
        let chroma = metadata?.chromaFormat
        // HDR transfers are not carried at 8 bits.
        if depth == nil, result.transfer == 16 || result.transfer == 18 { depth = 10 }
        result.bitDepth = Int32(depth ?? 8)
        result.pixelFormat = MatroskaCodecParameters.pixelFormat(
            forBitDepth: result.bitDepth, chromaFormat: Int32(chroma ?? 1))

        if let horizontal = metadata?.chromaSitingHorz, let vertical = metadata?.chromaSitingVert,
           (1...2).contains(horizontal), (1...2).contains(vertical) {
            result.chromaLocation = switch (horizontal, vertical) {
            case (1, 2): 1
            case (2, 2): 2
            case (1, 1): 3
            default: 4
            }
        } else if let location = metadata?.bitstreamChromaLocationTop, (0...5).contains(location) {
            result.chromaLocation = Int32(location + 1)
        } else if ["V_MPEG4/ISO/AVC", "V_MPEGH/ISO/HEVC"].contains(model.codec), (chroma ?? 1) == 1 {
            result.chromaLocation = 1 // Unsignalled 4:2:0 is left-sited (H.273).
        }
        if let num = metadata?.sampleAspectRatioNum, let den = metadata?.sampleAspectRatioDen, num > 0, den > 0 {
            result.sarNum = Int32(clamping: num)
            result.sarDen = Int32(clamping: den)
        }
        return result
    }

    private func doviRecord(of stream: Stream) -> (data: Data, profile: UInt8, compatibility: UInt8)? {
        guard let configuration = stream.track.model.dolbyVisionConfigurationData,
              configuration.count >= 5,
              let record = MatroskaCodecParameters.doviRecord(fromConfiguration: configuration) else { return nil }
        let bytes = [UInt8](configuration)
        return (record, (bytes[2] >> 1) & 0x7F, bytes[4] >> 4)
    }

    // MARK: - Track selection

    func getAudioTracks() -> [FFmpegAudioTrackInfo]? {
        let tracks = streams.values.filter { $0.track.model.type == .audio }.sorted { $0.index < $1.index }.map { stream in
            let info = FFmpegAudioTrackInfo()
            info.streamIndex = stream.index
            info.language = stream.track.model.metadata.language
            info.title = stream.track.model.metadata.title
            info.codecName = MatroskaCodecParameters.decoderName(forCodecID: stream.codecID)
            info.sampleRate = stream.sampleRate
            info.channels = stream.channels
            info.isDefault = stream.index == audioStreamIndex
            info.hasJointObjectCoding = stream.jointObjectCoding
            if stream.track.model.codec.hasPrefix("A_AAC") {
                info.audioSpecificConfig = stream.extradata
            }
            return info
        }
        return tracks.isEmpty ? nil : tracks
    }

    func selectAudioStream(_ streamIndex: Int32) -> Bool {
        if streamIndex == -1 {
            selection.withLock { $0.audioStreamIndex = -1 }
            return true
        }
        guard streams[streamIndex]?.track.model.type == .audio else { return false }
        selection.withLock { $0.audioStreamIndex = streamIndex }
        return true
    }

    func selectedAudioStreamIndex() -> Int32 { audioStreamIndex }

    func getSubtitleTracks() -> [FFmpegSubtitleTrackInfo]? {
        let selected = selectedSubtitleStreamIndex()
        let tracks = streams.values.filter { $0.track.model.type == .subtitle }.sorted { $0.index < $1.index }.map { stream in
            let info = FFmpegSubtitleTrackInfo()
            info.streamIndex = stream.index
            info.codecName = MatroskaCodecParameters.decoderName(forCodecID: stream.codecID)
            info.language = stream.track.model.metadata.language
            info.title = stream.track.model.metadata.title
            info.isDefault = stream.index == selected
            info.isForced = stream.track.model.isForcedTrack
            info.isHearingImpaired = stream.track.model.isHearingImpairedTrack
            info.isBitmap = false
            return info
        }
        return tracks.isEmpty ? nil : tracks
    }

    func selectSubtitleStream(_ streamIndex: Int32) -> Bool {
        selectSubtitleStream(streamIndex, secondaryStream: -1)
    }

    func selectSubtitleStream(_ streamIndex: Int32, secondaryStream secondaryIndex: Int32) -> Bool {
        func valid(_ index: Int32) -> Bool { index == -1 || streams[index]?.track.model.type == .subtitle }
        guard valid(streamIndex), valid(secondaryIndex), streamIndex < 0 || streamIndex != secondaryIndex else {
            return false
        }
        selection.withLock {
            $0.subtitleStreamIndex = streamIndex
            $0.secondarySubtitleStreamIndex = secondaryIndex
        }
        return true
    }

    func selectedSubtitleStreamIndex() -> Int32 { selection.withLock { $0.subtitleStreamIndex } }

    // MARK: - Reading

    func readPacket(
        status: UnsafeMutablePointer<FFmpegDemuxReadStatus>, code: UnsafeMutablePointer<Int32>,
        videoOnly: Bool, skipAudio: Bool, audioEndFloor: Double
    ) -> FFmpegDemuxerPacket? {
        code.pointee = 0
        let state = selection.withLock { $0 }
        guard !state.isClosed else {
            status.pointee = .endOfFile
            code.pointee = MatroskaCodecParameters.errorEndOfFile
            return nil
        }
        let selectedAudio = state.audioStreamIndex
        let selectedSubtitles = [state.subtitleStreamIndex, state.secondarySubtitleStreamIndex]
        // Yield after a batch of skipped frames so cancellation and track changes can run.
        for _ in 0..<128 {
            let frame: ISOBMFFDemuxFrame?
            do {
                frame = try session.nextFrame()
            } catch {
                return fail(error, status: status, code: code)
            }
            guard let frame else {
                status.pointee = .endOfFile
                code.pointee = MatroskaCodecParameters.errorEndOfFile
                return nil
            }
            guard let index = streamIndexByTrack[frame.trackIndex] else { continue }
            let isVideo = index == videoStreamIndex
            let isAudio = index == selectedAudio
            let isSubtitle = selectedSubtitles.contains(index)
            if !videoOnly, !skipAudio, isAudio, audioEndFloor.isFinite {
                let start = frame.presentationTime
                let duration = max(0, frame.durationSeconds)
                if start + duration < audioEndFloor { continue }
            }
            guard isVideo || (!videoOnly && (isSubtitle || (isAudio && !skipAudio))) else { continue }
            do {
                let packet = try makePacket(frame, index: index, isVideo: isVideo, isAudio: isAudio, isSubtitle: isSubtitle)
                status.pointee = .packet
                return packet
            } catch {
                return fail(error, status: status, code: code)
            }
        }
        status.pointee = .skipped
        return nil
    }

    private func fail(
        _ error: Error, status: UnsafeMutablePointer<FFmpegDemuxReadStatus>, code: UnsafeMutablePointer<Int32>
    ) -> FFmpegDemuxerPacket? {
        if let error = error as? ISOBMFFDemuxError, case .interrupted = error {
            status.pointee = .interrupted
            code.pointee = MatroskaCodecParameters.errorExit
        } else {
            Self.logger.error("ISOBMFF read failed: \(String(describing: error), privacy: .public)")
            status.pointee = .failed
            code.pointee = MatroskaCodecParameters.errorInvalidData
        }
        return nil
    }

    private func makePacket(
        _ frame: ISOBMFFDemuxFrame, index: Int32, isVideo: Bool, isAudio: Bool, isSubtitle: Bool
    ) throws -> FFmpegDemuxerPacket {
        let size = frame.size
        guard size <= Int(Int32.max) else {
            throw ISOBMFFDemuxError.invalidData("Packet too large")
        }
        let packet: FFmpegDemuxerPacket
        if isVideo {
            let data = try session.videoPayload(of: frame)
            packet = FFmpegDemuxerPacket(streamIndex: index, videoPayload: data)
        } else {
            guard let allocated = FFmpegDemuxerPacket(streamIndex: index, payloadSize: Int32(size)) else {
                throw ISOBMFFDemuxError.invalidData("Cannot allocate a \(size)-byte packet")
            }
            packet = allocated
            if size > 0, let payload = packet.mutablePayload {
                try session.readPayload(
                    of: frame, into: UnsafeMutableRawBufferPointer(start: payload, count: size))
            }
        }
        let timescale = max(1, frame.mediaTimescale)
        packet.pts = frame.ptsTicks
        packet.dts = frame.dtsTicks
        packet.presentationTime = frame.presentationTime
        packet.duration = frame.durationTicks
        packet.durationSeconds = Double(frame.durationTicks) / Double(timescale)
        packet.isVideo = isVideo
        packet.isAudio = isAudio
        packet.isSubtitle = isSubtitle
        packet.isKeyframe = frame.isKeyframe
        packet.isDiscarded = frame.isDiscarded
        if isAudio, let rate = streams[index]?.sampleRate, rate > 0 {
            let samples = { (ticks: Int64) -> Int32 in
                let count = (Double(ticks) * Double(rate) / Double(timescale)).rounded()
                return Int32(max(Double(Int32.min), min(Double(Int32.max), count)))
            }
            packet.leadingTrimSamples = samples(frame.leadingTrimTicks)
            packet.trailingTrimSamples = samples(frame.trailingTrimTicks)
        }
        return packet
    }

    // MARK: - Seeking

    private var referenceStream: Stream? { streams[videoStreamIndex] ?? streams[audioStreamIndex] }

    func seek(to seconds: Double) -> Int32 {
        guard let reference = referenceStream, seconds.isFinite,
              abs(seconds) < Double(Int64.max) / Self.nanosecondsPerSecond else {
            return MatroskaCodecParameters.errorInvalidArgument
        }
        do {
            try session.seek(to: seconds, trackIndex: reference.track.trackIndex)
            return 0
        } catch let error as ISOBMFFDemuxError where error == .interrupted {
            return MatroskaCodecParameters.errorExit
        } catch {
            Self.logger.error("ISOBMFF seek failed: \(String(describing: error), privacy: .public)")
            return MatroskaCodecParameters.errorInvalidData
        }
    }

    func nextKeyframeTime(after seconds: Double) -> Double {
        guard let video = streams[videoStreamIndex], seconds.isFinite else { return .nan }
        guard let time = session.nextKeyframeTime(after: seconds, trackIndex: video.track.trackIndex),
              time > seconds else { return .nan }
        return time
    }

    func setSeekTimeout(_ seconds: Double) {
        session.setReadDeadline(seconds: seconds)
    }

    func audioSeekPreroll() -> Double {
        guard let audio = streams[audioStreamIndex] else { return 0 }
        let declared = max(0, audio.track.model.seekPreRoll ?? 0)
        let minimum = ["A_TRUEHD", "A_MLP"].contains(audio.track.model.codec) ? 0.25 : 0.1
        return max(minimum, declared)
    }

    /// The sample tables locate every cue, so no lookback scan is needed.
    func subtitlePreroll(forTime seconds: Double, lookback: Double) -> [FFmpegDemuxerPacket] {
        subtitlePackets(from: seconds, to: seconds, lookback: lookback)
    }

    func subtitlePackets(from start: Double, to end: Double, lookback: Double) -> [FFmpegDemuxerPacket] {
        let state = selection.withLock { $0 }
        guard !state.isClosed else { return [] }
        var packets: [FFmpegDemuxerPacket] = []
        for index in [state.subtitleStreamIndex, state.secondarySubtitleStreamIndex] {
            guard let stream = streams[index] else { continue }
            do {
                // As FFmpegDemuxer, cues beginning just after `end` are included.
                for frame in try session.frames(trackIndex: stream.track.trackIndex, from: start, to: end + 0.25) {
                    packets.append(try makePacket(
                        frame, index: index, isVideo: false, isAudio: false, isSubtitle: true))
                }
            } catch {
                Self.logger.error("ISOBMFF subtitle read failed: \(String(describing: error), privacy: .public)")
                break
            }
        }
        return packets.sorted { $0.presentationTime < $1.presentationTime }
    }

    func isSubtitleStreamIndexed(_ streamIndex: Int32) -> Bool {
        streams[streamIndex]?.track.model.type == .subtitle
    }

    // MARK: - Lifetime

    func requestAbortIO() { session.requestAbort() }
    func clearAbortIO() { session.clearAbort() }

    func close() {
        selection.withLock { $0.isClosed = true }
    }
}
