import CoreGraphics
import Foundation

extension MediaPlayer {
    /// Subtitle tracks that can be searched (both text tracks and bitmap PGS/VobSub tracks via Vision OCR).
    public var searchableSubtitleTracks: [SubtitleTrackInfo] {
        subtitleTracks.filter { $0.isBitmap || SubtitlePlainText.isText(codec: $0.codecName) }
    }

    /// Active display delay in seconds for `trackID`, or `0` if it is not currently selected.
    public func subtitleDelay(forTrackID trackID: Int) -> Double {
        let tracks = subtitleTracks
        if tracks.indices.contains(selectedSubtitleTrackIndex), tracks[selectedSubtitleTrackIndex].id == trackID {
            return subtitleDelay
        }
        if tracks.indices.contains(selectedSecondarySubtitleTrackIndex),
           tracks[selectedSecondarySubtitleTrackIndex].id == trackID {
            return secondarySubtitleDelay
        }
        return 0
    }

    /// Extracts all timed plain-text cues for `trackID` (sidecar cues from memory, or embedded tracks off the main actor).
    public func extractSubtitleSearchCues(forTrackID trackID: Int) async throws -> [SubtitleSearchCue] {
        if let external = externalSubtitleTracks.first(where: { $0.metadata.id == trackID }) {
            let sorted = external.textCues.sorted { $0.start < $1.start }
            var cues: [SubtitleSearchCue] = []
            cues.reserveCapacity(sorted.count)
            for cue in sorted {
                let text = SubtitlePlainText.plainText(from: cue)
                guard !text.isEmpty else { continue }
                cues.append(SubtitleSearchCue(
                    id: cues.count,
                    startTime: max(0, cue.start),
                    endTime: cue.end,
                    text: text
                ))
            }
            return cues
        }

        guard let track = subtitleTracks.first(where: { $0.id == trackID }),
              !track.isBitmap,
              SubtitlePlainText.isText(codec: track.codecName),
              let url = sourceURL else {
            return []
        }

        let streamIndex = track.streamIndex
        let titleID = decoder?.selectedTitleID
        return try await Self.extractEmbeddedSearchCues(
            url: url,
            streamIndex: streamIndex,
            titleID: titleID
        )
    }

    // MARK: - Bitmap OCR

    public func cachedOCRSubtitleCues(forTrackID trackID: Int) -> [SubtitleSearchCue]? {
        guard let key = ocrCacheKey(forTrackID: trackID, accuracy: .current) else { return nil }
        return SubtitleOCRCache.load(key: key)
    }

    public func subtitleOCRReadCost(forTrackID trackID: Int) async -> SubtitleOCRReadCost {
        if externalSubtitleTracks.contains(where: { $0.metadata.id == trackID }) {
            return .fast
        }
        guard let track = subtitleTracks.first(where: { $0.id == trackID }),
              track.isBitmap,
              let url = sourceURL else {
            return .fast
        }
        let values = try? url.resourceValues(forKeys: [.volumeIsLocalKey])
        if values?.volumeIsLocal == false {
            return .slowScan(reason: "This video is on a network volume; scanning subtitles may take a while.")
        }
        if decoder?.selectedTitleID != nil {
            return .slowScan(reason: "Scanning a disc title for bitmap subtitles may take a minute.")
        }
        return await Self.checkEmbeddedBitmapReadCost(url: url, streamIndex: track.streamIndex)
    }

