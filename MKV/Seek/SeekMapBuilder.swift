import Foundation

public struct SeekMapBuilder {
    public init() {}

    public func buildMinimal(from structuralState: MKVStructuralState, fileLength: Int64, revision: Int) -> SeekMap {
        var anchorsByTrack: [Int: [SeekMap.Anchor]] = [:]
        var byTrackPoint: [Int: [SeekMap.Anchor]] = [:]
        var allByOffset: [Int64: SeekMap.Anchor] = [:]
        for point in structuralState.cueSeekPoints {
            let anchor = SeekMap.Anchor(timeSeconds: point.timeSeconds, clusterOffset: point.clusterOffset, isKeyframeAligned: true)
            if let trackIndex = point.trackIndex {
                byTrackPoint[trackIndex, default: []].append(anchor)
            }
            if let existing = allByOffset[point.clusterOffset] {
                if anchor.timeSeconds < existing.timeSeconds {
                    allByOffset[point.clusterOffset] = anchor
                }
            } else {
                allByOffset[point.clusterOffset] = anchor
            }
        }
        let allCueAnchors = allByOffset.values.sorted { lhs, rhs in
            if lhs.timeSeconds == rhs.timeSeconds { return lhs.clusterOffset < rhs.clusterOffset }
            return lhs.timeSeconds < rhs.timeSeconds
        }
        let primaryTrackAnchors = byTrackPoint[0].map { anchors in
            anchors.sorted { lhs, rhs in
                if lhs.timeSeconds == rhs.timeSeconds { return lhs.clusterOffset < rhs.clusterOffset }
                return lhs.timeSeconds < rhs.timeSeconds
            }
        }
        let structuralAnchors = (primaryTrackAnchors?.isEmpty == false) ? primaryTrackAnchors! : allCueAnchors
        if !structuralAnchors.isEmpty {
            anchorsByTrack[-1] = structuralAnchors
        }
        for track in structuralState.tracks {
            if let trackAnchors = byTrackPoint[track.index], !trackAnchors.isEmpty {
                anchorsByTrack[track.index] = trackAnchors.sorted { lhs, rhs in
                    if lhs.timeSeconds == rhs.timeSeconds { return lhs.clusterOffset < rhs.clusterOffset }
                    return lhs.timeSeconds < rhs.timeSeconds
                }
            } else {
                anchorsByTrack[track.index] = allCueAnchors
            }
        }
        let statsByTrack = structuralState.tracks.reduce(into: [Int: SeekMap.TimelineStats]()) { partial, track in
            let cadence = max(0.001, (track.frameDuration.map { Double($0) / 1_000_000_000.0 } ?? 0.040))
            partial[track.index] = SeekMap.TimelineStats(
                medianStepSeconds: cadence,
                p95StepSeconds: cadence,
                estimatedGOPSeconds: max(0.5, cadence * 24.0),
                maxReorderFrames: max(0, track.maxReorderFrames ?? 0)
            )
        }
        return SeekMap(
            fileLength: fileLength,
            durationSeconds: structuralState.planningHints.durationSeconds,
            anchorsByTrack: anchorsByTrack,
            statsByTrack: statsByTrack,
            revision: revision
        )
    }

    public func enrich(_ existing: SeekMap, with snapshot: MKVIndexSnapshot, revision: Int) -> SeekMap {
        var mergedAnchors = existing.anchorsByTrack
        for track in snapshot.tracks {
            let fromSamples: [SeekMap.Anchor] = track.samples.compactMap { sample in
                guard sample.keyframe, sample.pts.isFinite else { return nil }
                return SeekMap.Anchor(timeSeconds: sample.pts, clusterOffset: sample.offset, isKeyframeAligned: true)
            }
            guard !fromSamples.isEmpty else { continue }
            let combined = (mergedAnchors[track.index] ?? []) + fromSamples
            let unique = Dictionary(grouping: combined, by: \.clusterOffset).compactMap { _, group in
                group.min(by: { $0.timeSeconds < $1.timeSeconds })
            }
            mergedAnchors[track.index] = unique.sorted { lhs, rhs in
                if lhs.timeSeconds == rhs.timeSeconds {
                    return lhs.clusterOffset < rhs.clusterOffset
                }
                return lhs.timeSeconds < rhs.timeSeconds
            }
        }
        return SeekMap(
            fileLength: existing.fileLength,
            durationSeconds: snapshot.containerMetadata.durationSeconds ?? existing.durationSeconds,
            anchorsByTrack: mergedAnchors,
            statsByTrack: existing.statsByTrack,
            revision: revision
        )
    }
}
