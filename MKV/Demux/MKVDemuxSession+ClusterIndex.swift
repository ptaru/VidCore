import Foundation
import MediaCore

// Seek index for files without Cues. Runs on the session's serial caller, like every other read.
extension MKVDemuxSession {
    /// Seek index from Cluster headers when Cues are absent: every Cluster for audio tracks, and for a video
    /// track only if one of its keyframes is among the first blocks (muxers start Clusters at video keyframes).
    /// Subtitles are excluded so their pre-roll scans back. Known-size Clusters cost one small read; unknown-size are walked.
    func clusterIndex() throws -> [Int: [(time: Int64, cluster: Int64)]] {
        let video = Set(tracks.filter { $0.type == .video }.map(\.number))
        let audio = tracks.filter { $0.type == .audio }.map(\.number)
        var result: [Int: [(time: Int64, cluster: Int64)]] = [:]
        var allClusters: [(time: Int64, cluster: Int64)] = []
        let probeBytes = 4096

        var cursor = firstClusterOffset
        while cursor < segmentEnd {
            if isAborted { throw MKVDemuxError.interrupted }
            guard let element = try? Self.readElementHeader(file, at: cursor) else { break }
            guard element.id == ID.cluster else {
                guard let size = element.size else { break }
                cursor = element.dataStart + size
                continue
            }
            let end = element.size.map { min(element.dataStart + $0, segmentEnd) }

            // Cluster timestamp and the first blocks, from one direct read.
            let count = Int(min(Int64(probeBytes), (end ?? segmentEnd) - element.dataStart))
            guard count > 0, let probe = try? file.readUncached(at: element.dataStart, count: count) else { break }
            var reader = EBMLDataReader(data: probe)
            var timestamp: Int64?
            var keyframes: [Int: Int64] = [:]
            while reader.offset < probe.count {
                guard let id = try? reader.readVINT(), let size = try? reader.readVINT(),
                      !EBMLIsUnknownSizedElement(value: size.value, length: size.length) else { break }
                let start = reader.offset
                if id.rawID == ID.clusterTimestamp, start + Int(size.value) <= probe.count, size.value <= 8 {
                    timestamp = Int64(clamping: probe[start..<(start + Int(size.value))].reduce(UInt64(0)) { $0 << 8 | UInt64($1) })
                } else if id.rawID == ID.simpleBlock, let timestamp,
                          let block = Self.blockKey(probe, at: start), video.contains(block.track),
                          block.flags & 0x80 != 0, keyframes[block.track] == nil {
                    keyframes[block.track] = (timestamp &+ block.relative) &* timestampScale
                } else if ID.topLevel.contains(id.rawID) {
                    break
                }
                guard Int64(start) + size.value <= Int64(probe.count) else { break }
                reader.seek(to: start + Int(size.value))
            }
            if let timestamp {
                let time = timestamp &* timestampScale
                allClusters.append((time, cursor))
                for track in audio { result[track, default: []].append((time, cursor)) }
                for (track, keyTime) in keyframes { result[track, default: []].append((keyTime, cursor)) }
            }

            if let end {
                cursor = end
            } else {
                cursor = try endOfUnknownSizedCluster(from: element.dataStart)
            }
        }
        // A video track with no keyframe found at any Cluster start falls back to every Cluster.
        for track in video where result[track] == nil && !allClusters.isEmpty { result[track] = allClusters }
        for key in result.keys { result[key]!.sort { $0.time < $1.time } }
        return result
    }

    /// Last Cluster starting at or before `nanoseconds`, bisecting byte position as libavformat does without Cues;
    /// nil if none. For video, steps back up to 16 Clusters to one whose first blocks include its keyframe.
    func bisectCluster(toNanoseconds nanoseconds: Int64, track: Int) throws -> (offset: Int64, time: Int64)? {
        guard var cluster = try bisectCluster(toNanoseconds: nanoseconds) else { return nil }
        guard tracks.contains(where: { $0.number == track && $0.type == .video }) else { return cluster }
        for _ in 0..<16 where !(try clusterOpensWithKeyframe(at: cluster.offset, track: track)) {
            guard cluster.time > 0, let earlier = try bisectCluster(toNanoseconds: cluster.time - 1),
                  earlier.offset < cluster.offset else { break }
            cluster = earlier
        }
        return cluster
    }

    private func clusterOpensWithKeyframe(at offset: Int64, track: Int) throws -> Bool {
        guard let element = try? Self.readElementHeader(file, at: offset), element.id == ID.cluster else { return false }
        let end = element.size.map { min(element.dataStart + $0, segmentEnd) } ?? segmentEnd
        let count = Int(min(4096, end - element.dataStart))
        guard count > 0, let probe = try? file.readUncached(at: element.dataStart, count: count) else { return false }
        var reader = EBMLDataReader(data: probe)
        while reader.offset < probe.count {
            guard let id = try? reader.readVINT(), let size = try? reader.readVINT(),
                  !EBMLIsUnknownSizedElement(value: size.value, length: size.length) else { return false }
            let start = reader.offset
            if id.rawID == ID.simpleBlock, let block = Self.blockKey(probe, at: start), block.track == track {
                return block.flags & 0x80 != 0
            } else if ID.topLevel.contains(id.rawID) {
                return false
            }
            guard Int64(start) + size.value <= Int64(probe.count) else { return false }
            reader.seek(to: start + Int(size.value))
        }
        return false
    }

