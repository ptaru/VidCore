// Writes AirPlay HLS playlists: multivariant (video variants × audio renditions, I-frames, WebVTT subtitles) and VOD media playlists.

import Foundation

enum AirPlayPlaylistBuilder {
    struct IFrameVariant {
        let id: String
        let video: AirPlayHLSVideoVariant
        let bandwidth: Int
        let averageBandwidth: Int
    }

    /// Multivariant playlist; URIs resolve against `baseURL` (the server URL ending in `/`).
    static func multivariantPlaylist(
        info: AirPlayHLSStreamInfo, iFrameVariants: [IFrameVariant], baseURL: URL
    ) -> String {
        func uri(_ id: String) -> String { baseURL.appendingPathComponent("\(id).m3u8").absoluteString }
        var lines = ["#EXTM3U", "#EXT-X-VERSION:7", "#EXT-X-INDEPENDENT-SEGMENTS", ""]

        for audio in info.audioRenditions {
            var attributes = [
                "TYPE=AUDIO", "GROUP-ID=\(quoted(audio.groupID))", "NAME=\(quoted(audio.name))",
            ]
            // Omit when language is unknown: validator rejects `und` (522066) and RFC 8216 makes LANGUAGE optional.
            if let language = audio.language { attributes.append("LANGUAGE=\(quoted(language))") }
            attributes += [
                "DEFAULT=YES", "AUTOSELECT=YES", "CHANNELS=\(quoted(audio.channelsAttribute))",
                "URI=\(quoted(uri(audio.id)))",
            ]
            lines.append("#EXT-X-MEDIA:" + attributes.joined(separator: ","))
        }
        if !info.audioRenditions.isEmpty { lines.append("") }

        for subtitle in info.subtitleRenditions {
            var attributes = [
                "TYPE=SUBTITLES", "GROUP-ID=\(quoted(AirPlayHLSSubtitleRendition.groupID))",
                "NAME=\(quoted(subtitle.name))",
            ]
            if let language = subtitle.language { attributes.append("LANGUAGE=\(quoted(language))") }
            attributes += [
                "DEFAULT=\(subtitle.isDefault ? "YES" : "NO")", "AUTOSELECT=YES",
            ]
            if subtitle.isForced { attributes.append("FORCED=YES") }
            if subtitle.isHearingImpaired {
                attributes.append(
                    "CHARACTERISTICS=\"public.accessibility.transcribes-spoken-dialog,public.accessibility.describes-music-and-sound\"")
            }
            attributes.append("URI=\(quoted(uri(subtitle.id)))")
            lines.append("#EXT-X-MEDIA:" + attributes.joined(separator: ","))
        }
        if !info.subtitleRenditions.isEmpty { lines.append("") }

        let audioChoices: [AirPlayHLSAudioRendition?] = info.audioRenditions.isEmpty ? [nil] : info.audioRenditions
        for video in info.videoVariants {
            for audio in audioChoices {
                var attributes = [
                    "BANDWIDTH=\(video.bandwidth + (audio?.bitrate ?? 0))",
                    "AVERAGE-BANDWIDTH=\(video.averageBandwidth + (audio?.bitrate ?? 0))",
                    "CODECS=\(quoted(([video.codec] + [audio?.codec].compactMap { $0 }).joined(separator: ",")))",
                ]
                if let supplemental = video.supplementalCodecs {
                    attributes.append("SUPPLEMENTAL-CODECS=\(quoted(supplemental))")
                }
                attributes += videoAttributes(video)
                if let audio { attributes.append("AUDIO=\(quoted(audio.groupID))") }
                if !info.subtitleRenditions.isEmpty {
                    attributes.append("SUBTITLES=\(quoted(AirPlayHLSSubtitleRendition.groupID))")
                }
                attributes.append("CLOSED-CAPTIONS=NONE")
                lines.append("#EXT-X-STREAM-INF:" + attributes.joined(separator: ","))
                lines.append(uri(video.id))
            }
        }

        if !iFrameVariants.isEmpty { lines.append("") }
        for variant in iFrameVariants {
            var attributes = [
                "BANDWIDTH=\(variant.bandwidth)",
                "AVERAGE-BANDWIDTH=\(variant.averageBandwidth)",
                "CODECS=\(quoted(variant.video.codec))",
            ]
            if let supplemental = variant.video.supplementalCodecs {
                attributes.append("SUPPLEMENTAL-CODECS=\(quoted(supplemental))")
            }
            attributes += videoAttributes(variant.video, includesFrameRate: false)
            attributes.append("URI=\(quoted(uri(variant.id)))")
            lines.append("#EXT-X-I-FRAME-STREAM-INF:" + attributes.joined(separator: ","))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// VOD media playlist of `durations`: segments `<id>/seg_<n>.m4s` after init `<id>/init.mp4`.
    static func mediaPlaylist(id: String, durations: [Double], iFramesOnly: Bool = false) -> String {
        let target = targetDuration(durations)
        var lines: [String] = [
            "#EXTM3U",
            "#EXT-X-VERSION:7",
            "#EXT-X-TARGETDURATION:\(target)",
            "#EXT-X-MEDIA-SEQUENCE:0",
            "#EXT-X-PLAYLIST-TYPE:VOD",
            "#EXT-X-INDEPENDENT-SEGMENTS",
        ]
        if iFramesOnly { lines.append("#EXT-X-I-FRAMES-ONLY") }
        lines.append("#EXT-X-MAP:URI=\"\(id)/init.mp4\"")
        lines.reserveCapacity(lines.count + durations.count * 2 + 1)
        for (index, duration) in durations.enumerated() {
            lines.append(String(format: "#EXTINF:%.6f,", duration))
            lines.append("\(id)/seg_\(index).m4s")
        }
        lines.append("#EXT-X-ENDLIST")
        return lines.joined(separator: "\n") + "\n"
    }

    /// VOD playlist of WebVTT segments `<id>/seg_<n>.vtt` on the video segment timeline.
    static func subtitlePlaylist(id: String, durations: [Double]) -> String {
        var lines: [String] = [
            "#EXTM3U",
            "#EXT-X-VERSION:7",
            "#EXT-X-TARGETDURATION:\(targetDuration(durations))",
            "#EXT-X-MEDIA-SEQUENCE:0",
            "#EXT-X-PLAYLIST-TYPE:VOD",
            "#EXT-X-INDEPENDENT-SEGMENTS",
        ]
        lines.reserveCapacity(lines.count + durations.count * 2 + 1)
        for (index, duration) in durations.enumerated() {
            lines.append(String(format: "#EXTINF:%.6f,", duration))
            lines.append("\(id)/seg_\(index).vtt")
        }
        lines.append("#EXT-X-ENDLIST")
        return lines.joined(separator: "\n") + "\n"
    }

    /// `EXT-X-TARGETDURATION` for `durations`: max rounded-to-nearest-second segment duration.
    static func targetDuration(_ durations: [Double]) -> Int {
        max(1, Int(durations.map { $0.rounded() }.max() ?? 1))
    }

    private static func videoAttributes(_ video: AirPlayHLSVideoVariant, includesFrameRate: Bool = true) -> [String] {
        var attributes = ["RESOLUTION=\(video.width)x\(video.height)"]
        if includesFrameRate { attributes.append(String(format: "FRAME-RATE=%.3f", video.frameRate)) }
        attributes += ["VIDEO-RANGE=\(video.videoRange)", "HDCP-LEVEL=NONE"]
        return attributes
    }

    /// A quoted string can't hold a double quote or line break, and the playlist no control characters.
    private static func quoted(_ value: String) -> String {
        let text = value.replacingOccurrences(of: "\"", with: "'")
            .components(separatedBy: CharacterSet.controlCharacters.union(.newlines))
            .filter { !$0.isEmpty }.joined(separator: " ")
        return "\"\(text)\""
    }
}
