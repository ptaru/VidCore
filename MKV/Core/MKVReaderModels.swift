import Foundation

/// Only navigation-planning inputs cross into the structural seek map.
public struct MKVStructuralTrackDescriptor: Sendable {
    public let index: Int
    public let frameDuration: Int64?
    public let maxReorderFrames: Int?

    public init(trackModel: MKVTrackModel) {
        index = trackModel.index
        frameDuration = trackModel.frameDuration
        maxReorderFrames = trackModel.maxReorderFrames
    }
}

public struct MKVProbePlanningHints {
    public var durationSeconds: Double?

    public init(durationSeconds: Double?) {
        self.durationSeconds = durationSeconds
    }
}

public struct MKVStructuralState {
    public var tracks: [MKVStructuralTrackDescriptor]
    public var cueSeekPoints: [MKVCueSeekPoint]
    public var planningHints: MKVProbePlanningHints
    public var revision: Int

    public static func fromSnapshot(
        _ snapshot: MKVIndexSnapshot,
        revision: Int,
        exposedTracks: [MKVTrackModel]
    ) -> MKVStructuralState {
        MKVStructuralState(
            tracks: exposedTracks.map(MKVStructuralTrackDescriptor.init(trackModel:)),
            cueSeekPoints: snapshot.cueSeekPoints,
            planningHints: MKVProbePlanningHints(
                durationSeconds: snapshot.containerMetadata.durationSeconds
            ),
            revision: revision
        )
    }

    public init(tracks: [MKVStructuralTrackDescriptor], cueSeekPoints: [MKVCueSeekPoint], planningHints: MKVProbePlanningHints, revision: Int) {
        self.tracks = tracks
        self.cueSeekPoints = cueSeekPoints
        self.planningHints = planningHints
        self.revision = revision
    }
}

/// Identity never survives a content change.
public final class MKVSampleRecords: Sendable {
    public let samples: [MKVSampleModel]
    let hasIncreasingOffsets: Bool
    public init(samples: [MKVSampleModel]) {
        self.samples = samples
        hasIncreasingOffsets = zip(samples, samples.dropFirst()).allSatisfy { $0.offset < $1.offset }
    }
}

public struct MKVSampleChunk: Sendable {
    public enum Source: String, Sendable {
        case parsed
        case reusedRangeCache
    }

    public struct TrackSlice: Sendable {
        public var trackIndex: Int
        public private(set) var records: MKVSampleRecords
        public var samples: [MKVSampleModel] {
            get { records.samples }
            set { records = MKVSampleRecords(samples: newValue) }
        }

        public var reachesTrackHead: Bool
        public var reachesTrackTail: Bool
        public var reconstructionEvidence: MKVTimingReconstructionEvidence?
        public var reorderDepth: Int?

        public init(trackIndex: Int, samples: [MKVSampleModel], reachesTrackHead: Bool = false, reachesTrackTail: Bool = false, reconstructionEvidence: MKVTimingReconstructionEvidence? = nil, reorderDepth: Int? = nil) {
            self.trackIndex = trackIndex
            self.records = MKVSampleRecords(samples: samples)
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
