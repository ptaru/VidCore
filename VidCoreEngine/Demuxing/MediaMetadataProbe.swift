import Foundation

/// What a file's headers say without creating a decoder, for Spotlight and other cheap callers.
/// Native Matroska reads EBML, Tracks, Chapters and Cues; libavformat probes as
/// `avformat_find_stream_info` does.
public struct MediaMetadataProbe: Sendable, Equatable {
    public struct Video: Sendable, Equatable {
        public var codec: String
        public var title: String?
        public var width: Int
        public var height: Int
    }

    public struct Audio: Sendable, Equatable {
        public var codec: String
        public var language: String?
        public var title: String?
        public var channels: Int
        public var sampleRate: Int
        public var isDefault: Bool
    }

    public struct Subtitle: Sendable, Equatable {
        public var codec: String
        public var language: String?
        public var title: String?
        public var isBitmap: Bool
        public var isDefault: Bool
    }

    /// What subtitle text to read, for search indexing.
    public struct SubtitleTextOptions: Sendable {
        /// Languages to include besides the default track, as BCP 47 or ISO 639 codes.
        public var languages: [String]
        public var maximumTracks: Int
        /// Characters of text kept in all; reading stops once it is reached.
        public var maximumCharacters: Int

        public init(languages: [String] = Locale.preferredLanguages, maximumTracks: Int = 3,
                    maximumCharacters: Int = 256 * 1024) {
            self.languages = languages
            self.maximumTracks = maximumTracks
            self.maximumCharacters = maximumCharacters
        }
    }

    public var container: String
    /// Seconds; 0 when unknown.
    public var duration: Double
    /// The default video stream's picture size, 0 × 0 without video.
    public var width: Int
    public var height: Int
    public var frameRate: Double
    public var bitsPerComponent: Int
    /// Bits per second; 0 when the container does not say.
    public var videoBitRate: Int64
    public var audioBitRate: Int64
    public var totalBitRate: Int64
    /// "Dolby Vision", "HDR10" or "HLG"; nil for SDR. HDR10+ needs decoded pictures, so is not reported.
    public var dynamicRange: String?
    public var dolbyVisionProfile: Int?
    public var videoTracks: [Video]
    public var audioTracks: [Audio]
    public var subtitleTracks: [Subtitle]
    public var chapterTitles: [String]
    /// Whole-file container tags keyed by upper-cased name (TITLE, DIRECTOR, DATE_RELEASED…);
    /// Matroska per-track tags are not included.
    public var tags: [String: String]
    /// Text of chosen subtitle tracks, one cue line per line, repeats removed. Nil when not
    /// asked for or no text track is indexed for direct block reads.
    public var subtitleText: String?

    /// Opens `url` with playback's demuxer, reads headers and closes it. With `subtitleText`,
    /// also reads chosen text tracks' blocks where Matroska Cues locate them (~0.4 ms/cue on a
    /// cold internal SSD); unlocated tracks and other containers are skipped rather than scanned.
    public static func probe(url: URL, subtitleText: SubtitleTextOptions? = nil) throws -> MediaMetadataProbe {
        let demuxer = try NativeMatroskaDemuxing.makeDemuxer(url: url)
        defer { demuxer.close() }
        let info = demuxer.getVideoInfo()

        let videoTracks = demuxer.getVideoTracks().map {
            Video(codec: $0.codecName, title: $0.title, width: Int($0.width), height: Int($0.height))
        }
        let audioTracks = (demuxer.getAudioTracks() ?? []).map {
            Audio(codec: $0.codecName, language: $0.language, title: $0.title, channels: Int($0.channels),
                  sampleRate: Int($0.sampleRate), isDefault: $0.isDefault)
        }
        let subtitleTracks = (demuxer.getSubtitleTracks() ?? []).map {
            Subtitle(codec: $0.codecName, language: $0.language, title: $0.title, isBitmap: $0.isBitmap,
                     isDefault: $0.isDefault)
        }
        let chapterTitles = demuxer.getChapters()
            .sorted { $0.startTime < $1.startTime }
            .compactMap { $0.title?.isEmpty == false ? $0.title : nil }

        let hasVideo = (info?.width ?? 0) > 0 && (info?.height ?? 0) > 0
        let dynamicRange: String? = if !hasVideo {
            nil
        } else if info?.isDolbyVision == true {
            "Dolby Vision"
        } else if info?.colorTransfer == 16 { // H.273: SMPTE ST 2084 (PQ)
            "HDR10"
        } else if info?.colorTransfer == 18 { // H.273: ARIB STD-B67 (HLG)
            "HLG"
        } else {
            nil
        }

        return MediaMetadataProbe(
            container: info?.formatName ?? "",
            duration: info.map { $0.duration.isFinite ? max(0, $0.duration) : 0 } ?? 0,
            width: hasVideo ? Int(info?.width ?? 0) : 0,
            height: hasVideo ? Int(info?.height ?? 0) : 0,
            frameRate: hasVideo ? (info?.frameRate ?? 0) : 0,
            bitsPerComponent: hasVideo ? Int(info?.bitsPerComponent ?? 0) : 0,
            videoBitRate: max(0, info?.videoBitRate ?? 0),
            audioBitRate: max(0, info?.audioBitRate ?? 0),
            totalBitRate: max(0, info?.containerBitRate ?? 0),
            dynamicRange: dynamicRange,
            dolbyVisionProfile: info?.isDolbyVision == true ? Int(info?.doviProfile ?? 0) : nil,
            videoTracks: videoTracks, audioTracks: audioTracks, subtitleTracks: subtitleTracks,
            chapterTitles: chapterTitles,
            tags: demuxer.getContainerMetadata(),
            subtitleText: subtitleText.flatMap { options in
                (demuxer as? MKVDemuxer).flatMap { readSubtitleText($0, options: options) }
            })
    }

