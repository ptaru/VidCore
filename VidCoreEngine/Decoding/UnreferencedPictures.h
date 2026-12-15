#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Whether a length-prefixed H.264 access unit contains an IDR slice, emptying the DPB.
FOUNDATION_EXPORT BOOL FFmpegH264AccessUnitIsIDR(const uint8_t *data, size_t size, int nalLengthSize);
/// The NAL length size an avcC record declares, or 0 when extradata is not avcC.
FOUNDATION_EXPORT int FFmpegH264NALLengthSize(const uint8_t *_Nullable extradata, size_t size);

/// Whether no other picture can reference this H.264 access unit so a seek may skip it: every
/// slice has nal_ref_idc 0 (no IDR/reference marking) and it ends neither sequence nor stream.
/// Parameter sets not judged here: see FFmpegH264ForEachParameterSet.
FOUNDATION_EXPORT BOOL FFmpegH264AccessUnitIsUnreferenced(
    const uint8_t *_Nullable data, size_t size, int nalLengthSize);

/// Visits the SPS, SPS extension and PPS NAL units of an access unit, header included.
FOUNDATION_EXPORT void FFmpegH264ForEachParameterSet(
    const uint8_t *_Nullable data, size_t size, int nalLengthSize,
    void (^NS_NOESCAPE visit)(const uint8_t *nal, size_t size));

/// Judges AV1 temporal units against the sequence header in force: unreferenced if it has at
/// least one frame and every frame header has refresh_frame_flags 0; existing-frame, sequence-
/// header or unparseable units never are. Not thread-safe: one tracker, decode order.
@interface FFmpegAV1ReferenceTracker : NSObject
/// `extradata` is an av1C record or raw configOBUs, as from the demuxer; may be empty.
- (instancetype)initWithExtradata:(nullable NSData *)extradata;
/// Call for every temporal unit in decode order; one with a sequence header updates the
/// tracker and is not unreferenced.
- (BOOL)isTemporalUnitUnreferenced:(const uint8_t *)data size:(size_t)size;
@end

NS_ASSUME_NONNULL_END
