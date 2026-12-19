// Stream-copy HLS segments: source video, keyframes or audio remuxed into fragmented MP4, one rendition per generator.

import Foundation

/// Builds one fragmented MP4 segment per window for one rendition.
/// Not Sendable: created by one `AirPlayHLSRendition` and used only from that actor.
protocol AirPlaySegmentGenerator: AnyObject {
    /// Init segment once known: built up front, or by the first segment.
    var initSegment: Data? { get }
    /// True when requests are served on arrival; false when the sequential generation loop with lookahead serves them.
    var generatesOnDemand: Bool { get }
    var seekCount: Int { get }
    /// The segment for `window`, continuing from the previous one when it directly follows.
    func segment(for window: AirPlaySegmentWindow) async throws -> Data
    /// Forgets the continuation state after a cancelled or failed segment.
    func reset()
    func stop()
    /// For a video encode, whether it runs on a hardware encoder; nil otherwise.
    var usesHardwareEncoder: Bool? { get }
}

extension AirPlaySegmentGenerator {
    var usesHardwareEncoder: Bool? { nil }
}

/// Not Sendable: owned by one `AirPlayHLSRendition` (see `AirPlaySegmentGenerator`).
final class AirPlayCopySegmentGenerator: AirPlaySegmentGenerator {
    enum Content: Equatable {
        case video(streamIndex: Int)
        /// Only the keyframe that starts each window, for an I-frame playlist.
        case keyframes(streamIndex: Int)
        case audio(streamIndex: Int)
    }

    private let sourceURL: URL
    private let rangeOrigin: Double
    private let content: Content
    /// Dolby Vision Profile 8 is tagged `hvc1`, with Dolby Vision as a supplemental codec.
    private let tagsDolbyVisionAsHEVC: Bool
    private var muxer: FFmpegMuxer?
    private var lastIndex: Int?
    /// Muxer that built the init segment for the first window, reused so that segment needs no second source open.
    private var prepared: (muxer: FFmpegMuxer, index: Int)?
    private(set) var initSegment: Data?
    private(set) var seekCount = 0
    let generatesOnDemand = true

    /// Builds the init segment from `first`, the window playback starts at.
    init(
        content: Content, sourceURL: URL, rangeOrigin: Double, tagsDolbyVisionAsHEVC: Bool,
        first: AirPlaySegmentWindow
    ) throws {
        self.sourceURL = sourceURL
        self.rangeOrigin = rangeOrigin
        self.content = content
        self.tagsDolbyVisionAsHEVC = tagsDolbyVisionAsHEVC
        initSegment = try buildInitSegment(first: first)
    }

    private func makeMuxer(for window: AirPlaySegmentWindow) throws -> FFmpegMuxer {
        let muxer = try FFmpegMuxer.fragmentedMP4()
        do {
            // Every rendition's media time starts at the range start.
            muxer.preserveCopiedTimestamps = true
            muxer.copiedTimeOrigin = rangeOrigin
            muxer.tagsDolbyVisionAsHEVC = tagsDolbyVisionAsHEVC
            let streamIndex: Int
            var isAudio = false
            switch content {
            case .video(let index):
                streamIndex = index
            case .keyframes(let index):
                streamIndex = index
                muxer.copiesKeyframesOnly = true
            case .audio(let index):
                streamIndex = index
                isAudio = true
            }
            try muxer.addCopiedStreams(
                from: sourceURL,
                streamIndices: [NSNumber(value: streamIndex)],
                startTime: window.start,
                endTime: window.end,
                alignToKeyframe: !isAudio
            )
            return muxer
        } catch {
            muxer.abort()
            throw error
        }
    }

    private func startMuxer(for window: AirPlaySegmentWindow) throws -> FFmpegMuxer {
        let muxer = try makeMuxer(for: window)
        do {
            muxer.fragmentBaseTimeOffset = max(0, muxer.copyOrigin - rangeOrigin)
            try muxer.writeHeader()
            return muxer
        } catch {
            muxer.abort()
            throw error
        }
    }

    /// Builds the init segment, keeping the muxer for `first` when the header alone produced it.
    private func buildInitSegment(first: AirPlaySegmentWindow) throws -> Data {
        let muxer = try startMuxer(for: first)
        var initData = try muxer.drainInitSegment()
        if !initData.isEmpty {
            prepared = (muxer, first.index)
            return initData
        }
        defer { muxer.abort() }
        try muxer.copyPackets(through: .infinity)
        _ = try muxer.flushFragment()
        initData = try muxer.drainInitSegment()
        return initData
    }

    func segment(for window: AirPlaySegmentWindow) async throws -> Data {
        if let muxer, lastIndex == window.index - 1 {
            do {
                muxer.advanceCopyEnd(to: window.end)
                try muxer.copyPackets(through: .infinity)
                let fragment = try muxer.flushFragment()
                lastIndex = window.index
                return fragment
            } catch {
                reset()
                throw error
            }
        }

        let reused = prepared.flatMap { $0.index == window.index ? $0.muxer : nil }
        if reused == nil { prepared?.muxer.abort() }
        prepared = nil
        reset()
        seekCount += 1
        let muxer = try reused ?? startMuxer(for: window)
        do {
            _ = try muxer.drainInitSegment()
            try muxer.copyPackets(through: .infinity)
            let fragment = try muxer.flushFragment()
            self.muxer = muxer
            lastIndex = window.index
            return fragment
        } catch {
            muxer.abort()
            throw error
        }
    }

    func reset() {
        muxer?.abort()
        muxer = nil
        lastIndex = nil
    }

    func stop() {
        reset()
        prepared?.muxer.abort()
        prepared = nil
    }
}

extension AudioToolboxAACEncoder {
    static func makeForMuxer(channels: Int) throws -> (AudioToolboxAACEncoder, FFmpegMuxerAudioFormat) {
        let aac = try AudioToolboxAACEncoder(channelCount: max(1, channels))
        let format = FFmpegMuxerAudioFormat()
        format.codec = .AAC
        format.sampleRate = Int32(aac.sampleRate)
        format.channelCount = Int32(aac.channelCount)
        format.bitrate = Int32(aac.bitrate)
        format.timescale = Int32(aac.sampleRate)
        format.extradata = aac.extradata
        return (aac, format)
    }
}
