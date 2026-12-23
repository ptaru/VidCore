import Foundation

/// Validates before analysis/window ingestion and again after clock arithmetic.
public enum MediaSampleTimingValidation {
    public static func validateRawTiming(_ samples: [MediaSample]) throws {
        guard samples.allSatisfy({ sample in
            sample.pts.isFinite && (sample.dts?.isFinite ?? true)
                && (sample.duration.map { $0.isFinite && $0 > 0 } ?? true)
        }) else {
            throw MediaProviderError.invalidData("Invalid explicit sample timing")
        }
    }

    public static func validatePublished(_ samples: [MediaSample], requireSuccessorTiming: Bool = false) throws {
        try validateRawTiming(samples)
        var previous: Double?
        for sample in samples {
            guard let dts = sample.dts, dts.isFinite, dts <= sample.pts + 0.000_001,
                  let duration = sample.duration, duration.isFinite, duration > 0,
                  previous == nil || dts > previous!,
                  !requireSuccessorTiming || (sample.nextDecodeOffset == nil) == (sample.nextDecodeTimestamp == nil),
                  sample.nextDecodeTimestamp.map({ $0.isFinite && $0 > dts && sample.nextDecodeOffset != nil }) ?? true else {
                throw MediaProviderError.unsupported("Resolved timing cannot be represented by the canonical clock")
            }
            previous = dts
        }
    }

    public static func validateChunk(_ chunk: MediaSampleChunk) throws {
        for slice in chunk.tracks {
            try validatePublished(slice.samples)
            guard slice.records.hasIncreasingOffsets else {
                throw MediaProviderError.invalidData("Sample chunk requires increasing unique decode offsets")
            }
        }
    }
}
