import Foundation
import CoreMedia
import MediaExtension
import MKV

enum MKVTrackInfoBuilder {




    struct TrackInfoRequest {
        let mediaType: CMMediaType
        let trackID: CMPersistentTrackID
        let formatDescription: CMFormatDescription?
        let model: MKVTrackModel
        let timescaleValue: Int
        let width: Int32
        let height: Int32
        let hasNonTrivialFrameReordering: Bool
        let resolvedLanguageTag: String?
    }





    static func makeTrackInfo(from request: TrackInfoRequest) -> METrackInfo {
        let info = METrackInfo(
            __mediaType: request.mediaType,
            trackID: request.trackID,
            formatDescriptions: request.formatDescription != nil ? [request.formatDescription!] : []
        )
        if request.mediaType == kCMMediaType_Audio {
            info.isEnabled = request.model.isEnabledTrack && request.model.isDefaultTrack
        } else {
            info.isEnabled = request.model.isEnabledTrack
        }
        if let resolvedLanguageTag = request.resolvedLanguageTag {
            info.extendedLanguageTag = resolvedLanguageTag
        }
        info.naturalTimescale = CMTimeScale(max(request.timescaleValue, 1))

        if request.mediaType == kCMMediaType_Video {
            info.naturalSize = CGSize(width: Double(request.width), height: Double(request.height))
            if let nominal = request.model.nominalFPS, nominal > 0 {
                info.nominalFrameRate = Float(nominal)
            }
            info.requiresFrameReordering = request.hasNonTrivialFrameReordering
        } else {
            info.requiresFrameReordering = false
        }
        return info
    }




}
