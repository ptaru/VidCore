// Avoid AVMediaType collision between AVFoundation and FFmpeg.
#define AVMediaType FFmpegAVMediaType
#import "FFmpegBridge.h"
#undef AVMediaType
extern "C" {
#include <libavutil/hdr_dynamic_metadata.h>
#include <libavutil/opt.h>
}
#include <algorithm>
#include <cmath>

#import "DolbyVisionRPU.h"
#import "FFmpegDecoder.h"
#import "DolbyVisionEnhancementDecoder.h"
#import "FFmpegDemuxer.h"
#import "FFmpegDoViMetadata.h"
#import "PixelFormatConverter.h"
#import "SoftwareFramePool.h"
#import "SoftwarePlanarFormat.h"
#import "Dav1dPlaybackDecoder.h"
#import "UnreferencedPictures.h"
#import "MPEG2PictureHeader.h"
#import "HDR10PlusLuminance.h"
#import "AV1Grain.h"
#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <CoreVideo/CoreVideo.h>
#import <VideoToolbox/VideoToolbox.h>

@interface MCHEVCInBandMetadata : NSObject
@property(nonatomic, readonly, nullable) NSData *dolbyVisionRPU;
@property(nonatomic, readonly) BOOL hasHDR10Plus;
@property(nonatomic, readonly) double hdr10PlusPeakNits;
@property(nonatomic, readonly) double hdr10PlusAverageNits;
+ (nullable MCHEVCInBandMetadata *)extractFromAccessUnit:(NSData *)data
                                              lengthSize:(NSInteger)lengthSize;
@end
// MediaCore does not install its generated Objective-C header.
@interface MCVideoColorTags : NSObject
+ (void)applyToPixelBuffer:(CVPixelBufferRef)pixelBuffer
                primaries:(NSInteger)primaries
                 transfer:(NSInteger)transfer
                   matrix:(NSInteger)matrix;
@end

#import <mutex>
#import <os/log.h>

static os_log_t decoder_log(void) {
  static os_log_t log = nil;
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    log = os_log_create("uk.tarun.vidcore", "FFmpegDecoder");
  });
  return log;
}

static enum AVPixelFormat get_hw_format(AVCodecContext *ctx,
                                        const enum AVPixelFormat *pix_fmts);

static uint16_t nitsToPQ12(double nits) {
  if (nits <= 0.0) return 0;
  constexpr double m1 = 0.1593017578125;
  constexpr double m2 = 78.84375;
  constexpr double c1 = 0.8359375;
  constexpr double c2 = 18.8515625;
  constexpr double c3 = 18.6875;
  const double y = std::pow(std::min(nits, 10000.0) / 10000.0, m1);
  const double pq = std::pow((c1 + c2 * y) / (1.0 + c3 * y), m2);
  return static_cast<uint16_t>(std::clamp(std::lround(pq * 4095.0), 0L, 4095L));
}

#pragma mark - FFmpegVideoInfo

@implementation FFmpegVideoInfo
- (BOOL)isHDR {
  // AVCOL_TRC_SMPTE2084 (16, PQ/HDR10), AVCOL_TRC_ARIB_STD_B67 (18, HLG).
  return _colorTransfer == 16 || _colorTransfer == 18;
}
@end

#pragma mark - FFmpegFrame & Subclasses

@implementation FFmpegFrame
@end

@implementation FFmpegVideoFrame
+ (OSType)planar10Format { return SoftwarePlanarFormat::forFrame(AV_PIX_FMT_YUV420P10LE)->video; }
+ (int)privatePlanarDepth:(OSType)type {
  const auto *layout = SoftwarePlanarFormat::forPrivateType(type);
  return layout ? layout->depth : 0;
}
+ (BOOL)privatePlanarFullRange:(OSType)type {
  const auto *layout = SoftwarePlanarFormat::forPrivateType(type);
  return layout && type == layout->full;
}
+ (CVPixelBufferRef)copyStandardFromPlanar:(CVPixelBufferRef)pixels {
  return [SoftwareFramePool copyStandard:pixels];
}
+ (CVPixelBufferRef)copyP010FromPlanar:(CVPixelBufferRef)pixels {
  if (CVPixelBufferGetPixelFormatType(pixels) != self.planar10Format) return NULL;
  return [SoftwareFramePool copyStandard:pixels];
}

- (void)dealloc {
  if (_enhancementPixelBuffer) CVPixelBufferRelease(_enhancementPixelBuffer);
  if (_pixelBuffer) {
    CVPixelBufferRelease(_pixelBuffer);
    _pixelBuffer = NULL;
  }
}
@end

@implementation FFmpegAudioFrame
@end

@implementation FFmpegSubtitleBitmap
@end

@implementation FFmpegSubtitleFrame
@end

@interface FFmpegDemuxerPacket (VidCoreInternalPacketBridge)
- (BOOL)copyToAVPacket:(void *)outPacket;
- (BOOL)getClipStart:(double *)start end:(double *)end;
@end

/// What a P7 RPU says about the enhancement layer's residual.
typedef NS_ENUM(NSInteger, DolbyVisionResidual) {
  DolbyVisionResidualUnknown,
  /// The RPU switches the residual off for its picture.
  DolbyVisionResidualDisabled,
  /// Neutral residual parameters: a minimal enhancement layer.
  DolbyVisionResidualMinimal,
  /// A full enhancement layer.
  DolbyVisionResidualFull,
};

@interface FFmpegDecoder ()
- (double)decodedVideoPresentationTime;

@property(nonatomic, assign)
    AVCodecContext *codecContext;
@property(nonatomic, assign)
    AVCodecContext *audioCodecContext;
@property(nonatomic, assign)
    AVCodecContext *subtitleCodecContext;

@property(nonatomic, assign) SwrContext *swrContext;
@property(nonatomic, assign) AVFrame *frame;
@property(nonatomic, assign) AVFrame *swFrame; // For hardware frame transfer
@property(nonatomic, assign) AVFrame *audioFrame;
@property(nonatomic, assign) AVChannelLayout swrChannelLayout;
@property(nonatomic, assign) AVPacket *packet;
@property(nonatomic, assign) int videoStreamIndex;
@property(nonatomic, assign) int audioStreamIndex;
@property(nonatomic, assign) int subtitleStreamIndex;
@property(nonatomic, strong) FFmpegVideoInfo *videoInfo;
@property(nonatomic, assign) AVBufferRef *hwDeviceCtx;
@property(nonatomic, assign) BOOL usingHardwareDecoder;
@property(nonatomic, assign) enum AVPixelFormat hwPixelFormat;
@property(nonatomic, strong) PixelFormatConverter *pixelFormatConverter;
@property(nonatomic, strong, nullable) DolbyVisionEnhancementDecoder *enhancementDecoder;
/// Video stream codec ID and extradata, for either path.
@property(nonatomic, assign) int videoCodecID;
@property(nonatomic, copy, nullable) NSData *videoExtradata;
/// Output-order base pictures awaiting P7 enhancement pairing; nil unless presenting EL.
@property(nonatomic, strong, nullable) NSMutableArray<FFmpegVideoFrame *> *pendingBasePictures;
@property(nonatomic, assign) int64_t nextPictureID;
@property(nonatomic, assign) BOOL usesMELCompatibility;
@property(nonatomic, assign) BOOL preferHDR10Plus;
@property(nonatomic, copy, nullable) NSData *enhancementExtradata;
@property(nonatomic, assign) DolbyVisionResidual enhancementLayerKind;
@property(nonatomic, assign) int minimalLayerPictures;
@property(nonatomic, copy, nullable) NSData *lastProfile7RPU;
@property(nonatomic, assign) int borrowedProfile7RPUs;
@property(nonatomic, copy, nullable) NSData *streamAmbientViewingEnvironment;

@property(nonatomic, assign) int32_t videoTimeBaseNum;
@property(nonatomic, assign) int32_t videoTimeBaseDen;
@property(nonatomic, assign) int32_t audioTimeBaseNum;
@property(nonatomic, assign) int32_t audioTimeBaseDen;
@property(nonatomic, assign) int32_t subtitleTimeBaseNum;
@property(nonatomic, assign) int32_t subtitleTimeBaseDen;
@property(nonatomic, assign) double audioNextPTS;
@property(nonatomic, assign) int32_t swrSrcSampleRate;
@property(nonatomic, assign) enum AVSampleFormat swrSrcFormat;
@property(nonatomic, strong, nullable) AVAudioFormat *cachedAudioFormat;
@property(nonatomic, assign) int consecutiveVideoDecodeErrors;
@property(nonatomic, assign) BOOL isClosed;
@end
#pragma mark - Internal Helper Functions

static const enum AVSampleFormat kAudioSampleFormat = AV_SAMPLE_FMT_FLTP;
static const int kAudioSampleRateFallback = 48000;
static const int kAudioChannelsFallback = 2;

static UInt32
CoreAudioChannelBitmapFromFFmpegLayout(const AVChannelLayout *layout) {
  if (!layout || layout->order != AV_CHANNEL_ORDER_NATIVE) {
    return 0;
  }

  uint64_t mask = layout->u.mask;

  UInt32 bitmap = 0;
  if (mask & AV_CH_FRONT_LEFT)
    bitmap |= kAudioChannelBit_Left;
  if (mask & AV_CH_FRONT_RIGHT)
    bitmap |= kAudioChannelBit_Right;
  if (mask & AV_CH_FRONT_CENTER)
    bitmap |= kAudioChannelBit_Center;
  if (mask & AV_CH_LOW_FREQUENCY)
    bitmap |= kAudioChannelBit_LFEScreen;
  if (mask & AV_CH_BACK_LEFT)
    bitmap |= kAudioChannelBit_LeftSurround;
  if (mask & AV_CH_BACK_RIGHT)
    bitmap |= kAudioChannelBit_RightSurround;
  if (mask & AV_CH_FRONT_LEFT_OF_CENTER)
    bitmap |= kAudioChannelBit_LeftCenter;
  if (mask & AV_CH_FRONT_RIGHT_OF_CENTER)
    bitmap |= kAudioChannelBit_RightCenter;
  if (mask & AV_CH_BACK_CENTER)
    bitmap |= kAudioChannelBit_CenterSurround;
  if (mask & AV_CH_SIDE_LEFT)
    bitmap |= kAudioChannelBit_LeftSurroundDirect;
  if (mask & AV_CH_SIDE_RIGHT)
    bitmap |= kAudioChannelBit_RightSurroundDirect;
  if (mask & AV_CH_TOP_CENTER)
    bitmap |= kAudioChannelBit_TopCenterSurround;
  if (mask & AV_CH_TOP_FRONT_LEFT)
    bitmap |= kAudioChannelBit_VerticalHeightLeft;
  if (mask & AV_CH_TOP_FRONT_CENTER)
    bitmap |= kAudioChannelBit_VerticalHeightCenter;
  if (mask & AV_CH_TOP_FRONT_RIGHT)
    bitmap |= kAudioChannelBit_VerticalHeightRight;
  if (mask & AV_CH_TOP_BACK_LEFT)
    bitmap |= kAudioChannelBit_TopBackLeft;
  if (mask & AV_CH_TOP_BACK_CENTER)
    bitmap |= kAudioChannelBit_TopBackCenter;
  if (mask & AV_CH_TOP_BACK_RIGHT)
    bitmap |= kAudioChannelBit_TopBackRight;

  return bitmap;
}

static AVAudioChannelLayout *
CreateChannelLayoutFromFFmpeg(const AVChannelLayout *layout, int channels) {
  if (!layout || channels <= 2) {
    return nil;
  }

  UInt32 bitmap = CoreAudioChannelBitmapFromFFmpegLayout(layout);
  if (bitmap == 0) {
    return nil;
  }

  if (__builtin_popcount(bitmap) != channels) {
    return nil;
  }

  AudioChannelLayout acl = {0};
  acl.mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelBitmap;
  acl.mChannelBitmap = bitmap;
  acl.mNumberChannelDescriptions = 0;

  return [[AVAudioChannelLayout alloc] initWithLayout:&acl];
}

static enum AVPixelFormat get_hw_format(AVCodecContext *ctx,
                                        const enum AVPixelFormat *pix_fmts) {
  FFmpegDecoder *decoder = ctx ? (__bridge FFmpegDecoder *)ctx->opaque : nil;
  enum AVPixelFormat target = decoder ? decoder.hwPixelFormat : AV_PIX_FMT_VIDEOTOOLBOX;
  for (const enum AVPixelFormat *p = pix_fmts; *p != AV_PIX_FMT_NONE; p++) {
    if (*p == target) {
      return *p;
    }
  }
  return pix_fmts[0];
}

#pragma mark - FFmpegDecoder Implementation

@implementation FFmpegDecoder {
  /// AV1 skip state; created lazily and decoder-actor-only like isUnreferencedVideoPacket:.
  FFmpegAV1ReferenceTracker *_av1References;
  SoftwareFramePool *_softwarePool;
  Dav1dPlaybackDecoder *_dav1d;
  BOOL _nativePlanarPlayback;
  BOOL _directSoftwarePictures;
  SoftwareDecodeStatistics *_softwareStatistics;
  double _nominalFrameRate;
  BOOL _lastFrameWasVideoToolbox;
  VTDecompressionSessionRef _vtSession;
  /// The session's creation options, to recreate it when a flush must clear its references.
  NSDictionary *_vtDecoderSpecification;
  NSDictionary *_vtImageAttributes;
  int _vtCodecID;
  /// H.264 only: avcC NAL length size and stale-reference flag after flush; decoder-actor-owned.
  int _vtH264NALLengthSize;
  BOOL _vtH264ReferencesStale;
  /// The session holds no H.264 pictures yet: it is new, so its first packet may be a non-IDR entry.
  BOOL _vtH264SessionIsEmpty;
  /// PTS of a new session's non-IDR entry picture while its leading pictures can follow, else NaN.
  double _vtH264EntryTime;
  /// Set under `_vtMutex` on kVTInvalidSessionErr (iOS background teardown); next packet replaces session.
  BOOL _vtSessionInvalidated;
  CMVideoFormatDescriptionRef _vtFormatDesc;
  NSMutableArray<FFmpegVideoFrame *> *_vtOutputFrames;
  std::mutex _vtMutex;
  uint64_t _vtGeneration;
  int _vtInFlight;
  NSUInteger _vtReorderDepth;
  int _vtColorPrimaries;
  int _vtColorTransfer;
  int _vtColorSpace;
  int _vtColorRange;
  /// The stream's chroma siting, or NULL when it does not signal one.
  CFStringRef _vtChromaLocation;
  int _vtHEVCNALLengthSize;
  // Last HDR10+ summary, carried from IRAP-only ST 2094-40 until next or flush; decode/flush-thread-owned.
  BOOL _hasCarriedHDR10Plus;
  double _carriedHDR10PlusPeakNits;
  double _carriedHDR10PlusAverageNits;
  /// Resolves Profile 5 and 7 RPUs for the direct path, fed in decode order on the decoding thread.
  DolbyVisionRPUParser *_vtRPUParser;
  /// Profile 5 decoded as Dolby Vision HEVC, which VideoToolbox tags itself.
  BOOL _vtNativeProfile5;
  BOOL _vtHardwareAccelerated;
  /// MPEG-2 sequence and picture header state, owned by the decoder actor.
  MPEG2SequenceInfo _mpeg2Sequence;
  MPEG2HeaderState _mpeg2HeaderState;
  /// Set after a flush or session replacement so the next MPEG-2 packet gets the sequence prefix.
  BOOL _vtMPEG2NeedsSequencePrefix;
}

