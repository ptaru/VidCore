import Foundation
import CoreMedia
import MKV

/// The track reader performs the asynchronous work and owns its completion.
enum MKVTrackFormatPolicy {
    struct HydrationRequirement {
        let requireVideoHydration: Bool
        let requireInBandHEVCParameterHydration: Bool
        let requireAudioSampleHydration: Bool
    }

    static func hydrationRequirement(model: MKVTrackModel, mediaType: CMMediaType) -> HydrationRequirement {
        guard mediaType == kCMMediaType_Video else {
            let codec = model.codec.uppercased()
            let isAC3OrEAC3 = codec.contains("AC3") || codec.contains("AC-3") || codec.contains("EAC3") || codec.contains("E-AC-3")
            let extradata = model.effectiveExtradata ?? model.extradata
            // AC-3's speaker layout is only in the bitstream, so it needs a frame even when its length is known.
            let isAC3 = isAC3OrEAC3 && !codec.contains("EAC3") && !codec.contains("E-AC-3")
            let needsAudio = model.type == .audio && isAC3OrEAC3 && (extradata?.isEmpty ?? true)
                && (isAC3 || (model.samplesPerFrame ?? 0) <= 0) && model.samples.isEmpty
            return HydrationRequirement(requireVideoHydration: false,
                requireInBandHEVCParameterHydration: false, requireAudioSampleHydration: needsAudio)
        }
        let requiresParameters = MKVCodecReadinessPolicy.isHEVCVideoTrack(model)
            && !MKVCodecReadinessPolicy.hasCompleteHEVCParameterSets(extradata: model.effectiveExtradata ?? model.extradata)
        return HydrationRequirement(requireVideoHydration: true,
            requireInBandHEVCParameterHydration: requiresParameters, requireAudioSampleHydration: false)
    }
}
