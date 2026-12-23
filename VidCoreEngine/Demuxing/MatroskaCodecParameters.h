#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Libavcodec side of a Matroska track: codec IDs, extradata, pixel formats, DoVi, decoder properties.
@interface MatroskaCodecParameters : NSObject

- (instancetype)init NS_UNAVAILABLE;

/// AVCodecID for a Matroska CodecID (0 unmapped); bitDepth selects PCM, codecPrivate carries VfW/ACM header.
+ (int)codecIDForMatroskaCodec:(NSString *)codecID
                     bitDepth:(int)bitDepth
                 codecPrivate:(nullable NSData *)codecPrivate;

+ (NSString *)nameForCodecID:(int)codecID;

/// The decoder libavcodec picks for the codec, or "unknown".
+ (NSString *)decoderNameForCodecID:(int)codecID;

/// Extradata as libavcodec expects: ALAC `alac` atom added, VfW/ACM header removed.
+ (nullable NSData *)extradataForMatroskaCodec:(NSString *)codecID
                                  codecPrivate:(nullable NSData *)codecPrivate;

/// Planar YUV AVPixelFormat for bit depth/chroma (0=4:0:0, 1=4:2:0, 2=4:2:2, 3=4:4:4), or NONE.
+ (int)pixelFormatForBitDepth:(int)bitDepth chromaFormat:(int)chromaFormat;

/// AVDOVIDecoderConfigurationRecord from dvcC/dvvC payload, or nil.
+ (nullable NSData *)doviRecordFromConfiguration:(NSData *)configuration;

/// Display transform from Matroska Projection pose (roll rotates, yaw ±180 flips); NO for unsupported poses.
+ (BOOL)displayTransformForProjectionYaw:(double)yaw
                                   pitch:(double)pitch
                                    roll:(double)roll
                               transform:(CGAffineTransform *)transform;

/// Whether libavcodec parser finds interlaced field order in `packet`, or nil if unknown.
+ (nullable NSNumber *)probeVideoInterlacedForCodecID:(int)codecID
                                            extradata:(nullable NSData *)extradata
                                               packet:(NSData *)packet;

/// Probes first packets like libavformat; keys: sampleRate, channels, jointObjectCoding, dtsHDMasterAudio, trueHDAtmos.
+ (NSDictionary<NSString *, NSNumber *> *)probeAudioCodecID:(int)codecID
                                                  extradata:(nullable NSData *)extradata
                                                 sampleRate:(int)sampleRate
                                                   channels:(int)channels
                                                    packets:(NSArray<NSData *> *)packets;

/// libavformat status codes, so `DemuxError` reports MKV failures like FFmpeg's.
@property(class, nonatomic, readonly) int errorEndOfFile;
@property(class, nonatomic, readonly) int errorExit;
@property(class, nonatomic, readonly) int errorInvalidData;
@property(class, nonatomic, readonly) int errorInvalidArgument;
/// AV_NOPTS_VALUE.
@property(class, nonatomic, readonly) int64_t noTimestamp;

@end

NS_ASSUME_NONNULL_END
