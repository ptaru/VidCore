import AVFoundation
import Foundation
import VidCoreEngine

@MainActor
enum AirPlayStatsRecorder {
    static let sampleInterval = Duration.seconds(1)

    struct Sample: Encodable {
        /// Seconds since the stream started playing.
        var elapsed: Double
        /// Source time AVPlayer is at.
        var mediaTime: Double
        var status: String
        var bufferAhead: Double
        var stalls: Int
        var droppedFrames: Int
        var footprintMB: Double
        /// malloc'd memory: the sender's buffers, without AVPlayer's media buffers.
        var heapMB: Double
        var cpuPercent: Double
        var generatingIndex: Int?
        var lastSegmentGenMs: Double?
        var cachedSegments: Int?
        var cachedMB: Double?
        /// The HLS video variant the client last asked for.
        var activeVideo: String?
        /// The HLS audio rendition the client last asked for.
        var activeAudio: String?
    }

    /// What the client asked of one HLS rendition over the run.
    struct Rendition: Encodable {
        var id: String
        var kind: String
        var requests: Int
        var active: Bool
        var generatorSeeks: Int
        var cacheHits: Int
        var cacheMisses: Int
    }

    struct Summary: Encodable {
        var file: String
        var stream: String
        var requestedSeconds: Double
        var prepareSeconds: Double
        /// From asking for the stream to AVPlayer playing, preparation included; nil if never started.
        var firstPlaySeconds: Double?
        var wallSeconds: Double
        /// Media time played: forward progress between samples, not counting seeks.
        var playedSeconds: Double
        var stalls: Int
        var droppedFrames: Int
        var baselineFootprintMB: Double
        var preparedFootprintMB: Double
        var meanFootprintMB: Double
        var peakFootprintMB: Double
        var meanHeapMB: Double
        var peakHeapMB: Double
        /// CPU time over wall time while playing, as a percentage of one core.
        var cpuPercent: Double
        var segmentsMeasured: Int
        var medianSegmentGenMs: Double?
        var p95SegmentGenMs: Double?
        var seeks: [Double]
        var generatorSeeks: Int?
        var cacheHits: Int?
        var cacheMisses: Int?
        var error: String?
        var loggedErrors: [String: Int]
        var renditions: [Rendition]
        var samples: [Sample]
    }

