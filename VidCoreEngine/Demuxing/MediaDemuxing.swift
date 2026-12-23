import Foundation
import ISOBMFF
import MKV
import os

/// Demuxer surface: FFmpegDemuxer, MKVDemuxer or ISOBMFFDemuxer; MediaDecoder uses it via DemuxerActor.
/// Abort and timeout methods are callable from any thread.
protocol MediaDemuxing: AnyObject, Sendable {
    var discTitles: [DiscTitleDescriptor] { get }
    var selectedTitleID: String? { get }
    var supportsDiscMenu: Bool { get }
    var videoStreamIndex: Int32 { get }
    var timeBaseNum: Int32 { get }
    var timeBaseDen: Int32 { get }
    var didSynthesizeExtradata: Bool { get }

    func streamIndicesByTransportPID() -> [NSNumber: NSNumber]
    func getVideoInfo() -> FFmpegDemuxerVideoInfo?
    func getVideoTracks() -> [FFmpegVideoTrackInfo]
    func getChapters() -> [FFmpegChapterInfo]
    func getFontAttachments() -> [FFmpegFontAttachment]
    func getDecoderConfig() -> [String: Any]?
    func extractCoverImage() -> Data?
    /// Whole-file tags (upper-cased, title as TITLE); may read past headers (Matroska Tags), so ask lazily.
    func getContainerMetadata() -> [String: String]

    func getAudioTracks() -> [FFmpegAudioTrackInfo]?
    func selectAudioStream(_ streamIndex: Int32) -> Bool
    func selectedAudioStreamIndex() -> Int32
    func getAudioDecoderConfig(forStream streamIndex: Int32) -> [String: Any]?

    func getSubtitleTracks() -> [FFmpegSubtitleTrackInfo]?
    func selectSubtitleStream(_ streamIndex: Int32) -> Bool
    func selectSubtitleStream(_ streamIndex: Int32, secondaryStream secondaryIndex: Int32) -> Bool
    func selectedSubtitleStreamIndex() -> Int32
    func getSubtitleDecoderConfig(forStream streamIndex: Int32) -> [String: Any]?

    func readPacket(
        status: UnsafeMutablePointer<FFmpegDemuxReadStatus>, code: UnsafeMutablePointer<Int32>,
        videoOnly: Bool, skipAudio: Bool, audioEndFloor: Double
    ) -> FFmpegDemuxerPacket?
    func seek(to seconds: Double) -> Int32
    func nextKeyframeTime(after seconds: Double) -> Double
    func subtitlePreroll(forTime seconds: Double, lookback: Double) -> [FFmpegDemuxerPacket]
    func subtitlePackets(from start: Double, to end: Double, lookback: Double) -> [FFmpegDemuxerPacket]
    func isSubtitleStreamIndexed(_ streamIndex: Int32) -> Bool
    func audioSeekPreroll() -> Double

    func requestAbortIO()
    func clearAbortIO()
    func setSeekTimeout(_ seconds: Double)
    func close()
}

extension FFmpegDemuxer: MediaDemuxing {}

public struct DemuxerSummary: Sendable, Equatable {
    public static let nativeName = "VidCore Matroska"
    public static let nativeISOBMFFName = "VidCore ISOBMFF"
    public static let libavformatName = "libavformat"

    public let name: String
    /// How seeks are indexed, when the demuxer says (Cues, a Cluster scan or sample table).
    public let index: String?
    /// Why native demuxing was turned down, when it was tried.
    public let fallbackReason: String?
}

public enum NativeMatroskaDemuxing {
    public static let preferenceKey = "NativeMatroskaDemuxing"

    /// On unless disabled; --native-mkv/--no-native-mkv override for A/B runs; read at open.
    static var isEnabled: Bool {
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("--no-native-mkv") { return false }
        if arguments.contains("--native-mkv") { return true }
        return UserDefaults.standard.object(forKey: preferenceKey) as? Bool ?? true
    }

    /// Bytes read from files and payload passed on; ratio is read overhead.
    public static var byteTotals: (read: Int64, payload: Int64) { MKVDemuxByteCounts.current }

    /// MKVDemuxer for Matroska when enabled, else libavformat.
    static func makeDemuxer(url: URL, videoStreamIndex: Int32 = -1, titleID: String? = nil) throws -> any MediaDemuxing {
        try makeDemuxerWithSummary(url: url, videoStreamIndex: videoStreamIndex, titleID: titleID).demuxer
    }

    static func makeDemuxerWithSummary(
        url: URL, videoStreamIndex: Int32 = -1, titleID: String? = nil
    ) throws -> (demuxer: any MediaDemuxing, summary: DemuxerSummary) {
        var fallbackReason: String?
        if titleID == nil, isEnabled, handles(url) {
            do {
                let demuxer = try MKVDemuxer(url: url, videoStreamIndex: videoStreamIndex)
                return (demuxer, DemuxerSummary(name: DemuxerSummary.nativeName, index: demuxer.indexDescription, fallbackReason: nil))
            } catch {
                fallbackReason = MKVDemuxer.describe(error)
                Logger(subsystem: "uk.tarun.vidcore", category: "MKVDemuxer").notice("Native Matroska demuxing unavailable, using libavformat: \(fallbackReason ?? "", privacy: .public)")
            }
        }
        let demuxer = try FFmpegDemuxer(url: url, videoStreamIndex: videoStreamIndex, titleID: titleID)
        return (demuxer, DemuxerSummary(name: DemuxerSummary.libavformatName, index: nil, fallbackReason: fallbackReason))
    }

