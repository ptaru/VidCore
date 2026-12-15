import Foundation

public struct MKVProbeBudgetPolicy: Sendable {
    public let packetProbeLimit: Int
    public let minProbeWindowBytes: Int64
    public let maxProbeWindowBytes: Int64
    public let defaultProbeWindowBytes: Int64
    public let hydrationHardCeilingBytes: Int64
    public let bitrateMultiplier: Double
    public let trackDensityMultiplier: Double

    public static let `default` = MKVProbeBudgetPolicy(
        packetProbeLimit: 2000,
        minProbeWindowBytes: 16 * 1024 * 1024,
        maxProbeWindowBytes: 256 * 1024 * 1024,
        defaultProbeWindowBytes: 32 * 1024 * 1024,
        hydrationHardCeilingBytes: 512 * 1024 * 1024,
        bitrateMultiplier: 0.35,
        trackDensityMultiplier: 0.12
    )

    public init(packetProbeLimit: Int, minProbeWindowBytes: Int64, maxProbeWindowBytes: Int64, defaultProbeWindowBytes: Int64, hydrationHardCeilingBytes: Int64, bitrateMultiplier: Double, trackDensityMultiplier: Double) {
        self.packetProbeLimit = packetProbeLimit
        self.minProbeWindowBytes = minProbeWindowBytes
        self.maxProbeWindowBytes = maxProbeWindowBytes
        self.defaultProbeWindowBytes = defaultProbeWindowBytes
        self.hydrationHardCeilingBytes = hydrationHardCeilingBytes
        self.bitrateMultiplier = bitrateMultiplier
        self.trackDensityMultiplier = trackDensityMultiplier
    }

    public func adaptiveProbeWindowBytes(
        fileLength: Int64,
        durationSeconds: Double?,
        trackCount: Int
    ) -> Int64 {
        guard fileLength > 0 else { return minProbeWindowBytes }
        guard let durationSeconds, durationSeconds > 0 else {
            return min(max(defaultProbeWindowBytes, minProbeWindowBytes), min(fileLength, maxProbeWindowBytes))
        }

        let bytesPerSecond = Double(fileLength) / durationSeconds
        let densityFactor = 1.0 + (Double(max(0, trackCount - 1)) * trackDensityMultiplier)
        let adaptive = bytesPerSecond * densityFactor * bitrateMultiplier
        let clamped = min(max(adaptive, Double(minProbeWindowBytes)), Double(maxProbeWindowBytes))
        return min(Int64(clamped.rounded()), fileLength)
    }

    public func adaptiveHydrationProbeSizes(
        fileLength: Int64,
        durationSeconds: Double?,
        trackCount: Int
    ) -> [Int64] {
        guard fileLength > 0 else { return [] }
        let base = adaptiveProbeWindowBytes(
            fileLength: fileLength,
            durationSeconds: durationSeconds,
            trackCount: trackCount
        )
        let second = min(hydrationHardCeilingBytes, max(base, base * 3))
        let third = min(hydrationHardCeilingBytes, max(second, base * 8))
        let capped = [base, second, third].map { min($0, fileLength) }.filter { $0 > 0 }
        var ordered: [Int64] = []
        for size in capped where ordered.last != size {
            ordered.append(size)
        }
        return ordered
    }

}