    private static func readSubtitleText(_ demuxer: MKVDemuxer, options: SubtitleTextOptions) -> String? {
        let tracks = (demuxer.getSubtitleTracks() ?? []).filter { !$0.isBitmap && SubtitlePlainText.isText(codec: $0.codecName) }
        let streams = chooseTextTracks(
            tracks.map { (Int($0.streamIndex), $0.language, $0.isDefault, $0.isForced) },
            languages: options.languages, limit: options.maximumTracks)
        guard !streams.isEmpty else { return nil }
        let codecs = Dictionary(tracks.map { (Int($0.streamIndex), $0.codecName) }, uniquingKeysWith: { first, _ in first })

        var seen = Set<String>()
        var lines: [String] = []
        var characters = 0
        var readAny = false
        outer: for stream in streams {
            // Payload bytes run close to the text they hold; markup makes them a little larger.
            let byteLimit = max(0, options.maximumCharacters - characters) * 2
            guard byteLimit > 0, let payloads = demuxer.cuedSubtitlePayloads(streamIndex: Int32(stream), byteLimit: byteLimit)
            else { continue }
            readAny = true
            for payload in payloads {
                for line in SubtitlePlainText.lines(from: payload, codec: codecs[stream] ?? "subrip")
                where seen.insert(line).inserted {
                    if characters + line.count + 1 > options.maximumCharacters { break outer }
                    lines.append(line)
                    characters += line.count + 1
                }
            }
        }
        return readAny && !lines.isEmpty ? lines.joined(separator: "\n") : nil
    }

    /// Stream indices to read: default track first, then tracks in `languages` order,
    /// forced-only last; without either the first track. At most `limit`.
    static func chooseTextTracks(
        _ tracks: [(stream: Int, language: String?, isDefault: Bool, isForced: Bool)], languages: [String], limit: Int
    ) -> [Int] {
        guard limit > 0, !tracks.isEmpty else { return [] }
        let wanted = languages.compactMap(languageCode)
        func rank(_ track: (stream: Int, language: String?, isDefault: Bool, isForced: Bool)) -> Int? {
            if track.isDefault { return 0 }
            guard let code = track.language.flatMap(languageCode), let position = wanted.firstIndex(of: code) else { return nil }
            return 1 + position + (track.isForced ? wanted.count : 0)
        }
        let ranked = tracks.enumerated().compactMap { offset, track in rank(track).map { (rank: $0, offset: offset, stream: track.stream) } }
            .sorted { ($0.rank, $0.offset) < ($1.rank, $1.offset) }
            .map(\.stream)
        return Array((ranked.isEmpty ? [tracks[0].stream] : ranked).prefix(limit))
    }

    /// Two-letter language code from BCP 47 ("en-GB") or ISO 639-2 ("eng", "fre") codes.
    static func languageCode(_ code: String) -> String? {
        guard !code.isEmpty, code != "und", code != "mul", code != "zxx" else { return nil }
        let lowered = code.lowercased()
        let base = Locale.Language(identifier: bibliographicToTerminology[lowered] ?? lowered).languageCode
            ?? Locale.LanguageCode(lowered)
        return base.identifier(.alpha2) ?? base.identifier
    }

    /// ISO 639-2/B codes (used by Matroska Language) that differ from 639-2/T codes Foundation reads.
    private static let bibliographicToTerminology: [String: String] = [
        "alb": "sqi", "arm": "hye", "baq": "eus", "bur": "mya", "chi": "zho", "cze": "ces", "dut": "nld",
        "fre": "fra", "geo": "kat", "ger": "deu", "gre": "ell", "ice": "isl", "mac": "mkd", "mao": "mri",
        "may": "msa", "per": "fas", "rum": "ron", "slo": "slk", "tib": "bod", "wel": "cym",
    ]
}
