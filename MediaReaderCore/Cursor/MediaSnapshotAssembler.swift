import Foundation

/// Pure given inputs; session supplies window, proven track bounds and revision.
public enum MediaSnapshotAssembler {
    /// Track first/last ingested offsets; reaching one proves a track boundary.
    public struct TrackBounds {
        public let firstOffset: Int64?
        public let lastOffset: Int64?
        public init(firstOffset: Int64?, lastOffset: Int64?) {
            self.firstOffset = firstOffset
            self.lastOffset = lastOffset
        }
    }

    /// One bounded entry per session, independent of shared analysis retention.
    public final class Cache {
        public init() {}
        private struct Key: Equatable {
            let windowRevision: UInt64
            let trackIndex: Int
            let revision: Int
            let firstOffset: Int64?
            let lastOffset: Int64?
            let reorderDepth: Int?
            let anchorSeconds: Double?
            let anchorOffset: Int64?
            let timeline: MediaSampleCoverageTimeline
            let direction: SeekContinuationDirection?
            let analysisCache: ObjectIdentifier?
        }
        private var entry: (key: Key, snapshot: MediaCursorCacheSnapshot)?

        public func makeSnapshot(windowRevision: UInt64, trackIndex: Int, trackBounds: TrackBounds,
                          reorderDepth: Int?, revision: Int, anchorSeconds: Double?, anchorOffset: Int64?,
                          timeline: MediaSampleCoverageTimeline, direction: SeekContinuationDirection?,
                          analysisCache: MediaCursorAnalysisCache?, window: () -> MediaSampleWindow?) -> MediaCursorCacheSnapshot {
            let key = Key(windowRevision: windowRevision, trackIndex: trackIndex, revision: revision,
                          firstOffset: trackBounds.firstOffset, lastOffset: trackBounds.lastOffset, reorderDepth: reorderDepth,
                          anchorSeconds: anchorSeconds, anchorOffset: anchorOffset, timeline: timeline,
                          direction: direction, analysisCache: analysisCache.map(ObjectIdentifier.init))
            if let entry, entry.key == key { return entry.snapshot }
            let snapshot = MediaSnapshotAssembler.makeSnapshot(window: window(), trackBounds: trackBounds,
                revision: revision, anchorSeconds: anchorSeconds, anchorOffset: anchorOffset,
                timeline: timeline, direction: direction, analysisCache: analysisCache)
            entry = (key, snapshot)
            return snapshot
        }
    }

    public static func makeSnapshot(
        window: MediaSampleWindow?,
        trackBounds: TrackBounds,
        revision: Int,
        anchorSeconds: Double?,
        anchorOffset: Int64?,
        timeline: MediaSampleCoverageTimeline,
        direction: SeekContinuationDirection?,
        analysisCache: MediaCursorAnalysisCache?
    ) -> MediaCursorCacheSnapshot {
        guard let window, !window.isEmpty else {
            return MediaCursorSnapshotBuilder.makeSnapshot(samples: [], revision: revision)
        }

        let decodeOrderedSamples = window.samplesByOffset
        guard let anchorSeconds, anchorSeconds.isFinite, decodeOrderedSamples.count > 2048 else {
            return MediaCursorSnapshotBuilder.makeSnapshot(
                analysis: analysisCache?.analysis(records: window.records) ?? MediaCursorSampleAnalysis(samples: decodeOrderedSamples),
                revision: revision,
                reachesTrackHead: reachesHead(decodeOrderedSamples, bounds: trackBounds),
                reachesTrackTail: reachesTail(decodeOrderedSamples, bounds: trackBounds)
            )
        }

        let timelineAnchorIndex = window.bestAnchorIndex(around: anchorSeconds, timeline: timeline) ?? 0
        let anchorSampleOffset = anchorOffset ?? decodeOrderedSamples[timelineAnchorIndex].offset
        let decodeAnchorIndex: Int = {
            var low = 0
            var high = decodeOrderedSamples.count
            while low < high {
                let mid = (low + high) / 2
                if decodeOrderedSamples[mid].offset < anchorSampleOffset {
                    low = mid + 1
                } else {
                    high = mid
                }
            }
            return max(0, min(low, decodeOrderedSamples.count - 1))
        }()
        let startPos = max(0, decodeAnchorIndex - (direction == .backward ? 2048 : 128))
        let endPos = min(decodeOrderedSamples.count, decodeAnchorIndex + (direction == .backward ? 128 : 2048))
        let analysis = analysisCache?.analysis(records: window.records, range: startPos..<endPos) ??
            MediaCursorSampleAnalysis(samples: Array(decodeOrderedSamples[startPos..<endPos]))
        return MediaCursorSnapshotBuilder.makeSnapshot(
            analysis: analysis,
            revision: revision,
            reachesTrackHead: reachesHead(analysis.samples, bounds: trackBounds),
            reachesTrackTail: reachesTail(analysis.samples, bounds: trackBounds)
        )
    }

    private static func reachesHead(_ samples: [MediaSample], bounds: TrackBounds) -> Bool {
        guard let first = samples.first else { return false }
        return bounds.firstOffset == first.offset
    }

    private static func reachesTail(_ samples: [MediaSample], bounds: TrackBounds) -> Bool {
        guard let last = samples.last else { return false }
        return bounds.lastOffset == last.offset
    }
}
