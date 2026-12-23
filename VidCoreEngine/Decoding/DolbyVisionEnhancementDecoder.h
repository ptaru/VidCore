#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>

#import "FFmpegDecoder.h"

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(NSInteger, DolbyVisionEnhancementPictureStatus) {
  DolbyVisionEnhancementPictureReady,
  /// The picture may still be decoded.
  DolbyVisionEnhancementPicturePending,
  /// The picture will not be decoded: present the base layer on its own.
  DolbyVisionEnhancementPictureUnavailable,
};

/// Decodes Profile 7 HEVC enhancement layers with VideoToolbox, pairing by display position (POC;
/// same AU when GOPs match). Submitted before base; partner waits. Not thread-safe: single owner; VT handlers lock.
@interface DolbyVisionEnhancementDecoder : NSObject
/// `baseExtraData` is hvcC; `enhancementExtraData` the EL's when present; parameter sets may arrive in band.
- (nullable instancetype)initWithBaseExtraData:(nullable NSData *)baseExtraData
                          enhancementExtraData:(nullable NSData *)enhancementExtraData;
/// Decodes one access unit's enhancement layer in decode order; `pictureID` 0 is reference-only.
- (void)decodeAccessUnit:(const uint8_t *_Nullable)data size:(size_t)size pictureID:(int64_t)pictureID;
/// The enhancement picture for the base picture from access unit `pictureID`; ready is retained.
- (DolbyVisionEnhancementPictureStatus)takePictureForBasePicture:(int64_t)pictureID
                                                     pixelBuffer:(CVPixelBufferRef _Nullable *_Nonnull)pixelBuffer;
- (void)reset;
@end

FOUNDATION_EXPORT FFmpegEnhancementLayerEntry FFmpegEnhancementLayerEntryForAccessUnit(
    const uint8_t *_Nullable data, size_t size, int nalLengthSize);

/// The temporal layer count an hvcC record declares, or 0 when unknown.
FOUNDATION_EXPORT int FFmpegHEVCTemporalLayerCount(const uint8_t *_Nullable extradata, size_t size);

/// Whether no other picture can reference this HEVC AU (base and P7 EL) so a seek may skip it: only
/// sub-layer non-reference pictures in `highestTemporalID`, never at sequence end; parameter sets not judged.
FOUNDATION_EXPORT BOOL FFmpegHEVCAccessUnitIsUnreferenced(
    const uint8_t *_Nullable data, size_t size, int nalLengthSize, int highestTemporalID);

/// Visits VPS/SPS/PPS NAL units (base and wrapped P7 EL), header included.
FOUNDATION_EXPORT void FFmpegHEVCForEachParameterSet(
    const uint8_t *_Nullable data, size_t size, int nalLengthSize,
    void (^NS_NOESCAPE visit)(const uint8_t *nal, size_t size));

/// The NAL length size an hvcC record declares, or 0 for Annex B.
FOUNDATION_EXPORT int FFmpegHEVCNALLengthSize(const uint8_t *_Nullable extradata, size_t size);

NS_ASSUME_NONNULL_END