    func bisectCluster(toNanoseconds nanoseconds: Int64) throws -> (offset: Int64, time: Int64)? {
        guard let first = try clusterStart(atOrAfter: firstClusterOffset) else { return nil }
        if nanoseconds <= first.time { return (first.offset, first.time) }
        // Interpolate by time between a Cluster at/before target and a bound after it (time is roughly
        // linear in bytes); stop once the next Cluster after best is past target, since its size locates it.
        var best = first
        var upper = (offset: segmentEnd, time: max(durationNanoseconds.map { first.time + $0 } ?? 0, nanoseconds + 1))
        for _ in 0..<32 {
            if isAborted { throw MKVDemuxError.interrupted }
            if let end = best.end, end < upper.offset, let next = clusterHeader(at: end) {
                if next.time > nanoseconds { break }
                best = next
            }
            let floor = best.end ?? (best.offset + 1)
            guard upper.offset - floor > 1 else { break }
            let fraction = Double(nanoseconds - best.time) / Double(max(1, upper.time - best.time))
            let estimate = floor + Int64(Double(upper.offset - floor) * min(max(fraction, 0), 1))
            let mid = min(max(estimate, floor), upper.offset - 1)
            guard let cluster = try clusterStart(atOrAfter: mid), cluster.offset < upper.offset else {
                upper = (mid, upper.time)
                continue
            }
            if cluster.time <= nanoseconds {
                best = cluster
            } else {
                upper = (cluster.offset, cluster.time)
                // Nothing starts between `mid` and that Cluster; look before `mid` next.
                if mid > floor { upper.offset = mid }
            }
        }
        return (best.offset, best.time)
    }

    /// First Cluster at or after `offset` (within 16 MB) whose header and leading Timestamp parse;
    /// Cluster-ID-like payload bytes are skipped. `end` is nil for unknown-sized Clusters.
    private func clusterStart(atOrAfter offset: Int64) throws -> (offset: Int64, time: Int64, end: Int64?)? {
        let window = 256 * 1024
        let clusterID = Data([0x1F, 0x43, 0xB6, 0x75])
        var base = offset
        while base < min(segmentEnd, offset + 16 << 20) {
            if isAborted { throw MKVDemuxError.interrupted }
            let count = Int(min(Int64(window + 3), segmentEnd - base))
            guard count > 4, let data = try? file.readUncached(at: base, count: count) else { return nil }
            var searchStart = data.startIndex
            while let found = data.range(of: clusterID, in: searchStart..<data.endIndex) {
                let candidate = base + Int64(found.lowerBound - data.startIndex)
                if let header = clusterHeader(at: candidate) { return header }
                searchStart = found.lowerBound + 1
            }
            base += Int64(window)
        }
        return nil
    }

    private func clusterHeader(at offset: Int64) -> (offset: Int64, time: Int64, end: Int64?)? {
        guard let element = try? Self.readElementHeader(file, at: offset), element.id == ID.cluster,
              element.size.map({ element.dataStart + $0 <= segmentEnd }) ?? true,
              let time = clusterTimestamp(dataStart: element.dataStart) else { return nil }
        return (offset, time, element.size.map { element.dataStart + $0 })
    }

    private func clusterTimestamp(dataStart: Int64) -> Int64? {
        guard let probe = try? file.readUncached(at: dataStart, count: Int(min(64, segmentEnd - dataStart))) else { return nil }
        var reader = EBMLDataReader(data: probe)
        // CRC-32, Void, Position and PrevSize may precede the Timestamp.
        let skippable: Set<Int64> = [0xBF, 0xEC, 0xA7, 0xAB]
        var id = try? reader.readVINT()
        var size = try? reader.readVINT()
        while let current = id, skippable.contains(current.rawID), let length = size,
              reader.offset + Int(length.value) < probe.count {
            reader.seek(to: reader.offset + Int(length.value))
            id = try? reader.readVINT()
            size = try? reader.readVINT()
        }
        guard let id, id.rawID == ID.clusterTimestamp, let size, (1...8).contains(size.value),
              reader.offset + Int(size.value) <= probe.count else { return nil }
        let start = probe.startIndex + reader.offset
        let value = probe[start..<(start + Int(size.value))].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        return Int64(clamping: value) &* timestampScale
    }

    /// The offset of the level-1 element ending an unknown-sized Cluster.
    private func endOfUnknownSizedCluster(from start: Int64) throws -> Int64 {
        var cursor = start
        while cursor < segmentEnd {
            if isAborted { throw MKVDemuxError.interrupted }
            guard let child = try? Self.readElementHeader(file, at: cursor) else { return segmentEnd }
            if ID.topLevel.contains(child.id) { return cursor }
            guard let size = child.size else { return segmentEnd }
            cursor = child.dataStart + size
        }
        return segmentEnd
    }

    private static func blockKey(_ data: Data, at offset: Int) -> (track: Int, relative: Int64, flags: UInt8)? {
        var reader = EBMLDataReader(data: data)
        reader.seek(to: offset)
        guard let track = try? reader.readVINT(), reader.offset + 3 <= data.count else { return nil }
        let base = data.startIndex + reader.offset
        let relative = Int64(Int16(bitPattern: UInt16(data[base]) << 8 | UInt16(data[base + 1])))
        return (Int(track.value), relative, data[base + 2])
    }
}
