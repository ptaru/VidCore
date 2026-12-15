import Foundation

public enum MKVSampleCoverageTimeline: Hashable, Sendable {
    case presentation
    case decode
}

/// Immutable view metadata over one authoritative analysis allocation.
public struct MKVCursorCacheSnapshot: Sendable {
    public let analysis: MKVCursorSampleAnalysis
    public let reachesTrackHead: Bool
    public let reachesTrackTail: Bool
    public let revision: Int
    public var samples: [MKVSampleModel] { analysis.samples }
    public var decodeTimelineByDecodeIndex: [Double] { analysis.decodeTimelineByDecodeIndex }
    public var presentationOrderDecodeIndices: [Int] { analysis.presentationOrderDecodeIndices }
    public var presentationPositionByDecodeIndex: [Int] { analysis.presentationPositionByDecodeIndex }
    public var presentationPTSByPosition: [Double] { analysis.presentationPTSByPosition }
    public var prefixMaxPTS: [Double] { analysis.prefixMaxPTS }
    public var suffixMinPTS: [Double] { analysis.suffixMinPTS }

    public init(revision: Int, analysis: MKVCursorSampleAnalysis,
                reachesTrackHead: Bool = false, reachesTrackTail: Bool = false) {
        self.analysis = analysis
        self.reachesTrackHead = reachesTrackHead
        self.reachesTrackTail = reachesTrackTail
        self.revision = revision
    }
}
