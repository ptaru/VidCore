import Foundation

public struct MediaCursorWindowStoreConfiguration: Sendable {
    public var maxTracks: Int
    public var maxSamplesPerTrack: Int

    public static let `default` = MediaCursorWindowStoreConfiguration(
        maxTracks: 8,
        maxSamplesPerTrack: 4096
    )

    public init(maxTracks: Int, maxSamplesPerTrack: Int) {
        self.maxTracks = maxTracks
        self.maxSamplesPerTrack = maxSamplesPerTrack
    }
}

public final class MediaCursorWindowStore {
    private let configuration: MediaCursorWindowStoreConfiguration
    private var windowsByTrack: [Int: MediaSampleWindow] = [:]
    private var firstOffsetByTrack: [Int: Int64] = [:]
    private var lastOffsetByTrack: [Int: Int64] = [:]
    private var ingestOrder: [Int] = []
    private var reorderDepthByTrack: [Int: Int] = [:]

    public private(set) var revision: UInt64 = 0
    public private(set) var contiguousDerivationCount = 0
    private struct ContiguousKey: Equatable {
        let revision: UInt64
        let trackIndex: Int
        let seconds: Double?
        let timeline: MediaSampleCoverageTimeline
        let anchorOffset: Int64?
    }
    private var contiguousEntry: (key: ContiguousKey, window: MediaSampleWindow?)?

    public func reorderDepth(for trackIndex: Int) -> Int? { reorderDepthByTrack[trackIndex] }

    public init(configuration: MediaCursorWindowStoreConfiguration = .default) {
        self.configuration = configuration
    }

    public func ingest(_ chunk: MediaSampleChunk, requestedTrackIndex: Int? = nil, anchorOffset: Int64? = nil, targetSeconds: Double? = nil, timeline: MediaSampleCoverageTimeline = .presentation) {
        // Bump revision even for empty, boundary-only and reorder-only slices.
        revision &+= 1
        contiguousEntry = nil
        if let requestedTrackIndex {
            noteIngest(trackIndex: requestedTrackIndex)
        }
        for slice in chunk.tracks {
            if let depth = slice.reorderDepth { reorderDepthByTrack[slice.trackIndex] = depth }
            var window = windowsByTrack[slice.trackIndex] ?? MediaSampleWindow()
            let reusesRecords = (window.isEmpty && slice.records.hasIncreasingOffsets) || window.records === slice.records
            let merged = reusesRecords ? slice.samples :
                MediaSnapshotMerge.mergeSamples(existing: window.samplesByOffset, incoming: slice.samples)
            // Keep a bounded neighbourhood around this operation's anchor so a remote tail cannot evict a live head continuation.
            let working: [MediaSample]
            if merged.count > configuration.maxSamplesPerTrack {
                let focus = anchorOffset ?? targetSeconds.flatMap { target in
                    if target == .infinity { return merged.last?.offset }
                    return merged.min { lhs, rhs in
                        let left = timeline == .presentation ? lhs.pts : (lhs.dts ?? lhs.pts)
                        let right = timeline == .presentation ? rhs.pts : (rhs.dts ?? rhs.pts)
                        return abs(left - target) < abs(right - target)
                    }?.offset
                } ?? slice.samples.first?.offset
                let center = focus.flatMap { offset in merged.firstIndex { $0.offset >= offset } } ?? 0
                let lower = max(0, min(merged.count - configuration.maxSamplesPerTrack, center - configuration.maxSamplesPerTrack / 2))
                working = Array(merged[lower..<min(merged.count, lower + configuration.maxSamplesPerTrack)])
            } else { working = merged }
            if reusesRecords && slice.samples.count <= configuration.maxSamplesPerTrack {
                window.update(with: slice.records, maxSamples: configuration.maxSamplesPerTrack)
            } else {
                window.update(with: working, maxSamples: configuration.maxSamplesPerTrack)
            }
            windowsByTrack[slice.trackIndex] = window
            
            if slice.reachesTrackHead, let first = slice.samples.first { firstOffsetByTrack[slice.trackIndex] = first.offset }
            if slice.reachesTrackTail, let last = slice.samples.last { lastOffsetByTrack[slice.trackIndex] = last.offset }
            noteIngest(trackIndex: slice.trackIndex)
        }
        while ingestOrder.count > configuration.maxTracks {
            let evicted = ingestOrder.removeFirst()
            windowsByTrack.removeValue(forKey: evicted)
            firstOffsetByTrack.removeValue(forKey: evicted)
            lastOffsetByTrack.removeValue(forKey: evicted)
            reorderDepthByTrack.removeValue(forKey: evicted)
        }
    }

    public func samples(for trackIndex: Int) -> [MediaSample] {
        windowsByTrack[trackIndex]?.samplesByOffset ?? []
    }

    public func window(for trackIndex: Int) -> MediaSampleWindow? {
        windowsByTrack[trackIndex]
    }

    public func firstIngestedOffset(for trackIndex: Int) -> Int64? { firstOffsetByTrack[trackIndex] }

    public func lastIngestedOffset(for trackIndex: Int) -> Int64? { lastOffsetByTrack[trackIndex] }

    /// Return one proven decode chain. A union of disjoint byte ranges is not coverage.
    public func contiguousWindow(for trackIndex: Int, around seconds: Double?, timeline: MediaSampleCoverageTimeline, anchorOffset: Int64? = nil) -> MediaSampleWindow? {
        let key = ContiguousKey(revision: revision, trackIndex: trackIndex, seconds: seconds,
                                timeline: timeline, anchorOffset: anchorOffset)
        if let entry = contiguousEntry, entry.key == key { return entry.window }
        let result = deriveContiguousWindow(for: trackIndex, around: seconds, timeline: timeline, anchorOffset: anchorOffset)
        contiguousEntry = (key, result)
        return result
    }

    private func deriveContiguousWindow(for trackIndex: Int, around seconds: Double?, timeline: MediaSampleCoverageTimeline, anchorOffset: Int64?) -> MediaSampleWindow? {
        if MediaReaderLog.mode != .minimal { contiguousDerivationCount += 1 }
        guard let window = windowsByTrack[trackIndex], !window.isEmpty else { return nil }
        let samples = window.samplesByOffset
        let anchor: Int
        if let anchorOffset {
            guard let exact = window.exactOffsetIndex(anchorOffset) else { return nil }
            anchor = exact
        } else if let seconds, seconds != .infinity {
            // Nearest time retains decode-offset tie order for reordered/duplicate timestamps; the assembler uses floor separately.
            anchor = samples.indices.min { lhs, rhs in
                let left = timeline == .decode ? (samples[lhs].dts ?? samples[lhs].pts) : samples[lhs].pts
                let right = timeline == .decode ? (samples[rhs].dts ?? samples[rhs].pts) : samples[rhs].pts
                return abs(left - seconds) < abs(right - seconds)
            } ?? 0
        } else { anchor = samples.count - 1 }
        var lower = anchor
        var upper = anchor + 1
        while lower > 0, samples[lower - 1].nextDecodeOffset == samples[lower].offset { lower -= 1 }
        while upper < samples.count, samples[upper - 1].nextDecodeOffset == samples[upper].offset { upper += 1 }
        if lower == 0 && upper == samples.count { return window }
        var result = MediaSampleWindow()
        result.update(with: Array(samples[lower..<upper]), maxSamples: upper - lower)
        return result
    }

    private func noteIngest(trackIndex: Int) {
        if let existing = ingestOrder.firstIndex(of: trackIndex) {
            ingestOrder.remove(at: existing)
        }
        ingestOrder.append(trackIndex)
    }

}
