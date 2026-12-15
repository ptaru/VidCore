import Foundation
import MKV
import os

/// Demuxer surface for playback: `FFmpegDemuxer` for everything, `MKVDemuxer` for Matroska
/// when native demuxing is on. `MediaDecoder` reads metadata in setup then uses it only via
/// `DemuxerActor`; abort and timeout methods may be called from any thread.
protocol MediaDemuxing: AnyObject, Sendable {
    var discTitles: [DiscPlaylist] { get }
    var selectedPlaylistID: String? { get }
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
    /// Whole-file tags keyed by upper-cased name, with the container title as `TITLE`.
    /// May read past headers (Matroska Tags often follow Clusters), so ask only when needed.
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

/// Which demuxer opened a file, for the debug overlay and `--stats-json`.
public struct DemuxerSummary: Sendable, Equatable {
    public static let nativeName = "VidCore Matroska"
    public static let libavformatName = "libavformat"

    public let name: String
    /// How seeks are indexed, when the demuxer says (Cues, or a Cluster scan).
    public let index: String?
    /// Why native demuxing was turned down, when it was tried.
    public let fallbackReason: String?
}

public enum NativeMatroskaDemuxing {
    /// The Settings toggle's key. On by default.
    public static let preferenceKey = "NativeMatroskaDemuxing"

    /// On unless the setting is off; `--native-mkv`/`--no-native-mkv` override for A/B runs;
    /// read when a file opens.
    static var isEnabled: Bool {
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("--no-native-mkv") { return false }
        if arguments.contains("--native-mkv") { return true }
        return UserDefaults.standard.object(forKey: preferenceKey) as? Bool ?? true
    }

    /// Bytes the native demuxer read from files in this process and payload passed on; their
    /// ratio is its read overhead.
    public static var byteTotals: (read: Int64, payload: Int64) { MKVDemuxByteCounts.current }

    /// A demuxer for `url`: `MKVDemuxer` for Matroska when native demuxing is on, falling back
    /// to libavformat for anything else.
    static func makeDemuxer(url: URL, videoStreamIndex: Int32 = -1, playlistID: String? = nil) throws -> any MediaDemuxing {
        try makeDemuxerWithSummary(url: url, videoStreamIndex: videoStreamIndex, playlistID: playlistID).demuxer
    }

    /// `makeDemuxer`, with which demuxer was chosen and why, for diagnostics.
    static func makeDemuxerWithSummary(
        url: URL, videoStreamIndex: Int32 = -1, playlistID: String? = nil
    ) throws -> (demuxer: any MediaDemuxing, summary: DemuxerSummary) {
        var fallbackReason: String?
        if playlistID == nil, isEnabled, handles(url) {
            do {
                let demuxer = try MKVDemuxer(url: url, videoStreamIndex: videoStreamIndex)
                return (demuxer, DemuxerSummary(name: DemuxerSummary.nativeName, index: demuxer.indexDescription, fallbackReason: nil))
            } catch {
                fallbackReason = MKVDemuxer.describe(error)
                Logger(subsystem: "uk.tarun.vidcore", category: "MKVDemuxer").notice("Native Matroska demuxing unavailable, using libavformat: \(fallbackReason ?? "", privacy: .public)")
            }
        }
        let demuxer = try FFmpegDemuxer(url: url, videoStreamIndex: videoStreamIndex, playlistID: playlistID)
        return (demuxer, DemuxerSummary(name: DemuxerSummary.libavformatName, index: nil, fallbackReason: fallbackReason))
    }

    /// Local Matroska files by extension or EBML header DocType, so misnamed files and other
    /// extensions (`.mks`, none) are recognised too.
    static func handles(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        if ["mkv", "mk3d", "mka", "webm"].contains(url.pathExtension.lowercased()) { return true }
        return hasMatroskaDocType(url)
    }

    /// Reads the first bytes for the EBML magic and a `matroska` or `webm` DocType.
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
