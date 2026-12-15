import Foundation

/// Validate before analysis/window ingestion, and again after clock arithmetic.
enum MKVSampleTimingValidation {
    static func validateRawTiming(_ samples: [MKVSampleModel]) throws {
        guard samples.allSatisfy({ sample in
            sample.pts.isFinite && (sample.dts?.isFinite ?? true)
                && (sample.duration.map { $0.isFinite && $0 > 0 } ?? true)
        }) else {
            throw MKVProviderError.invalidData("Invalid explicit sample timing")
        }
    }

    static func validatePublished(_ samples: [MKVSampleModel], requireSuccessorTiming: Bool = false) throws {
        try validateRawTiming(samples)
        var previous: Double?
        for sample in samples {
            guard let dts = sample.dts, dts.isFinite, dts <= sample.pts + 0.000_001,
                  let duration = sample.duration, duration.isFinite, duration > 0,
                  previous == nil || dts > previous!,
                  !requireSuccessorTiming || (sample.nextDecodeOffset == nil) == (sample.nextDecodeTimestamp == nil),
                  sample.nextDecodeTimestamp.map({ $0.isFinite && $0 > dts && sample.nextDecodeOffset != nil }) ?? true else {
                throw MKVProviderError.unsupported("Resolved timing cannot be represented by the canonical clock")
            }
            previous = dts
        }
    }

    static func validateChunk(_ chunk: MKVSampleChunk) throws {
        for slice in chunk.tracks {
            try validatePublished(slice.samples)
            guard slice.records.hasIncreasingOffsets else {
                throw MKVProviderError.invalidData("Sample chunk requires increasing unique decode offsets")
            }
        }
    }
}
