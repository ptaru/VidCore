import CoreGraphics
import Foundation
import MKV
import MediaCore
import os

/// Matroska demuxing through `MKVDemuxSession`; packets, track lists and configs take
/// `FFmpegDemuxer`'s shape so decoder/passthrough/subtitle paths are shared. Sendable:
/// `MediaDecoder` reads it in setup then only via `DemuxerActor`; only the locked abort flag is cross-thread.
final class MKVDemuxer: MediaDemuxing, @unchecked Sendable {
    private static let logger = Logger(subsystem: "uk.tarun.vidcore", category: "MKVDemuxer")
    private static let nanosecondsPerSecond = 1_000_000_000.0

    private struct Stream {
        let index: Int32
        let track: MKVDemuxTrack
        let codecID: Int32
        var extradata: Data?
        /// ProRes frames get their `icpf` header back (`MatroskaCodecSetup.proResFrameHeader`).
        var restoresProResHeader = false
        var sampleRate: Int32 = 0
        var channels: Int32 = 0
        var jointObjectCoding = false
        var dtsHDMasterAudio = false
        var trueHDAtmos = false
        /// From libavcodec's parser, for tracks whose container states no interlacing.
        var probedInterlaced: Bool?

        var isBitmapSubtitle: Bool {
            ["S_HDMV/PGS", "S_VOBSUB", "S_DVBSUB"].contains(track.codecID)
        }
    }

    private let session: MKVDemuxSession
    /// By stream index: the TrackEntry's position in Tracks, as libavformat numbers them.
    private let streams: [Int32: Stream]
    private let streamIndexByTrack: [Int: Int32]
    /// Media origin in nanoseconds; packet times are relative to it.
    private let origin: Int64
    private let nominalFrameRate: Double
    private let fileSize: Int64
    private var videoInfo: FFmpegDemuxerVideoInfo?

    let videoStreamIndex: Int32
    private var audioStreamIndex: Int32
    private var subtitleStreamIndex: Int32
    private var secondarySubtitleStreamIndex: Int32 = -1
    private var isClosed = false

    let discTitles: [DiscTitleDescriptor] = []
    let selectedTitleID: String? = nil
    let supportsDiscMenu = false
    let didSynthesizeExtradata = false
    let timeBaseNum: Int32
    let timeBaseDen: Int32

