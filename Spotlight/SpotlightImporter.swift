import CoreFoundation
import CoreServices
import Foundation
import VidCoreEngine

/// Fills Spotlight attributes from a header-only probe, called by mdworker through the
/// CFPlugIn glue in main.c one file at a time per instance. The probe keeps no state, so
/// concurrent instances are safe. Never decodes or uses the network; deterministic.
@_cdecl("VidCoreSpotlightImport")
func vidCoreSpotlightImport(
    _ attributes: CFMutableDictionary, _ contentTypeUTI: CFString, _ pathToFile: CFString
) -> DarwinBoolean {
    let url = URL(fileURLWithPath: pathToFile as String)
    // Settings' status probe: echo the file's token so the app can find it in the index.
    if contentTypeUTI as String == "uk.tarun.vidcore.spotlight-probe" {
        guard let data = try? Data(contentsOf: url, options: .uncached), data.count <= 128,
              let token = String(data: data, encoding: .utf8), !token.isEmpty
        else { return false }
        (attributes as NSMutableDictionary)[kMDItemTitle as String] = token
        return true
    }
    // Subtitle text costs ~1 s for a long film on a cold SSD (Matroska only; Cues must
    // locate the blocks or tracks are skipped).
    guard let probe = try? MediaMetadataProbe.probe(url: url, subtitleText: .init()) else { return false }
    let values = SpotlightAttributes.make(probe)
    let dictionary = attributes as NSMutableDictionary
    for (key, value) in values { dictionary[key] = value }
    return true
}

enum SpotlightAttributes {
    static func make(_ probe: MediaMetadataProbe) -> [String: Any] {
        var values: [String: Any] = [:]
        if probe.duration > 0 { values[kMDItemDurationSeconds as String] = probe.duration }
        if probe.width > 0, probe.height > 0 {
            values[kMDItemPixelWidth as String] = probe.width
            values[kMDItemPixelHeight as String] = probe.height
        }
        if probe.videoBitRate > 0 { values[kMDItemVideoBitRate as String] = probe.videoBitRate / 1000 }
        if probe.audioBitRate > 0 { values[kMDItemAudioBitRate as String] = probe.audioBitRate / 1000 }
        if probe.totalBitRate > 0 { values[kMDItemTotalBitRate as String] = probe.totalBitRate / 1000 }

        let codecs = probe.videoTracks.map(\.codec) + probe.audioTracks.map(\.codec)
        if !codecs.isEmpty { values[kMDItemCodecs as String] = unique(codecs.map(displayCodec)) }

        let streams = (probe.videoTracks.isEmpty ? [] : ["Video"]) + (probe.audioTracks.isEmpty ? [] : ["Sound"])
        if !streams.isEmpty { values[kMDItemMediaTypes as String] = streams }

        let languages = probe.audioTracks.compactMap(\.language) + probe.subtitleTracks.compactMap(\.language)
        let knownLanguages = unique(languages.filter { !$0.isEmpty && $0 != "und" })
        if !knownLanguages.isEmpty { values[kMDItemLanguages as String] = knownLanguages }

        if let audio = probe.audioTracks.first(where: \.isDefault) ?? probe.audioTracks.first {
            if audio.channels > 0 { values[kMDItemAudioChannelCount as String] = audio.channels }
            if audio.sampleRate > 0 { values[kMDItemAudioSampleRate as String] = audio.sampleRate }
        }

        addTags(probe.tags, to: &values)

        // Track and chapter titles are searchable text, not a title for the whole file.
        let trackTitles = probe.videoTracks.compactMap(\.title) + probe.audioTracks.compactMap(\.title)
            + probe.subtitleTracks.compactMap(\.title)
        let titles = unique((trackTitles + probe.chapterTitles).filter { !$0.isEmpty })
        let text = (titles + [probe.subtitleText].compactMap { $0 }).joined(separator: "\n")
        if !text.isEmpty { values[kMDItemTextContent as String] = text }

        // Custom attributes, declared in schema.xml.
        if let range = probe.dynamicRange { values["uk_tarun_vidcore_dynamicRange"] = range }
        if let profile = probe.dolbyVisionProfile { values["uk_tarun_vidcore_dolbyVisionProfile"] = profile }
        if probe.frameRate > 0 { values["uk_tarun_vidcore_frameRate"] = (probe.frameRate * 1000).rounded() / 1000 }
        if probe.bitsPerComponent > 0 { values["uk_tarun_vidcore_bitDepth"] = probe.bitsPerComponent }
        if !probe.audioTracks.isEmpty { values["uk_tarun_vidcore_audioTrackCount"] = probe.audioTracks.count }
        if !probe.subtitleTracks.isEmpty {
            values["uk_tarun_vidcore_subtitleTrackCount"] = probe.subtitleTracks.count
            values["uk_tarun_vidcore_subtitleCodecs"] = unique(probe.subtitleTracks.map(\.codec))
        }
        if !probe.chapterTitles.isEmpty { values["uk_tarun_vidcore_chapterCount"] = probe.chapterTitles.count }
        return values
    }

