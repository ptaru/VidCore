import Foundation
import MediaReaderCore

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
