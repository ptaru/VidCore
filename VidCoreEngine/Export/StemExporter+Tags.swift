@preconcurrency import AVFoundation
import CoreMedia
import Foundation
import ImageIO
import UniformTypeIdentifiers

extension StemExporter {
    /// Source song tags/artwork as iTunes metadata, titled "Song (Instrumental)" to distinguish parts.
    static func metadata(of source: URL, part: Part) async throws -> [AVMetadataItem] {
        // Without a video stream the decoder reads the container's tags and leaves the cover alone.
        let decoder = try MediaDecoder(url: source, videoStreamIndex: -1, hardware: nil)
        defer { decoder.close() }
        return metadata(tags: decoder.audioTags, cover: await decoder.extractCoverImage(), part: part)
    }

    static func metadata(tags: [String: String], cover: Data?, part: Part) -> [AVMetadataItem] {
        func tag(_ key: String) -> String? {
            guard let value = tags[key]?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
            return value
        }
        var items: [AVMetadataItem] = []
        func add(_ identifier: AVMetadataIdentifier, _ value: (any NSCopying & NSObjectProtocol)?, _ type: CFString) {
            guard let value else { return }
            let item = AVMutableMetadataItem()
            item.identifier = identifier
            item.value = value
            item.dataType = type as String
            item.extendedLanguageTag = "und"
            items.append(item)
        }
        let text = kCMMetadataBaseDataType_UTF8, raw = kCMMetadataBaseDataType_RawData
        add(.iTunesMetadataSongName, tag("TITLE").map { "\($0) (\(part.title))" as NSString }, text)
        for (key, identifier) in [
            ("ARTIST", AVMetadataIdentifier.iTunesMetadataArtist), ("ALBUM", .iTunesMetadataAlbum),
            ("ALBUM_ARTIST", .iTunesMetadataAlbumArtist), ("GENRE", .iTunesMetadataUserGenre),
            ("COMPOSER", .iTunesMetadataComposer), ("DATE", .iTunesMetadataReleaseDate),
            ("COPYRIGHT", .iTunesMetadataCopyright), ("COMMENT", .iTunesMetadataUserComment),
        ] {
            add(identifier, tag(key).map { $0 as NSString }, text)
        }
        let lyrics = ["LYRICS", "UNSYNCEDLYRICS"] + tags.keys.filter { $0.hasPrefix("LYRICS-") }.sorted()
        add(.iTunesMetadataLyrics, lyrics.lazy.compactMap(tag).first.map { $0 as NSString }, text)
        add(.iTunesMetadataTrackNumber, tag("TRACK").flatMap { position($0, padding: 2) }, raw)
        add(.iTunesMetadataDiscNumber, tag("DISC").flatMap { position($0, padding: 0) }, raw)
        if let (data, isPNG) = cover.flatMap(artwork) {
            add(.iTunesMetadataCoverArt, data as NSData, isPNG ? kCMMetadataBaseDataType_PNG : kCMMetadataBaseDataType_JPEG)
        }
        return items
    }

    /// "3/12" or "3" as the big-endian number and total that `trkn` and `disk` atoms hold.
    static func position(_ text: String, padding: Int) -> NSData? {
        let parts = text.split(separator: "/", maxSplits: 1).map { UInt16($0.trimmingCharacters(in: .whitespaces)) }
        guard let first = parts.first, let number = first, number > 0 else { return nil }
        let total = parts.count > 1 ? parts[1] ?? 0 : 0
        let bytes = [0, 0, UInt8(number >> 8), UInt8(number & 0xFF), UInt8(total >> 8), UInt8(total & 0xFF)]
        return Data(bytes + [UInt8](repeating: 0, count: padding)) as NSData
    }

    /// JPEG and PNG covers as they are; anything else (WebP, HEIC…) as JPEG, which is all the tag allows.
    private static func artwork(_ data: Data) -> (Data, isPNG: Bool)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
            let type = CGImageSourceGetType(source) as String? else { return nil }
        if type == UTType.jpeg.identifier { return (data, false) }
        if type == UTType.png.identifier { return (data, true) }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImageFromSource(
            destination, source, 0, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? (output as Data, false) : nil
    }

    /// Copies the audio of `url` unchanged into `output` with `metadata`.
    static func write(_ metadata: [AVMetadataItem], copying url: URL, to output: URL) async throws {
        guard let session = AVAssetExportSession(asset: AVURLAsset(url: url), presetName: AVAssetExportPresetPassthrough)
        else { throw CocoaError(.fileWriteUnknown) }
        session.metadata = metadata
        if #available(macOS 15, iOS 18, *) {
            try await session.export(to: output, as: .m4a)
        } else {
            session.outputURL = output
            session.outputFileType = .m4a
            await session.export()
            guard session.status == .completed else { throw session.error ?? CocoaError(.fileWriteUnknown) }
        }
    }
}
