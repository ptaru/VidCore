#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Libavcodec side of a Matroska track parsed by `MKVDemuxer`: codec IDs, extradata layout,
/// pixel formats, Dolby Vision records and decoder-only properties, matching libavformat's
/// Matroska demuxer.
@interface MatroskaCodecParameters : NSObject

- (instancetype)init NS_UNAVAILABLE;

/// `AVCodecID` for a Matroska CodecID, or 0 when unmapped. `bitDepth` selects the PCM sample
/// format; `codecPrivate` carries the VfW/ACM header of `V_MS/VFW/FOURCC` or `A_MS/ACM` tracks.
+ (int)codecIDForMatroskaCodec:(NSString *)codecID
                     bitDepth:(int)bitDepth
                 codecPrivate:(nullable NSData *)codecPrivate;

/// `avcodec_get_name`.
+ (NSString *)nameForCodecID:(int)codecID;

/// The decoder libavcodec picks for the codec, or "unknown".
+ (NSString *)decoderNameForCodecID:(int)codecID;

/// Extradata as libavcodec expects: CodecPrivate with ALAC's `alac` atom header added and the
/// VfW/ACM header removed.
+ (nullable NSData *)extradataForMatroskaCodec:(NSString *)codecID
                                  codecPrivate:(nullable NSData *)codecPrivate;

/// Planar YUV `AVPixelFormat` for bit depth and chroma format (0=4:0:0, 1=4:2:0, 2=4:2:2,
/// 3=4:4:4), or AV_PIX_FMT_NONE.
+ (int)pixelFormatForBitDepth:(int)bitDepth chromaFormat:(int)chromaFormat;

/// An `AVDOVIDecoderConfigurationRecord` from a `dvcC`/`dvvC` payload, or nil.
+ (nullable NSData *)doviRecordFromConfiguration:(NSData *)configuration;

/// Display transform libavformat derives from a Matroska Projection pose (degrees): roll
/// rotates, yaw ±180° flips horizontally. NO for a pose that is not a 2D rotation or flip,
/// which libavformat ignores too.
+ (BOOL)displayTransformForProjectionYaw:(double)yaw
                                   pitch:(double)pitch
                                    roll:(double)roll
                               transform:(CGAffineTransform *)transform;

/// Whether libavcodec's parser finds interlaced pictures in `packet` (its `field_order` as
/// libavformat's probe reports it), or nil when the parser cannot tell.
+ (nullable NSNumber *)probeVideoInterlacedForCodecID:(int)codecID
                                            extradata:(nullable NSData *)extradata
                                               packet:(NSData *)packet;

/// Parses and decodes first packets to learn what libavformat's probe reports (TrueHD's parser
/// reports Atmos only after buffering from a major sync). Keys: `sampleRate`, `channels` (NSNumber,
/// absent when unknown), `jointObjectCoding`, `dtsHDMasterAudio`, `trueHDAtmos` (NSNumber BOOL).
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
