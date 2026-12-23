import AVFoundation
import Foundation

enum DemuxError: LocalizedError {
    case interrupted
    case libavformat(Int32)

    var errorDescription: String? {
        switch self {
        case .interrupted:
            return "Media I/O was interrupted."
        case .libavformat(let code):
            return "Libavformat: \(FFmpegDemuxer.message(forErrorCode: code)) (\(code))"
        }
    }
}

/// All format-context access goes through this actor; only atomic I/O flag/deadline are off-actor.
actor DemuxerActor {
    private struct Reference: Sendable {
        let demuxer: any MediaDemuxing
    }

    private nonisolated let reference: Reference
    private var demuxer: any MediaDemuxing { reference.demuxer }

    init(demuxer: any MediaDemuxing) {
        self.reference = Reference(demuxer: demuxer)
    }

    func demuxNextPacket(
        videoOnly: Bool = false, skipAudio: Bool = false, audioEndFloor: Double = .nan
    ) async throws -> FFmpegDemuxerPacket? {
        while true {
            try Task.checkCancellation()
            let (packet, status, code) = autoreleasepool {
                var status = FFmpegDemuxReadStatus.packet
                var code: Int32 = 0
                let packet = demuxer.readPacket(
                    status: &status, code: &code, videoOnly: videoOnly, skipAudio: skipAudio, audioEndFloor: audioEndFloor
                )
                return (packet, status, code)
            }
            switch status {
            case .packet:
                return packet
            case .endOfFile:
                return nil
            case .retry:
                try await Task.sleep(for: .milliseconds(2))
            case .skipped:
                await Task.yield()
            case .interrupted:
                try Task.checkCancellation()
                throw DemuxError.interrupted
            case .failed:
                throw DemuxError.libavformat(code)
            @unknown default:
                throw DemuxError.libavformat(code)
            }
        }
    }

    func demuxNextPackets(maxCount: Int) async throws -> [FFmpegDemuxerPacket] {
        guard maxCount > 0 else { return [] }
        var batch: [FFmpegDemuxerPacket] = []
        batch.reserveCapacity(min(maxCount, 32))

        while batch.count < maxCount {
            try Task.checkCancellation()
            let (packet, status, code) = autoreleasepool {
                var status = FFmpegDemuxReadStatus.packet
                var code: Int32 = 0
                let packet = demuxer.readPacket(
                    status: &status, code: &code, videoOnly: false, skipAudio: false, audioEndFloor: .nan
                )
                return (packet, status, code)
            }
            switch status {
            case .packet:
                if let packet {
                    batch.append(packet)
                    if packet.isVideo || packet.isSubtitle {
                        return batch
                    }
                }
            case .endOfFile:
                return batch
            case .retry:
                if !batch.isEmpty { return batch }
                try await Task.sleep(for: .milliseconds(2))
            case .skipped:
                if !batch.isEmpty { return batch }
                await Task.yield()
            case .interrupted:
                try Task.checkCancellation()
                if !batch.isEmpty { return batch }
                throw DemuxError.interrupted
            case .failed:
                throw DemuxError.libavformat(code)
            @unknown default:
                throw DemuxError.libavformat(code)
            }
        }
        return batch
    }

    func demuxPacketBatch(
        maxCount: Int,
        maxVideoPackets: Int? = nil,
        videoOnly: Bool = false,
        skipAudio: Bool = false,
        audioEndFloor: Double = .nan
    ) async throws -> (packets: [FFmpegDemuxerPacket], reachedEOF: Bool) {
        guard maxCount > 0 else { return ([], false) }
        var batch: [FFmpegDemuxerPacket] = []
        batch.reserveCapacity(min(maxCount, 32))
        var videoCount = 0

        while batch.count < maxCount && (maxVideoPackets.map { videoCount < $0 } ?? true) {
            try Task.checkCancellation()
            let (packet, status, code) = autoreleasepool {
                var status = FFmpegDemuxReadStatus.packet
                var code: Int32 = 0
                let packet = demuxer.readPacket(
                    status: &status, code: &code, videoOnly: videoOnly, skipAudio: skipAudio, audioEndFloor: audioEndFloor
                )
                return (packet, status, code)
            }
            switch status {
            case .packet:
                if let packet {
                    batch.append(packet)
                    if packet.isVideo { videoCount += 1 }
                }
            case .endOfFile:
                return (batch, true)
            case .retry:
                if !batch.isEmpty { return (batch, false) }
                try await Task.sleep(for: .milliseconds(2))
            case .skipped:
                if !batch.isEmpty { return (batch, false) }
                await Task.yield()
            case .interrupted:
                try Task.checkCancellation()
                throw DemuxError.interrupted
            case .failed:
                throw DemuxError.libavformat(code)
            @unknown default:
                throw DemuxError.libavformat(code)
            }
        }
        return (batch, false)
    }

    func nextKeyframeTime(after seconds: Double) -> Double? {
        let t = demuxer.nextKeyframeTime(after: seconds)
        return t.isFinite ? t : nil
    }

    func seek(to seconds: Double) throws {
        try Task.checkCancellation()
        let code = demuxer.seek(to: seconds)
        try Task.checkCancellation()
        guard code >= 0 else { throw DemuxError.libavformat(code) }
    }

    func subtitlePreroll(at time: Double, lookback: Double = 30) -> [FFmpegDemuxerPacket] {
        autoreleasepool { demuxer.subtitlePreroll(forTime: time, lookback: lookback) }
    }

    func audioSeekPreroll() -> Double {
        demuxer.audioSeekPreroll()
    }

    func extractCoverImage() -> Data? {
        autoreleasepool { demuxer.extractCoverImage() }
    }

    func close() {
        demuxer.close()
    }

    nonisolated var httpStatistics: [String: Double]? {
        (reference.demuxer as? FFmpegDemuxer)?.httpStatistics?.mapValues { $0.doubleValue }
    }

    nonisolated func requestAbortIO() {
        reference.demuxer.requestAbortIO()
    }

    nonisolated func clearAbortIO() {
        reference.demuxer.clearAbortIO()
    }

    nonisolated func setSeekTimeout(_ seconds: Double) {
        reference.demuxer.setSeekTimeout(seconds)
    }

    func getAudioTracks() -> [FFmpegAudioTrackInfo]? {
        return demuxer.getAudioTracks()
    }

    func selectedAudioStreamIndex() -> Int32 {
        return demuxer.selectedAudioStreamIndex()
    }

    func selectAudioStream(_ streamIndex: Int32) -> Bool {
        return demuxer.selectAudioStream(streamIndex)
    }

    func getAudioDecoderConfig(forStream streamIndex: Int32) -> DecoderConfiguration? {
        return demuxer.getAudioDecoderConfig(forStream: streamIndex).map(DecoderConfiguration.init)
    }

    func getSubtitleTracks() -> [FFmpegSubtitleTrackInfo]? {
        return demuxer.getSubtitleTracks()
    }

    func selectedSubtitleStreamIndex() -> Int32 {
        return demuxer.selectedSubtitleStreamIndex()
    }

    func selectSubtitleStreams(primary: Int32, secondary: Int32) -> Bool {
        demuxer.selectSubtitleStream(primary, secondaryStream: secondary)
    }

    func getSubtitleDecoderConfig(forStream streamIndex: Int32) -> DecoderConfiguration? {
        return demuxer.getSubtitleDecoderConfig(forStream: streamIndex).map(DecoderConfiguration.init)
    }
}