#pragma mark - Initialization & Lifecycle

- (nullable instancetype)initWithDemuxerConfig:
                             (NSDictionary<NSString *, id> *)config
                                         error:(NSError **)error {
  self = [super init];
  if (self) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
      av_log_set_level(AV_LOG_ERROR);
    });

    _codecContext = NULL;
    _audioCodecContext = NULL;
    _swrContext = NULL;
    _frame = NULL;
    _swFrame = NULL;
    _audioFrame = NULL;
    _packet = NULL;
    _videoStreamIndex = 0; // Dummy index for decode-only mode
    _audioStreamIndex = -1;
    _hwDeviceCtx = NULL;
    _usingHardwareDecoder = NO;
    _hwPixelFormat = AV_PIX_FMT_VIDEOTOOLBOX;
    _pixelFormatConverter = [[PixelFormatConverter alloc] init];
    _softwareStatistics = [SoftwareDecodeStatistics new];
    _audioNextPTS = -1.0;

    _subtitleStreamIndex = -1;
    _subtitleCodecContext = NULL;
    _swrSrcSampleRate = 0;
    _swrSrcFormat = AV_SAMPLE_FMT_NONE;
    _cachedAudioFormat = nil;
    _consecutiveVideoDecodeErrors = 0;
    _isClosed = NO;

    NSNumber *videoCodecIdNum = config[@"videoCodecId"];
    int videoCodecId = videoCodecIdNum ? [videoCodecIdNum intValue] : 0;
    int width = [config[@"width"] intValue];
    int height = [config[@"height"] intValue];
    int pixelFormat = [config[@"pixelFormat"] intValue];
    NSData *videoExtradata = config[@"videoExtradata"];
    _streamAmbientViewingEnvironment = [config[@"ambientViewingEnvironment"] copy];

    const AVCodec *codec = NULL;
    if (videoCodecId > 0) {
      codec = avcodec_find_decoder((enum AVCodecID)videoCodecId);
      if (!codec) {
        if (error) {
          *error = [NSError
              errorWithDomain:@"FFmpegDecoder"
                         code:2001
                     userInfo:@{
                       NSLocalizedDescriptionKey : @"Video codec not found"
                     }];
        }
        return nil;
      }
    }

    if (codec) {
      _nominalFrameRate = [config[@"frameRate"] doubleValue];
      _nativePlanarPlayback = [config[@"nativePlanarPlayback"] boolValue] && ![config[@"doviProfile"] intValue];
      // Debug and benchmark switch: NO forces conventional conversion for every picture.
      NSNumber *direct = config[@"directSoftwarePictures"];
      _directSoftwarePictures = direct ? direct.boolValue : YES;
      _videoCodecID = [config[@"videoCodecId"] intValue];
      _videoExtradata = [config[@"videoExtradata"] copy];
      BOOL usedDirectVT = [self initDirectVideoToolboxWithConfig:config];
      if (!usedDirectVT) {
        _codecContext = avcodec_alloc_context3(codec);
        if (!_codecContext) {
          if (error) {
            *error = [NSError errorWithDomain:@"FFmpegDecoder"
                                         code:2002
                                     userInfo:@{
                                       NSLocalizedDescriptionKey :
                                           @"Failed to allocate codec context"
                                     }];
          }
          return nil;
        }

        _codecContext->width = width;
        _codecContext->height = height;
        _codecContext->pix_fmt = (enum AVPixelFormat)pixelFormat;
        _codecContext->color_primaries =
            (enum AVColorPrimaries)[config[@"colorPrimaries"] intValue];
        _codecContext->color_trc = (enum AVColorTransferCharacteristic)
            [config[@"colorTransfer"] intValue];
        _codecContext->colorspace =
            (enum AVColorSpace)[config[@"colorSpace"] intValue];
        _codecContext->color_range =
            (enum AVColorRange)[config[@"colorRange"] intValue];

        _videoTimeBaseNum = [config[@"videoTimeBaseNum"] intValue];
        _videoTimeBaseDen = [config[@"videoTimeBaseDen"] intValue];

        if (_videoTimeBaseDen > 0) {
          AVRational tb = (AVRational){_videoTimeBaseNum, _videoTimeBaseDen};
          _codecContext->pkt_timebase = tb;
          _codecContext->time_base = tb;
        }

        if (videoExtradata && videoExtradata.length > 0) {
          _codecContext->extradata = (uint8_t *)av_mallocz(
              videoExtradata.length + AV_INPUT_BUFFER_PADDING_SIZE);
          if (_codecContext->extradata) {
            memcpy(_codecContext->extradata, videoExtradata.bytes,
                   videoExtradata.length);
            _codecContext->extradata_size = (int)videoExtradata.length;
          }
        }

        BOOL allowHardware = isHardwareDecodeEnabledForCodec((enum AVCodecID)videoCodecId, config);
        BOOL hwSuccess = allowHardware && [self initHardwareDecoder:codec error:nil];
        if (hwSuccess && _hwDeviceCtx) {
          _codecContext->hw_device_ctx = av_buffer_ref(_hwDeviceCtx);
          _codecContext->opaque = (__bridge void *)self;
          _codecContext->get_format = get_hw_format;
          _usingHardwareDecoder = YES;
        } else {
#if TARGET_OS_IOS
          BOOL isAppExtension = [[[NSBundle mainBundle] bundleURL].pathExtension isEqualToString:@"appex"];
          if (isAppExtension) {
            _codecContext->thread_count = 1;
            [self configureSoftwareDecoder:_codecContext];
            _codecContext->thread_type = 0;
          } else {
            _codecContext->thread_count = 0;
            [self configureSoftwareDecoder:_codecContext];
            _codecContext->thread_type = FF_THREAD_FRAME | FF_THREAD_SLICE;
          }
#else
          _codecContext->thread_count = 0;
          [self configureSoftwareDecoder:_codecContext];
          _codecContext->thread_type = FF_THREAD_FRAME | FF_THREAD_SLICE;
#endif
        }

        if ([config[@"discClipRanges"] boolValue])
          _codecContext->flags |= AV_CODEC_FLAG_COPY_OPAQUE;
        [self configureProfile7WithConfig:config];
        if (_pendingBasePictures) _codecContext->flags |= AV_CODEC_FLAG_COPY_OPAQUE;

        if (!_dav1d && avcodec_open2(_codecContext, codec, NULL) < 0) {
          if (error) {
            *error = [NSError
                errorWithDomain:@"FFmpegDecoder"
                           code:2003
                       userInfo:@{
                         NSLocalizedDescriptionKey : @"Failed to open video codec"
                       }];
          }
          avcodec_free_context(&_codecContext);
          return nil;
        }
      }
    }

    if (config[@"audioCodecId"]) {
      [self switchAudioStream:config];
    }
    if (config[@"subtitleCodecId"] && ![self switchSubtitleStream:config]) {
      if (error) {
        *error = [NSError errorWithDomain:@"FFmpegDecoder" code:2005
                                 userInfo:@{NSLocalizedDescriptionKey : @"Failed to open subtitle codec"}];
      }
      [self close];
      return nil;
    }

    _frame = av_frame_alloc();
    _swFrame = av_frame_alloc();
    _audioFrame = av_frame_alloc();
      _packet = av_packet_alloc();

    if (!_frame || !_swFrame || !_packet || !_audioFrame) {
      if (error) {
        *error = [NSError
            errorWithDomain:@"FFmpegDecoder"
                       code:2004
                   userInfo:@{
                     NSLocalizedDescriptionKey : @"Failed to allocate frames"
                   }];
      }
      [self close];
      return nil;
    }

    BOOL directVideoToolboxHardware = _vtSession ? _vtHardwareAccelerated : _usingHardwareDecoder;
    _videoInfo = [[FFmpegVideoInfo alloc] init];
    _videoInfo.width = width;
    _videoInfo.height = height;
    if (codec) {
      _videoInfo.codecName = [NSString stringWithUTF8String:codec->name];
      _videoInfo.decoderName =
          _usingHardwareDecoder
              ? [NSString stringWithFormat:@"%s_videotoolbox", avcodec_get_name(codec->id)]
              : [NSString stringWithFormat:@"%s", codec->name];
      if (!_usingHardwareDecoder) {
        _videoInfo.decoderDescription = @"Software Decoding (CPU)";
      } else if (directVideoToolboxHardware) {
        _videoInfo.decoderDescription = @"Hardware Acceleration (VideoToolbox)";
      } else {
        _videoInfo.decoderDescription = @"Software Decoding (VideoToolbox)";
      }
    } else {
      _videoInfo.codecName = @"none";
      _videoInfo.decoderName = @"none";
      _videoInfo.decoderDescription = @"None";
    }
    _videoInfo.isHardwareAccelerated = directVideoToolboxHardware;
    _videoInfo.colorPrimaries = [config[@"colorPrimaries"] intValue];
    _videoInfo.colorTransfer = [config[@"colorTransfer"] intValue];
    _videoInfo.colorSpace = [config[@"colorSpace"] intValue];
    _videoInfo.colorRange = [config[@"colorRange"] intValue];
    _videoInfo.isDolbyVision = [config[@"isDolbyVision"] boolValue];
    _videoInfo.doviProfile = [config[@"doviProfile"] intValue];
    _videoInfo.frameRate = _nominalFrameRate ?: (codec ? 30.0 : 0.0);
    _videoInfo.duration = [config[@"duration"] doubleValue];

    if (config[@"audioCodecId"]) {
      const AVCodec *audioCodec = avcodec_find_decoder(
          (enum AVCodecID)[config[@"audioCodecId"] intValue]);
      if (audioCodec) {
        _videoInfo.audioCodecName =
            [NSString stringWithUTF8String:audioCodec->name];
      }
      _videoInfo.audioSampleRate = [config[@"audioSampleRate"] intValue];
      _videoInfo.audioChannels = [config[@"audioChannels"] intValue];
    }
  }
  return self;
}

- (void)dealloc {
  [self close];
}

static CMVideoCodecType videoToolboxCodecType(enum AVCodecID codecID) {
  switch (codecID) {
  case AV_CODEC_ID_H263: return kCMVideoCodecType_H263;
  case AV_CODEC_ID_H264: return kCMVideoCodecType_H264;
  case AV_CODEC_ID_HEVC: return kCMVideoCodecType_HEVC;
  case AV_CODEC_ID_MPEG1VIDEO: return kCMVideoCodecType_MPEG1Video;
  case AV_CODEC_ID_MPEG2VIDEO: return kCMVideoCodecType_MPEG2Video;
  case AV_CODEC_ID_MPEG4: return kCMVideoCodecType_MPEG4Video;
  case AV_CODEC_ID_PRORES: return kCMVideoCodecType_AppleProRes422;
  case AV_CODEC_ID_VP9: return kCMVideoCodecType_VP9;
  case AV_CODEC_ID_AV1: return kCMVideoCodecType_AV1;
  default: return 0;
  }
}

- (BOOL)initHardwareDecoder:(const AVCodec *)codec error:(NSError **)error {
  // FFmpeg hwaccel silently falls back to software; ask VT up front so unsupported codecs (MPEG-2) run as software.
  CMVideoCodecType vtCodec = videoToolboxCodecType(codec->id);
  if (vtCodec == 0 || !VTIsHardwareDecodeSupported(vtCodec)) {
    return NO;
  }

  int ret = av_hwdevice_ctx_create(&_hwDeviceCtx, AV_HWDEVICE_TYPE_VIDEOTOOLBOX,
                                   NULL, NULL, 0);
  if (ret < 0) {

    return NO;
  }

  for (int i = 0;; i++) {
    const AVCodecHWConfig *config = avcodec_get_hw_config(codec, i);
    if (!config) {

      av_buffer_unref(&_hwDeviceCtx);
      _hwDeviceCtx = NULL;
      return NO;
    }
    if (config->methods & AV_CODEC_HW_CONFIG_METHOD_HW_DEVICE_CTX &&
        config->device_type == AV_HWDEVICE_TYPE_VIDEOTOOLBOX) {
      _hwPixelFormat = config->pix_fmt;

      break;
    }
  }

  return YES;
}

/// The 24-byte `dvcC` body for a Profile 5 decoder configuration record, or nil.
static NSData *dolbyVisionConfigurationAtom(NSData *recordData) {
  if (![recordData isKindOfClass:NSData.class] ||
      recordData.length < sizeof(AVDOVIDecoderConfigurationRecord)) {
    return nil;
  }
  const auto *record = static_cast<const AVDOVIDecoderConfigurationRecord *>(recordData.bytes);
  if (record->dv_profile != 5 || record->el_present_flag || !record->rpu_present_flag) {
    return nil;
  }
  uint8_t body[24] = {
      record->dv_version_major,
      record->dv_version_minor,
      static_cast<uint8_t>((record->dv_profile << 1) | (record->dv_level >> 5)),
      static_cast<uint8_t>(((record->dv_level & 0x1f) << 3) | (record->rpu_present_flag << 2) |
                           (record->el_present_flag << 1) | record->bl_present_flag),
      static_cast<uint8_t>(record->dv_bl_signal_compatibility_id << 4),
  };
  return [NSData dataWithBytes:body length:sizeof(body)];
}

/// Core Video chroma location for AVChromaLocation (NULL if unspecified); VT leaves siting untagged.
static CFStringRef chromaLocationAttachment(int location) {
  switch (location) {
  case AVCHROMA_LOC_LEFT: return kCVImageBufferChromaLocation_Left;
  case AVCHROMA_LOC_CENTER: return kCVImageBufferChromaLocation_Center;
  case AVCHROMA_LOC_TOPLEFT: return kCVImageBufferChromaLocation_TopLeft;
  case AVCHROMA_LOC_TOP: return kCVImageBufferChromaLocation_Top;
  case AVCHROMA_LOC_BOTTOMLEFT: return kCVImageBufferChromaLocation_BottomLeft;
  case AVCHROMA_LOC_BOTTOM: return kCVImageBufferChromaLocation_Bottom;
  default: return NULL;
  }
}

