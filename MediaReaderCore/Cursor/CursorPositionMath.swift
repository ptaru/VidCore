import Foundation

/// Pure position math; no cursor state, locks or callbacks.
public enum CursorPositionMath {
    public static func decodeIndex(forDecodeOrderKey key: Int64, in samples: [MediaSample]) -> Int? {
        var low = 0, high = samples.count
        while low < high {
            let mid = (low + high) / 2
            if samples[mid].decodeOrderKey < key { low = mid + 1 } else { high = mid }
        }
        return low < samples.count && samples[low].decodeOrderKey == key ? low : nil
    }

    public static func decodeIndexNearest(toPresentationPTS targetPTS: Double, in snapshot: MediaCursorCacheSnapshot) -> Int {
        guard !snapshot.samples.isEmpty else { return 0 }
        let ptsByPosition = snapshot.presentationPTSByPosition
        let decodeIndices = snapshot.presentationOrderDecodeIndices
        var low = 0
        var high = ptsByPosition.count - 1
        var lastAtOrBefore = -1
        while low <= high {
            let mid = (low + high) / 2
            if ptsByPosition[mid] <= targetPTS {
                lastAtOrBefore = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        let position = lastAtOrBefore >= 0 ? lastAtOrBefore : 0
        return decodeIndices[position]
    }

    public static func decodeIndexNearest(toDecodeSeconds targetSeconds: Double, in snapshot: MediaCursorCacheSnapshot) -> Int {
        guard !snapshot.samples.isEmpty else { return 0 }
        let timeline = snapshot.decodeTimelineByDecodeIndex
        var low = 0
        var high = timeline.count - 1
        var lastAtOrBefore = -1
        while low <= high {
            let mid = (low + high) / 2
            if timeline[mid] <= targetSeconds {
                lastAtOrBefore = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        return lastAtOrBefore >= 0 ? lastAtOrBefore : 0
    }

    public static func decodeIndex(
        forDecodeAnchor targetSeconds: Double,
        direction: SeekContinuationDirection?,
        in snapshot: MediaCursorCacheSnapshot
    ) -> Int {
        guard !snapshot.samples.isEmpty else { return 0 }
        switch direction {
        case .forward:
            var low = 0
            var high = snapshot.decodeTimelineByDecodeIndex.count - 1
            var result = high
            while low <= high {
                let mid = (low + high) / 2
                if snapshot.decodeTimelineByDecodeIndex[mid] >= targetSeconds {
                    result = mid
                    high = mid - 1
                } else {
                    low = mid + 1
                }
            }
            return result
        case .backward:
            return decodeIndexNearest(toDecodeSeconds: targetSeconds, in: snapshot)
        case .none:
            return decodeIndexNearest(toDecodeSeconds: targetSeconds, in: snapshot)
        @unknown default:
            return decodeIndexNearest(toDecodeSeconds: targetSeconds, in: snapshot)
        }
    }

    public static func decodeIndex(
        forPresentationAnchor targetSeconds: Double,
        direction: SeekContinuationDirection?,
        in snapshot: MediaCursorCacheSnapshot
    ) -> Int {
        guard !snapshot.samples.isEmpty else { return 0 }
        switch direction {
        case .forward:
            var low = 0
            var high = snapshot.presentationPTSByPosition.count - 1
            var result = high
            while low <= high {
                let mid = (low + high) / 2
                if snapshot.presentationPTSByPosition[mid] >= targetSeconds {
                    result = mid
                    high = mid - 1
                } else {
                    low = mid + 1
                }
            }
            return snapshot.presentationOrderDecodeIndices[result]
        case .backward:
            return decodeIndexNearest(toPresentationPTS: targetSeconds, in: snapshot)
        case .none:
            return decodeIndexNearest(toPresentationPTS: targetSeconds, in: snapshot)
        @unknown default:
            return decodeIndexNearest(toPresentationPTS: targetSeconds, in: snapshot)
        }
    }

    public static func approximateStepDuration(
        sampleDuration: Double?,
        frameDurationNanoseconds: Int64,
        isAudio: Bool,
        samplesPerFrame: Int,
        sampleRate: Double
    ) -> Double {
        if let duration = sampleDuration, duration.isFinite, duration > 0 {
            return duration
        }
        if frameDurationNanoseconds > 0 {
            return Double(frameDurationNanoseconds) / 1_000_000_000.0
        }
        if isAudio, samplesPerFrame > 0, sampleRate.isFinite, sampleRate > 0 {
            return Double(samplesPerFrame) / sampleRate
        }
        return 0.040
    }

    /// Suspicious decode step: canonical records need a proven traversal; legacy records must lack an
    /// out-of-range adjacent gap.
    public static func isSuspiciousDecodeGap(
        samples: [MediaSample],
        decodeTimeline: [Double],
        from fromIndex: Int,
        to toIndex: Int,
        fallbackStepSeconds: Double
    ) -> Bool {
        let lower = min(fromIndex, toIndex)
        let upper = max(fromIndex, toIndex)
        guard lower >= 0, upper < samples.count, lower < upper else { return false }
        if samples[lower...upper].allSatisfy(\.hasCanonicalTiming) {
            return !SeekOperationEvaluator.hasProvenTraversal(samples[lower...upper])
        }
        for i in lower..<upper {
            if samples[i].hasCanonicalTiming {
                if samples[i].nextDecodeOffset != samples[i + 1].offset { return true }
            } else {
                // Legacy input has no adjacency proof; check adjacent gaps, not elapsed time across the whole request.
                let gap = decodeTimeline[i + 1] - decodeTimeline[i]
                let nominal = max(0.001, samples[i].duration ?? fallbackStepSeconds)
                if !gap.isFinite || gap <= 0 || gap > max(2, nominal * 128) { return true }
            }
        }
        return false
    }
}
