import Foundation

/// Single definition of record validity and decode adjacency behind navigation proofs.
extension MediaSample {
    /// Strictly increasing decode-order identity: table position when present, else offset.
    public var decodeOrderKey: Int64 { decodeOrdinal ?? offset }

    /// Canonical timing navigability: table-ordered records may present before decode and have zero duration;
    /// inferred may not.
    var hasNavigableTiming: Bool {
        guard hasCanonicalTiming, pts.isFinite, let dts, dts.isFinite,
              let duration, duration.isFinite else { return false }
        if decodeOrdinal != nil { return duration >= 0 }
        return duration > 0 && dts <= pts + 0.000_001
    }

    /// Whether `next` directly follows in decode order.
    func isProvenPredecessor(of next: MediaSample) -> Bool {
        guard nextDecodeOffset == next.offset, let dts, let nextDTS = next.dts,
              nextDecodeTimestamp.map({ $0 == nextDTS }) ?? true else { return false }
        switch (decodeOrdinal, next.decodeOrdinal) {
        case let (ordinal?, nextOrdinal?): return ordinal + 1 == nextOrdinal && dts <= nextDTS
        case (nil, nil): return offset < next.offset && dts < nextDTS
        default: return false
        }
    }
}
