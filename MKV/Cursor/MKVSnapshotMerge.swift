import Foundation
import MediaReaderCore

public extension MediaSnapshotMerge {
    static func mergeCueSeekPoints(existing: [MKVCueSeekPoint], incoming: [MKVCueSeekPoint]) -> [MKVCueSeekPoint] {
        guard !incoming.isEmpty else { return existing }
        guard !existing.isEmpty else { return incoming }
        if existing.count == incoming.count,
           let existingFirst = existing.first,
           let existingLast = existing.last,
           let incomingFirst = incoming.first,
           let incomingLast = incoming.last,
           existingFirst.clusterOffset == incomingFirst.clusterOffset,
           existingLast.clusterOffset == incomingLast.clusterOffset,
           existingFirst.timeSeconds == incomingFirst.timeSeconds,
           existingLast.timeSeconds == incomingLast.timeSeconds {
            return existing
        }
        struct Key: Hashable {
            let trackIndex: Int?
            let clusterOffset: Int64
        }
        var byKey: [Key: MKVCueSeekPoint] = [:]
        byKey.reserveCapacity(existing.count + incoming.count)
        for point in existing { byKey[Key(trackIndex: point.trackIndex, clusterOffset: point.clusterOffset)] = point }
        for point in incoming { byKey[Key(trackIndex: point.trackIndex, clusterOffset: point.clusterOffset)] = point }
        return byKey.values.sorted { lhs, rhs in
            if lhs.timeSeconds == rhs.timeSeconds {
                return lhs.clusterOffset < rhs.clusterOffset
            }
            return lhs.timeSeconds < rhs.timeSeconds
        }
    }
}