    /// Container tags: Matroska names (DIRECTOR, DATE_RELEASED…) and libavformat's
    /// lower-case MP4/AVI keys, both upper-cased by the demuxers.
    static func addTags(_ tags: [String: String], to values: inout [String: Any]) {
        func first(_ names: String...) -> String? {
            names.lazy.compactMap { tags[$0]?.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty }
        }
        func list(_ names: String...) -> [String] {
            unique(names.compactMap { tags[$0] }.flatMap { $0.split(whereSeparator: { $0 == ";" || $0 == "," || $0 == "/" }) }
                .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
        }
        if let title = first("TITLE") { values[kMDItemTitle as String] = title }
        if let director = first("DIRECTOR") { values[kMDItemDirector as String] = director }
        if let producer = first("PRODUCER") { values[kMDItemProducer as String] = producer }
        if let copyright = first("COPYRIGHT") { values[kMDItemCopyright as String] = copyright }
        if let description = first("SUMMARY", "SYNOPSIS", "DESCRIPTION", "COMMENT") {
            values[kMDItemDescription as String] = description
        }
        let performers = list("ACTOR", "PERFORMER", "ARTIST")
        if !performers.isEmpty { values[kMDItemPerformers as String] = performers }
        let genres = list("GENRE")
        if !genres.isEmpty { values[kMDItemGenre as String] = genres.joined(separator: ", ") }
        // Plain DATE with a time of day is the mux time some tools write, not a release date.
        let plainDate = first("DATE").flatMap { $0.contains(":") ? nil : $0 }
        if let date = first("DATE_RELEASED", "DATE_RECORDED") ?? plainDate ?? first("YEAR"), let year = Int(date.prefix(4)),
           (1800...3000).contains(year)
        {
            values[kMDItemRecordingYear as String] = year
            // DATE_* tags are ISO 8601 and may be just a year or a year and month.
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withFullDate]
            if let day = formatter.date(from: String(date.prefix(10))) {
                values[kMDItemRecordingDate as String] = day
            }
        }
    }

    /// The names people search for, from libavcodec's codec names.
    static func displayCodec(_ name: String) -> String {
        switch name.lowercased() {
        case "hevc", "h265": "HEVC"
        case "h264", "avc": "H.264"
        case "av1", "libdav1d": "AV1"
        case "vp9": "VP9"
        case "vp8": "VP8"
        case "mpeg2video": "MPEG-2"
        case "mpeg4": "MPEG-4"
        case "prores": "ProRes"
        case "aac": "AAC"
        case "ac3": "AC-3"
        case "eac3": "E-AC-3"
        case "truehd": "TrueHD"
        case "dts": "DTS"
        case "flac": "FLAC"
        case "opus": "Opus"
        case "vorbis": "Vorbis"
        case "mp3": "MP3"
        default: name
        }
    }

    private static func unique(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { seen.insert($0).inserted }
    }
}
