import Foundation

public enum MediaSnapshotMerge {
    private static func preferredSampleForDuplicateOffset(_ lhs: MediaSample, _ rhs: MediaSample) -> MediaSample {
        // Canonical records are immutable; overlapping scans must reproduce them.
        if lhs.hasCanonicalTiming { return lhs }
        if rhs.hasCanonicalTiming { return rhs }
        func score(_ sample: MediaSample) -> Int {
            var value = 0
            if let dts = sample.dts, dts.isFinite {
                value += 4
            }
            if let duration = sample.duration, duration.isFinite, duration > 0 {
                value += 2
            }
            if sample.keyframe {
                value += 1
            }
            return value
        }

        let lhsScore = score(lhs)
        let rhsScore = score(rhs)
        if rhsScore > lhsScore {
            return rhs
        }
        if lhsScore > rhsScore {
            return lhs
        }
        // Tie-breaker prefers incoming sample to keep newest parsed metadata.
        return rhs
    }

    public static func mergeTrackModel(
        existing: MediaTrackModel,
        incoming: MediaTrackModel,
        mergeSampleData: Bool = true
    ) -> MediaTrackModel {
        var merged = existing
        merged.codec = incoming.codec
        merged.width = incoming.width
        merged.height = incoming.height
        merged.extradata = incoming.extradata ?? existing.extradata
        merged.effectiveExtradata = incoming.effectiveExtradata ?? existing.effectiveExtradata
        merged.codecConfigSource = incoming.codecConfigSource ?? existing.codecConfigSource
        merged.dolbyVisionConfigurationData = incoming.dolbyVisionConfigurationData ?? existing.dolbyVisionConfigurationData
        merged.fourcc = incoming.fourcc ?? existing.fourcc
        merged.timescale = max(incoming.timescale, 1)
        merged.nominalFPS = incoming.nominalFPS ?? existing.nominalFPS
        merged.frameDuration = incoming.frameDuration ?? existing.frameDuration
        merged.sampleRate = incoming.sampleRate ?? existing.sampleRate
        merged.channels = incoming.channels ?? existing.channels
        merged.audioBitDepth = incoming.audioBitDepth ?? existing.audioBitDepth
        merged.samplesPerFrame = incoming.samplesPerFrame ?? existing.samplesPerFrame
        merged.codecDelay = incoming.codecDelay ?? existing.codecDelay
        merged.seekPreRoll = incoming.seekPreRoll ?? existing.seekPreRoll
        merged.maxReorderFrames = incoming.maxReorderFrames ?? existing.maxReorderFrames
        merged.observedFrameReordering = existing.observedFrameReordering || incoming.observedFrameReordering
        merged.videoMetadata = incoming.videoMetadata ?? existing.videoMetadata
        merged.containerVideoMetadata = incoming.containerVideoMetadata ?? existing.containerVideoMetadata
        merged.isEnabledTrack = incoming.isEnabledTrack
        merged.isDefaultTrack = incoming.isDefaultTrack
        merged.metadata = incoming.metadata
        if mergeSampleData {
            merged.samples = mergeSamples(existing: existing.samples, incoming: incoming.samples)
        }
        return merged
    }

    public static func mergeSamples(existing: [MediaSample], incoming: [MediaSample]) -> [MediaSample] {
        guard !existing.isEmpty else { return incoming }
        guard !incoming.isEmpty else { return existing }
        let isSortedByOffset: ([MediaSample]) -> Bool = { samples in
            guard samples.count > 1 else { return true }
            for idx in 1..<samples.count where samples[idx - 1].offset > samples[idx].offset {
                return false
            }
            return true
        }

        if isSortedByOffset(existing), isSortedByOffset(incoming) {
            let existingLastOffset = existing[existing.count - 1].offset
            let incomingFirstOffset = incoming[0].offset
            if incomingFirstOffset > existingLastOffset {
                var combined = existing
                combined.append(contentsOf: incoming)
                return combined
            }

            let incomingLastOffset = incoming[incoming.count - 1].offset
            let existingFirstOffset = existing[0].offset
            if incomingLastOffset < existingFirstOffset {
                var combined = incoming
                combined.append(contentsOf: existing)
                return combined
            }

            if incomingFirstOffset >= existingFirstOffset {
                var lower = 0
                var upper = existing.count
                while lower < upper {
                    let mid = (lower + upper) / 2
                    if existing[mid].offset < incomingFirstOffset {
                        lower = mid + 1
                    } else {
                        upper = mid
                    }
                }
                if lower > 0 {
                    let prefix = existing[0..<lower]
                    let overlap = Array(existing[lower...])
                    let mergedOverlap = mergeSamples(existing: overlap, incoming: incoming)
                    var combined = Array(prefix)
                    combined.reserveCapacity(prefix.count + mergedOverlap.count)
                    combined.append(contentsOf: mergedOverlap)
                    return combined
                }
            } else if incomingLastOffset <= existingLastOffset {
                var lower = 0
                var upper = existing.count
                while lower < upper {
                    let mid = (lower + upper) / 2
                    if existing[mid].offset <= incomingLastOffset {
                        lower = mid + 1
                    } else {
                        upper = mid
                    }
                }
                if lower < existing.count {
                    let suffix = existing[lower..<existing.count]
                    let overlap = Array(existing[0..<lower])
                    let mergedOverlap = mergeSamples(existing: overlap, incoming: incoming)
                    var combined: [MediaSample] = []
                    combined.reserveCapacity(mergedOverlap.count + suffix.count)
                    combined.append(contentsOf: mergedOverlap)
                    combined.append(contentsOf: suffix)
                    return combined
                }
            }

            var merged: [MediaSample] = []
            merged.reserveCapacity(existing.count + incoming.count)
            var i = 0
            var j = 0
            while i < existing.count && j < incoming.count {
                let lhs = existing[i]
                let rhs = incoming[j]
                if lhs.offset < rhs.offset {
                    merged.append(lhs)
                    i += 1
                } else if lhs.offset > rhs.offset {
                    merged.append(rhs)
                    j += 1
                } else {
                    merged.append(preferredSampleForDuplicateOffset(lhs, rhs))
                    i += 1
                    j += 1
                }
            }
            if i < existing.count {
                merged.append(contentsOf: existing[i...])
            }
            if j < incoming.count {
                merged.append(contentsOf: incoming[j...])
            }
            return merged
        }

        var combined = existing
        combined.reserveCapacity(existing.count + incoming.count)
        combined.append(contentsOf: incoming)
        combined.sort { lhs, rhs in
            if lhs.offset == rhs.offset { return lhs.pts < rhs.pts }
            return lhs.offset < rhs.offset
        }

        var unique: [MediaSample] = []
        unique.reserveCapacity(combined.count)
        var lastOffset: Int64?
        for sample in combined {
            if sample.offset != lastOffset {
                unique.append(sample)
                lastOffset = sample.offset
            } else {
                let previous = unique[unique.count - 1]
                unique[unique.count - 1] = preferredSampleForDuplicateOffset(previous, sample)
            }
        }
        return unique
    }
}
