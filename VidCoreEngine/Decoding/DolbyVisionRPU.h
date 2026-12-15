#import <Foundation/Foundation.h>

struct AVDOVIMetadata;

NS_ASSUME_NONNULL_BEGIN

/// Converts an HEVC P5 RPU payload to P8.1 for reconstructed BT.2020 PQ pixels. Payloads
/// omit the NAL header and retain HEVC emulation prevention bytes.
FOUNDATION_EXPORT NSData * _Nullable ConvertProfile5RPUToProfile81(NSData *payload);

/// Checks that FFmpeg resolved the mapping requested by a Profile 7 picture.
FOUNDATION_EXPORT BOOL Profile7RPUHasResolvedMapping(
    NSData *payload, const struct AVDOVIMetadata *metadata);

/// Converts a P7 RPU to P8.1 for the base layer alone: keeps the source mapping and drops
/// residual. `metadata` (FFmpeg's resolution) supplies the mapping if the RPU refers to an
/// earlier one.
FOUNDATION_EXPORT NSData * _Nullable ConvertProfile7RPUToProfile81(
    NSData *payload, const struct AVDOVIMetadata * _Nullable metadata);

/// Converts a P7 RPU to P8.1 after the mapping and residual are applied: keeps display
/// metadata and writes an identity mapping.
FOUNDATION_EXPORT NSData * _Nullable ConvertProfile7RPUToComposedProfile81(
    NSData *payload, const struct AVDOVIMetadata * _Nullable metadata);

/// Remaps Level 5 offsets in a P8 RPU. Edge indices are left, right, top, bottom.
FOUNDATION_EXPORT NSData * _Nullable OrientDolbyVisionRPU(
    NSData *payload, uint8_t left, uint8_t right, uint8_t top, uint8_t bottom);

FOUNDATION_EXPORT NSData * _Nullable ScaleDolbyVisionRPUActiveArea(
    NSData *payload, double scaleX, double scaleY);

/// Synthesises a Dolby Vision Profile 8.1 RPU (identity mapping + DM Level 1) from HDR10+
/// dynamic metadata (12-bit PQ values in 0..4095).
FOUNDATION_EXPORT NSData * _Nullable SynthesizeProfile81RPUFromHDR10Plus(
    uint16_t minPQ, uint16_t maxPQ, uint16_t avgPQ);

/// Resolves HEVC RPUs (P5 and P7 with NLQ residual) into FFmpeg's `AVDOVIMetadata` layout
/// for pictures VideoToolbox decodes without FFmpeg. RPUs may reuse earlier mappings or
/// colour metadata, so feed every RPU in decode order. Not thread-safe: single owner.
@interface DolbyVisionRPUParser : NSObject
/// The `AVDOVIMetadata` (allocated layout, offsets from its start) for `payload`, or nil if
/// invalid or referring to unseen metadata. Transactional: failure leaves cached state unchanged.
- (nullable NSData *)metadataFromRPU:(NSData *)payload;
/// Forgets cached mappings and colour metadata at a timeline discontinuity (seek or flush).
/// Later RPUs referring to earlier metadata return nil rather than resolving against another
/// part of the stream.
- (void)reset;
@end

NS_ASSUME_NONNULL_END
