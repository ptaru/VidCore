import Foundation

public enum MediaSampleCoverageTimeline: Hashable, Sendable {
    case presentation
    case decode
}

/// Immutable view metadata over one authoritative analysis allocation.
public struct MediaCursorCacheSnapshot: Sendable {
    public let analysis: MediaCursorSampleAnalysis
    public let reachesTrackHead: Bool
    public let reachesTrackTail: Bool
    public let revision: Int
    public var samples: [MediaSample] { analysis.samples }
    public var decodeTimelineByDecodeIndex: [Double] { analysis.decodeTimelineByDecodeIndex }
    public var presentationOrderDecodeIndices: [Int] { analysis.presentationOrderDecodeIndices }
    public var presentationPositionByDecodeIndex: [Int] { analysis.presentationPositionByDecodeIndex }
    public var presentationPTSByPosition: [Double] { analysis.presentationPTSByPosition }
    public var prefixMaxPTS: [Double] { analysis.prefixMaxPTS }
    public var suffixMinPTS: [Double] { analysis.suffixMinPTS }

    public init(revision: Int, analysis: MediaCursorSampleAnalysis,
                reachesTrackHead: Bool = false, reachesTrackTail: Bool = false) {
        self.analysis = analysis
        self.reachesTrackHead = reachesTrackHead
        self.reachesTrackTail = reachesTrackTail
        self.revision = revision
    }
}
