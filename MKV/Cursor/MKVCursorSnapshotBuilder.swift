import Foundation

/// Per-reader analysis cache keyed by immutable record identity and slice; arbitrary-array callers require exact content agreement.
/// Track boundaries stay in snapshots, not cached analyses.
public final class MKVCursorAnalysisCache: @unchecked Sendable {
    private enum Key: Hashable {
        case content(first: Int64, last: Int64, count: Int)
        case records(ObjectIdentifier, Range<Int>)
    }
    private struct Entry {
        let analysis: MKVCursorSampleAnalysis
        // Retain the identity owner so object identifiers cannot be recycled.
        let records: MKVSampleRecords?
        let cost: Int
        var access: UInt64
    }
    private let lock = NSLock()
    private let maximumBytes: Int
    private let maximumEntries: Int
    private var entries: [Key: Entry] = [:]
    private var bytes = 0
    private var clock: UInt64 = 0

    public init(maximumBytes: Int = 2 * 1024 * 1024, maximumEntries: Int = 32) {
        self.maximumBytes = max(0, maximumBytes)
        self.maximumEntries = max(0, maximumEntries)
    }

    /// Identity and exact slice establish agreement without scanning records; arbitrary arrays use the checked content path.
    public func analysis(records: MKVSampleRecords, range: Range<Int>? = nil) -> MKVCursorSampleAnalysis {
        let range = range ?? records.samples.indices
        precondition(range.lowerBound >= 0 && range.upperBound <= records.samples.count)
        let key = Key.records(ObjectIdentifier(records), range)
        lock.lock()
        if var entry = entries[key] {
            clock &+= 1; entry.access = clock; entries[key] = entry
            lock.unlock()
            return entry.analysis
        }
        lock.unlock()
        let samples = range == records.samples.indices ? records.samples : Array(records.samples[range])
        let analysis = MKVCursorSampleAnalysis(samples: samples)
        let cost = records.samples.count * MemoryLayout<MKVSampleModel>.stride +
            samples.count * (80 + (range == records.samples.indices ? 0 : MemoryLayout<MKVSampleModel>.stride)) + 256
        guard cost <= maximumBytes, maximumEntries > 0 else { return analysis }
        lock.lock(); defer { lock.unlock() }
        // Another builder may have installed exactly this immutable range.
        if let entry = entries[key] { return entry.analysis }
        while bytes + cost > maximumBytes || entries.count >= maximumEntries {
            guard let victim = entries.min(by: { $0.value.access < $1.value.access }) else { break }
            bytes -= victim.value.cost; entries.removeValue(forKey: victim.key)
        }
        clock &+= 1
        entries[key] = Entry(analysis: analysis, records: records, cost: cost, access: clock)
        bytes += cost
        return analysis
    }

    public func analysis(samples: [MKVSampleModel]) -> MKVCursorSampleAnalysis {
        guard let first = samples.first, let last = samples.last else {
            return MKVCursorSampleAnalysis(samples: samples)
        }
        let key = Key.content(first: first.offset, last: last.offset, count: samples.count)
        lock.lock()
        let candidate = entries[key]?.analysis
        lock.unlock()
        // Compare immutable records outside the lock, then revalidate identity before touching LRU/accounting.
        if let candidate, candidate.samples == samples {
            lock.lock()
            if var entry = entries[key], entry.analysis === candidate {
                clock &+= 1; entry.access = clock; entries[key] = entry
                lock.unlock()
                return candidate
            }
            lock.unlock()
        }
        guard samples.allSatisfy(\.hasCanonicalTiming) else { return MKVCursorSampleAnalysis(samples: samples) }
        let analysis = MKVCursorSampleAnalysis(samples: samples)
        let cost = samples.count * (MemoryLayout<MKVSampleModel>.stride + 80) + 256
        guard cost <= maximumBytes, maximumEntries > 0 else { return analysis }
        lock.lock(); defer { lock.unlock() }
        if let old = entries.removeValue(forKey: key) { bytes -= old.cost }
        while bytes + cost > maximumBytes || entries.count >= maximumEntries {
            guard let victim = entries.min(by: { $0.value.access < $1.value.access }) else { break }
            bytes -= victim.value.cost; entries.removeValue(forKey: victim.key)
        }
        clock &+= 1
        entries[key] = Entry(analysis: analysis, records: nil, cost: cost, access: clock); bytes += cost
        return analysis
    }
}

public enum MKVCursorSnapshotBuilder {
    public static func makeSnapshot(
        analysis: MKVCursorSampleAnalysis,
        revision: Int,
        reachesTrackHead: Bool = false,
        reachesTrackTail: Bool = false
    ) -> MKVCursorCacheSnapshot {
        MKVCursorCacheSnapshot(
            revision: revision,
            analysis: analysis,
            reachesTrackHead: reachesTrackHead,
            reachesTrackTail: reachesTrackTail
        )
    }

    public static func makeSnapshot(
        samples: [MKVSampleModel],
        revision: Int,
        reachesTrackHead: Bool = false,
        reachesTrackTail: Bool = false,
        analysisCache: MKVCursorAnalysisCache? = nil
    ) -> MKVCursorCacheSnapshot {
        makeSnapshot(
            analysis: analysisCache?.analysis(samples: samples) ?? MKVCursorSampleAnalysis(samples: samples),
            revision: revision,
            reachesTrackHead: reachesTrackHead,
            reachesTrackTail: reachesTrackTail
        )
    }
}