    /// Throws for anything libavformat should handle instead: unmapped codecs, missing Cues,
    /// content compression, or codec setup libavformat would synthesise.
    init(url: URL, videoStreamIndex requested: Int32) throws {
        let session = try MKVDemuxSession(url: url)
        self.session = session
        origin = session.firstTimestampNanoseconds
        fileSize = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0

        var streams: [Int32: Stream] = [:]
        var streamIndexByTrack: [Int: Int32] = [:]
        for (position, track) in session.tracks.enumerated() where track.type != .other {
            let index = Int32(position)
            let codecID = MatroskaCodecParameters.codecID(
                forMatroskaCodec: track.codecID, bitDepth: Int32(track.bitDepth ?? 0), codecPrivate: track.codecPrivate)
            guard codecID != 0 else {
                throw MKVDemuxError.unsupported("Codec \(track.codecID) is left to libavformat")
            }
            if track.codecID == "V_MPEGH/ISO/HEVC", (track.codecPrivate?.count ?? 0) < 23 {
                throw MKVDemuxError.unsupported("HEVC without an hvcC header in CodecPrivate")
            }
            var extradata = MatroskaCodecParameters.extradata(forMatroskaCodec: track.codecID, codecPrivate: track.codecPrivate)
            if track.codecID.hasPrefix("A_AAC"), (track.codecPrivate?.count ?? 0) < 2 {
                guard let config = MatroskaCodecSetup.aacAudioSpecificConfig(
                    codecID: track.codecID, samplingFrequency: track.samplingFrequency,
                    outputSamplingFrequency: track.outputSamplingFrequency, channels: track.channels) else {
                    throw MKVDemuxError.unsupported("AAC without an AudioSpecificConfig or sampling frequency")
                }
                extradata = config
            } else if track.codecID == "A_TTA1" {
                guard let header = MatroskaCodecSetup.ttaHeader(
                    channels: track.channels, bitDepth: track.bitDepth,
                    sampleRate: track.samplingFrequency, durationNanoseconds: session.durationNanoseconds) else {
                    throw MKVDemuxError.unsupported("TTA without channels, bit depth, rate or duration")
                }
                extradata = header
            }
            var stream = Stream(index: index, track: track, codecID: codecID, extradata: extradata)
            stream.restoresProResHeader = track.codecID == "V_PRORES"
            stream.sampleRate = Int32(track.sampleRate ?? 0)
            stream.channels = Int32(track.channels ?? 0)
            streams[index] = stream
            streamIndexByTrack[track.number] = index
        }

        // Read the start once: audio packets for the codec probe (up to 16 packets / 1 MB per
        // track; one is not enough for TrueHD's Atmos flag) and video timestamps for a frame rate
        // when the track declares no default duration.
        var probePackets: [Int: [Data]] = [:]
        var probeBytes: [Int: Int] = [:]
        var firstVideoPackets: [Int: Data] = [:]
        func probeDone(_ track: Int) -> Bool { (probePackets[track]?.count ?? 0) >= 16 || (probeBytes[track] ?? 0) >= 1 << 20 }
        var videoTimes: [Int: [Int64]] = [:]
        let audioTracks = Set(streams.values.filter { $0.track.type == .audio }.map(\.track.number))
        let videoTracks = Set(streams.values.filter { $0.track.type == .video }.map(\.track.number))
        for _ in 0..<4096 {
            let needsMore = audioTracks.contains { !probeDone($0) }
                || videoTracks.contains { (videoTimes[$0]?.count ?? 0) < 48 }
            guard needsMore, let frame = try session.nextFrame() else { break }
            guard let index = streamIndexByTrack[frame.trackNumber], let stream = streams[index] else { continue }
            if stream.track.type == .audio, !probeDone(frame.trackNumber), frame.size <= 1 << 20 {
                var data = Data(count: frame.size)
                try data.withUnsafeMutableBytes { try session.readPayload(of: frame, into: $0) }
                probePackets[frame.trackNumber, default: []].append(data)
                probeBytes[frame.trackNumber, default: 0] += data.count
            } else if stream.track.type == .video {
                if let time = frame.timestampNanoseconds { videoTimes[frame.trackNumber, default: []].append(time) }
                let needsParameterSets = MatroskaCodecSetup.hevcConfigurationLacksParameterSets(
                    codecID: stream.track.codecID, extradata: stream.extradata)
                if firstVideoPackets[frame.trackNumber] == nil,
                   stream.track.videoMetadata?.interlaced == nil || needsParameterSets ||
                   (stream.track.codecID == "V_MPEG2" && stream.extradata == nil),
                   frame.size <= 16 << 20 {
                    var data = Data(count: frame.size)
                    try data.withUnsafeMutableBytes { try session.readPayload(of: frame, into: $0) }
                    firstVideoPackets[frame.trackNumber] = data
                }
            }
        }
        session.rewind()
        // FFmpeg's Matroska muxer leaves V_MPEG2 CodecPrivate empty and sends the sequence
        // header in the first block; build the extradata libavformat synthesises from it.
        for (index, stream) in streams where stream.track.codecID == "V_MPEG2" && stream.extradata == nil {
            guard let packet = firstVideoPackets[stream.track.number],
                  let extradata = MatroskaCodecSetup.mpeg2SequenceExtradata(fromPacket: packet) else { continue }
            streams[index]?.extradata = extradata
        }
        // Some muxers leave HEVC VPS/SPS/PPS out of hvcC and send them in-band as libavformat
        // tolerates; build the arrays from the first packet's parameter sets.
        for (index, stream) in streams where MatroskaCodecSetup.hevcConfigurationLacksParameterSets(
            codecID: stream.track.codecID, extradata: stream.extradata) {
            guard let packet = firstVideoPackets[stream.track.number], let header = stream.extradata,
                  let completed = MatroskaCodecSetup.hevcConfiguration(header, addingParameterSetsFrom: packet) else {
                throw MKVDemuxError.unsupported("HEVC without parameter sets in CodecPrivate or its first packet")
            }
            streams[index]?.extradata = completed
        }
        for (index, stream) in streams where stream.track.type == .video {
            guard let packet = firstVideoPackets[stream.track.number] else { continue }
            streams[index]?.probedInterlaced = MatroskaCodecParameters.probeVideoInterlaced(
                forCodecID: stream.codecID, extradata: stream.extradata, packet: packet)?.boolValue
        }
        for (index, stream) in streams where stream.track.type == .audio {
            let probe = MatroskaCodecParameters.probeAudioCodecID(
                stream.codecID, extradata: stream.extradata, sampleRate: stream.sampleRate,
                channels: stream.channels, packets: probePackets[stream.track.number] ?? [])
            streams[index]?.sampleRate = probe["sampleRate"]?.int32Value ?? stream.sampleRate
            streams[index]?.channels = probe["channels"]?.int32Value ?? stream.channels
            streams[index]?.jointObjectCoding = probe["jointObjectCoding"]?.boolValue ?? false
            streams[index]?.dtsHDMasterAudio = probe["dtsHDMasterAudio"]?.boolValue ?? false
            streams[index]?.trueHDAtmos = probe["trueHDAtmos"]?.boolValue ?? false
        }
        self.streams = streams
        self.streamIndexByTrack = streamIndexByTrack

        let ordered = streams.values.sorted { $0.index < $1.index }
        let videos = ordered.filter { $0.track.type == .video }
        guard requested < 0 || streams[requested]?.track.type == .video else {
            throw MKVDemuxError.invalidData("Invalid video track")
        }
        let videoIndex = requested >= 0 ? requested
            : (videos.first { $0.track.isEnabled } ?? videos.first)?.index ?? -1
        // libavformat flags every Matroska track default unless FlagDefault is 0; the last wins.
        let audios = ordered.filter { $0.track.type == .audio }
        let audioIndex = audios.last { $0.track.isDefault }?.index ?? audios.first?.index ?? -1
        videoStreamIndex = videoIndex
        audioStreamIndex = audioIndex
        subtitleStreamIndex = ordered.last { $0.track.type == .subtitle && $0.track.isDefault }?.index ?? -1
        guard videoIndex >= 0 || audioIndex >= 0 else {
            throw MKVDemuxError.invalidData("No video or audio stream found")
        }

        let scale = session.timestampScale
        let divisor = Self.gcd(scale, 1_000_000_000)
        timeBaseNum = Int32(clamping: scale / divisor)
        timeBaseDen = Int32(clamping: 1_000_000_000 / divisor)

        let video = streams[videoIndex]
        nominalFrameRate = video.map { Self.frameRate(of: $0.track, times: videoTimes[$0.track.number] ?? []) } ?? 0
        videoInfo = makeVideoInfo()
    }

