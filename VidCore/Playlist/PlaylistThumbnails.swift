import CoreGraphics
import ImageIO
import SwiftUI
import VidCoreEngine

/// Picture from 10% into item, decoded in-app so every format works.
struct PlaylistThumbnail: View {
    let url: URL
    var playlist: Playlist? = nil
    var itemID: Playlist.Item.ID?
    @State private var image: CGImage?

    var body: some View {
        ZStack {
            Rectangle().fill(.black.opacity(0.4))
            if let image {
                Image(decorative: image, scale: 2)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .transition(.opacity)
            } else {
                Image(systemName: PlaylistLoader.kind(of: url) == .audio ? "music.note" : "film")
                    .foregroundStyle(.tertiary)
            }
        }
        .animation(.easeOut(duration: 0.2), value: image != nil)
        .task(id: url) {
            let result = await PlaylistThumbnails.shared.thumbnail(for: url)
            guard !Task.isCancelled else { return }
            image = result.image
            if let playlist, let itemID, let item = playlist.itemByID(itemID) {
                playlist.update(itemID, duration: item.duration == nil ? result.duration : nil, badges: result.badges)
            }
        }
    }
}

/// Serial thumbnail queue so long lists don't compete with playback.
@MainActor
final class PlaylistThumbnails {
    struct Result: Sendable {
        var image: CGImage?
        var duration: Double?
        var badges: [String] = []
    }

    static let shared = PlaylistThumbnails()
    private final class Entry {
        let result: Result
        init(_ result: Result) { self.result = result }
    }

    private let cache = NSCache<NSURL, Entry>()
    private var queue: Task<Void, Never>?

    private init() {
        cache.totalCostLimit = 32 * 1024 * 1024
        cache.countLimit = 512
    }

    func thumbnail(for url: URL) async -> Result {
        if let cached = cache.object(forKey: url as NSURL) { return cached.result }
        let previous = queue
        let task = Task<Result, Never> {
            await previous?.value
            guard !Task.isCancelled else { return Result() }
            if let cached = cache.object(forKey: url as NSURL) { return cached.result }
            let result = await Self.make(url)
            if !Task.isCancelled, let image = result.image {
                cache.setObject(Entry(result), forKey: url as NSURL, cost: image.bytesPerRow * image.height)
            }
            return result
        }
        queue = Task { _ = await task.value }
        return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    /// FFmpeg transfer characteristics: SMPTE ST 2084 (PQ) and ARIB STD-B67 (HLG).
    private nonisolated static let transferPQ = 16, transferHLG = 18

    nonisolated static func badges(for info: VideoInfo) -> [String] {
        var badges: [String] = []
        if max(info.width, info.height) >= 3200 || min(info.width, info.height) >= 2000 { badges.append("4K") }
        if info.isDolbyVision {
            badges.append("Dolby Vision")
        } else if info.colorTransfer == transferPQ {
            badges.append("HDR10")
        } else if info.colorTransfer == transferHLG {
            badges.append("HLG")
        } else if info.isHDR {
            badges.append("HDR")
        }
        if info.audioTracks.contains(where: \.hasJointObjectCoding) { badges.append("Atmos") }
        return badges
    }

    @concurrent private nonisolated static func make(_ url: URL) async -> Result {
        switch PlaylistLoader.kind(of: url) {
        case .video: break
        case .audio: return await albumArt(url)
        default: return Result()
        }
        var result = Result()
        await TimelineThumbnails.withThumbnailDecoder(url: url, streamIndex: -1, titleID: nil) { decoder, capture in
            let info = decoder.videoInfo
            result.badges = Self.badges(for: info)
            let duration = info.duration
            result.duration = duration.isFinite && duration > 0 ? duration : nil
            let time = result.duration.map { min($0 * 0.1, 300) } ?? 10
            if let frame = await TimelineThumbnails.thumbnailFrame(decoder, at: time) {
                result.image = capture(frame)
            }
        }
        return result
    }
}

extension PlaylistThumbnails {
    /// Embedded cover art/duration for audio; no video decoded.
    @concurrent nonisolated static func albumArt(_ url: URL) async -> Result {
        let hasSecurityScope = url.startAccessingSecurityScopedResource()
        defer { if hasSecurityScope { url.stopAccessingSecurityScopedResource() } }
        guard !Task.isCancelled, let decoder = try? MediaDecoder(url: url, videoStreamIndex: -1, titleID: nil)
        else { return Result() }
        defer { decoder.close() }
        var result = Result()
        let duration = decoder.videoInfo.duration
        result.duration = duration.isFinite && duration > 0 ? duration : nil
        result.badges = badges(for: decoder.videoInfo)
        guard let data = await decoder.extractCoverImage(), !Task.isCancelled,
              let source = CGImageSourceCreateWithData(data as CFData, nil) else { return result }
        result.image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 256
        ] as CFDictionary)
        return result
    }
}

enum PlaylistFormat {
    /// Durations come from playlist files and saved state; keeps the integer conversion in range.
    private static func bounded(_ seconds: Double) -> Double { seconds.isFinite ? min(max(seconds, 0), 1e9) : 0 }

    /// `43:12` or `1:02:05`.
    static func time(_ seconds: Double) -> String {
        let total = Int(bounded(seconds).rounded())
        let hours = total / 3600, minutes = total / 60 % 60, secs = total % 60
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, secs) : String(format: "%d:%02d", minutes, secs)
    }

    /// `4 h 31 min`.
    static func duration(_ seconds: Double) -> String {
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = seconds >= 3600 ? [.hour, .minute] : [.minute]
        formatter.unitsStyle = .short
        return formatter.string(from: max(bounded(seconds), 60)) ?? ""
    }
}

struct PlaylistBadges: View {
    let badges: [String]

    var body: some View {
        HStack(spacing: 4) {
            ForEach(badges, id: \.self) { badge in
                Text(badge)
                    .font(.system(size: 9, weight: .semibold))
                    .padding(.horizontal, 3)
                    .padding(.vertical, 1)
                    .overlay(RoundedRectangle(cornerRadius: 3).stroke(.secondary.opacity(0.6), lineWidth: 0.5))
                    .fixedSize()
            }
        }
    }
}
