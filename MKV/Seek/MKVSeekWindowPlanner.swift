import Foundation

public enum MKVSeekWindowPlanner {
    public static func hydrationRanges(
        fileLength: Int64,
        durationSeconds: Double?,
        trackCount: Int,
        probeBudget: MKVProbeBudgetPolicy
    ) -> [Range<Int64>] {
        guard fileLength > 0 else { return [] }
        let sizes = probeBudget.adaptiveHydrationProbeSizes(
            fileLength: fileLength,
            durationSeconds: durationSeconds,
            trackCount: trackCount
        )
        return sizes
            .filter { $0 > 0 }
            .map { min(fileLength, $0) }
            .compactMap { upper in
                guard upper > 0 else { return nil }
                return Int64(0)..<upper
            }
    }
}