/// Whether hardware decoding is enabled in settings for `codecID` (defaults to YES).
static BOOL isHardwareDecodeEnabledForCodec(enum AVCodecID codecID,
                                            NSDictionary<NSString *, id> *config) {
  NSDictionary<NSString *, NSNumber *> *codecs = config[@"hardwareDecodeCodecs"];
  if (![codecs isKindOfClass:[NSDictionary class]]) {
    return YES;
  }
  NSString *key = nil;
  switch (codecID) {
  case AV_CODEC_ID_H264: key = @"h264"; break;
  case AV_CODEC_ID_HEVC: key = @"hevc"; break;
  case AV_CODEC_ID_VP9: key = @"vp9"; break;
  case AV_CODEC_ID_AV1: key = @"av1"; break;
  case AV_CODEC_ID_PRORES: key = @"prores"; break;
  case AV_CODEC_ID_MPEG2VIDEO: key = @"mpeg2"; break;
  default: return YES;
  }
  NSNumber *enabled = codecs[key];
  return enabled ? [enabled boolValue] : YES;
}

- (BOOL)initDirectVideoToolboxWithConfig:(NSDictionary<NSString *, id> *)config {
  int videoCodecId = [config[@"videoCodecId"] intValue];
  if ([config[@"discClipRanges"] boolValue] ||
      !isHardwareDecodeEnabledForCodec((enum AVCodecID)videoCodecId, config)) {
    return NO;
  }

  int doviProfile = [config[@"doviProfile"] intValue];
  // Profile 5 decodes as Dolby Vision HEVC (VT tags RPU/PQ; reshaping from in-band RPUs); Profile 7
  // decodes base as plain HEVC with DolbyVisionEnhancementDecoder; profile 8/PQ HDR10+ use MediaCore.
  NSData *dolbyVisionAtom = nil;
  if (doviProfile == 7) {
    if (videoCodecId != AV_CODEC_ID_HEVC) return NO;
  } else if (doviProfile == 5) {
    dolbyVisionAtom = dolbyVisionConfigurationAtom(config[@"dolbyVisionConfig"]);
    if (videoCodecId != AV_CODEC_ID_HEVC || !dolbyVisionAtom ||
        !VTIsHardwareDecodeSupported(kCMVideoCodecType_DolbyVisionHEVC)) {
      return NO;
    }
  }

  int width = [config[@"width"] intValue];
  int height = [config[@"height"] intValue];
  int pixelFormat = [config[@"pixelFormat"] intValue];
  if (width <= 0 || height <= 0) {
    return NO;
  }

  int colorPrimaries = [config[@"colorPrimaries"] intValue];
  int colorTransfer = [config[@"colorTransfer"] intValue];
  int colorSpace = [config[@"colorSpace"] intValue];
  int colorRange = [config[@"colorRange"] intValue];
  NSData *videoExtradata = config[@"videoExtradata"];
  MPEG2SequenceInfo mpeg2Sequence = {0, YES, NO};
  if (videoCodecId == AV_CODEC_ID_MPEG2VIDEO && videoExtradata.length > 0) {
    mpeg2Sequence = MPEG2ParseSequenceInfo((const uint8_t *)videoExtradata.bytes,
                                           videoExtradata.length);
  }
  BOOL isFullRange = (colorRange == AVCOL_RANGE_JPEG) ||
                     (pixelFormat == AV_PIX_FMT_YUVJ420P) ||
                     (pixelFormat == AV_PIX_FMT_YUVJ422P);

  uint8_t bitDepth = 8;
  OSType cvPixelFormat = isFullRange
      ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
      : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
  if (videoCodecId == AV_CODEC_ID_MPEG2VIDEO) {
    if (mpeg2Sequence.hasSequenceExtension && mpeg2Sequence.chromaFormat == 3) {
      return NO;
    }
    const BOOL is422 =
        (mpeg2Sequence.hasSequenceExtension && mpeg2Sequence.chromaFormat == 2) ||
        pixelFormat == AV_PIX_FMT_YUV422P || pixelFormat == AV_PIX_FMT_YUVJ422P;
    if (pixelFormat != AV_PIX_FMT_YUV420P && pixelFormat != AV_PIX_FMT_YUVJ420P &&
        pixelFormat != AV_PIX_FMT_YUV422P && pixelFormat != AV_PIX_FMT_YUVJ422P &&
        pixelFormat != AV_PIX_FMT_NONE) {
      return NO;
    }
    cvPixelFormat = is422
        ? (isFullRange ? kCVPixelFormatType_422YpCbCr8BiPlanarFullRange
                       : kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange)
        : (isFullRange ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
                       : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange);
  } else if (pixelFormat == AV_PIX_FMT_YUV420P10LE) {
    if (videoCodecId == AV_CODEC_ID_H264) {
      // Apple Silicon H.264 hardware decode is 8-bit only.
      return NO;
    }
    bitDepth = 10;
    cvPixelFormat = isFullRange
        ? kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        : kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange;
  } else if (pixelFormat != AV_PIX_FMT_YUV420P && pixelFormat != AV_PIX_FMT_YUVJ420P &&
             pixelFormat != AV_PIX_FMT_NONE) {
    return NO;
  }

  CMVideoCodecType vtCodec = 0;
  NSDictionary *atoms = nil;

  switch (videoCodecId) {
  case AV_CODEC_ID_VP9: {
#if TARGET_OS_OSX
    static dispatch_once_t vp9Once;
    dispatch_once(&vp9Once, ^{
      VTRegisterSupplementalVideoDecoderIfAvailable(kCMVideoCodecType_VP9);
    });
#endif
    vtCodec = kCMVideoCodecType_VP9;
    uint8_t profile = (bitDepth == 10) ? 2 : 0;
    auto normalizeColor = [](int value, int fallback) -> uint8_t {
      return (value > 0 && value != 2) ? (uint8_t)value : (uint8_t)fallback;
    };
    uint8_t vpcCBytes[12] = {
        1, 0, 0, 0,
        profile,
        51,
        (uint8_t)((bitDepth << 4) | (1 << 1) | (isFullRange ? 1 : 0)),
        normalizeColor(colorPrimaries, AVCOL_PRI_BT709),
        normalizeColor(colorTransfer, AVCOL_TRC_BT709),
        normalizeColor(colorSpace, AVCOL_SPC_BT709),
        0, 0,
    };
    atoms = @{@"vpcC" : [NSData dataWithBytes:vpcCBytes length:sizeof(vpcCBytes)]};
    break;
  }
  case AV_CODEC_ID_H264: {
    if (!videoExtradata || videoExtradata.length < 7) {
      return NO;
    }
    const uint8_t *bytes = (const uint8_t *)videoExtradata.bytes;
    if (bytes[0] != 1) {
      return NO;
    }
    vtCodec = kCMVideoCodecType_H264;
    atoms = @{@"avcC" : videoExtradata};
    break;
  }
  case AV_CODEC_ID_HEVC: {
    if (!videoExtradata || videoExtradata.length < 23) {
      return NO;
    }
    const uint8_t *bytes = (const uint8_t *)videoExtradata.bytes;
    if (bytes[0] != 1) {
      return NO;
    }
    if (dolbyVisionAtom) {
      vtCodec = kCMVideoCodecType_DolbyVisionHEVC;
      atoms = @{@"hvcC" : videoExtradata, @"dvcC" : dolbyVisionAtom};
    } else {
      vtCodec = kCMVideoCodecType_HEVC;
      atoms = @{@"hvcC" : videoExtradata};
    }
    break;
  }
  case AV_CODEC_ID_AV1: {
    if (!videoExtradata || videoExtradata.length < 4) {
      return NO;
    }
    const uint8_t *bytes = (const uint8_t *)videoExtradata.bytes;
    if ((bytes[0] & 0x80) != 0x80) {
      return NO;
    }
    vtCodec = kCMVideoCodecType_AV1;
    atoms = @{@"av1C" : videoExtradata};
    break;
  }
  case AV_CODEC_ID_MPEG2VIDEO: {
    static dispatch_once_t mpeg2Once;
    dispatch_once(&mpeg2Once, ^{
#if TARGET_OS_OSX
      if (@available(macOS 11.0, *)) {
        VTRegisterSupplementalVideoDecoderIfAvailable(kCMVideoCodecType_MPEG2Video);
      }
#else
      if (@available(iOS 26.2, *)) {
        VTRegisterSupplementalVideoDecoderIfAvailable(kCMVideoCodecType_MPEG2Video);
      }
#endif
    });
    vtCodec = kCMVideoCodecType_MPEG2Video;
    break;
  }
  default:
    return NO;
  }

  if (videoCodecId != AV_CODEC_ID_MPEG2VIDEO && !VTIsHardwareDecodeSupported(vtCodec)) {
    return NO;
  }

  NSDictionary *extensions = atoms
      ? @{
          (__bridge NSString *)kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms : atoms,
        }
      : nil;

  CMVideoFormatDescriptionRef formatDesc = NULL;
  OSStatus status = CMVideoFormatDescriptionCreate(
      kCFAllocatorDefault, vtCodec, width, height,
      (__bridge CFDictionaryRef)extensions, &formatDesc);
  if (status != noErr || !formatDesc) {
    return NO;
  }

  NSDictionary *decoderSpec = @{
      (__bridge NSString *)kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder : @YES,
  };
  NSDictionary *imageAttrs = @{
      (__bridge NSString *)kCVPixelBufferPixelFormatTypeKey : @(cvPixelFormat),
      (__bridge NSString *)kCVPixelBufferMetalCompatibilityKey : @YES,
      (__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey : @{},
  };
  VTDecompressionSessionRef session = NULL;
  status = VTDecompressionSessionCreate(
      kCFAllocatorDefault, formatDesc, (__bridge CFDictionaryRef)decoderSpec,
      (__bridge CFDictionaryRef)imageAttrs, NULL, &session);
  if (status != noErr || !session) {
    CFRelease(formatDesc);
    return NO;
  }

  BOOL vtHardwareAccelerated = NO;
  CFTypeRef hardwareValue = NULL;
  if (VTSessionCopyProperty(session,
                            kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder,
                            kCFAllocatorDefault, &hardwareValue) == noErr &&
      hardwareValue) {
    vtHardwareAccelerated = CFEqual(hardwareValue, kCFBooleanTrue);
    CFRelease(hardwareValue);
  } else {
    vtHardwareAccelerated = VTIsHardwareDecodeSupported(vtCodec);
  }

  _vtFormatDesc = formatDesc;
  _vtSession = session;
  _vtDecoderSpecification = decoderSpec;
  _vtImageAttributes = imageAttrs;
  _vtCodecID = videoCodecId;
  _vtHardwareAccelerated = vtHardwareAccelerated;
  _mpeg2Sequence = mpeg2Sequence;
  _mpeg2HeaderState = MPEG2DefaultHeaderState(mpeg2Sequence);
  _vtMPEG2NeedsSequencePrefix = videoCodecId == AV_CODEC_ID_MPEG2VIDEO;
  _vtH264NALLengthSize = videoCodecId == AV_CODEC_ID_H264
      ? FFmpegH264NALLengthSize((const uint8_t *)videoExtradata.bytes, videoExtradata.length)
      : 0;
  _vtH264ReferencesStale = NO;
  _vtH264SessionIsEmpty = YES;
  _vtH264EntryTime = NAN;
  _vtSessionInvalidated = NO;
  _vtOutputFrames = [NSMutableArray array];
  _vtGeneration = 0;
  _vtInFlight = 0;
  _vtReorderDepth =
      (videoCodecId == AV_CODEC_ID_H264 || videoCodecId == AV_CODEC_ID_HEVC ||
       videoCodecId == AV_CODEC_ID_MPEG2VIDEO)
          ? 4
          : 0;
  _vtColorPrimaries = colorPrimaries;
  _vtColorTransfer = colorTransfer;
  _vtColorSpace = colorSpace;
  _vtColorRange = colorRange;
  _vtChromaLocation = chromaLocationAttachment([config[@"chromaLocation"] intValue]);
  _vtHEVCNALLengthSize = (videoCodecId == AV_CODEC_ID_HEVC && videoExtradata.length >= 23)
      ? FFmpegHEVCNALLengthSize((const uint8_t *)videoExtradata.bytes, (int)videoExtradata.length)
      : 0;
  _preferHDR10Plus = [config[@"preferHDR10Plus"] boolValue];
  _vtRPUParser = doviProfile == 5 || doviProfile == 7 ? [[DolbyVisionRPUParser alloc] init] : nil;
  _vtNativeProfile5 = doviProfile == 5;
  _usingHardwareDecoder = YES;
  [self configureProfile7WithConfig:config];
  return YES;
}

/// VideoToolbox keeps H.264 DPB across flush; only IDR clears it. After an open-GOP I picture, stale refs
/// shift lists, so first post-flush packet gets a new session unless IDR (HEVC/AV1 name refs).
- (void)resetStaleVTReferencesBeforePacket:(FFmpegDemuxerPacket *)packetData {
  if (!_vtH264ReferencesStale) return;
  _vtH264ReferencesStale = NO;
  NSData *data = packetData.data;
  if (_vtH264NALLengthSize > 0 &&
      FFmpegH264AccessUnitIsIDR((const uint8_t *)data.bytes, data.length, _vtH264NALLengthSize)) {
    return;
  }
  [self replaceVTSession];
}

/// Swaps in a new session with same format/attributes; NO (keeping old) if creation fails.
- (BOOL)replaceVTSession {
  VTDecompressionSessionRef session = NULL;
  const OSStatus status = VTDecompressionSessionCreate(
      kCFAllocatorDefault, _vtFormatDesc, (__bridge CFDictionaryRef)_vtDecoderSpecification,
      (__bridge CFDictionaryRef)_vtImageAttributes, NULL, &session);
  if (status != noErr || !session) {
    os_log_error(decoder_log(), "VideoToolbox session replacement failed: %d", (int)status);
    return NO;
  }
  {
    std::lock_guard<std::mutex> lock(_vtMutex);
    _vtGeneration++;
    _vtSessionInvalidated = NO;
    _vtInFlight = 0;
  }
  VTDecompressionSessionInvalidate(_vtSession);
  CFRelease(_vtSession);
  _vtSession = session;
  _vtH264SessionIsEmpty = YES;
  _vtH264EntryTime = NAN;
  if (_vtCodecID == AV_CODEC_ID_MPEG2VIDEO) {
    _mpeg2HeaderState = MPEG2DefaultHeaderState(_mpeg2Sequence);
    _vtMPEG2NeedsSequencePrefix = YES;
  }
  return YES;
}

/// Leading pictures of an open-GOP keyframe are shown before it and refer to the GOP before it. A new
/// session never decoded that, and VideoToolbox then drops every picture up to the next IDR.
- (BOOL)isUndecodableLeadingPacket:(FFmpegDemuxerPacket *)packetData {
  if (_vtH264NALLengthSize <= 0) return NO;
  if (_vtH264SessionIsEmpty) {
    _vtH264SessionIsEmpty = NO;
    NSData *data = packetData.data;
    if (packetData.isKeyframe &&
        !FFmpegH264AccessUnitIsIDR((const uint8_t *)data.bytes, data.length, _vtH264NALLengthSize)) {
      _vtH264EntryTime = packetData.presentationTime;
    }
    return NO;
  }
  if (packetData.presentationTime < _vtH264EntryTime) return YES;
  // Leading pictures precede every trailing picture in decode order.
  _vtH264EntryTime = NAN;
  return NO;
}

static CMBlockBufferRef CreateCopiedBlockBuffer(NSData *data) CF_RETURNS_RETAINED {
  if (data.length == 0) return NULL;
  CMBlockBufferRef blockBuffer = NULL;
  OSStatus status = CMBlockBufferCreateWithMemoryBlock(
      kCFAllocatorDefault, NULL, data.length, kCFAllocatorDefault, NULL, 0, data.length,
      kCMBlockBufferAssureMemoryNowFlag, &blockBuffer);
  if (status != noErr || !blockBuffer) return NULL;
  status = CMBlockBufferReplaceDataBytes(data.bytes, blockBuffer, 0, data.length);
  if (status != noErr) {
    CFRelease(blockBuffer);
    return NULL;
  }
  return blockBuffer;
}

- (void)submitPacketToVT:(FFmpegDemuxerPacket *)packetData {
  if (!_vtSession || !_vtFormatDesc || !packetData || packetData.size <= 0) {
    return;
  }
  BOOL invalidated = NO;
  {
    std::lock_guard<std::mutex> lock(_vtMutex);
    invalidated = _vtSessionInvalidated;
    _vtSessionInvalidated = NO;
  }
  if (invalidated) {
    os_log(decoder_log(), "VideoToolbox session was invalidated; replacing it");
    if ([self replaceVTSession]) _vtH264ReferencesStale = NO;
  }
  [self resetStaleVTReferencesBeforePacket:packetData];
  if ([self isUndecodableLeadingPacket:packetData]) return;

  const BOOL isMPEG2 = _vtCodecID == AV_CODEC_ID_MPEG2VIDEO;
  NSData *payload = packetData.data;
  // A trimmed picture is still decoded for those that refer to it.
  const BOOL discard = packetData.isDiscarded;
  const VTDecodeFrameFlags decodeFlags = kVTDecodeFrame_EnableAsynchronousDecompression
      | (discard ? kVTDecodeFrame_DoNotOutputFrame : 0);
  MPEG2PacketInfo mpeg2Packet = {};
  BOOL prefixed = NO;
  if (isMPEG2 && payload.length > 0) {
    mpeg2Packet = MPEG2ParsePacketInfo(
        (const uint8_t *)payload.bytes, payload.length, &_mpeg2HeaderState);
    if (!mpeg2Packet.containsSequenceHeader &&
        (_vtMPEG2NeedsSequencePrefix || packetData.isKeyframe) &&
        _videoExtradata.length > 0) {
      NSMutableData *combined = [NSMutableData dataWithData:_videoExtradata];
      [combined appendData:payload];
      payload = combined;
      prefixed = YES;
    }
    _vtMPEG2NeedsSequencePrefix = NO;
  }
  CMBlockBufferRef blockBuffer =
      prefixed ? CreateCopiedBlockBuffer(payload) : [packetData createCMBlockBuffer];
  if (!blockBuffer) {
    return;
  }

  CMSampleTimingInfo timing = {
      .duration = packetData.durationSeconds > 0
          ? CMTimeMakeWithSeconds(packetData.durationSeconds, 1000000)
          : kCMTimeInvalid,
      .presentationTimeStamp = isfinite(packetData.presentationTime)
          ? CMTimeMakeWithSeconds(packetData.presentationTime, 1000000)
          : kCMTimeInvalid,
      .decodeTimeStamp = kCMTimeInvalid,
  };
  size_t sampleSize = (size_t)payload.length;
  CMSampleBufferRef sampleBuffer = NULL;
  OSStatus status = CMSampleBufferCreateReady(
      kCFAllocatorDefault, blockBuffer, _vtFormatDesc, 1, 1, &timing, 1, &sampleSize, &sampleBuffer);
  CFRelease(blockBuffer);
  if (status != noErr || !sampleBuffer) {
    return;
  }

  __block uint64_t generation = 0;
  {
    std::lock_guard<std::mutex> lock(_vtMutex);
    generation = _vtGeneration;
    _vtInFlight++;
  }

  MCHEVCInBandMetadata *inBand = nil;
  if (_vtHEVCNALLengthSize > 0 && packetData.data.length > 0) {
    inBand = [MCHEVCInBandMetadata extractFromAccessUnit:packetData.data
                                              lengthSize:_vtHEVCNALLengthSize];
  }

  double sidePeakNits = 0, sideAverageNits = 0;
  if (inBand.hasHDR10Plus) {
    _hasCarriedHDR10Plus = YES;
    _carriedHDR10PlusPeakNits = inBand.hdr10PlusPeakNits;
    _carriedHDR10PlusAverageNits = inBand.hdr10PlusAverageNits;
  } else if ([packetData getHDR10PlusPeakNits:&sidePeakNits averageNits:&sideAverageNits]) {
    // Matroska BlockAdditions (HDR10+ outside the bitstream), from either demuxer.
    _hasCarriedHDR10Plus = YES;
    _carriedHDR10PlusPeakNits = sidePeakNits;
    _carriedHDR10PlusAverageNits = sideAverageNits;
  }
  const BOOL hasHDR10Plus = _hasCarriedHDR10Plus;
  const double hdr10PlusPeakNits = _carriedHDR10PlusPeakNits;
  const double hdr10PlusAverageNits = _carriedHDR10PlusAverageNits;

  NSData *rpuMetadata = _vtRPUParser && inBand.dolbyVisionRPU
      ? [_vtRPUParser metadataFromRPU:inBand.dolbyVisionRPU] : nil;
  const auto *parsedMetadata = static_cast<const AVDOVIMetadata *>(rpuMetadata.bytes);
  const BOOL nativeProfile5 = _vtNativeProfile5;

  // Resolve Profile 7 here in decode order as FFmpeg does; output handler only adds the picture.
  FFmpegVideoFrame *profile7Frame = nil;
  if (_videoInfo.doviProfile == 7) {
    profile7Frame = [[FFmpegVideoFrame alloc] init];
    if (inBand.dolbyVisionRPU) {
      profile7Frame.originalDolbyVisionRPU = inBand.dolbyVisionRPU;
      [self attachProfile7RPU:inBand.dolbyVisionRPU metadata:parsedMetadata toFrame:profile7Frame];
    }
    [self borrowProfile7RPUForFrame:profile7Frame];
    int64_t pictureID = 0;
    if (_pendingBasePictures && !discard) {
      pictureID = ++_nextPictureID;
      profile7Frame.pictureID = pictureID;
    }
    NSData *unit = packetData.data;
    [_enhancementDecoder decodeAccessUnit:static_cast<const uint8_t *>(unit.bytes)
                                     size:unit.length
                                pictureID:pictureID];
  }

  double pktPTS = packetData.presentationTime;
  double pktDur = packetData.durationSeconds;
  const MPEG2PictureInfo mpeg2Picture = mpeg2Packet.picture;
  VTDecodeInfoFlags infoFlags = 0;
  VTDecompressionOutputHandler handler =
      ^(OSStatus frameStatus, VTDecodeInfoFlags outputFlags, CVImageBufferRef imageBuffer,
        CMTime presentationTimeStamp, CMTime presentationDuration) {
        if (!discard && frameStatus == noErr && imageBuffer != NULL && !(outputFlags & kVTDecodeInfo_FrameDropped)) {
          CVPixelBufferRef pixelBuffer = (CVPixelBufferRef)CVBufferRetain(imageBuffer);
          CFStringRef chromaLocation = self->_vtChromaLocation;
          if (chromaLocation && !CVBufferHasAttachment(pixelBuffer, kCVImageBufferChromaLocationTopFieldKey)) {
            CVBufferSetAttachment(pixelBuffer, kCVImageBufferChromaLocationTopFieldKey, chromaLocation,
                                  kCVAttachmentMode_ShouldPropagate);
            CVBufferSetAttachment(pixelBuffer, kCVImageBufferChromaLocationBottomFieldKey, chromaLocation,
                                  kCVAttachmentMode_ShouldPropagate);
          }
          // VideoToolbox tags Profile 5 IPT as PQ without primaries or a matrix.
          if (!nativeProfile5) {
            [MCVideoColorTags applyToPixelBuffer:pixelBuffer
                                      primaries:self->_vtColorPrimaries
                                       transfer:self->_vtColorTransfer
                                         matrix:self->_vtColorSpace];
          }
          FFmpegVideoFrame *videoFrame = profile7Frame ?: [[FFmpegVideoFrame alloc] init];
          videoFrame.pixelBuffer = pixelBuffer;
          videoFrame.presentationTime = CMTIME_IS_NUMERIC(presentationTimeStamp)
              ? CMTimeGetSeconds(presentationTimeStamp)
              : (isfinite(pktPTS) ? pktPTS : 0.0);
          videoFrame.sourceDuration = CMTIME_IS_NUMERIC(presentationDuration)
              ? CMTimeGetSeconds(presentationDuration)
              : (pktDur > 0 ? pktDur : 0.0);
          videoFrame.doviProfile = self->_videoInfo.doviProfile;
          if (isMPEG2) {
            videoFrame.interlaced = mpeg2Picture.interlaced;
            videoFrame.topFieldFirst = mpeg2Picture.topFieldFirst;
            videoFrame.repeatsFirstField = mpeg2Picture.repeatsFirstField;
          }
          // Messages to a nil `inBand` read as nil and NO, so carried HDR10+ still applies.
          if (inBand || hasHDR10Plus) {
            if (inBand.dolbyVisionRPU && !profile7Frame) {
              if (videoFrame.doviProfile == 0) {
                videoFrame.doviProfile = 8;
                if (self->_vtColorPrimaries == AVCOL_PRI_BT2020 &&
                    (self->_vtColorSpace == AVCOL_SPC_BT2020_NCL ||
                     self->_vtColorSpace == AVCOL_SPC_BT2020_CL)) {
                  if (self->_vtColorTransfer == AVCOL_TRC_SMPTE2084) {
                    videoFrame.inferredDolbyVisionCompatibilityID = 1;
                  } else if (self->_vtColorTransfer == AVCOL_TRC_ARIB_STD_B67) {
                    videoFrame.inferredDolbyVisionCompatibilityID = 4;
                  }
                }
              }
              videoFrame.dolbyVisionRPU = inBand.dolbyVisionRPU;
            }
            if (parsedMetadata) {
              const auto *metadata = static_cast<const AVDOVIMetadata *>(rpuMetadata.bytes);
              if (nativeProfile5) videoFrame.doviMetadata = [FFmpegDoViMetadata metadataFromDoVi:metadata];
              for (int i = 0; i < metadata->num_ext_blocks; ++i) {
                const AVDOVIDmData *block = av_dovi_get_ext(metadata, i);
                if (block->level == 5) {
                  videoFrame.activeAreaLeft = block->l5.left_offset;
                  videoFrame.activeAreaRight = block->l5.right_offset;
                  videoFrame.activeAreaTop = block->l5.top_offset;
                  videoFrame.activeAreaBottom = block->l5.bottom_offset;
                  break;
                }
              }
            }
            if (hasHDR10Plus && self->_vtColorTransfer == AVCOL_TRC_SMPTE2084) {
              const double peakNits = hdr10PlusPeakNits;
              const double avgNits = hdr10PlusAverageNits;
              videoFrame.isHDR10Plus = YES;
              videoFrame.hdr10PlusPeakNits = static_cast<float>(peakNits);
              if (videoFrame.doviProfile == 0 || self->_preferHDR10Plus) {
                NSData *synthesized = SynthesizeProfile81RPUFromHDR10Plus(
                    0, nitsToPQ12(peakNits), nitsToPQ12(avgNits));
                if (synthesized) {
                  videoFrame.doviProfile = 8;
                  videoFrame.inferredDolbyVisionCompatibilityID = 1;
                  videoFrame.dolbyVisionRPU = synthesized;
                }
              }
            }
          }
          std::lock_guard<std::mutex> lock(self->_vtMutex);
          if (self->_vtGeneration == generation) {
            [self->_vtOutputFrames addObject:videoFrame];
          }
        }
        std::lock_guard<std::mutex> lock(self->_vtMutex);
        if (self->_vtGeneration == generation) {
          if (frameStatus == kVTInvalidSessionErr) self->_vtSessionInvalidated = YES;
          if (self->_vtInFlight > 0) {
            self->_vtInFlight--;
          }
        }
      };
  OSStatus decodeStatus = VTDecompressionSessionDecodeFrameWithOutputHandler(
      _vtSession, sampleBuffer, decodeFlags, &infoFlags, handler);
  if (decodeStatus == kVTInvalidSessionErr) {
    os_log(decoder_log(), "VideoToolbox session was invalidated; replacing it and retrying");
    if ([self replaceVTSession]) {
      {
        std::lock_guard<std::mutex> lock(_vtMutex);
        generation = _vtGeneration;
        _vtInFlight++;
      }
      infoFlags = 0;
      decodeStatus = VTDecompressionSessionDecodeFrameWithOutputHandler(
          _vtSession, sampleBuffer, decodeFlags, &infoFlags, handler);
    }
  }
  CFRelease(sampleBuffer);

  if (decodeStatus != noErr) {
    std::lock_guard<std::mutex> lock(_vtMutex);
    if (_vtInFlight > 0) {
      _vtInFlight--;
    }
  }
}

- (nullable NSArray<FFmpegVideoFrame *> *)drainVTOutputFramesKeepingReorderWindow:(BOOL)keepWindow {
  std::lock_guard<std::mutex> lock(_vtMutex);
  if (_vtOutputFrames.count == 0) {
    return nil;
  }
  if (_vtOutputFrames.count > 1) {
    [_vtOutputFrames sortUsingComparator:^NSComparisonResult(
        FFmpegVideoFrame *a, FFmpegVideoFrame *b) {
      if (a.presentationTime < b.presentationTime) return NSOrderedAscending;
      if (a.presentationTime > b.presentationTime) return NSOrderedDescending;
      return NSOrderedSame;
    }];
  }
  NSUInteger keep = keepWindow ? _vtReorderDepth : 0;
  if (_vtOutputFrames.count <= keep) {
    return nil;
  }
  NSUInteger emitCount = _vtOutputFrames.count - keep;
  NSRange emitRange = NSMakeRange(0, emitCount);
  NSArray<FFmpegVideoFrame *> *frames = [_vtOutputFrames subarrayWithRange:emitRange];
  [_vtOutputFrames removeObjectsInRange:emitRange];
  return frames;
}

/// Holds direct VT base pictures in output order until paired with enhancement pictures.
- (nullable NSArray<FFmpegVideoFrame *> *)pairVTOutputFrames:(nullable NSArray<FFmpegVideoFrame *> *)frames
                                                    draining:(BOOL)draining {
  if (!_pendingBasePictures) return frames;
  if (frames) [_pendingBasePictures addObjectsFromArray:frames];
  NSMutableArray<FFmpegVideoFrame *> *paired = [NSMutableArray array];
  FFmpegVideoFrame *ready;
  while ((ready = [self takePairedPictureDraining:draining])) [paired addObject:ready];
  return paired.count > 0 ? paired : nil;
}

- (NSString *)activeDecodePath {
  if (!_vtSession)
    return _lastFrameWasVideoToolbox ? @"ffmpeg-vt" : @"software";
  CFTypeRef value = NULL;
  OSStatus status = VTSessionCopyProperty(_vtSession,
      kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder,
      kCFAllocatorDefault, &value);
  if (status != noErr || !value)
    return _vtHardwareAccelerated ? @"vt-hardware" : @"vt-software";
  BOOL hardware = CFEqual(value, kCFBooleanTrue);
  CFRelease(value);
  return hardware ? @"vt-hardware" : @"vt-software";
}

- (nullable FFmpegVideoInfo *)getVideoInfo {
  return _videoInfo;
}

- (BOOL)decodesEnhancementLayer {
  return _enhancementDecoder != nil;
}

- (FFmpegEnhancementLayerEntry)enhancementLayerEntryForPacket:(FFmpegDemuxerPacket *)packetData {
  NSData *data = packetData.data;
  if (_videoCodecID != AV_CODEC_ID_HEVC || data.length == 0) return FFmpegEnhancementLayerEntryNone;
  const int lengthSize = FFmpegHEVCNALLengthSize(
      static_cast<const uint8_t *>(_videoExtradata.bytes), _videoExtradata.length);
  return FFmpegEnhancementLayerEntryForAccessUnit(
      static_cast<const uint8_t *>(data.bytes), data.length, lengthSize);
}

- (BOOL)isUnreferencedVideoPacket:(FFmpegDemuxerPacket *)packetData
             knownParameterSets:(NSMutableSet<NSData *> *)knownParameterSets {
  if (!packetData.isVideo) return NO;
  NSData *data = packetData.data;
  const uint8_t *bytes = static_cast<const uint8_t *>(data.bytes);
  const auto *extradata = static_cast<const uint8_t *>(_videoExtradata.bytes);
  const size_t extradataSize = _videoExtradata.length;

  if (_videoCodecID == AV_CODEC_ID_AV1) {
    if (!_av1References) _av1References = [[FFmpegAV1ReferenceTracker alloc] initWithExtradata:_videoExtradata];
    return [_av1References isTemporalUnitUnreferenced:bytes size:data.length];
  }

  int lengthSize = 0;
  int highestTemporalID = 0;
  if (_videoCodecID == AV_CODEC_ID_HEVC) {
    lengthSize = FFmpegHEVCNALLengthSize(extradata, extradataSize);
    // 0 means unknown: then no layer can be called the highest.
    highestTemporalID = FFmpegHEVCTemporalLayerCount(extradata, extradataSize) - 1;
    if (highestTemporalID < 0) return NO;
  } else if (_videoCodecID == AV_CODEC_ID_H264) {
    lengthSize = FFmpegH264NALLengthSize(extradata, extradataSize);
  }
  if (lengthSize == 0) return NO;

  NSMutableArray<NSData *> *parameterSets = [NSMutableArray array];
  auto collect = ^(const uint8_t *nal, size_t size) {
    [parameterSets addObject:[NSData dataWithBytes:nal length:size]];
  };
  if (_videoCodecID == AV_CODEC_ID_HEVC) {
    FFmpegHEVCForEachParameterSet(bytes, data.length, lengthSize, collect);
  } else {
    FFmpegH264ForEachParameterSet(bytes, data.length, lengthSize, collect);
  }
  BOOL known = YES;
  for (NSData *set in parameterSets) {
    if (![knownParameterSets containsObject:set]) known = NO;
  }
  // Only a repeat of parameter sets the decoder already has can be skipped with its picture.
  const BOOL unreferenced = _videoCodecID == AV_CODEC_ID_HEVC
      ? FFmpegHEVCAccessUnitIsUnreferenced(bytes, data.length, lengthSize, highestTemporalID)
      : FFmpegH264AccessUnitIsUnreferenced(bytes, data.length, lengthSize);
  if (known && unreferenced) return YES;
  [knownParameterSets addObjectsFromArray:parameterSets];
  return NO;
}

- (nullable FFmpegSubtitleFrame *)decodeSubtitlePacket:
    (FFmpegDemuxerPacket *)packetData {
  if (!packetData || !packetData.isSubtitle || !_subtitleCodecContext ||
      packetData.streamIndex != _subtitleStreamIndex) {
    return nil;
  }

  AVPacket *pkt = [self createAVPacketFromPacket:packetData];
  if (!pkt)
    return nil;

  FFmpegSubtitleFrame *result = [self decodeSubtitlePacketAV:pkt];
  av_packet_free(&pkt);
  double start, end;
  if (result && [packetData getClipStart:&start end:&end]) {
    result.startTime = fmax(start, result.startTime);
    result.endTime = fmin(end, result.endTime);
    if (result.endTime <= result.startTime) return nil;
  }
  return result;
}

- (nullable NSArray<FFmpegVideoFrame *> *)decodeVideoPacketWithAllFrames:
    (FFmpegDemuxerPacket *)packetData {
  if (!packetData || !packetData.isVideo) {
    return nil;
  }
  if (_vtSession) {
    [self submitPacketToVT:packetData];
    BOOL shouldWait = NO;
    {
      std::lock_guard<std::mutex> lock(_vtMutex);
      shouldWait = (_vtInFlight >= 6);
    }
    if (shouldWait) {
      VTDecompressionSessionWaitForAsynchronousFrames(_vtSession);
    }
    return [self pairVTOutputFrames:[self drainVTOutputFramesKeepingReorderWindow:YES] draining:NO];
  }
  if (!_codecContext) {
    return nil;
  }

  if (!_packet || ![packetData copyToAVPacket:_packet]) {
    return nil;
  }

  NSArray<FFmpegVideoFrame *> *result = [self decodeVideoPacket:_packet];
  av_packet_unref(_packet);
  return result;
}

- (nullable NSArray<FFmpegVideoFrame *> *)decodeVideoPackets:
    (NSArray<FFmpegDemuxerPacket *> *)packets {
  if (packets.count == 0) {
    return nil;
  }
  if (_vtSession) {
    for (FFmpegDemuxerPacket *packetData in packets) {
      if (packetData.isVideo) {
        [self submitPacketToVT:packetData];
      }
    }
    VTDecompressionSessionWaitForAsynchronousFrames(_vtSession);
    return [self pairVTOutputFrames:[self drainVTOutputFramesKeepingReorderWindow:YES] draining:NO];
  }
  if (!_codecContext || !_packet) {
    return nil;
  }

  NSMutableArray<FFmpegVideoFrame *> *allFrames = [NSMutableArray array];
  for (FFmpegDemuxerPacket *packetData in packets) {
    if (!packetData.isVideo) {
      continue;
    }
    if (![packetData copyToAVPacket:_packet]) {
      continue;
    }
    NSArray<FFmpegVideoFrame *> *frames = [self decodeVideoPacket:_packet];
    av_packet_unref(_packet);
    if (frames.count > 0) {
      [allFrames addObjectsFromArray:frames];
    }
  }
  return allFrames.count > 0 ? allFrames : nil;
}

- (nullable NSArray<FFmpegVideoFrame *> *)drainVideoReorderWindow {
  if (!_vtSession) {
    return nil;
  }
  VTDecompressionSessionWaitForAsynchronousFrames(_vtSession);
  return [self pairVTOutputFrames:[self drainVTOutputFramesKeepingReorderWindow:NO] draining:NO];
}

- (nullable AVPacket *)createAVPacketFromPacket:(FFmpegDemuxerPacket *)packetData {
  AVPacket *pkt = av_packet_alloc();
  if (!pkt) {
    return nil;
  }

  if (![packetData copyToAVPacket:pkt]) {
    av_packet_free(&pkt);
    return nil;
  }

  return pkt;
}

- (void)configureSoftwareDecoder:(AVCodecContext *)context {
  _softwarePool = [SoftwareFramePool new];
  _softwarePool.statistics = _softwareStatistics;
  _softwarePool.allowsPrivateFormats = _nativePlanarPlayback;
  if (!_directSoftwarePictures) return;
  _softwarePool.streamFullRange = context->color_range == AVCOL_RANGE_JPEG;
  // Only playback opts in; other consumers keep FFmpeg wrapper (DoVi, export, AirPlay, or open failure).
  if (_nativePlanarPlayback && context->codec_id == AV_CODEC_ID_AV1)
    _dav1d = [[Dav1dPlaybackDecoder alloc] initWithPool:_softwarePool
                                                 frameRate:_nominalFrameRate
                                                 extradata:context->extradata
                                                      size:context->extradata_size];
  if (!_dav1d) [_softwarePool installOn:context];
}

- (BOOL)prefersLowLatency {
  return _dav1d.lowLatency;
}

- (void)setPrefersLowLatency:(BOOL)prefersLowLatency {
  _dav1d.lowLatency = prefersLowLatency;
}

- (int)sendVideoPacket:(AVPacket *)packet {
  return _dav1d ? [_dav1d sendPacket:packet] : avcodec_send_packet(_codecContext, packet);
}

- (int)receiveVideoFrame {
  return _dav1d ? [_dav1d receiveFrame:_frame] : avcodec_receive_frame(_codecContext, _frame);
}

- (void)drainAvailableVideoFramesInto:(NSMutableArray<FFmpegVideoFrame *> *)frames {
  while (true) {
    int ret = [self receiveVideoFrame];

    if (ret == AVERROR(EAGAIN) || ret == AVERROR_EOF) {
      break;
    }
    if (ret < 0) {
      _consecutiveVideoDecodeErrors++;
      if (_consecutiveVideoDecodeErrors == 1 || _consecutiveVideoDecodeErrors % 30 == 0) {
        os_log_error(decoder_log(),
                     "avcodec_receive_frame failed (err=%d, hw=%d, streak=%d)",
                     ret, _usingHardwareDecoder, _consecutiveVideoDecodeErrors);
      }
      break;
    }

    FFmpegVideoFrame *videoFrame =
        [self createVideoFrameFromDecodedFrame:[self decodedVideoPresentationTime]];
    if (!videoFrame) {
      continue;
    }

    _consecutiveVideoDecodeErrors = 0;
    if (_pendingBasePictures) [_pendingBasePictures addObject:videoFrame];
    else [frames addObject:videoFrame];
  }
}

- (nullable NSArray<FFmpegVideoFrame *> *)decodeVideoPacket:(AVPacket *)pkt {
  BOOL discard = (_codecContext->flags & AV_CODEC_FLAG_COPY_OPAQUE) &&
                 (pkt->flags & AV_PKT_FLAG_DISCARD);
  if (_pendingBasePictures || discard) {
    // Both decoders carry AU identity to output pictures through reorder delay for EL pairing.
    int64_t pictureID = 0;
    av_buffer_unref(&pkt->opaque_ref);
    pkt->opaque_ref = av_buffer_alloc(sizeof(int64_t));
    if (pkt->opaque_ref) {
      if (_pendingBasePictures && !discard) pictureID = ++_nextPictureID;
      int64_t outputID = discard ? -1 : pictureID;
      memcpy(pkt->opaque_ref->data, &outputID, sizeof(outputID));
    }
    [_enhancementDecoder decodeAccessUnit:pkt->data size:pkt->size > 0 ? pkt->size : 0 pictureID:pictureID];
  }
  NSMutableArray<FFmpegVideoFrame *> *frames = [NSMutableArray array];
  int sendRet = [self sendVideoPacket:pkt];
  if (sendRet == AVERROR(EAGAIN)) {
    [self drainAvailableVideoFramesInto:frames];
    sendRet = [self sendVideoPacket:pkt];
  }
  if (sendRet < 0) {
    _consecutiveVideoDecodeErrors++;
    if (_consecutiveVideoDecodeErrors == 1 || _consecutiveVideoDecodeErrors % 30 == 0) {
      os_log_error(decoder_log(),
                   "avcodec_send_packet failed (err=%d, hw=%d, streak=%d)",
                   sendRet, _usingHardwareDecoder, _consecutiveVideoDecodeErrors);
    }
    [self recoverVideoDecoderIfNeeded];
    FFmpegVideoFrame *ready;
    while ((ready = [self takePairedPictureDraining:NO])) [frames addObject:ready];
    return frames.count > 0 ? frames : nil;
  }

  [self drainAvailableVideoFramesInto:frames];
  if (frames.count == 0 && _consecutiveVideoDecodeErrors >= 16) {
    [self recoverVideoDecoderIfNeeded];
  }

  FFmpegVideoFrame *ready;
  while ((ready = [self takePairedPictureDraining:NO])) [frames addObject:ready];
  return frames.count > 0 ? frames : nil;
}

- (void)recoverVideoDecoderIfNeeded {
  if (_consecutiveVideoDecodeErrors < 16 || !_usingHardwareDecoder || _pendingBasePictures ||
      !_codecContext || !_codecContext->codec) {
    return;
  }

  const AVCodec *codec = _codecContext->codec;
  AVCodecContext *next = avcodec_alloc_context3(codec);
  if (!next) {
    return;
  }

  next->width = _codecContext->width;
  next->height = _codecContext->height;
  next->pix_fmt = _codecContext->pix_fmt;
  next->color_primaries = _codecContext->color_primaries;
  next->color_trc = _codecContext->color_trc;
  next->colorspace = _codecContext->colorspace;
  next->color_range = _codecContext->color_range;
  next->pkt_timebase = _codecContext->pkt_timebase;
  next->time_base = _codecContext->time_base;
  next->flags = _codecContext->flags;
  next->thread_count = 0;
  next->thread_type = FF_THREAD_FRAME | FF_THREAD_SLICE;

  if (_codecContext->extradata && _codecContext->extradata_size > 0) {
    next->extradata = (uint8_t *)av_mallocz(
        (size_t)_codecContext->extradata_size + AV_INPUT_BUFFER_PADDING_SIZE);
    if (!next->extradata) {
      avcodec_free_context(&next);
      return;
    }
    memcpy(next->extradata, _codecContext->extradata, _codecContext->extradata_size);
    next->extradata_size = _codecContext->extradata_size;
  }

  [self configureSoftwareDecoder:next];
  if (!_dav1d && avcodec_open2(next, codec, NULL) < 0) {
    avcodec_free_context(&next);
    return;
  }

  avcodec_free_context(&_codecContext);
  if (_hwDeviceCtx) {
    av_buffer_unref(&_hwDeviceCtx);
    _hwDeviceCtx = NULL;
  }
  _codecContext = next;
  _usingHardwareDecoder = NO;
  _consecutiveVideoDecodeErrors = 0;
  _videoInfo.isHardwareAccelerated = NO;
  _videoInfo.decoderName = [NSString stringWithFormat:@"%s", codec->name];
  _videoInfo.decoderDescription = @"Software Decoding (CPU fallback)";
  os_log_error(decoder_log(),
               "Fell back to software decoding for %s after repeated VideoToolbox errors",
               codec->name);
}

/// How many base pictures wait behind one whose enhancement picture is still being decoded.
static constexpr NSUInteger kMaximumPendingBasePictures = 8;

- (nullable FFmpegVideoFrame *)takePairedPictureDraining:(BOOL)draining {
  FFmpegVideoFrame *base = _pendingBasePictures.firstObject;
  if (!base) return nil;
  CVPixelBufferRef pixels = NULL;
  const DolbyVisionEnhancementPictureStatus status = _enhancementDecoder
      ? [_enhancementDecoder takePictureForBasePicture:base.pictureID pixelBuffer:&pixels]
      : DolbyVisionEnhancementPictureUnavailable;
  if (base.enhancementMetadata) {
    if (status == DolbyVisionEnhancementPicturePending && !draining &&
        _pendingBasePictures.count <= kMaximumPendingBasePictures) return nil;
    if (pixels) {
      base.enhancementPixelBuffer = pixels;
    } else {
      // No residual: RPU keeps source mapping so base still presents as Dolby Vision.
      base.enhancementMetadata = nil;
      base.enhancementRPU = nil;
    }
  } else if (pixels) {
    CVPixelBufferRelease(pixels);
  }
  [_pendingBasePictures removeObjectAtIndex:0];
  return base;
}

- (nullable FFmpegAudioFrame *)decodeAudioPacket:(AVPacket *)pkt {
  NSArray<FFmpegAudioFrame *> *frames =
      [self decodeAudioPacketWithAllFramesAV:pkt];
  return frames.firstObject;
}

- (nullable NSArray<FFmpegAudioFrame *> *)decodeAudioPacketWithAllFrames:
    (FFmpegDemuxerPacket *)packetData {
  if (!packetData || !packetData.isAudio || !_audioCodecContext) {
    return nil;
  }

  AVPacket *pkt = [self createAVPacketFromPacket:packetData];
  if (!pkt)
    return nil;

  NSArray<FFmpegAudioFrame *> *frames =
      [self decodeAudioPacketWithAllFramesAV:pkt];
  av_packet_free(&pkt);
  return frames;
}

- (nullable NSArray<FFmpegAudioFrame *> *)decodeAudioPackets:
    (NSArray<FFmpegDemuxerPacket *> *)packets {
  if (packets.count == 0 || !_audioCodecContext || !_packet) {
    return nil;
  }

  NSMutableArray<FFmpegAudioFrame *> *allFrames = [NSMutableArray array];
  for (FFmpegDemuxerPacket *packetData in packets) {
    if (!packetData.isAudio) {
      continue;
    }
    if (![packetData copyToAVPacket:_packet]) {
      continue;
    }
    NSArray<FFmpegAudioFrame *> *decoded =
        [self decodeAudioPacketWithAllFramesAV:_packet];
    av_packet_unref(_packet);
    if (decoded.count > 0) {
      [allFrames addObjectsFromArray:decoded];
    }
  }

  return allFrames.count > 0 ? allFrames : nil;
}

- (nullable NSArray<FFmpegAudioFrame *> *)decodeAudioPacketWithAllFramesAV:
    (AVPacket *)pkt {
  // libavcodec applies Dolby compression unless told otherwise; the decoder reads this per frame.
  if (_audioCodecContext->codec_id == AV_CODEC_ID_AC3 || _audioCodecContext->codec_id == AV_CODEC_ID_EAC3)
    av_opt_set_double(_audioCodecContext->priv_data, "drc_scale", _reducesLoudSounds ? 1.0 : 0.0, 0);
  if (avcodec_send_packet(_audioCodecContext, pkt) < 0) {
    return nil;
  }

  NSMutableArray<FFmpegAudioFrame *> *frames = [NSMutableArray array];

  while (true) {
    int ret = avcodec_receive_frame(_audioCodecContext, _audioFrame);
    if (ret == AVERROR(EAGAIN) || ret == AVERROR_EOF) {
      break;
    }
    if (ret < 0) {
      break;
    }

    AVAudioPCMBuffer *pcmBuffer = [self convertAudioFrame:_audioFrame];
    if (!pcmBuffer) {
      continue;
    }

    double pts = 0.0;
    bool hasPTS = false;
    int64_t ts = _audioFrame->pts;
    if (ts == AV_NOPTS_VALUE) {
      ts = _audioFrame->best_effort_timestamp;
    }
    if (ts != AV_NOPTS_VALUE && _audioTimeBaseDen > 0) {
      pts = (double)ts * (double)_audioTimeBaseNum / (double)_audioTimeBaseDen;
      hasPTS = true;
    } else if (_audioNextPTS >= 0.0) {
      pts = _audioNextPTS;
    }

    double duration = 0.0;
    if (pcmBuffer.frameLength > 0) {
      duration =
          (double)pcmBuffer.frameLength / (double)pcmBuffer.format.sampleRate;
    }

    if (_audioNextPTS >= 0.0 && hasPTS) {
      if (fabs(pts - _audioNextPTS) < 0.015) {
        // Keep sample-accurate continuity instead of MKV 1 ms quantization jitter.
        pts = _audioNextPTS;
      } else if (pts < _audioNextPTS - 0.000001) {
        // Enforce monotonic audio PTS for system renderer stability.
        pts = _audioNextPTS;
      }
    }
    _audioNextPTS = pts + duration;

    FFmpegAudioFrame *audioFrame = [[FFmpegAudioFrame alloc] init];
    audioFrame.pcmBuffer = pcmBuffer;
    audioFrame.presentationTime = pts;

    [frames addObject:audioFrame];
  }

  return frames.count > 0 ? frames : nil;
}

- (nullable FFmpegSubtitleFrame *)decodeSubtitlePacketAV:(AVPacket *)pkt {
  if (!_subtitleCodecContext)
    return nil;

  int gotSubtitle = 0;
  AVSubtitle subtitle;
  int ret = avcodec_decode_subtitle2(_subtitleCodecContext, &subtitle,
                                     &gotSubtitle, pkt);

  if (ret < 0 || !gotSubtitle) {
    return nil;
  }

  FFmpegSubtitleFrame *frame = [[FFmpegSubtitleFrame alloc] init];
  double pts = 0.0;
  if (subtitle.pts != AV_NOPTS_VALUE) {
    pts = (double)subtitle.pts / AV_TIME_BASE;
  } else if (pkt->pts != AV_NOPTS_VALUE && _subtitleTimeBaseDen > 0) {
    pts = (double)pkt->pts * (double)_subtitleTimeBaseNum /
          (double)_subtitleTimeBaseDen;
  }

  double startTime = pts + (double)subtitle.start_display_time / 1000.0;
  double endTime = pts + (double)subtitle.end_display_time / 1000.0;

  if (subtitle.end_display_time <= subtitle.start_display_time) {
    if (pkt->duration > 0 && _subtitleTimeBaseDen > 0) {
      double pktDuration = (double)pkt->duration *
                           (double)_subtitleTimeBaseNum /
                           (double)_subtitleTimeBaseDen;
      endTime = startTime + pktDuration;
    } else {
      endTime = startTime + 3.0;
    }
  }

  frame.startTime = startTime;
  frame.endTime = endTime;

  if (subtitle.num_rects > 0) {
    NSMutableString *fullText = [NSMutableString string];
    NSMutableArray *bitmaps = [NSMutableArray array];
    BOOL hasASS = NO;

    for (unsigned int i = 0; i < subtitle.num_rects; i++) {
      AVSubtitleRect *rect = subtitle.rects[i];

      if (rect->type == SUBTITLE_TEXT) {
        if (!hasASS && rect->text) {
          NSString *textStr = [NSString stringWithUTF8String:rect->text];
          if (textStr) {
            [fullText appendString:textStr];
          }
        }
      } else if (rect->type == SUBTITLE_ASS) {
        if (rect->ass) {
          NSString *assStr = [NSString stringWithUTF8String:rect->ass];
          if (assStr) {
            if (!hasASS) {
              [fullText setString:@""];
            }
            [fullText appendString:assStr];
          }
          frame.isASS = YES;
          hasASS = YES;
        }
      } else if (rect->type == SUBTITLE_BITMAP) {
        int w = rect->w;
        int h = rect->h;
        uint8_t *srcData = rect->data[0];
        int srcLinesize = rect->linesize[0];
        uint32_t *palette =
            (uint32_t *)rect->data[1]; // AVPacket palettes live in data[1].

        if (w > 0 && h > 0 && w <= 16384 && h <= 16384 &&
            rect->nb_colors > 0 && palette && srcData && srcLinesize >= w) {
          size_t dataSize = (size_t)w * (size_t)h * 4;
          uint8_t *rgbaData = (uint8_t *)malloc(dataSize);

          if (rgbaData) {
            for (int y = 0; y < h; y++) {
              for (int x = 0; x < w; x++) {
                uint8_t colorIndex = srcData[(size_t)y * (size_t)srcLinesize + (size_t)x];
                // Copy palette color as-is (AABBGGRR).
                uint32_t color = (colorIndex < rect->nb_colors) ? palette[colorIndex] : 0;
                uint32_t *dstPixel =
                    (uint32_t *)(rgbaData + ((size_t)y * (size_t)w + (size_t)x) * 4);
                *dstPixel = color;
              }
            }

            if (rgbaData) {
              NSData *bitmapData = [NSData dataWithBytesNoCopy:rgbaData
                                                        length:dataSize
                                                  freeWhenDone:YES];

              double refWidth = 0;
              double refHeight = 0;

              if (_subtitleCodecContext && _subtitleCodecContext->width > 0 &&
                  _subtitleCodecContext->height > 0) {
                refWidth = (double)_subtitleCodecContext->width;
                refHeight = (double)_subtitleCodecContext->height;
              } else if (_codecContext && _codecContext->width > 0 &&
                         _codecContext->height > 0) {
                refWidth = (double)_codecContext->width;
                refHeight = (double)_codecContext->height;
              } else {
                refWidth = _videoInfo.width;
                refHeight = _videoInfo.height;
              }

              double normX = 0, normY = 0, normW = 0, normH = 0;
              if (refWidth > 0 && refHeight > 0) {
                normX = (double)rect->x / refWidth;
                normY = (double)rect->y / refHeight;
                normW = (double)w / refWidth;
                normH = (double)h / refHeight;
              }

              FFmpegSubtitleBitmap *bitmap =
                  [[FFmpegSubtitleBitmap alloc] init];
              bitmap.data = bitmapData;
              bitmap.width = w;
              bitmap.height = h;
              bitmap.normalizedX = normX;
              bitmap.normalizedY = normY;
              bitmap.normalizedWidth = normW;
              bitmap.normalizedHeight = normH;

              [bitmaps addObject:bitmap];
            }
          }
        }
      }
    }

    if (bitmaps.count > 0) {
      frame.bitmaps = bitmaps;
    } else if (fullText.length > 0) {
      frame.text = fullText;
    }
  }

  avsubtitle_free(&subtitle);
  return frame;
}

#pragma mark - Decoder Flushing & Draining

- (void)flushMediaDecoder {
  if (_vtSession) {
    VTDecompressionSessionWaitForAsynchronousFrames(_vtSession);
    std::lock_guard<std::mutex> lock(_vtMutex);
    if (_vtOutputFrames.count > 1) {
      [_vtOutputFrames sortUsingComparator:^NSComparisonResult(
          FFmpegVideoFrame *a, FFmpegVideoFrame *b) {
        if (a.presentationTime < b.presentationTime) return NSOrderedAscending;
        if (a.presentationTime > b.presentationTime) return NSOrderedDescending;
        return NSOrderedSame;
      }];
    }
    return;
  }
  if (!_codecContext) {
    return;
  }
  [self sendVideoPacket:NULL];
}

- (nullable FFmpegVideoFrame *)drainVideoFrame {
  if (_vtSession && _pendingBasePictures) {
    NSArray<FFmpegVideoFrame *> *frames = [self drainVTOutputFramesKeepingReorderWindow:NO];
    if (frames) [_pendingBasePictures addObjectsFromArray:frames];
    return [self takePairedPictureDraining:YES];
  }
  if (_vtSession) {
    std::lock_guard<std::mutex> lock(_vtMutex);
    if (_vtOutputFrames.count == 0) {
      return nil;
    }
    FFmpegVideoFrame *frame = _vtOutputFrames.firstObject;
    [_vtOutputFrames removeObjectAtIndex:0];
    return frame;
  }
  if (!_codecContext) {
    return nil;
  }

  if (_pendingBasePictures) {
    while ([self receiveVideoFrame] >= 0) {
      FFmpegVideoFrame *frame = [self createVideoFrameFromDecodedFrame:[self decodedVideoPresentationTime]];
      if (frame) [_pendingBasePictures addObject:frame];
    }
    return [self takePairedPictureDraining:YES];
  }
  while ([self receiveVideoFrame] >= 0) {
    FFmpegVideoFrame *frame = [self createVideoFrameFromDecodedFrame:[self decodedVideoPresentationTime]];
    if (frame) return frame;
  }
  return nil;
}

- (double)decodedVideoPresentationTime {
  int64_t pts = _frame->pts == AV_NOPTS_VALUE ? _frame->best_effort_timestamp : _frame->pts;
  return pts != AV_NOPTS_VALUE && _videoTimeBaseDen > 0
      ? pts * av_q2d((AVRational){_videoTimeBaseNum, _videoTimeBaseDen})
      : 0.0;
}

- (void)flushAudioDecoder {
  if (!_audioCodecContext) {
    return;
  }
  avcodec_send_packet(_audioCodecContext, NULL);
}

- (nullable FFmpegAudioFrame *)drainAudioFrame {
  if (!_audioCodecContext) {
    return nil;
  }

  int ret = avcodec_receive_frame(_audioCodecContext, _audioFrame);

  if (ret == AVERROR_EOF) {
    return nil;
  }

  if (ret == AVERROR(EAGAIN) || ret < 0) {
    return nil;
  }

  AVAudioPCMBuffer *pcmBuffer = [self convertAudioFrame:_audioFrame];
  if (!pcmBuffer) {
    return nil;
  }

  double pts = 0.0;
  bool hasPTS = false;
  int64_t ts = _audioFrame->pts;
  if (ts == AV_NOPTS_VALUE) {
    ts = _audioFrame->best_effort_timestamp;
  }
  if (ts != AV_NOPTS_VALUE && _audioTimeBaseDen > 0) {
    pts = (double)ts * (double)_audioTimeBaseNum / (double)_audioTimeBaseDen;
    hasPTS = true;
  } else if (_audioNextPTS >= 0.0) {
    pts = _audioNextPTS;
  }

  double duration = 0.0;
  if (pcmBuffer.frameLength > 0) {
    duration =
        (double)pcmBuffer.frameLength / (double)pcmBuffer.format.sampleRate;
  }

  if (_audioNextPTS >= 0.0 && hasPTS) {
    if (fabs(pts - _audioNextPTS) < 0.015) {
      // Keep sample-accurate continuity instead of MKV 1 ms quantization jitter.
      pts = _audioNextPTS;
    } else if (pts < _audioNextPTS - 0.000001) {
      // Enforce monotonic audio PTS for system renderer stability.
      pts = _audioNextPTS;
    }
  }
  _audioNextPTS = pts + duration;

  FFmpegAudioFrame *audioFrame = [[FFmpegAudioFrame alloc] init];
  audioFrame.pcmBuffer = pcmBuffer;
  audioFrame.presentationTime = pts;
  return audioFrame;
}

- (void)flushCodecBuffers {
  [_enhancementDecoder reset];
  [_pendingBasePictures removeAllObjects];
  _lastProfile7RPU = nil;
  _borrowedProfile7RPUs = 0;
  _hasCarriedHDR10Plus = NO;
  [_vtRPUParser reset];
  _consecutiveVideoDecodeErrors = 0;
  if (_vtSession) {
    {
      std::lock_guard<std::mutex> lock(_vtMutex);
      _vtGeneration++;
    }
    VTDecompressionSessionWaitForAsynchronousFrames(_vtSession);
    {
      std::lock_guard<std::mutex> lock(_vtMutex);
      [_vtOutputFrames removeAllObjects];
      _vtInFlight = 0;
    }
    _vtH264ReferencesStale = _vtCodecID == AV_CODEC_ID_H264;
    _vtH264EntryTime = NAN;
    if (_vtCodecID == AV_CODEC_ID_MPEG2VIDEO) {
      _mpeg2HeaderState = MPEG2DefaultHeaderState(_mpeg2Sequence);
      _vtMPEG2NeedsSequencePrefix = YES;
    }
  }
  if (_dav1d) {
    [_dav1d flush];
  } else if (_codecContext) {
    avcodec_flush_buffers(_codecContext);
  }
  if (_audioCodecContext) {
    avcodec_flush_buffers(_audioCodecContext);
  }
  if (_subtitleCodecContext) {
    avcodec_flush_buffers(_subtitleCodecContext);
  }
  swr_free(&_swrContext);
  _audioNextPTS = -1.0;
}

static BOOL CopyTrackExtradata(AVCodecContext *context, NSData *data) {
  if (data.length == 0) {
    return YES;
  }
  if (data.length > INT_MAX - AV_INPUT_BUFFER_PADDING_SIZE) {
    return NO;
  }
  context->extradata = (uint8_t *)av_mallocz(data.length + AV_INPUT_BUFFER_PADDING_SIZE);
  if (!context->extradata) {
    return NO;
  }
  memcpy(context->extradata, data.bytes, data.length);
  context->extradata_size = (int)data.length;
  return YES;
}

- (nullable NSString *)subtitleHeader {
  if (!_subtitleCodecContext || !_subtitleCodecContext->subtitle_header ||
      _subtitleCodecContext->subtitle_header_size <= 0)
    return nil;
  return [[NSString alloc] initWithBytes:_subtitleCodecContext->subtitle_header
                                 length:_subtitleCodecContext->subtitle_header_size
                               encoding:NSUTF8StringEncoding];
}

- (BOOL)switchSubtitleStream:(NSDictionary<NSString *, id> *)config {
  const AVCodec *codec =
      avcodec_find_decoder((enum AVCodecID)[config[@"subtitleCodecId"] intValue]);
  if (!codec)
    return NO;

  AVCodecContext *next = avcodec_alloc_context3(codec);
  if (!next)
    return NO;

  AVRational timeBase = { [config[@"subtitleTimeBaseNum"] intValue],
                          [config[@"subtitleTimeBaseDen"] intValue] };
  next->pkt_timebase = timeBase;
  next->width = [config[@"subtitleWidth"] intValue];
  next->height = [config[@"subtitleHeight"] intValue];
  if (!CopyTrackExtradata(next, config[@"subtitleExtradata"]) ||
      avcodec_open2(next, codec, NULL) < 0) {
    avcodec_free_context(&next);
    return NO;
  }

  avcodec_free_context(&_subtitleCodecContext);
  _subtitleCodecContext = next;
  _subtitleTimeBaseNum = timeBase.num;
  _subtitleTimeBaseDen = timeBase.den;
  _subtitleStreamIndex = [config[@"subtitleStreamIndex"] intValue];
  return YES;
}

- (BOOL)switchAudioStream:(NSDictionary<NSString *, id> *)config {
  const AVCodec *codec =
      avcodec_find_decoder((enum AVCodecID)[config[@"audioCodecId"] intValue]);
  if (!codec)
    return NO;

  AVCodecContext *next = avcodec_alloc_context3(codec);
  if (!next)
    return NO;

  AVRational timeBase = { [config[@"audioTimeBaseNum"] intValue],
                          [config[@"audioTimeBaseDen"] intValue] };
  next->pkt_timebase = timeBase;
  next->sample_rate = [config[@"audioSampleRate"] intValue];
  av_channel_layout_default(&next->ch_layout, [config[@"audioChannels"] intValue]);
  if (!CopyTrackExtradata(next, config[@"audioExtradata"]) ||
      avcodec_open2(next, codec, NULL) < 0) {
    avcodec_free_context(&next);
    return NO;
  }

  avcodec_free_context(&_audioCodecContext);
  swr_free(&_swrContext);
  _cachedAudioFormat = nil;
  _audioNextPTS = -1.0;
  _audioCodecContext = next;
  _audioTimeBaseNum = timeBase.num;
  _audioTimeBaseDen = timeBase.den;
  _audioStreamIndex = config[@"audioStreamIndex"] ? [config[@"audioStreamIndex"] intValue] : 1;
  _videoInfo.audioCodecName = [NSString stringWithUTF8String:codec->name];
  _videoInfo.audioSampleRate = next->sample_rate;
  _videoInfo.audioChannels = next->ch_layout.nb_channels;
  return YES;
}

#pragma mark - Internal Frame Conversion & Processing

- (AVAudioPCMBuffer *)convertAudioFrame:(AVFrame *)frame {
  const int sampleRate =
      frame->sample_rate > 0 ? frame->sample_rate : kAudioSampleRateFallback;
  const int channels = frame->ch_layout.nb_channels > 0
                           ? frame->ch_layout.nb_channels
                           : kAudioChannelsFallback;
  const enum AVSampleFormat sampleFormat = (enum AVSampleFormat)frame->format;
  AVChannelLayout defaultLayout = {};
  const AVChannelLayout *layout = &frame->ch_layout;
  if (layout->order == AV_CHANNEL_ORDER_UNSPEC) {
    av_channel_layout_default(&defaultLayout, channels);
    layout = &defaultLayout;
  }

  if (!_swrContext || _swrSrcSampleRate != sampleRate ||
      _swrSrcFormat != sampleFormat ||
      av_channel_layout_compare(&_swrChannelLayout, layout) != 0) {
    swr_free(&_swrContext);
    av_channel_layout_uninit(&_swrChannelLayout);
    int ret = av_channel_layout_copy(&_swrChannelLayout, layout);
    if (ret >= 0) {
      ret = swr_alloc_set_opts2(&_swrContext, &_swrChannelLayout,
                               kAudioSampleFormat, sampleRate,
                               &_swrChannelLayout, sampleFormat, sampleRate,
                               0, NULL);
    }
    av_channel_layout_uninit(&defaultLayout);
    if (ret < 0 || swr_init(_swrContext) < 0) {
      swr_free(&_swrContext);
      return nil;
    }

    _swrSrcSampleRate = sampleRate;
    _swrSrcFormat = sampleFormat;
    AVAudioChannelLayout *channelLayout =
        CreateChannelLayoutFromFFmpeg(&_swrChannelLayout, channels);
    if (!channelLayout && channels > 2) {
      channelLayout = [[AVAudioChannelLayout alloc]
          initWithLayoutTag:kAudioChannelLayoutTag_DiscreteInOrder | channels];
    }
    if (channelLayout) {
      _cachedAudioFormat = [[AVAudioFormat alloc]
          initWithCommonFormat:AVAudioPCMFormatFloat32
                    sampleRate:sampleRate
                   interleaved:NO
                 channelLayout:channelLayout];
    } else {
      _cachedAudioFormat = [[AVAudioFormat alloc]
          initWithCommonFormat:AVAudioPCMFormatFloat32
                    sampleRate:sampleRate
                      channels:channels
                   interleaved:NO];
    }
  } else {
    av_channel_layout_uninit(&defaultLayout);
  }

  int capacity = swr_get_out_samples(_swrContext, frame->nb_samples);
  if (!_cachedAudioFormat || capacity <= 0 || !frame->extended_data) {
    return nil;
  }

  AVAudioPCMBuffer *buffer =
      [[AVAudioPCMBuffer alloc] initWithPCMFormat:_cachedAudioFormat
                                    frameCapacity:capacity];
  if (!buffer.floatChannelData) {
    return nil;
  }

  int samples = swr_convert(_swrContext, (uint8_t **)buffer.floatChannelData,
                            capacity, (const uint8_t **)frame->extended_data,
                            frame->nb_samples);
  if (samples <= 0) {
    return nil;
  }

  buffer.frameLength = samples;
  return buffer;
}

- (CVPixelBufferRef)extractPixelBufferFromHardwareFrame:(AVFrame *)frame {
  // VideoToolbox stores the CVPixelBuffer in frame->data[3]
  CVPixelBufferRef pixelBuffer = (CVPixelBufferRef)frame->data[3];

  if (pixelBuffer) {
    // Retain since we're giving ownership to the caller
    CVPixelBufferRetain(pixelBuffer);
    return pixelBuffer;
  }

  return NULL;
}

+ (void)prepareSoftwareDecodingWaiting:(BOOL)wait {
  if (wait) [AV1Grain waitUntilPrepared];
  else [AV1Grain prepare];
}

- (SoftwareDecodeStatistics *)softwareStatistics {
  return _softwareStatistics;
}

- (CVPixelBufferRef)convertFrameToPixelBuffer:(AVFrame *)frame {
  if (CVPixelBufferRef grained = [_dav1d takeMetalPicture]) return grained;
  if (CVPixelBufferRef direct = [_softwarePool copyPicture:frame]) return direct;
  SoftwareFallbackReason reason;
  if (!_softwarePool || !_directSoftwarePictures) reason = SoftwareFallbackReasonDisabled;
  else if (!_dav1d && !_softwarePool.installed) reason = SoftwareFallbackReasonNoDirectRendering;
  else reason = [_softwarePool fallbackReasonForFrame:frame];
  [_softwareStatistics recordFallback:reason];
  CVPixelBufferRef converted = [_pixelFormatConverter convertFrame:frame];
  if (converted) {
    IOSurfaceRef io = CVPixelBufferGetIOSurface(converted);
    [_softwareStatistics addConvertedBytes:io ? (int64_t)IOSurfaceGetAllocSize(io)
                                              : (int64_t)CVPixelBufferGetDataSize(converted)];
  }
  return converted;
}

#pragma mark - Seeking

// FFmpeg resolves reference RPUs against the current decoder's mapping state.
static DolbyVisionResidual Profile7Residual(const AVDOVIMetadata *metadata) {
  if (!metadata) return DolbyVisionResidualUnknown;
  const AVDOVIRpuDataHeader *header = av_dovi_get_header(metadata);
  const AVDOVIDataMapping *mapping = av_dovi_get_mapping(metadata);
  if (header->disable_residual_flag) return DolbyVisionResidualDisabled;
  if (header->coef_log2_denom > 23 || mapping->nlq_method_idc != AV_DOVI_NLQ_LINEAR_DZ)
    return DolbyVisionResidualUnknown;
  const uint64_t unity = uint64_t{1} << header->coef_log2_denom;
  for (const AVDOVINLQParams &component : mapping->nlq) {
    if (component.nlq_offset != 0 || component.vdr_in_max != unity ||
        component.linear_deadzone_slope != 0 || component.linear_deadzone_threshold != 0)
      return DolbyVisionResidualFull;
  }
  return DolbyVisionResidualMinimal;
}

// Infer single-layer profiles from FFmpeg-parsed RPU; P8 needs known base-layer signal (PQ vs HLG/SDR).
static int InBandDolbyVisionProfile(const AVDOVIMetadata *metadata) {
  const AVDOVIRpuDataHeader *header = av_dovi_get_header(metadata);
  if (header->vdr_rpu_profile == 0 && header->bl_video_full_range_flag &&
      header->disable_residual_flag)
    return 5;
  if (header->vdr_rpu_profile == 1 &&
      !(header->el_spatial_resampling_filter_flag && !header->disable_residual_flag))
    return 8;
  return 0;
}

static constexpr int kMinimalLayerPicturesBeforeStopping = 30;
/// Pictures that may reuse previous RPU when theirs is missing/unreadable.
static constexpr int kBorrowedRPUPictures = 3;

/// Sets up P7 enhancement presentation unless base-only is chosen, MEL compatibility or HDR10+.
- (void)configureProfile7WithConfig:(NSDictionary<NSString *, id> *)config {
  _usesMELCompatibility = [config[@"usesMELCompatibility"] boolValue];
  _preferHDR10Plus = [config[@"preferHDR10Plus"] boolValue];
  if (_videoCodecID != AV_CODEC_ID_HEVC || [config[@"doviProfile"] intValue] != 7 ||
      [config[@"usesBaseLayer"] boolValue] || _usesMELCompatibility || _preferHDR10Plus) return;
  _enhancementExtradata = [config[@"enhancementExtradata"] copy];
  _enhancementDecoder = [self makeEnhancementDecoder];
  _pendingBasePictures = [NSMutableArray array];
}

- (nullable DolbyVisionEnhancementDecoder *)makeEnhancementDecoder {
  return [[DolbyVisionEnhancementDecoder alloc] initWithBaseExtraData:_videoExtradata
                                                 enhancementExtraData:_enhancementExtradata];
}

/// `metadata` is the same RPU resolved by FFmpeg's decoder or `DolbyVisionRPUParser`.
- (void)attachProfile7RPU:(NSData *)payload
                 metadata:(const AVDOVIMetadata *)metadata
                  toFrame:(FFmpegVideoFrame *)videoFrame {
  const DolbyVisionResidual residual = Profile7Residual(metadata);
  videoFrame.dolbyVisionRPU = ConvertProfile7RPUToProfile81(payload, metadata);
  if (residual == DolbyVisionResidualFull && _pendingBasePictures &&
      (videoFrame.dolbyVisionRPU || Profile7RPUHasResolvedMapping(payload, metadata))) {
    videoFrame.enhancementMetadata = metadata ? [FFmpegDoViMetadata enhancementMetadataFromDoVi:metadata] : nil;
    if (videoFrame.enhancementMetadata)
      videoFrame.enhancementRPU = ConvertProfile7RPUToComposedProfile81(payload, metadata);
  }
  if (residual == DolbyVisionResidualFull || residual == DolbyVisionResidualMinimal) {
    videoFrame.dolbyVisionFEL = @(residual == DolbyVisionResidualFull);
    [self classifyEnhancementLayer:residual];
  }
}

- (void)borrowProfile7RPUForFrame:(FFmpegVideoFrame *)videoFrame {
  if (videoFrame.dolbyVisionRPU) {
    _lastProfile7RPU = videoFrame.dolbyVisionRPU;
    _borrowedProfile7RPUs = 0;
  } else if (_lastProfile7RPU && _borrowedProfile7RPUs < kBorrowedRPUPictures) {
    // A missing or unreadable RPU. Display metadata holds across neighbouring pictures.
    videoFrame.dolbyVisionRPU = _lastProfile7RPU;
    ++_borrowedProfile7RPUs;
  }
}

/// A MEL has no residual; stop after neutral residual parameters, any full residual makes FEL.
- (void)classifyEnhancementLayer:(DolbyVisionResidual)residual {
  if (!_pendingBasePictures || _enhancementLayerKind == DolbyVisionResidualFull) return;
  if (residual == DolbyVisionResidualFull) {
    _enhancementLayerKind = DolbyVisionResidualFull;
    if (!_enhancementDecoder) {
      // The EL restarts at its next IRAP picture. Until then the base layer is presented.
      _enhancementDecoder = [self makeEnhancementDecoder];
    }
  } else if (_enhancementLayerKind == DolbyVisionResidualUnknown &&
             ++_minimalLayerPictures >= kMinimalLayerPicturesBeforeStopping) {
    _enhancementLayerKind = DolbyVisionResidualMinimal;
    _enhancementDecoder = nil;
  }
}

- (nullable FFmpegVideoFrame *)createVideoFrameFromDecodedFrame:(double)pts {
  // VT discard flags: keep original packet identity so reordered output checks its own clip.
  int64_t pictureID = 0;
  if (_frame->opaque_ref && _frame->opaque_ref->size == sizeof(pictureID))
    memcpy(&pictureID, _frame->opaque_ref->data, sizeof(pictureID));
  if (pictureID < 0)
    return nil;

  CVPixelBufferRef pixelBuffer = NULL;
  _lastFrameWasVideoToolbox = _usingHardwareDecoder && _frame->format == _hwPixelFormat;
  if (_lastFrameWasVideoToolbox) {
    pixelBuffer = [self extractPixelBufferFromHardwareFrame:_frame];
  } else {
    pixelBuffer = [self convertFrameToPixelBuffer:_frame];
  }

  if (!pixelBuffer) {
    return nil;
  }

  if (_frame->format != _hwPixelFormat) {
    CFStringRef location = chromaLocationAttachment(_frame->chroma_location);
    if (location) {
      CVBufferSetAttachment(pixelBuffer, kCVImageBufferChromaLocationTopFieldKey, location,
                            kCVAttachmentMode_ShouldPropagate);
      CVBufferSetAttachment(pixelBuffer, kCVImageBufferChromaLocationBottomFieldKey, location,
                            kCVAttachmentMode_ShouldPropagate);
    }
  }
  [MCVideoColorTags applyToPixelBuffer:pixelBuffer
                            primaries:_frame->color_primaries
                             transfer:_frame->color_trc
                               matrix:_frame->colorspace];

  FFmpegVideoFrame *videoFrame = [[FFmpegVideoFrame alloc] init];
  videoFrame.pixelBuffer = pixelBuffer;
  videoFrame.presentationTime = pts;
  videoFrame.pictureID = pictureID;
  if (_frame->duration > 0 && _videoTimeBaseNum > 0 && _videoTimeBaseDen > 0) {
    videoFrame.sourceDuration =
        _frame->duration * av_q2d((AVRational){_videoTimeBaseNum, _videoTimeBaseDen});
  }
  videoFrame.interlaced = (_frame->flags & AV_FRAME_FLAG_INTERLACED) != 0;
  videoFrame.topFieldFirst = (_frame->flags & AV_FRAME_FLAG_TOP_FIELD_FIRST) != 0;
  videoFrame.repeatsFirstField = _frame->repeat_pict > 0;
  // Some VideoToolbox paths report field order on the returned image buffer.
  if (_usingHardwareDecoder && _frame->format == _hwPixelFormat) {
    NSNumber *fieldCount = CFBridgingRelease(
        CVBufferCopyAttachment(pixelBuffer, kCVImageBufferFieldCountKey, NULL));
    if ([fieldCount isKindOfClass:NSNumber.class] && fieldCount.intValue == 2) {
      NSString *detail = CFBridgingRelease(
          CVBufferCopyAttachment(pixelBuffer, kCVImageBufferFieldDetailKey, NULL));
      if ([detail isEqual:(__bridge NSString *)kCVImageBufferFieldDetailTemporalTopFirst] ||
          [detail isEqual:(__bridge NSString *)kCVImageBufferFieldDetailSpatialFirstLineEarly]) {
        videoFrame.topFieldFirst = YES;
      } else if ([detail isEqual:(__bridge NSString *)kCVImageBufferFieldDetailTemporalBottomFirst] ||
                 [detail isEqual:(__bridge NSString *)kCVImageBufferFieldDetailSpatialFirstLineLate]) {
        videoFrame.topFieldFirst = NO;
      } else if (!videoFrame.interlaced) {
        videoFrame.topFieldFirst = YES;
      }
      videoFrame.interlaced = YES;
    }
  }
  const AVFrameSideData *doviMeta = av_frame_get_side_data(_frame, AV_FRAME_DATA_DOVI_METADATA);
  const AVDOVIMetadata *metadata = doviMeta && doviMeta->size >= sizeof(AVDOVIMetadata)
      ? reinterpret_cast<const AVDOVIMetadata *>(doviMeta->data) : nullptr;
  const AVFrameSideData *rpu = av_frame_get_side_data(_frame, AV_FRAME_DATA_DOVI_RPU_BUFFER);
  const BOOL hasRPU = rpu && rpu->size > 0 && rpu->data[0] == 0x19;
  videoFrame.doviProfile = _videoInfo.doviProfile;
  if (videoFrame.doviProfile == 0 && _codecContext->codec_id == AV_CODEC_ID_HEVC && metadata && hasRPU) {
    videoFrame.doviProfile = InBandDolbyVisionProfile(metadata);
    if (videoFrame.doviProfile == 8 && _frame->color_primaries == AVCOL_PRI_BT2020 &&
        (_frame->colorspace == AVCOL_SPC_BT2020_NCL || _frame->colorspace == AVCOL_SPC_BT2020_CL)) {
      if (_frame->color_trc == AVCOL_TRC_SMPTE2084)
        videoFrame.inferredDolbyVisionCompatibilityID = 1;
      else if (_frame->color_trc == AVCOL_TRC_ARIB_STD_B67)
        videoFrame.inferredDolbyVisionCompatibilityID = 4;
    }
  }
  if (videoFrame.doviProfile > 0) {
    if (videoFrame.doviProfile == 5)
      videoFrame.doviMetadata = [FFmpegDoViMetadata metadataFromFrame:_frame];
    if (metadata) {
      for (int i = 0; i < metadata->num_ext_blocks; ++i) {
        const AVDOVIDmData *block = av_dovi_get_ext(metadata, i);
        if (block && block->level == 5) {
          videoFrame.activeAreaLeft = block->l5.left_offset;
          videoFrame.activeAreaRight = block->l5.right_offset;
          videoFrame.activeAreaTop = block->l5.top_offset;
          videoFrame.activeAreaBottom = block->l5.bottom_offset;
          break;
        }
      }
    }
    if (rpu && rpu->size > 0 && (_videoInfo.doviProfile > 0 || hasRPU)) {
      NSData *payload = [NSData dataWithBytes:rpu->data length:rpu->size];
      videoFrame.originalDolbyVisionRPU = payload;
      if (videoFrame.doviProfile == 7) {
        [self attachProfile7RPU:payload metadata:metadata toFrame:videoFrame];
      } else {
        videoFrame.dolbyVisionRPU = payload;
      }
    }
    if (_videoInfo.doviProfile == 7) [self borrowProfile7RPUForFrame:videoFrame];
  }
  if (_frame->color_trc == AVCOL_TRC_SMPTE2084) {
    const AVFrameSideData *hdrPlusSide =
        av_frame_get_side_data(_frame, AV_FRAME_DATA_DYNAMIC_HDR_PLUS);
    double peakNits = 0, avgNits = 0;
    if (hdrPlusSide && hdrPlusSide->size >= sizeof(AVDynamicHDRPlus) &&
        FFmpegHDR10PlusNits(reinterpret_cast<const AVDynamicHDRPlus *>(hdrPlusSide->data),
                            &peakNits, &avgNits)) {
      videoFrame.isHDR10Plus = YES;
      videoFrame.hdr10PlusPeakNits = static_cast<float>(peakNits);
      if (videoFrame.doviProfile == 0 || _preferHDR10Plus) {
        NSData *synthesized = SynthesizeProfile81RPUFromHDR10Plus(
            0, nitsToPQ12(peakNits), nitsToPQ12(avgNits));
        if (synthesized) {
          videoFrame.doviProfile = 8;
          videoFrame.inferredDolbyVisionCompatibilityID = 1;
          videoFrame.dolbyVisionRPU = synthesized;
        }
      }
    }
  }

  AVFrameSideData *sd =
      av_frame_get_side_data(_frame, AV_FRAME_DATA_AMBIENT_VIEWING_ENVIRONMENT);
  NSData *ambientData = sd && sd->size >= sizeof(AVAmbientViewingEnvironment)
      ? [NSData dataWithBytes:sd->data length:sd->size]
      : _streamAmbientViewingEnvironment;
  if (ambientData.length >= sizeof(AVAmbientViewingEnvironment)) {
    videoFrame.ambientLightMetadata = ambientData;
    const AVAmbientViewingEnvironment *ambient =
        (const AVAmbientViewingEnvironment *)ambientData.bytes;
    if (ambient->ambient_illuminance.den > 0 && ambient->ambient_light_x.den > 0 &&
        ambient->ambient_light_y.den > 0 &&
        !CVBufferHasAttachment(pixelBuffer, kCVImageBufferAmbientViewingEnvironmentKey)) {
      uint32_t illuminance = CFSwapInt32HostToBig(
          (uint32_t)llround(av_q2d(ambient->ambient_illuminance) * 10000));
      uint16_t x = CFSwapInt16HostToBig(
          (uint16_t)llround(av_q2d(ambient->ambient_light_x) * 50000));
      uint16_t y = CFSwapInt16HostToBig(
          (uint16_t)llround(av_q2d(ambient->ambient_light_y) * 50000));
      NSMutableData *attachment = [NSMutableData dataWithBytes:&illuminance
                                                         length:sizeof(illuminance)];
      [attachment appendBytes:&x length:sizeof(x)];
      [attachment appendBytes:&y length:sizeof(y)];
      CVBufferSetAttachment(pixelBuffer, kCVImageBufferAmbientViewingEnvironmentKey,
                            (__bridge CFDataRef)attachment, kCVAttachmentMode_ShouldPropagate);
    }
  }

  return videoFrame;
}

#pragma mark - Cleanup

- (void)close {
  // dealloc also calls close.
  if (_isClosed) {
    return;
  }
  _isClosed = YES;
  _consecutiveVideoDecodeErrors = 0;
  _enhancementDecoder = nil;
  [_pendingBasePictures removeAllObjects];

  if (_vtSession) {
    {
      std::lock_guard<std::mutex> lock(_vtMutex);
      _vtGeneration++;
    }
    VTDecompressionSessionInvalidate(_vtSession);
    CFRelease(_vtSession);
    _vtSession = NULL;
  }
  if (_vtFormatDesc) {
    CFRelease(_vtFormatDesc);
    _vtFormatDesc = NULL;
  }
  {
    std::lock_guard<std::mutex> lock(_vtMutex);
    [_vtOutputFrames removeAllObjects];
    _vtInFlight = 0;
  }

  if (_swrContext) {
    swr_free(&_swrContext);
    _swrContext = NULL;
  }

  if (_frame) {
    av_frame_free(&_frame);
    _frame = NULL;
  }

  if (_swFrame) {
    av_frame_free(&_swFrame);
    _swFrame = NULL;
  }

  if (_audioFrame) {
    av_frame_free(&_audioFrame);
    _audioFrame = NULL;
  }

  av_channel_layout_uninit(&_swrChannelLayout);

  if (_packet) {
    av_packet_free(&_packet);
    _packet = NULL;
  }

  _dav1d = nil;
  if (_codecContext) {
    avcodec_free_context(&_codecContext);
    _codecContext = NULL;
  }
  _softwarePool = nil;

  if (_audioCodecContext) {
    avcodec_free_context(&_audioCodecContext);
    _audioCodecContext = NULL;
  }

  if (_subtitleCodecContext) {
    avcodec_free_context(&_subtitleCodecContext);
    _subtitleCodecContext = NULL;
  }

  if (_hwDeviceCtx) {
    av_buffer_unref(&_hwDeviceCtx);
    _hwDeviceCtx = NULL;
  }

  [_pixelFormatConverter cleanup];
  _pixelFormatConverter = nil;
  _cachedAudioFormat = nil;

  _usingHardwareDecoder = NO;
}
@end
