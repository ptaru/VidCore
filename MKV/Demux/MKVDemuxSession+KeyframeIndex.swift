import Foundation

// Exact video keyframe index: Cues merged with every keyframe read, filled in by header-only scans
// where a seek finds a gap. Runs on the session's serial caller, like every other read.
extension MKVDemuxSession {
    /// A seek scans for a closer keyframe when the nearest known one is further back than this.
    static let keyframeScanThreshold: Int64 = 1_000_000_000
    /// How far past the known keyframe a scan reads, in media time.
    static let keyframeScanSpan: Int64 = 30_000_000_000

    /// Search the two sorted sources without merging them or starting a cluster scan.
    public func knownKeyframe(track: Int, atOrAfter time: Int64) -> Int64? {
        func first(_ entries: [(time: Int64, cluster: Int64)]) -> Int64? {
            let i = entries.partitioningIndex { $0.time >= time }
            return i < entries.count ? entries[i].time : nil
        }
        let cue = first(cueStore?[track] ?? [])
        let observed = first(observedKeyframes[track] ?? [])
        if let cue, let observed { return min(cue, observed) }
        return cue ?? observed
    }

    /// Every known keyframe of a video track by time and Cluster: Cues (or scan index) merged with keyframes read since opening.
    func keyframeIndex(track: Int) -> [(time: Int64, cluster: Int64)] {
        let cues = (try? cueIndex())?[track] ?? []
        let observed = observedKeyframes[track] ?? []
        guard !observed.isEmpty else { return cues }
        var merged: [(time: Int64, cluster: Int64)] = []
        merged.reserveCapacity(cues.count + observed.count)
        var i = 0, j = 0
        while i < cues.count || j < observed.count {
            let next: (time: Int64, cluster: Int64)
            if j >= observed.count || (i < cues.count && cues[i].time <= observed[j].time) {
                next = cues[i]
                i += 1
            } else {
                next = observed[j]
                j += 1
            }
            if merged.last?.time != next.time { merged.append(next) }
        }
        return merged
    }

    /// Records a keyframe read at `time` in the Cluster at `cluster`, noting whether the
    /// track's Cues list it.
    func recordKeyframe(track: Int, time: Int64, cluster: Int64) {
        var list = observedKeyframes[track] ?? []
        if !isIndexedByScan, cuesListEveryKeyframe[track] != false, let cues = cueStore?[track] {
            let index = cues.partitioningIndex { $0.time >= time }
            if index == cues.count || cues[index].time != time {
                cuesListEveryKeyframe[track] = false
            } else if index > 0, let previous = Self.latest(in: list, atOrBefore: time - 1),
                      previous.time == cues[index - 1].time {
                // Two keyframes read in a row, adjacent in Cues too.
                cuesListEveryKeyframe[track] = true
            }
        }
        if let last = list.last, last.time < time {
            list.append((time, cluster))
        } else {
            let index = list.partitioningIndex { $0.time >= time }
            guard index == list.count || list[index].time != time else { return }
            list.insert((time, cluster), at: index)
        }
        observedKeyframes[track] = list
    }

    static func latest(in list: [(time: Int64, cluster: Int64)], atOrBefore time: Int64) -> (time: Int64, cluster: Int64)? {
        let index = list.partitioningIndex { $0.time > time }
        return index > 0 ? list[index - 1] : nil
    }

    /// Reads block headers (no payloads) from the Cluster at `offset` until `track` passes `end`, recording keyframes; caller resets read position.
    func scanHeaders(track: Int, from offset: Int64, through end: Int64) throws {
        resetReadState(at: offset)
        scan: while try readNextBlock() {
            if isAborted { throw MKVDemuxError.interrupted }
            for frame in takePendingFrames() where frame.trackNumber == track {
                if let time = frame.timestampNanoseconds, time > end { break scan }
            }
        }
    }

    /// Without Cues, finds the latest keyframe at/before `target` from cache or by bisecting a little before it,
    /// scanning headers forward with widening spans. nil if none found.
    func keyframeByBisection(track: Int, toward target: Int64) throws -> (time: Int64, cluster: Int64)? {
        if let known = Self.latest(in: observedKeyframes[track] ?? [], atOrBefore: target),
           target - known.time <= Self.keyframeScanThreshold {
            return known
        }
        for span in Self.bisectionScanSpans {
            guard let cluster = try bisectCluster(toNanoseconds: max(0, target - span)) else { return nil }
            try scanHeaders(track: track, from: cluster.offset, through: target)
            if let known = Self.latest(in: observedKeyframes[track] ?? [], atOrBefore: target), known.time >= cluster.time {
                return known
            }
            if cluster.offset <= firstClusterOffset { break }
        }
        return Self.latest(in: observedKeyframes[track] ?? [], atOrBefore: target)
    }

    /// How far before a target a cue-less seek starts scanning, widening until a keyframe is found.
    static let bisectionScanSpans: [Int64] = [2, 10, 30, 120].map { $0 * 1_000_000_000 }

    /// Latest keyframe at/before `target`, starting from `landing`: already-read keyframes may be closer, and a gap
    /// over one second scans headers (no payloads) to the target. Caller must reset the read position.
    func refinedKeyframe(track: Int, from landing: (time: Int64, cluster: Int64), toward target: Int64)
        throws -> (time: Int64, cluster: Int64) {
        var best = landing
        if let known = Self.latest(in: observedKeyframes[track] ?? [], atOrBefore: target), known.time > best.time {
            best = known
        }
        guard target - best.time > Self.keyframeScanThreshold, cuesListEveryKeyframe[track] != true else { return best }
        let knownBefore = observedKeyframes[track]?.count ?? 0
        try scanHeaders(track: track, from: best.cluster, through: min(target, best.time + Self.keyframeScanSpan))
        if let known = Self.latest(in: observedKeyframes[track] ?? [], atOrBefore: target), known.time > best.time {
            best = known
        } else if cuesListEveryKeyframe[track] == nil, (observedKeyframes[track]?.count ?? 0) <= knownBefore + 1 {
            // Nothing between known keyframe and target: long GOPs, not sparse Cues.
            cuesListEveryKeyframe[track] = true
        }
        return best
    }
}

private extension Array {
    /// The first index whose element satisfies `predicate`, which must be false then true along the array.
    func partitioningIndex(where predicate: (Element) -> Bool) -> Int {
        var low = 0, high = count
        while low < high {
            let mid = (low + high) / 2
            if predicate(self[mid]) { high = mid } else { low = mid + 1 }
        }
        return low
    }
}
