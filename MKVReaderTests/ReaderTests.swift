import XCTest
import MediaCore
@testable import MKV

final class ReaderTests: XCTestCase {
    func model(_ samples: [MKVSampleModel] = [], depth: Int? = 2, type: MKVTrackType = .video) -> MKVTrackModel {
        MKVTrackModel(index: 0, type: type, codec: "V_MPEG4/ISO/AVC", width: 1920, height: 1080,
                      extradata: nil, effectiveExtradata: nil, codecConfigSource: nil,
                      dolbyVisionConfigurationData: nil, fourcc: nil, timescale: 1_000_000_000,
                      nominalFPS: 25, frameDuration: 40_000_000, sampleRate: nil, channels: nil,
                      audioBitDepth: nil, samplesPerFrame: nil, codecDelay: nil, seekPreRoll: nil,
                      videoMetadata: nil, containerVideoMetadata: nil, maxReorderFrames: depth,
                      isEnabledTrack: true, isDefaultTrack: true,
                      metadata: MKVTrackMetadata(), samples: samples)
    }

    func samples(_ pts: [Double], offset: Int64 = 100) -> [MKVSampleModel] {
        pts.enumerated().map { MKVSampleModel(pts: $0.element, dts: nil, duration: 0.04,
                                             offset: offset + Int64($0.offset * 100), size: 10, keyframe: $0.offset == 0) }
    }

    func snapshot(_ model: MKVTrackModel, range: Range<Int64>, head: Bool, tail: Bool) -> MKVIndexSnapshot {
        MKVIndexSnapshot(fileName: "test.mkv", containerMetadata: MKVContainerMetadata(), tracks: [model],
                         cueSeekPoints: [],
                         parsedCoverage: .init(range: range, reachesTrackHead: head, reachesTrackTail: tail))
    }

    func cursor(_ track: MKVTrackReader, samples: [MKVSampleModel], index: Int = 0, head: Bool = true, tail: Bool = true) -> MKVSampleCursor {
        MKVSampleCursor(trackReader: track, startIndex: index,
                        initialCache: MKVCursorSnapshotBuilder.makeSnapshot(samples: samples, revision: 1,
                                                                            reachesTrackHead: head, reachesTrackTail: tail))
    }

    func step(_ cursor: MKVSampleCursor, count: Int64, presentation: Bool = false) async -> (Int64, Error?) {
        await withCheckedContinuation { continuation in
            if presentation { cursor.stepInPresentationOrder(by: count) { continuation.resume(returning: ($0, $1)) } }
            else { cursor.stepInDecodeOrder(by: count) { continuation.resume(returning: ($0, $1)) } }
        }
    }

    func makeAACSyncExtensionCookie(sbrPresent: Bool) -> Data {
        var writer = BitWriter()
        writer.write(2, bits: 5) // AAC LC
        writer.write(6, bits: 4) // 24 kHz core
        writer.write(2, bits: 4) // Stereo
        writer.write(0, bits: 3) // GASpecificConfig
        writer.write(0x2b7, bits: 11)
        writer.write(5, bits: 5)
        writer.write(sbrPresent ? 1 : 0, bits: 1)
        if sbrPresent { writer.write(3, bits: 4) } // 48 kHz output
        return writer.data
    }

    func waitForQueued(_ scheduler: MKVRefillScheduler, key: String) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while ContinuousClock.now < deadline {
            if await scheduler.state().queued.contains(key) { return }
            await Task.yield()
        }
        XCTFail("Job did not enter queue: \(key)")
    }

    func probePlanner(
        fileLength: Int64 = 128 * 1024 * 1024,
        duration: Double? = 600,
        anchors: [Int: [SeekMap.Anchor]] = [:]
    ) -> SeekProbePlanner {
        SeekProbePlanner(
            seekMap: SeekMap(
                fileLength: fileLength,
                durationSeconds: duration,
                anchorsByTrack: anchors,
                statsByTrack: [0: .init(medianStepSeconds: 0.04, p95StepSeconds: 0.04, estimatedGOPSeconds: 1, maxReorderFrames: 0)],
                revision: 1
            ),
            trackIndex: 0,
            fileLength: fileLength,
            probeBudget: .default
        )
    }

    func probeRequest(
        targetSeconds: Double?,
        timeline: MKVSampleCoverageTimeline = .presentation,
        continuationDirection: SeekContinuationDirection? = nil,
        anchorOffset: Int64? = nil
    ) -> SeekRequest {
        SeekRequest(trackIndex: 0, timeline: timeline, targetSeconds: targetSeconds, snapshotAnchorSeconds: targetSeconds,
                    forceReload: false, continuationDirection: continuationDirection,
                    anchorOffset: anchorOffset)
    }
}