    public func recognizeBitmapSubtitleCues(forTrackID trackID: Int) -> AsyncThrowingStream<SubtitleOCRProgress, Error> {
        let accuracy = SubtitleOCRAccuracy.current
        let cacheKey = ocrCacheKey(forTrackID: trackID, accuracy: accuracy)
        if let cacheKey, let cached = SubtitleOCRCache.load(key: cacheKey) {
            return AsyncThrowingStream { continuation in
                continuation.yield(SubtitleOCRProgress(
                    completed: cached.count, total: cached.count, cues: cached, isFinished: true
                ))
                continuation.finish()
            }
        }

        if let external = externalSubtitleTracks.first(where: { $0.metadata.id == trackID }) {
            let frames = external.frames
            let language = external.metadata.language
            return Self.streamOCRWithCache(
                frames: frames, language: language, accuracy: accuracy, cacheKey: cacheKey)
        }

        guard let track = subtitleTracks.first(where: { $0.id == trackID }),
              track.isBitmap,
              let url = sourceURL else {
            return AsyncThrowingStream { continuation in
                continuation.yield(SubtitleOCRProgress(completed: 0, total: 0, cues: [], isFinished: true))
                continuation.finish()
            }
        }

        let streamIndex = track.streamIndex
        let codecName = track.codecName
        let language = track.language
        let titleID = decoder?.selectedTitleID
        let videoDuration = duration

        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let frames = try await Self.extractEmbeddedBitmapFrames(
                        url: url,
                        streamIndex: streamIndex,
                        codecName: codecName,
                        titleID: titleID,
                        videoDuration: videoDuration
                    )
                    let stream = SubtitleOCR.recognizeStream(
                        frames: frames, language: language, accuracy: accuracy)
                    for try await progress in stream {
                        try Task.checkCancellation()
                        if progress.isFinished, let cacheKey {
                            SubtitleOCRCache.save(progress.cues, forKey: cacheKey)
                        }
                        continuation.yield(progress)
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish(throwing: CancellationError())
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    private func ocrCacheKey(forTrackID trackID: Int, accuracy: SubtitleOCRAccuracy) -> String? {
        if let external = externalSubtitleTracks.first(where: { $0.metadata.id == trackID }),
           let url = external.metadata.sourceURL {
            return SubtitleOCRCache.cacheKey(
                fileURL: url, streamIndex: trackID, codecName: external.metadata.codecName, titleID: nil,
                accuracy: accuracy
            )
        }
        guard let track = subtitleTracks.first(where: { $0.id == trackID }),
              let url = sourceURL else { return nil }
        return SubtitleOCRCache.cacheKey(
            fileURL: url,
            streamIndex: track.streamIndex,
            codecName: track.codecName,
            titleID: decoder?.selectedTitleID,
            accuracy: accuracy
        )
    }

    private static func streamOCRWithCache(
        frames: [SubtitleFrame],
        language: String?,
        accuracy: SubtitleOCRAccuracy,
        cacheKey: String?
    ) -> AsyncThrowingStream<SubtitleOCRProgress, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let stream = SubtitleOCR.recognizeStream(
                        frames: frames, language: language, accuracy: accuracy)
                    for try await progress in stream {
                        try Task.checkCancellation()
                        if progress.isFinished, let cacheKey {
                            SubtitleOCRCache.save(progress.cues, forKey: cacheKey)
                        }
                        continuation.yield(progress)
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish(throwing: CancellationError())
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    @concurrent
    private static func checkEmbeddedBitmapReadCost(url: URL, streamIndex: Int) async -> SubtitleOCRReadCost {
        guard let demuxer = try? NativeDemuxing.makeDemuxer(url: url) else {
            return .slowScan(reason: "This track isn’t indexed; scanning the whole file may take a minute.")
        }
        defer { demuxer.close() }
        if let mkv = demuxer as? MKVDemuxer, mkv.hasCuedSubtitleBlocks(streamIndex: Int32(streamIndex)) {
            return .fast
        }
        return .slowScan(reason: "This track isn’t indexed; scanning the whole file may take a minute.")
    }

    /// Throws rather than returning part of a track, which callers would cache as all of it.
    nonisolated private static func allSubtitlePackets(
        in demuxer: FFmpegDemuxer, streamIndex: Int
    ) throws -> [FFmpegDemuxerPacket] {
        do {
            return try demuxer.allSubtitlePackets(forStream: Int32(streamIndex))
        } catch {
            try Task.checkCancellation()
            throw error
        }
    }

    @concurrent
    static func extractEmbeddedBitmapFrames(
        url: URL,
        streamIndex: Int,
        codecName: String,
        titleID: String?,
        videoDuration: Double
    ) async throws -> [SubtitleFrame] {
        let demuxer = try NativeDemuxing.makeDemuxer(url: url, titleID: titleID)
        defer { demuxer.close() }

        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let packets: [FFmpegDemuxerPacket]
            let config: [String: Any]

            if let mkv = demuxer as? MKVDemuxer,
               let cuedPackets = mkv.cuedBitmapSubtitlePackets(streamIndex: Int32(streamIndex)),
               let mkvConfig = mkv.getSubtitleDecoderConfig(forStream: Int32(streamIndex)) {
                packets = cuedPackets
                config = mkvConfig
            } else {
                let ffmpegDemuxer: FFmpegDemuxer
                if let existing = demuxer as? FFmpegDemuxer {
                    ffmpegDemuxer = existing
                } else {
                    ffmpegDemuxer = try FFmpegDemuxer(url: url, videoStreamIndex: -1, titleID: titleID)
                }
                defer {
                    if ffmpegDemuxer !== demuxer {
                        ffmpegDemuxer.close()
                    }
                }
                guard let ffConfig = ffmpegDemuxer.getSubtitleDecoderConfig(forStream: Int32(streamIndex)) else {
                    return []
                }
                config = ffConfig
                packets = try await withTaskCancellationHandler {
                    try Self.allSubtitlePackets(in: ffmpegDemuxer, streamIndex: streamIndex)
                } onCancel: {
                    if ffmpegDemuxer !== demuxer {
                        ffmpegDemuxer.requestAbortIO()
                    }
                }
            }

            try Task.checkCancellation()
            let decoder = try FFmpegDecoder(demuxerConfig: config)
            var frames: [SubtitleFrame] = []
            frames.reserveCapacity(packets.count)
            for packet in packets {
                if Task.isCancelled { throw CancellationError() }
                guard let decoded = decoder.decodeSubtitlePacket(packet) else { continue }
                let bitmaps = (decoded.bitmaps ?? []).map {
                    SubtitleBitmap(
                        data: $0.data,
                        width: Int($0.width),
                        height: Int($0.height),
                        rect: CGRect(
                            x: $0.normalizedX, y: $0.normalizedY,
                            width: $0.normalizedWidth, height: $0.normalizedHeight
                        )
                    )
                }
                let start = packet.presentationTime.isFinite ? packet.presentationTime : decoded.startTime
                guard start.isFinite else { continue }
                let end: Double? = if decoded.endTime > decoded.startTime {
                    start + (decoded.endTime - decoded.startTime)
                } else {
                    nil
                }
                frames.append(SubtitleFrame(content: .bitmaps(bitmaps), startTime: max(0, start), endTime: end))
            }

            if codecName.lowercased().contains("pgs") {
                return ExternalSubtitles.pgsDisplayIntervals(frames, videoDuration: videoDuration)
            }
            return frames
        } onCancel: {
            demuxer.requestAbortIO()
        }
    }

    @concurrent
    private static func extractEmbeddedSearchCues(
        url: URL,
        streamIndex: Int,
        titleID: String?
    ) async throws -> [SubtitleSearchCue] {
        let demuxer = try NativeDemuxing.makeDemuxer(url: url, titleID: titleID)
        defer { demuxer.close() }

        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            if let mkv = demuxer as? MKVDemuxer,
               let cued = mkv.cuedSubtitleCues(streamIndex: Int32(streamIndex)) {
                return cued
            }

            let ffmpegDemuxer: FFmpegDemuxer
            if let existing = demuxer as? FFmpegDemuxer {
                ffmpegDemuxer = existing
            } else {
                ffmpegDemuxer = try FFmpegDemuxer(url: url, videoStreamIndex: -1, titleID: titleID)
            }
            defer {
                if ffmpegDemuxer !== demuxer {
                    ffmpegDemuxer.close()
                }
            }

            return try await withTaskCancellationHandler {
                try Task.checkCancellation()
                guard let config = ffmpegDemuxer.getSubtitleDecoderConfig(forStream: Int32(streamIndex)) else {
                    return []
                }
                let decoder = try FFmpegDecoder(demuxerConfig: config)
                let packets = try Self.allSubtitlePackets(in: ffmpegDemuxer, streamIndex: streamIndex)
                try Task.checkCancellation()

                var rawCues: [SubtitleTextCue] = []
                rawCues.reserveCapacity(packets.count)
                for packet in packets {
                    if Task.isCancelled { throw CancellationError() }
                    guard let frame = decoder.decodeSubtitlePacket(packet),
                          let cue = SubtitleTextCue(packet: packet, frame: frame) else { continue }
                    rawCues.append(cue)
                }
                rawCues.sort { $0.start < $1.start }

                var cues: [SubtitleSearchCue] = []
                cues.reserveCapacity(rawCues.count)
                for cue in rawCues {
                    let text = SubtitlePlainText.plainText(from: cue)
                    guard !text.isEmpty else { continue }
                    cues.append(SubtitleSearchCue(
                        id: cues.count,
                        startTime: max(0, cue.start),
                        endTime: cue.end,
                        text: text
                    ))
                }
                return cues
            } onCancel: {
                if ffmpegDemuxer !== demuxer {
                    ffmpegDemuxer.requestAbortIO()
                }
            }
        } onCancel: {
            demuxer.requestAbortIO()
        }
    }
}
