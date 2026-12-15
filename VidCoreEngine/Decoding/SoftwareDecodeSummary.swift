import Foundation

/// Swift view of `SoftwareDecodeCounters`. Counts are monotonic except `poolLive`;
/// subtract an earlier summary for an interval.
public struct SoftwareDecodeSummary: Sendable, Equatable, Codable {
    /// Converted pictures by reason (`disabled`, `noDirectRendering`, `unsupportedFormat`,
    /// `standardFormatRequired`, `oddDimensions`, `allocationFailed`).
    public var fallbackFrames: [String: Int] = [:]
    public var convertedBytes: Int64 = 0
    public var packedBytes: Int64 = 0
    public var cpuGrainBytes: Int64 = 0
    public var poolAllocations = 0
    public var poolSurfacesCreated = 0
    public var poolsCreated = 0
    public var poolLive = 0
    public var poolPeakLive = 0

    public init() {}

    static let reasonNames = [
        "disabled", "noDirectRendering", "unsupportedFormat",
        "standardFormatRequired", "oddDimensions", "allocationFailed",
    ]

    init(_ counters: SoftwareDecodeCounters) {
        let fallback = withUnsafeBytes(of: counters.fallbackFrames) { Array($0.bindMemory(to: Int.self)) }
        for (name, count) in zip(Self.reasonNames, fallback) where count > 0 { fallbackFrames[name] = count }
        convertedBytes = counters.convertedBytes
        packedBytes = counters.packedBytes
        cpuGrainBytes = counters.cpuGrainBytes
        poolAllocations = counters.poolAllocations
        poolSurfacesCreated = counters.poolSurfacesCreated
        poolsCreated = counters.poolsCreated
        poolLive = counters.poolLive
        poolPeakLive = counters.poolPeakLive
    }

    public var totalFallbackFrames: Int { fallbackFrames.values.reduce(0, +) }
    /// Allocations served by an IOSurface the pool had already handed out.
    public var poolReuses: Int { poolAllocations - poolSurfacesCreated }

    /// Counts since `start`; live and peak use stay at their current values.
    public func since(_ start: SoftwareDecodeSummary) -> SoftwareDecodeSummary {
        var result = self
        result.fallbackFrames = fallbackFrames.reduce(into: [:]) { out, entry in
            let count = entry.value - (start.fallbackFrames[entry.key] ?? 0)
            if count > 0 { out[entry.key] = count }
        }
        result.convertedBytes -= start.convertedBytes
        result.packedBytes -= start.packedBytes
        result.cpuGrainBytes -= start.cpuGrainBytes
        result.poolAllocations -= start.poolAllocations
        result.poolSurfacesCreated -= start.poolSurfacesCreated
        result.poolsCreated -= start.poolsCreated
        return result
    }
}
