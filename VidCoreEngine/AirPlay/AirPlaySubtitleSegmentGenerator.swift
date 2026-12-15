// WebVTT segments of one text track: sidecar cues in memory, embedded tracks read per window through the container index.

import Foundation

/// Not Sendable: owned by one `AirPlayHLSRendition`; its demuxer and decoder are used only from that actor.
final class AirPlaySubtitleSegmentGenerator: AirPlaySegmentGenerator {
    enum Failure: LocalizedError {
        case unreadable(Int)

        var errorDescription: String? {
            switch self {
            case .unreadable(let index): "Subtitle stream \(index) can't be read for AirPlay."
            }
        }
    }

    /// How far before a window embedded cues still showing are searched; the index narrows reads so this rarely costs anything.
    private static let lookback = 60.0
    /// Windows whose cues are kept, so playing straight through reads each block once.
    private static let cachedWindows = 8

    private enum Source {
        case cues([AirPlayWebVTT.Cue])
        case embedded(demuxer: any MediaDemuxing, decoder: FFmpegDecoder, streamIndex: Int)
    }

    private let source: Source
    private let origin: Double
    private let delay: Double
    private var windowCues: [Int: [AirPlayWebVTT.Cue]] = [:]
    private var cacheOrder: [Int] = []

    let initSegment: Data? = nil
    let generatesOnDemand = true
    private(set) var seekCount = 0

    /// `origin` is the source time where the media timeline starts.
    init(track: AirPlaySubtitleTrack, sourceURL: URL, origin: Double) throws {
        self.origin = origin
        self.delay = track.delay
        if let cues = track.cues {
            source = .cues(AirPlayWebVTT.timelineCues(cues, origin: origin, delay: track.delay))
            return
        }
        let streamIndex = track.info.streamIndex
        let demuxer = try NativeMatroskaDemuxing.makeDemuxer(url: sourceURL)
        guard demuxer.selectSubtitleStream(Int32(streamIndex)),
              let config = demuxer.getSubtitleDecoderConfig(forStream: Int32(streamIndex))
        else { throw Failure.unreadable(streamIndex) }
        let decoder = try FFmpegDecoder(demuxerConfig: config)
        source = .embedded(demuxer: demuxer, decoder: decoder, streamIndex: streamIndex)
    }

    func segment(for window: AirPlaySegmentWindow) async throws -> Data {
        // The window is in source time; cues and segment times are on the media timeline.
        let start = window.start - origin
        let end = window.end - origin
        switch source {
        case .cues(let cues):
            return AirPlayWebVTT.segment(cues: cues, start: start, end: end)
        case .embedded(let demuxer, let decoder, _):
            if let cached = windowCues[window.index] {
                return AirPlayWebVTT.segment(cues: cached, start: start, end: end)
            }
            seekCount += 1
            // Cues delayed into the window started up to `delay` earlier in the source.
            let packets = demuxer.subtitlePackets(
                from: window.start - max(0, delay), to: window.end - min(0, delay), lookback: Self.lookback)
            decoder.flushCodecBuffers()
            let cues = packets.compactMap { packet -> SubtitleTextCue? in
                guard let frame = decoder.decodeSubtitlePacket(packet) else { return nil }
                return SubtitleTextCue(packet: packet, frame: frame)
            }
            let timeline = AirPlayWebVTT.timelineCues(cues, origin: origin, delay: delay)
            store(timeline, for: window.index)
            return AirPlayWebVTT.segment(cues: timeline, start: start, end: end)
        }
    }

    private func store(_ cues: [AirPlayWebVTT.Cue], for index: Int) {
        windowCues[index] = cues
        cacheOrder.append(index)
        while cacheOrder.count > Self.cachedWindows {
            windowCues[cacheOrder.removeFirst()] = nil
        }
    }

    func reset() {}

    func stop() {
        windowCues.removeAll()
        cacheOrder.removeAll()
    }
}

extension SubtitleTextCue {
    /// Text of a decoded packet timed from its elapsed time; nil for a bitmap or empty event.
    init?(packet: FFmpegDemuxerPacket, frame: FFmpegSubtitleFrame) {
        guard let text = frame.text, !text.isEmpty else { return nil }
        let start = packet.presentationTime
        guard start.isFinite else { return nil }
        let duration = frame.endTime > frame.startTime ? frame.endTime - frame.startTime : nil
        self.init(start: start, end: duration.map { start + $0 }, text: text, isASS: frame.isASS)
    }
}