actor DecoderActor {
    private let decoder: FFmpegDecoder

    init(decoder: FFmpegDecoder) {
        self.decoder = decoder
    }

    func decodeVideoPacket(withAllFrames packet: FFmpegDemuxerPacket) -> [FFmpegVideoFrame]? {
        autoreleasepool { decoder.decodeVideoPacket(withAllFrames: packet) }
    }

    func decodeVideoPackets(_ packets: [FFmpegDemuxerPacket]) -> [FFmpegVideoFrame]? {
        autoreleasepool { decoder.decodeVideoPackets(packets) }
    }

    func drainVideoReorderWindow() -> [FFmpegVideoFrame]? {
        autoreleasepool { decoder.drainVideoReorderWindow() }
    }

    func decodeAudioPacket(withAllFrames packet: FFmpegDemuxerPacket, reducingLoudSounds: Bool) -> [FFmpegAudioFrame]? {
        decoder.reducesLoudSounds = reducingLoudSounds
        return autoreleasepool { decoder.decodeAudioPacket(withAllFrames: packet) }
    }

    func decodeAudioPackets(_ packets: [FFmpegDemuxerPacket], reducingLoudSounds: Bool) -> [FFmpegAudioFrame]? {
        decoder.reducesLoudSounds = reducingLoudSounds
        return autoreleasepool { decoder.decodeAudioPackets(packets) }
    }

    func flushMediaDecoder() {
        decoder.flushMediaDecoder()
    }

    func flushAudioDecoder() {
        decoder.flushAudioDecoder()
    }

    func flushCodecBuffers() {
        decoder.flushCodecBuffers()
    }

    func drainVideoFrame() -> FFmpegVideoFrame? {
        autoreleasepool { decoder.drainVideoFrame() }
    }

    func drainAudioFrame() -> FFmpegAudioFrame? {
        autoreleasepool { decoder.drainAudioFrame() }
    }

    func switchAudioStream(_ config: DecoderConfiguration) -> Bool {
        return decoder.switchAudioStream(config.values)
    }

    func close() {
        decoder.close()
    }

    func activeDecodePath() -> String { decoder.activeDecodePath() }

    func getVideoInfo() -> FFmpegVideoInfo? {
        return decoder.getVideoInfo()
    }

    var decodesEnhancementLayer: Bool {
        decoder.decodesEnhancementLayer
    }

    /// Scrubbing: decode with the least latency from the next flush on.
    func setPrefersLowLatency(_ value: Bool) {
        decoder.prefersLowLatency = value
    }

    func enhancementLayerEntry(for packet: FFmpegDemuxerPacket) -> FFmpegEnhancementLayerEntry {
        decoder.enhancementLayerEntry(for: packet)
    }

    /// Parameter sets sent since seek began, so skipped AUs only repeat ones the decoder has.
    private var seekParameterSets = NSMutableSet()

    /// Starts tracking parameter sets for a seek that decodes from `anchor`.
    func beginSkippingUnreferenced(from anchor: FFmpegDemuxerPacket) {
        seekParameterSets = NSMutableSet()
        _ = decoder.isUnreferencedVideoPacket(anchor, knownParameterSets: seekParameterSets)
    }

    /// Drops unreferenced packets shown before `cutoff`; kept packets add their parameter sets.
    func droppingUnreferenced(
        _ packets: [FFmpegDemuxerPacket], before cutoff: Double
    ) -> (kept: [FFmpegDemuxerPacket], dropped: Int) {
        var kept: [FFmpegDemuxerPacket] = []
        kept.reserveCapacity(packets.count)
        for packet in packets {
            let early = packet.presentationTime.isFinite && packet.presentationTime < cutoff
            // Every packet is checked so that kept ones record their parameter sets.
            let unreferenced = decoder.isUnreferencedVideoPacket(packet, knownParameterSets: seekParameterSets)
            if early && unreferenced { continue }
            kept.append(packet)
        }
        return (kept, packets.count - kept.count)
    }
}