    // MARK: - Metadata

    /// The seek index's source, for the debug overlay.
    var indexDescription: String {
        session.isIndexedByScan ? "Cluster scan (no Cues)" : "Cues"
    }

    /// A short, readable reason for a native-demuxing failure.
    static func describe(_ error: any Error) -> String {
        switch error {
        case MKVDemuxError.unsupported(let reason): return reason
        case MKVDemuxError.invalidData(let reason): return "Invalid data: \(reason)"
        case MKVDemuxError.io(let code): return "Read error: \(String(cString: strerror(code)))"
        case MKVDemuxError.interrupted: return "Interrupted"
        default: return String(describing: error)
        }
    }

    func streamIndicesByTransportPID() -> [NSNumber: NSNumber] { [:] }

    func getVideoInfo() -> FFmpegDemuxerVideoInfo? { videoInfo }

    private var durationSeconds: Double {
        guard let duration = session.durationNanoseconds else { return 0 }
        return max(0, Double(duration) / Self.nanosecondsPerSecond)
    }

    private func makeVideoInfo() -> FFmpegDemuxerVideoInfo {
        let info = FFmpegDemuxerVideoInfo()
        info.displayTransform = .identity
        if let pose = streams[videoStreamIndex]?.track.videoMetadata?.projectionPose {
            var transform = CGAffineTransform.identity
            if MatroskaCodecParameters.displayTransform(
                forProjectionYaw: pose.yaw, pitch: pose.pitch, roll: pose.roll, transform: &transform) {
                info.displayTransform = transform
            }
        }
        info.formatName = "Matroska / WebM"
        info.duration = durationSeconds
        if durationSeconds > 0, fileSize > 0 {
            info.containerBitRate = Int64(Double(fileSize) * 8 / durationSeconds)
        }
        if let stream = streams[videoStreamIndex] {
            let colour = colourParameters(of: stream)
            info.width = stream.track.pixelWidth
            info.height = stream.track.pixelHeight
            info.codecName = MatroskaCodecParameters.decoderName(forCodecID: stream.codecID)
            info.colorPrimaries = colour.primaries
            info.colorTransfer = colour.transfer
            info.colorSpace = colour.space
            info.colorRange = colour.range
            info.chromaLocation = colour.chromaLocation
            info.bitsPerComponent = colour.bitDepth
            info.isInterlaced = stream.track.videoMetadata?.interlaced ?? stream.probedInterlaced ?? false
            info.frameRate = nominalFrameRate > 0 ? nominalFrameRate : 30
            info.sampleAspectRatioNum = colour.sarNum
            info.sampleAspectRatioDen = colour.sarDen
            if let record = doviRecord(of: stream) {
                info.isDolbyVision = true
                info.doviProfile = record.profile
                info.doviCompatibilityID = record.compatibility
            }
            if let light = stream.track.videoMetadata?.contentLight {
                info.maxContentLightLevel = light.maxCLL
                info.maxFrameAverageLightLevel = light.maxFALL
            }
            if let display = stream.track.videoMetadata?.masteringDisplay {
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

    func getVideoTracks() -> [FFmpegVideoTrackInfo] {
        streams.values.filter { $0.track.type == .video }.sorted { $0.index < $1.index }.map { stream in
            let info = FFmpegVideoTrackInfo()
            info.streamIndex = stream.index
            info.title = stream.track.name
            info.codecName = MatroskaCodecParameters.name(forCodecID: stream.codecID)
            info.width = stream.track.pixelWidth
            info.height = stream.track.pixelHeight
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
            info.chapterID = Int64(bitPattern: chapter.uid)
            info.startTime = max(0, Double(chapter.startNanoseconds - origin) / Self.nanosecondsPerSecond)
            info.title = chapter.title
            return info
        }
    }

    /// TrueType and OpenType attachments, recognised as libavformat does: by MIME type,
    /// else by extension.
    func getFontAttachments() -> [FFmpegFontAttachment] {
        let fontTypes: Set<String> = [
            "application/x-truetype-font", "application/x-font", "application/vnd.ms-opentype",
            "font/ttf", "font/otf", "font/sfnt", "font/collection",
        ]
        let fontExtensions: Set<String> = ["ttf", "otf", "ttc"]
        return session.attachments.enumerated().compactMap { position, attachment in
            let fileExtension = (attachment.name as NSString).pathExtension.lowercased()
            guard fontTypes.contains(attachment.mimeType.lowercased()) || fontExtensions.contains(fileExtension) else {
                return nil
            }
            let name = attachment.name.isEmpty ? "attachment-\(position).ttf" : attachment.name
            return FFmpegFontAttachment(filename: name, data: attachment.data)
        }
    }

    func getContainerMetadata() -> [String: String] {
        var metadata = (try? session.readTags()) ?? [:]
        if let title = session.title { metadata["TITLE"] = title }
        return metadata
    }

    func extractCoverImage() -> Data? {
        let imageTypes: Set<String> = ["image/jpeg", "image/png", "image/bmp", "image/webp"]
        return session.attachments.first { imageTypes.contains($0.mimeType.lowercased()) }?.data
    }

    // MARK: - Decoder configuration

    /// Numbers as `NSNumber` (as `FFmpegDemuxer`'s configs hold them) so readers' `as? Int` and
    /// `as? Double` casts match (a boxed `Int32` casts to neither).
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
            let colour = colourParameters(of: stream)
            config["videoCodecId"] = stream.codecID
            config["width"] = stream.track.pixelWidth
            config["height"] = stream.track.pixelHeight
            config["pixelFormat"] = colour.pixelFormat
            config["videoTimeBaseNum"] = timeBaseNum
            config["videoTimeBaseDen"] = timeBaseDen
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
        if let subtitle = streams[subtitleStreamIndex] {
            config["subtitleCodecId"] = subtitle.codecID
            config["subtitleStreamIndex"] = subtitle.index
            config["subtitleTimeBaseNum"] = timeBaseNum
            config["subtitleTimeBaseDen"] = timeBaseDen
            if let extradata = subtitle.extradata { config["subtitleExtradata"] = extradata }
        }
        if durationSeconds > 0 { config["duration"] = durationSeconds }
        return Self.bridged(config)
    }

    func getAudioDecoderConfig(forStream streamIndex: Int32) -> [String: Any]? {
        guard let stream = streams[streamIndex], stream.track.type == .audio else { return nil }
        var config: [String: Any] = [
            "audioCodecId": stream.codecID,
            "audioCodecName": MatroskaCodecParameters.name(forCodecID: stream.codecID),
            "audioDTSHDMA": stream.dtsHDMasterAudio,
            "audioTrueHDAtmos": stream.trueHDAtmos,
            "audioSampleRate": stream.sampleRate,
            "audioChannels": stream.channels,
            "audioTimeBaseNum": timeBaseNum,
            "audioTimeBaseDen": timeBaseDen,
            "audioStreamIndex": stream.index,
        ]
        if let extradata = stream.extradata { config["audioExtradata"] = extradata }
        return Self.bridged(config)
    }

    func getSubtitleDecoderConfig(forStream streamIndex: Int32) -> [String: Any]? {
        guard let stream = streams[streamIndex], stream.track.type == .subtitle else { return nil }
        // Bitmap subtitles are composed on the video's canvas.
        let canvas = stream.isBitmapSubtitle ? streams[videoStreamIndex]?.track : nil
        var config: [String: Any] = [
            "subtitleCodecId": stream.codecID,
            "subtitleStreamIndex": stream.index,
            "subtitleWidth": canvas?.pixelWidth ?? 0,
            "subtitleHeight": canvas?.pixelHeight ?? 0,
            "subtitleTimeBaseNum": timeBaseNum,
            "subtitleTimeBaseDen": timeBaseDen,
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
        let metadata = stream.track.videoMetadata
        if let code = metadata?.colorPrimariesCode { result.primaries = Int32(code) }
        if let code = metadata?.transferCharacteristicsCode { result.transfer = Int32(code) }
        if let code = metadata?.matrixCoefficientsCode { result.space = Int32(code) }
        if let full = metadata?.fullRange { result.range = full ? 2 : 1 }

        var depth = metadata?.bitDepthLuma
        var chroma = metadata?.chromaFormat
        switch stream.track.codecID {
        case "V_AV1":
            if let format = Self.av1Format(stream.track.codecPrivate) { depth = depth ?? format.depth; chroma = chroma ?? format.chroma }
        case "V_VP9":
            if let format = Self.vp9Format(stream.track.codecPrivate) { depth = depth ?? format.depth; chroma = chroma ?? format.chroma }
        default:
            break
        }
        // HDR transfers are not carried at 8 bits.
        if depth == nil, result.transfer == 16 || result.transfer == 18 { depth = 10 }
        result.bitDepth = Int32(depth ?? 8)
        result.pixelFormat = MatroskaCodecParameters.pixelFormat(forBitDepth: result.bitDepth, chromaFormat: Int32(chroma ?? 1))

        if let horizontal = metadata?.chromaSitingHorz, let vertical = metadata?.chromaSitingVert,
           (1...2).contains(horizontal), (1...2).contains(vertical) {
            // AVCHROMA_LOC_LEFT, CENTER, TOPLEFT, TOP from Matroska's siting.
            result.chromaLocation = switch (horizontal, vertical) {
            case (1, 2): 1
            case (2, 2): 2
            case (1, 1): 3
            default: 4
            }
        } else if let location = metadata?.bitstreamChromaLocationTop, (0...5).contains(location) {
            result.chromaLocation = Int32(location + 1)
        } else if ["V_MPEG4/ISO/AVC", "V_MPEGH/ISO/HEVC"].contains(stream.track.codecID), (chroma ?? 1) == 1 {
            result.chromaLocation = 1 // Unsignalled 4:2:0 is left-sited (H.273).
        }

        if let num = metadata?.sampleAspectRatioNum, let den = metadata?.sampleAspectRatioDen, num > 0, den > 0 {
            result.sarNum = Int32(clamping: num)
            result.sarDen = Int32(clamping: den)
        }
        return result
    }

    private func doviRecord(of stream: Stream) -> (data: Data, profile: UInt8, compatibility: UInt8)? {
        guard let configuration = stream.track.dolbyVisionConfiguration, configuration.count >= 5,
              let record = MatroskaCodecParameters.doviRecord(fromConfiguration: configuration) else { return nil }
        return (record, (configuration[configuration.startIndex + 2] >> 1) & 0x7F,
                configuration[configuration.startIndex + 4] >> 4)
    }

    /// Bit depth and chroma format (0=4:0:0 … 3=4:4:4) from an `av1C` record.
    private static func av1Format(_ data: Data?) -> (depth: Int, chroma: Int)? {
        guard let data, data.count >= 4 else { return nil }
        let flags = data[data.startIndex + 2]
        let high = flags & 0x40 != 0, twelve = flags & 0x20 != 0
        let mono = flags & 0x10 != 0, subX = flags & 0x08 != 0, subY = flags & 0x04 != 0
        let depth = high ? (twelve ? 12 : 10) : 8
        let chroma = mono ? 0 : (subX && subY ? 1 : (subX ? 2 : 3))
        return (depth, chroma)
    }

    /// Bit depth and chroma format from Matroska's VP9 CodecPrivate feature list.
    private static func vp9Format(_ data: Data?) -> (depth: Int, chroma: Int)? {
        guard let data else { return nil }
        let bytes = [UInt8](data)
        var depth: Int?
        var chroma: Int?
        var offset = 0
        while offset + 2 <= bytes.count {
            let id = bytes[offset], length = Int(bytes[offset + 1])
            guard offset + 2 + length <= bytes.count else { break }
            if length == 1 {
                let value = Int(bytes[offset + 2])
                if id == 3 { depth = value }
                if id == 4 { chroma = value <= 1 ? 1 : value }
            }
            offset += 2 + length
        }
        guard depth != nil || chroma != nil else { return nil }
        return (depth ?? 8, chroma ?? 1)
    }

    private static func frameRate(of track: MKVDemuxTrack, times: [Int64]) -> Double {
        if let duration = track.defaultDurationNanoseconds, duration > 0 {
            return nanosecondsPerSecond / Double(duration)
        }
        // The commonest gap between sorted presentation times.
        let sorted = times.sorted()
        let gaps = zip(sorted.dropFirst(), sorted).map { $0 - $1 }.filter { $0 > 0 }
        let counts = Dictionary(gaps.map { ($0, 1) }, uniquingKeysWith: +)
        guard let gap = counts.max(by: { $0.value < $1.value || ($0.value == $1.value && $0.key > $1.key) })?.key else {
            return 0
        }
        return nanosecondsPerSecond / Double(gap)
    }

    private static func gcd(_ a: Int64, _ b: Int64) -> Int64 {
        var (a, b) = (a, b)
        while b != 0 { (a, b) = (b, a % b) }
        return max(a, 1)
    }

    // MARK: - Track selection

    func getAudioTracks() -> [FFmpegAudioTrackInfo]? {
        let tracks = streams.values.filter { $0.track.type == .audio }.sorted { $0.index < $1.index }.map { stream in
            let info = FFmpegAudioTrackInfo()
            info.streamIndex = stream.index
            info.language = Self.language(of: stream.track)
            info.title = stream.track.name
            info.codecName = MatroskaCodecParameters.decoderName(forCodecID: stream.codecID)
            info.sampleRate = stream.sampleRate
            info.channels = stream.channels
            info.isDefault = stream.index == audioStreamIndex
            info.hasJointObjectCoding = stream.jointObjectCoding
            return info
        }
        return tracks.isEmpty ? nil : tracks
    }

    func selectAudioStream(_ streamIndex: Int32) -> Bool {
        if streamIndex == -1 {
            audioStreamIndex = -1
            return true
        }
        guard streams[streamIndex]?.track.type == .audio else { return false }
        audioStreamIndex = streamIndex
        return true
    }

    func selectedAudioStreamIndex() -> Int32 { audioStreamIndex }

    func getSubtitleTracks() -> [FFmpegSubtitleTrackInfo]? {
        let tracks = streams.values.filter { $0.track.type == .subtitle }.sorted { $0.index < $1.index }.map { stream in
            let info = FFmpegSubtitleTrackInfo()
            info.streamIndex = stream.index
            info.language = Self.language(of: stream.track)
            info.title = stream.track.name
            info.codecName = MatroskaCodecParameters.decoderName(forCodecID: stream.codecID)
            info.isDefault = stream.index == subtitleStreamIndex
            info.isBitmap = stream.isBitmapSubtitle
            info.isForced = stream.track.isForced
            info.isHearingImpaired = stream.track.isHearingImpaired
            return info
        }
        return tracks.isEmpty ? nil : tracks
    }

    func selectSubtitleStream(_ streamIndex: Int32) -> Bool {
        selectSubtitleStream(streamIndex, secondaryStream: -1)
    }

    func selectSubtitleStream(_ streamIndex: Int32, secondaryStream secondaryIndex: Int32) -> Bool {
        func valid(_ index: Int32) -> Bool { index == -1 || streams[index]?.track.type == .subtitle }
        guard valid(streamIndex), valid(secondaryIndex) else { return false }
        subtitleStreamIndex = streamIndex
        secondarySubtitleStreamIndex = secondaryIndex
        return true
    }

    func selectedSubtitleStreamIndex() -> Int32 { subtitleStreamIndex }

    /// As libavformat reports: legacy Language element (default English), ignoring LanguageIETF;
    /// "und" is no language.
    private static func language(of track: MKVDemuxTrack) -> String? {
        guard let language = track.legacyLanguage else { return "eng" }
        return language == "und" ? nil : language
    }

    // MARK: - Reading

    func readPacket(
        status: UnsafeMutablePointer<FFmpegDemuxReadStatus>, code: UnsafeMutablePointer<Int32>,
        videoOnly: Bool, skipAudio: Bool, audioEndFloor: Double
    ) -> FFmpegDemuxerPacket? {
        code.pointee = 0
        guard !isClosed else {
            status.pointee = .endOfFile
            code.pointee = MatroskaCodecParameters.errorEndOfFile
            return nil
        }
        // Yield after a batch of skipped frames so cancellation and track changes can run.
        for _ in 0..<128 {
            let frame: MKVDemuxFrame?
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
            guard let index = streamIndexByTrack[frame.trackNumber] else { continue }
            let isVideo = index == videoStreamIndex
            let isAudio = index == audioStreamIndex
            let isSubtitle = index == subtitleStreamIndex || index == secondarySubtitleStreamIndex
            if !videoOnly, !skipAudio, isAudio, audioEndFloor.isFinite, let time = frame.timestampNanoseconds {
                let start = Double(time - origin) / Self.nanosecondsPerSecond
                let duration = max(0, Double(frame.durationNanoseconds ?? 0) / Self.nanosecondsPerSecond)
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
        if case MKVDemuxError.interrupted = error {
            status.pointee = .interrupted
            code.pointee = MatroskaCodecParameters.errorExit
        } else {
            Self.logger.error("Matroska read failed: \(String(describing: error), privacy: .public)")
            status.pointee = .failed
            code.pointee = MatroskaCodecParameters.errorInvalidData
        }
        return nil
    }

    private func makePacket(
        _ frame: MKVDemuxFrame, index: Int32, isVideo: Bool, isAudio: Bool, isSubtitle: Bool
    ) throws -> FFmpegDemuxerPacket {
        let header = streams[index]?.restoresProResHeader == true
            ? MatroskaCodecSetup.proResFrameHeader(frameSize: frame.size) : nil
        let size = frame.size + (header?.count ?? 0)
        guard size <= Int(Int32.max) else {
            throw MKVDemuxError.invalidData("Packet too large")
        }
        let packet: FFmpegDemuxerPacket
        if isVideo {
            let data = try session.videoPayload(of: frame, header: header)
            packet = FFmpegDemuxerPacket(streamIndex: index, videoPayload: data)
        } else {
            guard let allocated = FFmpegDemuxerPacket(streamIndex: index, payloadSize: Int32(size)) else {
                throw MKVDemuxError.invalidData("Cannot allocate a \(size)-byte packet")
            }
            packet = allocated
            if size > 0, let payload = packet.mutablePayload {
                try session.readPayload(of: frame, into: UnsafeMutableRawBufferPointer(start: payload, count: size))
            }
        }
        let scale = session.timestampScale
        if let time = frame.timestampNanoseconds {
            let ticks = (time - origin) / scale
            packet.pts = ticks
            // Video may be reordered; libavcodec works from presentation times.
            packet.dts = isVideo ? MatroskaCodecParameters.noTimestamp : ticks
            packet.presentationTime = Double(time - origin) / Self.nanosecondsPerSecond
        }
        if let duration = frame.durationNanoseconds {
            packet.duration = duration / scale
            packet.durationSeconds = Double(duration) / Self.nanosecondsPerSecond
        }
        packet.isVideo = isVideo
        packet.isAudio = isAudio
        packet.isSubtitle = isSubtitle
        packet.isKeyframe = frame.isKeyframe
        // BlockAddID 4 is ITU-T T.35; libavformat attaches HDR10+ from it the same way.
        if isVideo {
            for addition in frame.additions where addition.id == 4 {
                packet.attachHDR10Plus(fromITUT35: addition.data)
            }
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
            let target = origin + Int64((seconds * Self.nanosecondsPerSecond).rounded(.down))
            try session.seek(toNanoseconds: target, track: reference.track.number)
            return 0
        } catch MKVDemuxError.interrupted {
            return MatroskaCodecParameters.errorExit
        } catch {
            Self.logger.error("Matroska seek failed: \(String(describing: error), privacy: .public)")
            return MatroskaCodecParameters.errorInvalidData
        }
    }

    func nextKeyframeTime(after seconds: Double) -> Double {
        guard let video = streams[videoStreamIndex], seconds.isFinite else { return .nan }
        let wanted = origin + Int64(((seconds + 0.001) * Self.nanosecondsPerSecond).rounded(.up))
        guard let time = session.knownKeyframe(track: video.track.number, atOrAfter: wanted) else { return .nan }
        let elapsed = Double(time - origin) / Self.nanosecondsPerSecond
        return elapsed > seconds ? elapsed : .nan
    }

    func setSeekTimeout(_ seconds: Double) {
        session.setReadDeadline(seconds: seconds)
    }

    func audioSeekPreroll() -> Double {
        guard let audio = streams[audioStreamIndex] else { return 0 }
        let declared = Double(audio.track.seekPreRollNanoseconds ?? 0) / Self.nanosecondsPerSecond
        let minimum = ["A_TRUEHD", "A_MLP"].contains(audio.track.codecID) ? 0.25 : 0.1
        return max(minimum, declared)
    }

    /// Selected subtitle packets still showing at `seconds`. Indexed tracks start just before
    /// their latest cued blocks; others `lookback` seconds earlier. Moves the read position, as
    /// `FFmpegDemuxer` does.
    func subtitlePreroll(forTime seconds: Double, lookback: Double) -> [FFmpegDemuxerPacket] {
        subtitlePackets(from: seconds, to: seconds, lookback: lookback, byteLimit: 96 * 1024 * 1024)
    }

    func subtitlePackets(from start: Double, to end: Double, lookback: Double) -> [FFmpegDemuxerPacket] {
        subtitlePackets(from: start, to: end, lookback: lookback, byteLimit: .max)
    }

    /// Payloads of text subtitle blocks the Cues locate exactly without reading the file through;
    /// nil when Cues do not. For indexing subtitle text.
    func cuedSubtitlePayloads(streamIndex: Int32, byteLimit: Int) -> [Data]? {
        guard let stream = streams[streamIndex], stream.track.type == .subtitle, !stream.isBitmapSubtitle,
              session.hasCuedBlocks(track: stream.track.number) else { return nil }
        return try? session.cuedSubtitlePayloads(track: stream.track.number, byteLimit: byteLimit)
    }

    /// Timed plain-text cues from Cues-indexed subtitle blocks; nil when Cues do not locate them.
    func cuedSubtitleCues(streamIndex: Int32) -> [SubtitleSearchCue]? {
        guard let stream = streams[streamIndex], stream.track.type == .subtitle, !stream.isBitmapSubtitle,
              session.hasCuedBlocks(track: stream.track.number) else { return nil }
        guard let blocks = try? session.cuedSubtitleBlocks(track: stream.track.number) else { return nil }
        let codec = stream.track.codecID == "S_TEXT/ASS" || stream.track.codecID == "S_TEXT/SSA" ? "ass" : "subrip"
        var cues: [SubtitleSearchCue] = []
        cues.reserveCapacity(blocks.count)
        for block in blocks {
            let start = Double(block.timestampNanoseconds - origin) / Self.nanosecondsPerSecond
            guard start.isFinite else { continue }
            let end = block.durationNanoseconds.map { start + Double($0) / Self.nanosecondsPerSecond }
            let text = SubtitlePlainText.lines(from: block.payload, codec: codec).joined(separator: "\n")
            guard !text.isEmpty else { continue }
            cues.append(SubtitleSearchCue(id: cues.count, startTime: max(0, start), endTime: end, text: text))
        }
        return cues
    }

    /// True when Cues locate `streamIndex`'s subtitle blocks directly.
    func hasCuedSubtitleBlocks(streamIndex: Int32) -> Bool {
        guard let stream = streams[streamIndex], stream.track.type == .subtitle else { return false }
        return session.hasCuedBlocks(track: stream.track.number)
    }

    /// Packets for a Cues-indexed bitmap subtitle stream, or nil when Cues do not locate them.
    func cuedBitmapSubtitlePackets(streamIndex: Int32) -> [FFmpegDemuxerPacket]? {
        guard let stream = streams[streamIndex], stream.track.type == .subtitle, stream.isBitmapSubtitle,
              session.hasCuedBlocks(track: stream.track.number) else { return nil }
        let blocks: [MKVCuedSubtitleBlock]?
        if stream.track.codecID == "S_HDMV/PGS" {
            blocks = try? session.cuedPGSDisplaySetBlocks(track: stream.track.number)
        } else {
            blocks = try? session.cuedSubtitleBlocks(track: stream.track.number)
        }
        guard let blocks else { return nil }
        var packets: [FFmpegDemuxerPacket] = []
        packets.reserveCapacity(blocks.count)
        for block in blocks {
            guard block.payload.count <= Int(Int32.max),
                  let packet = FFmpegDemuxerPacket(streamIndex: streamIndex, payloadSize: Int32(block.payload.count))
            else { continue }
            if !block.payload.isEmpty, let dest = packet.mutablePayload {
                block.payload.copyBytes(to: dest.assumingMemoryBound(to: UInt8.self), count: block.payload.count)
            }
            let start = Double(block.timestampNanoseconds - origin) / Self.nanosecondsPerSecond
            packet.presentationTime = start.isFinite ? max(0, start) : .nan
            packet.durationSeconds = block.durationNanoseconds.map { Double($0) / Self.nanosecondsPerSecond } ?? 0
            packet.isSubtitle = true
            packets.append(packet)
        }
        return packets
    }

    /// True when the track's own cues let a scan start near any time (`subtitlePackets`).
    func isSubtitleStreamIndexed(_ streamIndex: Int32) -> Bool {
        guard let stream = streams[streamIndex], stream.track.type == .subtitle else { return false }
        return session.hasCues(track: stream.track.number)
    }

    /// Subtitle packets from `start - lookback` (or the cues' scan start) that begin by
    /// `end`; the read stops once the reference stream passes `end` or `byteLimit` is read.
    private func subtitlePackets(from seconds: Double, to end: Double, lookback: Double, byteLimit: Int) -> [FFmpegDemuxerPacket] {
        let selected = [subtitleStreamIndex, secondarySubtitleStreamIndex].compactMap { streams[$0] }
        guard !selected.isEmpty, let reference = referenceStream else { return [] }

        var scanStart = seconds - lookback
        var earliest = Double.infinity
        var indexed = true
        for stream in selected {
            let start = indexedScanStart(for: stream, time: seconds, lookback: lookback)
            if start.isNaN { indexed = false; break }
            if start.isFinite { earliest = min(earliest, start) }
        }
        if indexed {
            // No cued block before the window: nothing carries into it, but blocks inside
            // it still count, so the scan starts at the window.
            scanStart = earliest.isFinite ? max(scanStart, earliest) : seconds
        }
        guard seek(to: max(-1, scanStart)) >= 0 else { return [] }

        let wanted = Set(selected.map(\.track.number))
        var packets: [FFmpegDemuxerPacket] = []
        var bytes = 0
        while bytes < byteLimit, let frame = try? session.nextFrame() {
            bytes += frame.size
            let time = frame.timestampNanoseconds.map { Double($0 - origin) / Self.nanosecondsPerSecond } ?? .nan
            if wanted.contains(frame.trackNumber), let index = streamIndexByTrack[frame.trackNumber] {
                if !time.isFinite || time <= end + 0.25,
                   let packet = try? makePacket(frame, index: index, isVideo: false, isAudio: false, isSubtitle: true) {
                    packets.append(packet)
                }
            } else if frame.trackNumber == reference.track.number, time > end + 0.5 {
                break
            }
        }
        return packets
    }

    /// Where a preroll scan starts from cues: just before the latest two cued blocks at or
    /// before `time`; -infinity if none falls in the lookback, NaN if the track has no cues.
    private func indexedScanStart(for stream: Stream, time: Double, lookback: Double) -> Double {
        let cues = session.cueTimes(track: stream.track.number)
        guard !cues.isEmpty else { return .nan }
        let wanted = origin + Int64(((time + 0.25) * Self.nanosecondsPerSecond).rounded(.down))
        guard let latest = cues.lastIndex(where: { $0 <= wanted }) else { return -.infinity }
        func elapsed(_ index: Int) -> Double { Double(cues[index] - origin) / Self.nanosecondsPerSecond }
        if elapsed(latest) < time - lookback { return -.infinity }
        return max(elapsed(max(0, latest - 1)), time - lookback) - 0.5
    }

    // MARK: - Lifetime

    func requestAbortIO() { session.requestAbort() }
    func clearAbortIO() { session.clearAbort() }

    func close() {
        isClosed = true
    }
}
