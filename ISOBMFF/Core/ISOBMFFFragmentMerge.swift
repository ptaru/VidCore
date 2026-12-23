import Foundation
import MediaReaderCore

enum ISOBMFFFragmentMerge {
    static func makeAccumulators(
        for index: ISOBMFFIndex, computePresentationDurations: Bool = true
    ) throws -> [Int: ISOFragmentTrackAccumulator] {
        var accumulators: [Int: ISOFragmentTrackAccumulator] = [:]
        for track in index.tracks where track.model.type == .video || track.model.type == .audio {
            accumulators[track.trackID] = try ISOFragmentTrackAccumulator(
                table: track.sampleTable, computePresentationDurations: computePresentationDurations)
        }
        return accumulators
    }

    static func apply(_ accumulators: [Int: ISOFragmentTrackAccumulator], to index: inout ISOBMFFIndex) throws {
        for trackOffset in index.tracks.indices {
            let track = index.tracks[trackOffset]
            guard let accumulator = accumulators[track.trackID] else { continue }
            let merged = try accumulator.makeTable()
            var model = track.model
            if merged.sampleCount > 0 {
                let totalTicks = merged.durations.total
                let count = merged.durations.count
                if model.frameDuration == nil, count > 0, totalTicks > 0, merged.timescale > 0 {
                    model.frameDuration = Int64((Double(totalTicks) / Double(count) / Double(merged.timescale) * 1_000_000_000.0).rounded())
                }
                let presentationTicks = merged.presentationDurationTicks
                if count > 0, presentationTicks > 0, merged.timescale > 0 {
                    model.nominalFPS = Double(count) * Double(merged.timescale) / Double(presentationTicks)
                }
                if !merged.compositionOffsets.isAllZero {
                    model.observedFrameReordering = true
                }
                if model.maxReorderFrames == nil {
                    model.maxReorderFrames = MediaReorderDepthParser.parse(
                        codecID: model.codec,
                        extradata: model.effectiveExtradata ?? model.extradata
                    ).maxReorderFrames
                }
            }
            index.tracks[trackOffset].model = model
            index.tracks[trackOffset].sampleTable = merged
            index.tracks[trackOffset].durationSeconds = index.tracks[trackOffset].resolvedDurationSeconds()
        }
        if index.durationSeconds == nil || index.durationSeconds == 0 {
            index.durationSeconds = index.tracks.compactMap(\.durationSeconds).max()
        }
    }
}
