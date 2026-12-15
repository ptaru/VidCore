// Dolby Vision Profile 5 (IPTPQc2) reshaping metadata in the layout VideoShaders.metal reads.

#import <Foundation/Foundation.h>

struct AVFrame;
struct AVDOVIMetadata;

NS_ASSUME_NONNULL_BEGIN

@interface FFmpegDoViMetadata : NSObject

/// One `DoViColorParams` (VideoShaderTypes.h).
@property(nonatomic, readonly) NSData *colorParams;
/// Three `DoViReshapeComponent`s, for I, P and T.
@property(nonatomic, readonly) NSData *reshapeComponents;
@property(nonatomic, readonly, nullable) NSData *enhancementParameters;
/// Source minimum luminance as a PQ value [0, 1].
@property(nonatomic, readonly) float sourceMinPQ;
/// Source maximum luminance as a PQ value [0, 1].
@property(nonatomic, readonly) float sourceMaxPQ;
/// Level 1 scene maximum luminance as a PQ value, or -1 without L1 metadata.
@property(nonatomic, readonly) float sceneMaxPQ;

/// Metadata for single-layer, full-range (Profile 5) RPUs; other profiles return nil.
+ (nullable instancetype)metadataFromFrame:(struct AVFrame *)frame;

/// As above, for metadata resolved without FFmpeg's decoder (e.g. `DolbyVisionRPUParser`).
+ (nullable instancetype)metadataFromDoVi:(const struct AVDOVIMetadata *)metadata;

+ (nullable instancetype)enhancementMetadataFromFrame:(struct AVFrame *)frame;
+ (nullable instancetype)enhancementMetadataFromDoVi:(const struct AVDOVIMetadata *)metadata;

- (instancetype)init NS_UNAVAILABLE;

@end

NS_ASSUME_NONNULL_END
