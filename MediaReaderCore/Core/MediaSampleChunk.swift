import Foundation

/// Scalar resolver hints; private unresolved records never enter navigation views.
public struct MediaTimingReconstructionEvidence: Sendable, Equatable {
    public let parsedRange: Range<Int64>
    public let needsPredecessor: Bool
    public let needsSuccessor: Bool
    public init(parsedRange: Range<Int64>, needsPredecessor: Bool, needsSuccessor: Bool) {
        self.parsedRange = parsedRange
        self.needsPredecessor = needsPredecessor
        self.needsSuccessor = needsSuccessor
    }
}

/// Identity never survives a content change.
public final class MediaSampleRecords: Sendable {
    public let samples: [MediaSample]
    public let hasIncreasingOffsets: Bool
    public init(samples: [MediaSample]) {
        self.samples = samples
        hasIncreasingOffsets = zip(samples, samples.dropFirst()).allSatisfy { $0.offset < $1.offset }
    }
}

public struct MediaSampleChunk: Sendable {
    public enum Source: String, Sendable {
        case parsed
        case reusedRangeCache
    }

    public struct TrackSlice: Sendable {
        public var trackIndex: Int
        public private(set) var records: MediaSampleRecords
        public var samples: [MediaSample] {
            get { records.samples }
            set { records = MediaSampleRecords(samples: newValue) }
        }

        public var reachesTrackHead: Bool
        public var reachesTrackTail: Bool
        public var reconstructionEvidence: MediaTimingReconstructionEvidence?
        public var reorderDepth: Int?

        public init(trackIndex: Int, samples: [MediaSample], reachesTrackHead: Bool = false, reachesTrackTail: Bool = false, reconstructionEvidence: MediaTimingReconstructionEvidence? = nil, reorderDepth: Int? = nil) {
            self.trackIndex = trackIndex
            self.records = MediaSampleRecords(samples: samples)
            self.reachesTrackHead = reachesTrackHead
            self.reachesTrackTail = reachesTrackTail
            self.reconstructionEvidence = reconstructionEvidence
            self.reorderDepth = reorderDepth
        }
    }

    public var source: Source
    public var tracks: [TrackSlice]

    public init(source: Source, tracks: [TrackSlice]) {
        self.source = source
        self.tracks = tracks
    }
}
