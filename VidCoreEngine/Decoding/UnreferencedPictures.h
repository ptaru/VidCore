#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Whether a length-prefixed H.264 AU contains an IDR slice (empties DPB).
FOUNDATION_EXPORT BOOL FFmpegH264AccessUnitIsIDR(const uint8_t *data, size_t size, int nalLengthSize);
/// The NAL length size an avcC record declares, or 0 when extradata is not avcC.
FOUNDATION_EXPORT int FFmpegH264NALLengthSize(const uint8_t *_Nullable extradata, size_t size);

/// Whether no picture can reference this H.264 AU: every slice has nal_ref_idc 0 and neither sequence nor
/// stream ends; parameter sets not judged.
FOUNDATION_EXPORT BOOL FFmpegH264AccessUnitIsUnreferenced(
    const uint8_t *_Nullable data, size_t size, int nalLengthSize);

/// Visits SPS, SPS extension and PPS NAL units, header included.
FOUNDATION_EXPORT void FFmpegH264ForEachParameterSet(
    const uint8_t *_Nullable data, size_t size, int nalLengthSize,
    void (^NS_NOESCAPE visit)(const uint8_t *nal, size_t size));

/// AV1 unit is unreferenced if it has a frame and every frame header has refresh_frame_flags 0;
/// existing-frame, sequence-header or unparseable units never are. Not thread-safe: one tracker, decode order.
@interface FFmpegAV1ReferenceTracker : NSObject
/// `extradata` is an av1C record or raw configOBUs, as from the demuxer; may be empty.
- (instancetype)initWithExtradata:(nullable NSData *)extradata;
/// Feed every temporal unit in decode order; a sequence header updates state and is not unreferenced.
- (BOOL)isTemporalUnitUnreferenced:(const uint8_t *)data size:(size_t)size;
@end

NS_ASSUME_NONNULL_END
