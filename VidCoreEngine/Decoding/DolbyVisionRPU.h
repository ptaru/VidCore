#import <Foundation/Foundation.h>

struct AVDOVIMetadata;

NS_ASSUME_NONNULL_BEGIN

/// Converts an HEVC P5 RPU to P8.1 for BT.2020 PQ; payload omits NAL header and retains emulation prevention.
FOUNDATION_EXPORT NSData * _Nullable ConvertProfile5RPUToProfile81(NSData *payload);

/// Checks that FFmpeg resolved the mapping requested by a Profile 7 picture.
FOUNDATION_EXPORT BOOL Profile7RPUHasResolvedMapping(
    NSData *payload, const struct AVDOVIMetadata *metadata);

/// P7 to P8.1 for base layer alone: keeps source mapping, drops residual; `metadata` supplies reused mappings.
FOUNDATION_EXPORT NSData * _Nullable ConvertProfile7RPUToProfile81(
    NSData *payload, const struct AVDOVIMetadata * _Nullable metadata);

/// P7 to P8.1 after mapping/residual: keeps display metadata, writes identity mapping.
FOUNDATION_EXPORT NSData * _Nullable ConvertProfile7RPUToComposedProfile81(
    NSData *payload, const struct AVDOVIMetadata * _Nullable metadata);

/// Remaps Level 5 offsets in a P8 RPU. Edge indices are left, right, top, bottom.
FOUNDATION_EXPORT NSData * _Nullable OrientDolbyVisionRPU(
    NSData *payload, uint8_t left, uint8_t right, uint8_t top, uint8_t bottom);

FOUNDATION_EXPORT NSData * _Nullable ScaleDolbyVisionRPUActiveArea(
    NSData *payload, double scaleX, double scaleY);

/// Synthesises P8.1 RPU (identity mapping + DM L1) from HDR10+ 12-bit PQ values (0..4095).
FOUNDATION_EXPORT NSData * _Nullable SynthesizeProfile81RPUFromHDR10Plus(
    uint16_t minPQ, uint16_t maxPQ, uint16_t avgPQ);

/// Resolves HEVC RPUs (P5, P7 with NLQ) into AVDOVIMetadata for VT pictures; feed in decode order, single owner.
@interface DolbyVisionRPUParser : NSObject
/// AVDOVIMetadata for payload (nil if invalid/unseen); transactional: failure leaves cache unchanged.
- (nullable NSData *)metadataFromRPU:(NSData *)payload;
/// Forgets mappings/colour metadata at seek or flush; later referrals to them return nil.
- (void)reset;
@end

NS_ASSUME_NONNULL_END