    /// Local Matroska by extension or EBML DocType (so misnamed/extensionless files match).
    static func handles(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        if ["mkv", "mk3d", "mka", "webm"].contains(url.pathExtension.lowercased()) { return true }
        return hasMatroskaDocType(url)
    }

    static func hasMatroskaDocType(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 64), head.starts(with: [0x1A, 0x45, 0xDF, 0xA3]) else { return false }
        // DocType (0x4282) sits in the EBML header; finding its ID and value is enough here.
        let bytes = [UInt8](head)
        for i in 4..<max(4, bytes.count - 3) where bytes[i] == 0x42 && bytes[i + 1] == 0x82 {
            let length = Int(bytes[i + 2] & 0x7F)
            guard bytes[i + 2] & 0x80 != 0, i + 3 + length <= bytes.count else { return false }
            let docType = String(decoding: bytes[(i + 3)..<(i + 3 + length)], as: UTF8.self)
            return docType == "matroska" || docType == "webm"
        }
        return false
    }
}

public enum NativeISOBMFFDemuxing {
    public static let preferenceKey = "NativeISOBMFFDemuxing"

    /// On unless disabled; --native-iso/--no-native-iso (or --native-isobmff) override for A/B runs; read at open.
    static var isEnabled: Bool {
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("--no-native-iso") || arguments.contains("--no-native-isobmff") { return false }
        if arguments.contains("--native-iso") || arguments.contains("--native-isobmff") { return true }
        return UserDefaults.standard.object(forKey: preferenceKey) as? Bool ?? true
    }

    public static var byteTotals: (read: Int64, payload: Int64) { ISOBMFFDemuxByteCounts.current }

    /// ISOBMFFDemuxer for ISO base media when enabled, else libavformat.
    static func makeDemuxer(url: URL, videoStreamIndex: Int32 = -1, titleID: String? = nil) throws -> any MediaDemuxing {
        try makeDemuxerWithSummary(url: url, videoStreamIndex: videoStreamIndex, titleID: titleID).demuxer
    }

    static func makeDemuxerWithSummary(
        url: URL, videoStreamIndex: Int32 = -1, titleID: String? = nil
    ) throws -> (demuxer: any MediaDemuxing, summary: DemuxerSummary) {
        var fallbackReason: String?
        if titleID == nil, isEnabled, handles(url) {
            do {
                let demuxer = try ISOBMFFDemuxer(url: url, videoStreamIndex: videoStreamIndex)
                return (demuxer, DemuxerSummary(
                    name: DemuxerSummary.nativeISOBMFFName, index: demuxer.indexDescription,
                    fallbackReason: nil))
            } catch {
                fallbackReason = ISOBMFFDemuxer.describe(error)
                Logger(subsystem: "uk.tarun.vidcore", category: "ISOBMFFDemuxer").notice(
                    "Native ISOBMFF demuxing unavailable, using libavformat: \(fallbackReason ?? "", privacy: .public)")
            }
        }
        let demuxer = try FFmpegDemuxer(url: url, videoStreamIndex: videoStreamIndex, titleID: titleID)
        return (demuxer, DemuxerSummary(name: DemuxerSummary.libavformatName, index: nil, fallbackReason: fallbackReason))
    }

    /// Local MP4/MOV files by extension, or by an `ftyp` box for misnamed files and other extensions.
    static func handles(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        let extensions: Set<String> = ["mp4", "m4v", "m4a", "m4b", "mov", "3gp", "3g2", "mp4vc"]
        if extensions.contains(url.pathExtension.lowercased()) { return true }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 12), head.count >= 8 else { return false }
        let bytes = [UInt8](head)
        return bytes[4] == 0x66 && bytes[5] == 0x74 && bytes[6] == 0x79 && bytes[7] == 0x70
    }
}

public enum NativeDemuxing {
    public static var byteTotals: (read: Int64, payload: Int64) {
        let matroska = NativeMatroskaDemuxing.byteTotals
        let iso = NativeISOBMFFDemuxing.byteTotals
        return (read: matroska.read + iso.read, payload: matroska.payload + iso.payload)
    }

    /// Native demuxer when enabled and recognised (Matroska or ISO), else libavformat.
    static func makeDemuxer(url: URL, videoStreamIndex: Int32 = -1, titleID: String? = nil) throws -> any MediaDemuxing {
        try makeDemuxerWithSummary(url: url, videoStreamIndex: videoStreamIndex, titleID: titleID).demuxer
    }

    static func makeDemuxerWithSummary(
        url: URL, videoStreamIndex: Int32 = -1, titleID: String? = nil
    ) throws -> (demuxer: any MediaDemuxing, summary: DemuxerSummary) {
        if titleID == nil {
            if NativeMatroskaDemuxing.isEnabled, NativeMatroskaDemuxing.handles(url) {
                return try NativeMatroskaDemuxing.makeDemuxerWithSummary(
                    url: url, videoStreamIndex: videoStreamIndex, titleID: titleID)
            }
            if NativeISOBMFFDemuxing.isEnabled, NativeISOBMFFDemuxing.handles(url) {
                return try NativeISOBMFFDemuxing.makeDemuxerWithSummary(
                    url: url, videoStreamIndex: videoStreamIndex, titleID: titleID)
            }
        }
        let demuxer = try FFmpegDemuxer(url: url, videoStreamIndex: videoStreamIndex, titleID: titleID)
        return (demuxer, DemuxerSummary(name: DemuxerSummary.libavformatName, index: nil, fallbackReason: nil))
    }
}
