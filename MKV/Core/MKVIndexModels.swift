import Foundation
import MediaCore
import CoreMedia
import MediaReaderCore

public struct MKVCueSeekPoint: Sendable {
    public var timeSeconds: Double
    public var clusterOffset: Int64
    public var trackIndex: Int? = nil

    public init(timeSeconds: Double, clusterOffset: Int64, trackIndex: Int? = nil) {
        self.timeSeconds = timeSeconds
        self.clusterOffset = clusterOffset
        self.trackIndex = trackIndex
    }
}

public struct MKVIndexSnapshot: Sendable {
    public var fileName: String
    public var containerMetadata: MediaContainerMetadata
    public var tracks: [MediaTrackModel]
    public var cueSeekPoints: [MKVCueSeekPoint]
    /// Only populated by contiguous metadata scans, never inferred from sample extrema.
    public var parsedCoverage: MediaParsedCoverage? = nil
}
