import Foundation

struct ExternalSubtitleTrack: Sendable {
    let metadata: SubtitleTrackInfo
    let renderer: LibASSRenderer?
    let frames: [SubtitleFrame]
    /// A text track's cues as text, for AirPlay's WebVTT renditions.
    let textCues: [SubtitleTextCue]
    private let latestEndTimes: [Double]

    init(metadata: SubtitleTrackInfo, renderer: LibASSRenderer?, frames: [SubtitleFrame], textCues: [SubtitleTextCue] = []) {
        self.metadata = metadata
        self.textCues = textCues
        self.renderer = renderer
        self.frames = frames.sorted { $0.startTime < $1.startTime }
        var latestEnd = -Double.infinity
        self.latestEndTimes = self.frames.map {
            latestEnd = max(latestEnd, $0.endTime ?? .infinity)
            return latestEnd
        }
    }

    func frame(at time: Double) -> SubtitleFrame? {
        var first = 0
        var end = frames.count
        while first < end {
            let middle = first + (end - first) / 2
            if frames[middle].startTime <= time {
                first = middle + 1
            } else {
                end = middle
            }
        }
        while first > 0 {
            first -= 1
            guard latestEndTimes[first] > time else { break }
            let frame = frames[first]
            if frame.endTime.map({ time < $0 }) ?? true { return frame }
        }
        return nil
    }
}

public enum ExternalSubtitles {
    public static let extensions = ["srt", "ass", "ssa", "vtt", "idx", "sub", "sup"]

    struct File: Sendable {
        let url: URL
        let companion: URL?
        var relatedTo: URL?
    }

    enum LoadingError: LocalizedError {
        case noTracks(URL)

        var errorDescription: String? {
            switch self {
            case .noTracks(let url):
                "No supported subtitle tracks were found in “\(url.lastPathComponent)”."
            }
        }
    }

