import Foundation
import MediaReaderCore

public struct MKVReusableIndexState {
    let ebmlState: EBMLReusableStructuralCueState

    init(ebmlState: EBMLReusableStructuralCueState) {
        self.ebmlState = ebmlState
    }

    /// Concurrent probes may share a snapshot; retain earlier independently recovered metadata when the later
    /// result lacks it.
    public func mergingMetadata(from previous: MKVReusableIndexState?) -> MKVReusableIndexState {
        guard let previous, previous.ebmlState.fileName == ebmlState.fileName,
              previous.ebmlState.fileLength == ebmlState.fileLength else { return self }
        var combined = ebmlState
        combined.trackBuilders = ebmlState.trackBuilders.mapValues { $0.structuralClone() }
        for (number, builder) in combined.trackBuilders {
            guard let old = previous.ebmlState.trackBuilders[number], old.codec == builder.codec,
                  old.extradata == builder.extradata, builder.videoMetadata == nil,
                  old.videoMetadata != nil else { continue }
            builder.videoMetadata = old.videoMetadata
            builder.effectiveExtradata = old.effectiveExtradata
            builder.codecConfigSource = old.codecConfigSource
            builder.updateDimensionsFromBitstream()
        }
        return MKVReusableIndexState(ebmlState: combined)
    }

}

public protocol MKVUnifiedIndexing: AnyObject {
    func load(
        byteSource: MKVByteSource,
        context: IndexingContext
    ) async throws -> MKVIndexSnapshot
    func exportReusableState(for byteSource: MKVByteSource) -> MKVReusableIndexState?
    func importReusableState(_ state: MKVReusableIndexState)
}

public final class MKVUnifiedIndexer: @unchecked Sendable, MKVUnifiedIndexing {
    private let provider: EBMLIndexProvider

    public init(
        probeBudget: MKVProbeBudgetPolicy = .default,
        limiterHitHandler: (@Sendable (ProbeLimiterHit, String) -> Void)? = nil
    ) {
        provider = EBMLIndexProvider(probeBudget: probeBudget, limiterHitHandler: limiterHitHandler)
    }

    /// The context is the single source of request mode, range and track scope.
    @concurrent
    public func load(byteSource: MKVByteSource, context: IndexingContext) async throws -> MKVIndexSnapshot {
        return try await MKVIndexingLog.$mode.withValue(byteSource.diagnosticsMode) {
            try await loadConfigured(byteSource: byteSource, context: context)
        }
    }

    private func loadConfigured(byteSource: MKVByteSource, context: IndexingContext) async throws -> MKVIndexSnapshot {
        switch context.intent {
        case .header:
            return try await provider.loadHeaderIndex(byteSource: byteSource, context: context)
        case let .metadataRangeProbe(range, trackIndex):
            return try await provider.loadRangeIndex(byteSource: byteSource, range: range, context: context,
                preferredSampleTrackIndex: trackIndex,
                performVideoMetadataEnrichment: true,
                videoMetadataEnrichmentTrackIndices: trackIndex.map { Set([$0]) })
        case let .canonicalRangeProbe(range, trackIndex):
            return try await provider.loadRangeIndex(byteSource: byteSource, range: range, context: context,
                preferredSampleTrackIndex: trackIndex)
        }
    }

    public func exportReusableState(for byteSource: MKVByteSource) -> MKVReusableIndexState? {
        guard let state = provider.exportReusableStructuralCueState(for: byteSource) else { return nil }
        return MKVReusableIndexState(ebmlState: state)
    }

    public func importReusableState(_ state: MKVReusableIndexState) {
        provider.importReusableStructuralCueState(state.ebmlState)
    }
}

