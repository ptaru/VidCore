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

/// Decodes Profile 7 HEVC enhancement layers with VideoToolbox, pairing pictures at the same
/// display position (POC from last reset; same AU when GOPs match). Enhancement is submitted
/// before base for parallel decode; taking a partner waits. Not thread-safe: single owner; VT output handlers lock.
@interface DolbyVisionEnhancementDecoder : NSObject
/// `baseExtraData` is the hvcC record; `enhancementExtraData` the enhancement layer's when
/// present. Parameter sets may also arrive in band.
- (nullable instancetype)initWithBaseExtraData:(nullable NSData *)baseExtraData
                          enhancementExtraData:(nullable NSData *)enhancementExtraData;
/// Splits and decodes one access unit's enhancement layer in decode order; `pictureID` 0
/// decodes for reference without keeping the picture.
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

/// Whether no other picture can reference this HEVC access unit (base and Profile 7 enhancement)
/// so a seek may skip it. True only for sub-layer non-reference pictures in `highestTemporalID`,
/// never for an AU ending a sequence; parameter sets not judged here: see FFmpegHEVCForEachParameterSet.
FOUNDATION_EXPORT BOOL FFmpegHEVCAccessUnitIsUnreferenced(
    const uint8_t *_Nullable data, size_t size, int nalLengthSize, int highestTemporalID);

/// Visits VPS, SPS and PPS NAL units of an access unit (base and Profile 7 enhancement
/// layer with its wrapper), header included.
FOUNDATION_EXPORT void FFmpegHEVCForEachParameterSet(
    const uint8_t *_Nullable data, size_t size, int nalLengthSize,
    void (^NS_NOESCAPE visit)(const uint8_t *nal, size_t size));

/// The NAL length size an hvcC record declares, or 0 for Annex B.
FOUNDATION_EXPORT int FFmpegHEVCNALLengthSize(const uint8_t *_Nullable extradata, size_t size);

NS_ASSUME_NONNULL_END