    static func discover(for video: URL, in directory: URL, tryRelatedFiles: Bool) -> [File] {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
        else { return tryRelatedFiles ? relatedFiles(for: video) : [] }

        let videoStem = video.deletingPathExtension().standardizedFileURL
        let stem = videoStem.lastPathComponent.lowercased()
        let subtitles = entries.filter { url in
            let name = url.deletingPathExtension().lastPathComponent.lowercased()
            return (name == stem || name.hasPrefix(stem + "."))
                && extensions.contains(url.pathExtension.lowercased())
                && (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != true
        }.sorted {
            let firstIsExact = $0.deletingPathExtension().lastPathComponent.lowercased() == stem
            let secondIsExact = $1.deletingPathExtension().lastPathComponent.lowercased() == stem
            if firstIsExact != secondIsExact { return firstIsExact }
            return $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
        }
        var files = files(from: subtitles)
        if tryRelatedFiles {
            for index in files.indices where files[index].url.deletingPathExtension().standardizedFileURL == videoStem {
                files[index].relatedTo = video
            }
        }
        return files
    }

    /// A sandbox grant for the video alone can cover same-stem files even when the directory cannot be enumerated.
    private static func relatedFiles(for video: URL) -> [File] {
        let base = video.deletingPathExtension()
        return extensions.map { suffix in
            File(url: base.appendingPathExtension(suffix),
                 companion: suffix == "idx" ? base.appendingPathExtension("sub") : nil,
                 relatedTo: video)
        }
    }

    /// VobSub is opened through its index, with the selected data file kept in scope.
    static func files(from urls: [URL]) -> [File] {
        func companion(for url: URL, extension suffix: String) -> URL? {
            let stem = url.deletingPathExtension()
            return urls.first {
                $0.pathExtension.lowercased() == suffix
                    && $0.deletingPathExtension().standardizedFileURL == stem.standardizedFileURL
            }
        }
        return urls.compactMap { url in
            switch url.pathExtension.lowercased() {
            case "idx": File(url: url, companion: companion(for: url, extension: "sub"))
            case "sub" where companion(for: url, extension: "idx") != nil: nil
            default: File(url: url, companion: nil)
            }
        }
    }

    static func load(
        _ file: File, videoInfo: VideoInfo, firstID: Int
    ) async throws -> [ExternalSubtitleTrack] {
        let accessed = [file.url, file.companion].compactMap { $0 }.filter {
            $0.startAccessingSecurityScopedResource()
        }
        defer { for url in accessed { url.stopAccessingSecurityScopedResource() } }

        let demuxer = try openDemuxer(for: file, frameRate: videoInfo.frameRate)
        let actor = DemuxerActor(demuxer: demuxer)
        let tracks = demuxer.getSubtitleTracks() ?? []
        var decoders: [Int: SubtitleTrackDecoder] = [:]
        var loaded: [(SubtitleTrackInfo, SubtitleTrackDecoder)] = []
        var fileStreamIndex: [Int: Int] = [:]
        for track in tracks {
            guard let config = demuxer.getSubtitleDecoderConfig(forStream: track.streamIndex) else { continue }
            let filename = file.url.lastPathComponent
            let label = track.title ?? track.language?.uppercased() ?? "Track \(loaded.count + 1)"
            let info = SubtitleTrackInfo(
                streamIndex: firstID - loaded.count, language: track.language,
                title: tracks.count == 1 ? filename : "\(filename) (\(label))",
                codecName: track.codecName, isBitmap: track.isBitmap, isForced: track.isForced,
                isHearingImpaired: track.isHearingImpaired, sourceURL: file.url)
            if let decoder = try? SubtitleTrackDecoder(
                track: info, config: DecoderConfiguration(config), videoInfo: videoInfo, renderStyledText: true)
            {
                decoders[Int(track.streamIndex)] = decoder
                fileStreamIndex[info.id] = Int(track.streamIndex)
                loaded.append((info, decoder))
            }
        }
        guard !loaded.isEmpty else { throw LoadingError.noTracks(file.url) }

        var frames: [Int: [SubtitleFrame]] = [:]
        var textCues: [Int: [SubtitleTextCue]] = [:]
        while let packet = try await actor.demuxNextPacket() {
            guard let decoder = decoders[Int(packet.streamIndex)] else { continue }
            let (frame, text) = await decoder.decodeWithText(packet)
            if let frame, let index = frame.streamIndex {
                frames[index, default: []].append(frame)
            }
            if let text {
                textCues[Int(packet.streamIndex), default: []].append(text)
            }
        }
        return loaded.map { info, decoder in
            let cues = frames[info.id] ?? []
            let timedCues = file.url.pathExtension.lowercased() == "sup"
                ? pgsDisplayIntervals(cues, videoDuration: videoInfo.duration) : cues
            return ExternalSubtitleTrack(
                metadata: info, renderer: decoder.renderer, frames: timedCues,
                textCues: info.isBitmap ? [] : textCues[fileStreamIndex[info.id] ?? -1] ?? [])
        }
    }

    // Each PGS composition replaces the previous one, including empty ones that clear the screen.
    static func pgsDisplayIntervals(
        _ frames: [SubtitleFrame], videoDuration: Double
    ) -> [SubtitleFrame] {
        let frames = frames.sorted { $0.startTime < $1.startTime }
        return frames.indices.compactMap { index in
            let frame = frames[index]
            guard case .bitmaps(let bitmaps) = frame.content, !bitmaps.isEmpty else { return nil }
            let end = index + 1 < frames.count
                ? frames[index + 1].startTime : (videoDuration > 0 ? videoDuration : .infinity)
            return SubtitleFrame(
                content: frame.content, startTime: frame.startTime,
                endTime: end > frame.startTime ? end : frame.startTime, streamIndex: frame.streamIndex)
        }
    }

    private static func openDemuxer(for file: File, frameRate: Double) throws -> FFmpegDemuxer {
        func open(_ url: URL, companion: URL?) throws -> FFmpegDemuxer {
            guard let video = file.relatedTo, let companion else {
                return try FFmpegDemuxer(subtitleFileURL: url, frameRate: frameRate, companion: companion)
            }
            return try withRelatedAccess(to: companion, video: video) { companion in
                try FFmpegDemuxer(subtitleFileURL: url, frameRate: frameRate, companion: companion)
            }
        }
        guard let video = file.relatedTo else {
            return try open(file.url, companion: file.companion)
        }
        return try withRelatedAccess(to: file.url, video: video) { url in
            try open(url, companion: file.companion)
        }
    }

    /// Coordinate access to a declared related item when only the media file was opened.
    public static func withRelatedAccess<T>(
        to url: URL, video: URL, read: (URL) throws -> T
    ) throws -> T {
        if FileManager.default.isReadableFile(atPath: url.path) {
            return try read(url)
        }
        let presenter = SidecarFilePresenter(url: url, video: video)
        NSFileCoordinator.addFilePresenter(presenter)
        defer { NSFileCoordinator.removeFilePresenter(presenter) }

        let coordinator = NSFileCoordinator(filePresenter: presenter)
        var error: NSError?
        var result: Result<T, Error>?
        coordinator.coordinate(readingItemAt: url, options: [.withoutChanges], error: &error) { url in
            result = Result { try read(url) }
        }
        if let result { return try result.get() }
        if let error { throw error }
        throw LoadingError.noTracks(url)
    }
}

private final class SidecarFilePresenter: NSObject, NSFilePresenter {
    let presentedItemURL: URL?
    #if os(macOS)
    let primaryPresentedItemURL: URL?
    #endif
    let presentedItemOperationQueue = OperationQueue()

    init(url: URL, video: URL) {
        presentedItemURL = url
        #if os(macOS)
        primaryPresentedItemURL = video
        #endif
    }
}