    /// Runs the AirPlay preview of `viewModel`'s file for `seconds` (with `seekTestCount` seeks),
    /// then writes the report to `output` and prints a summary line.
    static func record(
        _ viewModel: PlayerViewModel, seconds: Double, seekTestCount: Int, reencode: Bool, output: URL?
    ) async {
        let airPlay = viewModel.airPlay
        airPlay.forcesReencode = reencode
        let baseline = ProcessResources.now()
        let prepareStart = ContinuousClock.now
        do {
            try await airPlay.startLocalSession(showWindow: true, loopbackOnly: true)
        } catch {
            FileHandle.standardError.write(Data("AirPlay preview failed: \(error.localizedDescription)\n".utf8))
            return
        }
        // On standard error so standard output stays the JSON report; Scripts/hls-validate.sh reads this.
        if let url = airPlay.active?.url {
            FileHandle.standardError.write(Data("AirPlay stream: \(url.absoluteString)\n".utf8))
        }
        let prepareSeconds = (ContinuousClock.now - prepareStart) / .seconds(1)
        let firstPlaySeconds = await waitForPlayback(of: airPlay.avPlayer, timeout: .seconds(15))
            .map { ($0 - prepareStart) / .seconds(1) }
        let prepared = ProcessResources.now()
        let startTime = airPlay.currentTime

        let seeks = PlaybackStatsRecorder.seekTestTargets(count: seekTestCount, duration: viewModel.duration)
        let seekSpacing = seconds / Double(seeks.count + 1)
        var samples: [Sample] = []
        var segmentTimes: [Int: Double] = [:]
        var previous = prepared
        var metrics: AirPlayDebugMetrics?
        var nextSeek = 0
        let started = ContinuousClock.now
        while true {
            try? await Task.sleep(for: sampleInterval)
            let elapsed = (ContinuousClock.now - started) / .seconds(1)
            if nextSeek < seeks.count, elapsed >= seekSpacing * Double(nextSeek + 1) {
                await airPlay.seek(to: seeks[nextSeek])
                nextSeek += 1
            }
            let resources = ProcessResources.now()
            guard let current = await airPlay.captureDebugMetrics() else { break }
            metrics = current
            let segments = current.server.segments
            if let segments, let index = segments.lastSegmentIndex {
                segmentTimes[index] = segments.lastSegmentGenMs
            }
            samples.append(Sample(
                elapsed: elapsed, mediaTime: current.currentTime, status: current.controlStatus,
                bufferAhead: current.bufferAhead, stalls: current.stalls, droppedFrames: current.droppedFrames,
                footprintMB: resources.footprintMB, heapMB: resources.heapMB,
                cpuPercent: resources.cpuPercent(since: previous),
                generatingIndex: segments?.currentGeneratingIndex, lastSegmentGenMs: segments?.lastSegmentGenMs,
                cachedSegments: segments?.cachedSegments,
                cachedMB: segments.map { Double($0.cachedBytes) / 1_048_576 },
                activeVideo: current.server.activeVideoID, activeAudio: current.server.activeAudioID))
            previous = resources
            if current.failed || elapsed >= seconds { break }
        }
        let end = ProcessResources.now()
        let wallSeconds = (ContinuousClock.now - started) / .seconds(1)
        await airPlay.disconnectAsync()

        var played = 0.0
        var last = (elapsed: 0.0, media: startTime)
        for sample in samples {
            let advance = sample.mediaTime - last.media
            if advance > 0, advance <= (sample.elapsed - last.elapsed) * 1.5 + 0.1 { played += advance }
            last = (sample.elapsed, sample.mediaTime)
        }
        let genTimes = segmentTimes.values.sorted()
        let segments = metrics?.server.segments
        let summary = Summary(
            file: viewModel.url.path,
            stream: metrics.map { describe($0.server.stream) } ?? "none",
            requestedSeconds: seconds,
            prepareSeconds: prepareSeconds,
            firstPlaySeconds: firstPlaySeconds,
            wallSeconds: wallSeconds,
            playedSeconds: played,
            stalls: metrics?.stalls ?? 0,
            droppedFrames: metrics?.droppedFrames ?? 0,
            baselineFootprintMB: baseline.footprintMB,
            preparedFootprintMB: prepared.footprintMB,
            meanFootprintMB: samples.map(\.footprintMB).reduce(0, +) / Double(max(1, samples.count)),
            peakFootprintMB: end.peakFootprintMB,
            meanHeapMB: samples.map(\.heapMB).reduce(0, +) / Double(max(1, samples.count)),
            peakHeapMB: samples.map(\.heapMB).max() ?? 0,
            cpuPercent: end.cpuPercent(since: prepared),
            segmentsMeasured: genTimes.count,
            medianSegmentGenMs: genTimes.isEmpty ? nil : genTimes[genTimes.count / 2],
            p95SegmentGenMs: genTimes.isEmpty ? nil : genTimes[min(genTimes.count - 1, Int(Double(genTimes.count) * 0.95))],
            seeks: seeks,
            generatorSeeks: segments?.seekCount,
            cacheHits: segments?.cacheHits,
            cacheMisses: segments?.cacheMisses,
            error: metrics?.failed == true ? metrics?.lastError : nil,
            loggedErrors: metrics?.loggedErrors ?? [:],
            renditions: (metrics?.server.renditions ?? []).map {
                Rendition(
                    id: $0.id, kind: $0.kind.rawValue, requests: $0.requests, active: $0.isActive,
                    generatorSeeks: $0.segments.seekCount, cacheHits: $0.segments.cacheHits,
                    cacheMisses: $0.segments.cacheMisses)
            },
            samples: samples)

        var line = String(
            format: "AirPlay %@: played %.1f s in %.1f s, %d stalls, heap %.0f MB mean, CPU %.0f%%",
            summary.stream, summary.playedSeconds, summary.wallSeconds, summary.stalls, summary.meanHeapMB,
            summary.cpuPercent)
        if let median = summary.medianSegmentGenMs { line += String(format: ", segments %.0f ms median", median) }
        if !summary.loggedErrors.isEmpty { line += ", \(summary.loggedErrors.values.reduce(0, +)) logged errors" }
        PlaybackStatsRecorder.write(summary, line: line, what: "AirPlay stats", to: output)
    }

    private static func describe(_ info: AirPlayHLSStreamInfo) -> String {
        "HLS \(info.summary)"
    }

    /// When `player` is first playing with its time moving, or nil after `timeout`.
    private static func waitForPlayback(of player: AVPlayer, timeout: Duration) async -> ContinuousClock.Instant? {
        let start = ContinuousClock.now
        while ContinuousClock.now - start < timeout {
            if player.timeControlStatus == .playing, (player.currentItem?.currentTime().seconds ?? 0) > 0 {
                return .now
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return nil
    }
}
