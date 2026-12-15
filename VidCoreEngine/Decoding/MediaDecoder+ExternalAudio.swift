// Audio from a separate file (alternate mix, dub, commentary) played in place of container
// audio. Packets are offset onto the video timeline and fed to the same pipeline, so seeks
// and rate changes follow the video.

import Foundation

actor ExternalAudioSource {
    /// Keeps external stream configs apart from container streams so renderers see a source change.
    static let streamIndexBase = 100_000

    nonisolated let url: URL
    nonisolated let streamIndex: Int
    nonisolated let config: DecoderConfiguration
    private let demuxer: DemuxerActor
    private var isFinished = false

    struct Track: Sendable {
        let streamIndex: Int
        let language: String?
        let title: String?
        let codecName: String
        let sampleRate: Int
        let channels: Int
    }

    static func audioTracks(in url: URL) throws -> [Track] {
        let demuxer = try NativeMatroskaDemuxing.makeDemuxer(url: url)
        defer { demuxer.close() }
        return (demuxer.getAudioTracks() ?? []).map {
            Track(
                streamIndex: Int($0.streamIndex), language: $0.language, title: $0.title,
                codecName: $0.codecName, sampleRate: Int($0.sampleRate), channels: Int($0.channels))
        }
    }

    init(url: URL, streamIndex: Int) throws {
        let demuxer = try NativeMatroskaDemuxing.makeDemuxer(url: url)
        guard demuxer.selectAudioStream(Int32(streamIndex)),
            var config = demuxer.getAudioDecoderConfig(forStream: Int32(streamIndex))
        else {
            demuxer.close()
            throw NSError(
                domain: "ExternalAudioSource", code: -1,
                userInfo: [NSLocalizedDescriptionKey: "The file has no playable audio stream."])
        }
        config["audioStreamIndex"] = NSNumber(value: Self.streamIndexBase + streamIndex)
        // Only this stream is wanted from the file.
        _ = demuxer.selectSubtitleStream(-1)
        self.url = url
        self.streamIndex = streamIndex
        self.config = DecoderConfiguration(config)
        self.demuxer = DemuxerActor(demuxer: demuxer)
    }

    /// Seeks to `fileTime` (less decoder preroll); outside the file leaves it at start or end.
    func seek(to fileTime: Double) async throws {
        isFinished = false
        let preroll = await demuxer.audioSeekPreroll()
        do {
            try await demuxer.seek(to: max(0, fileTime - preroll))
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Past the end of the file there is nothing left to play.
            isFinished = true
        }
    }

    /// Reads up to `maxCount` packets shifted by `offset` seconds; packets at/after `end`
    /// finish the stream. Empty means the end.
    func nextPackets(maxCount: Int, offset: Double, end: Double) async throws -> [FFmpegDemuxerPacket] {
        var batch: [FFmpegDemuxerPacket] = []
        while !isFinished, batch.count < maxCount {
            guard let packet = try await demuxer.demuxNextPacket() else {
                isFinished = true
                break
            }
            guard packet.isAudio, Int(packet.streamIndex) == streamIndex else { continue }
            if packet.presentationTime.isFinite {
                packet.presentationTime += offset
                if packet.presentationTime >= end {
                    isFinished = true
                    break
                }
            }
            batch.append(packet)
        }
        return batch
    }

    func close() async {
        await demuxer.close()
    }
}

extension MediaDecoder {
    var usesExternalAudio: Bool {
        withLock { externalAudio != nil }
    }

    /// Plays `source` in place of the container's audio. The caller seeks afterwards to align it.
    func useExternalAudio(_ source: ExternalAudioSource, offset: Double) async -> Bool {
        guard !checkIsClosed() else { return false }
        let configuration = source.config
        let config = configuration.values
        if let decoderActor {
            guard await decoderActor.switchAudioStream(configuration) else { return false }
        } else {
            guard let decoder = try? FFmpegDecoder(demuxerConfig: config) else { return false }
            decoderActor = DecoderActor(decoder: decoder)
        }
        guard await demuxerActor.selectAudioStream(-1) else { return false }
        let passthrough = Self.makeAudioPassthrough(config: config)
        let previous = withLock { () -> ExternalAudioSource? in
            defer {
                externalAudio = source
                externalAudioOffset = offset
                audioPassthrough = passthrough
                audioStreamConfig = config
            }
            return externalAudio
        }
        if previous !== source { await previous?.close() }
        return true
    }

    /// Changes the external audio's sync offset. The caller seeks afterwards to apply it.
    func setExternalAudioOffset(_ offset: Double) {
        performUnderLock { externalAudioOffset = offset }
    }

    func seekExternalAudio(to time: Double) async throws {
        guard let (source, offset) = withLock({ externalAudio.map { ($0, externalAudioOffset) } })
        else { return }
        try await source.seek(to: time - offset)
    }

    /// An empty result means the end of the audio, or a closed or seeking decoder.
    func demuxExternalAudioPackets(maxCount: Int = 32) async throws -> [FFmpegDemuxerPacket] {
        try Task.checkCancellation()
        guard let (source, offset) = withLock({
            isClosed || isSeeking ? nil : externalAudio.map { ($0, externalAudioOffset) }
        }) else { return [] }
        // Audio longer than the video stops with it.
        let end = videoInfo.width > 0 && videoInfo.duration > 0 ? videoInfo.duration : .infinity
        return try await source.nextPackets(maxCount: maxCount, offset: offset, end: end)
    }
}
