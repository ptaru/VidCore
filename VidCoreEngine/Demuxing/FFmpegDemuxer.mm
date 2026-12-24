// Avoid AVMediaType collision between AVFoundation and FFmpeg.
#define AVMediaType FFmpegAVMediaType
#include <vector>
#import "FFmpegBridge.h"
#undef AVMediaType

extern "C" {
#include <libavutil/time.h>
#include <libavutil/intreadwrite.h>
}

#import "FFmpegDemuxer.h"
#import "BluRayISO.h"
#import "HDR10PlusLuminance.h"
#import "DVDVideo.h"
#import "DiscTitleDescriptor.h"
#import "DolbyVisionLayerMuxer.h"
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <deque>
#import <memory>
#import <stdatomic.h>
#import <time.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

#pragma mark - Data Structure Implementations

@implementation FFmpegFontAttachment
- (instancetype)initWithFilename:(NSString *)filename data:(NSData *)data {
  self = [super init];
  if (self) {
    _filename = [filename copy];
    _data = [data copy];
  }
  return self;
}
@end

@implementation FFmpegVideoTrackInfo
@end

@implementation FFmpegChapterInfo
@end

@implementation FFmpegDemuxerVideoInfo

- (BOOL)isHDR {
  // AVCOL_TRC_SMPTE2084 (16, PQ/HDR10), AVCOL_TRC_ARIB_STD_B67 (18, HLG).
  return _colorTransfer == 16 || _colorTransfer == 18;
}

@end

@implementation FFmpegAudioTrackInfo
- (instancetype)init {
  if ((self = [super init])) {
    _probedAACProfile = -1;
  }
  return self;
}
@end

@implementation FFmpegSubtitleTrackInfo
@end

struct DiscClipRange {
  int64_t startUS;
  int64_t endUS;
  int64_t prerollUS;
};

static BOOL readDiscClipRange(const AVPacket *packet, DiscClipRange *range) {
  size_t size = 0;
  const uint8_t *data = av_packet_get_side_data(packet, AV_PKT_DATA_STRINGS_METADATA, &size);
  if (!data)
    return NO;
  AVDictionary *metadata = NULL;
  av_packet_unpack_dictionary(data, size, &metadata);
  const AVDictionaryEntry *startEntry = av_dict_get(metadata, "player.clip_start", NULL, 0);
  const AVDictionaryEntry *durationEntry = av_dict_get(metadata, "player.clip_duration", NULL, 0);
  const AVDictionaryEntry *prerollEntry = av_dict_get(metadata, "player.clip_preroll", NULL, 0);
  if (!startEntry || !durationEntry || !prerollEntry) {
    av_dict_free(&metadata);
    return NO;
  }
  range->startUS = strtoll(startEntry->value, NULL, 10);
  range->endUS = av_sat_add64(range->startUS, strtoll(durationEntry->value, NULL, 10));
  range->prerollUS = strtoll(prerollEntry->value, NULL, 10);
  av_dict_free(&metadata);
  return YES;
}

@interface FFmpegDemuxerPacket ()
@property(nonatomic, assign, readwrite) int streamIndex;
- (void)setBackingPacket:(AVPacket *)packet;
- (BOOL)getClipStart:(double *)start end:(double *)end;
@end

static void ReleasePacketBackedBlockMemory(
    void *refCon, void *doomedMemoryBlock, size_t sizeInBytes) {
  (void)doomedMemoryBlock;
  (void)sizeInBytes;
  if (refCon) {
    CFRelease((CFTypeRef)refCon);
  }
}

@implementation FFmpegDemuxerPacket {
  AVPacket *_backingPacket;
  AVDynamicHDRPlus *_nativeHDR;
  size_t _nativeHDRSize;
  /// Native Matroska packets carry timing in the properties.
  BOOL _fieldsFromProperties;
}

- (nullable instancetype)initWithStreamIndex:(int)streamIndex payloadSize:(int)size {
  if (size < 0)
    return nil;
  self = [super init];
  if (self) {
    AVPacket *packet = av_packet_alloc();
    if (!packet || av_new_packet(packet, size) < 0) {
      av_packet_free(&packet);
      return nil;
    }
    _backingPacket = packet;
    _fieldsFromProperties = YES;
    self.streamIndex = streamIndex;
    self.size = size;
    self.pts = AV_NOPTS_VALUE;
    self.dts = AV_NOPTS_VALUE;
    self.presentationTime = NAN;
    self.data = size > 0 ? [NSData dataWithBytesNoCopy:packet->data length:size freeWhenDone:NO]
                         : [NSData data];
  }
  return self;
}

- (instancetype)initWithStreamIndex:(int)streamIndex videoPayload:(NSData *)payload {
  self = [super init];
  if (self) {
    _fieldsFromProperties = YES;
    self.streamIndex = streamIndex;
    self.size = payload.length;
    self.pts = AV_NOPTS_VALUE;
    self.dts = AV_NOPTS_VALUE;
    self.presentationTime = NAN;
    self.data = payload;
  }
  return self;
}

- (BOOL)attachHDR10PlusFromITUT35:(NSData *)payload {
  if (!_fieldsFromProperties)
    return NO;
  const uint8_t *bytes = (const uint8_t *)payload.bytes;
  size_t length = payload.length;
  // country 0xB5 (US), provider 0x003C (Samsung), oriented 0x0001, application 4.
  if (length < 6 || bytes[0] != 0xB5 || bytes[1] != 0x00 || bytes[2] != 0x3C ||
      bytes[3] != 0x00 || bytes[4] != 0x01 || bytes[5] != 0x04)
    return NO;
  size_t size = 0;
  AVDynamicHDRPlus *hdrPlus = av_dynamic_hdr_plus_alloc(&size);
  if (!hdrPlus)
    return NO;
  if (av_dynamic_hdr_plus_from_t35(hdrPlus, bytes + 6, length - 6) < 0) {
    av_free(hdrPlus);
    return NO;
  }
  if (!_backingPacket) {
    av_free(_nativeHDR);
    _nativeHDR = hdrPlus;
    _nativeHDRSize = size;
    return YES;
  }
  if (av_packet_add_side_data(_backingPacket, AV_PKT_DATA_DYNAMIC_HDR10_PLUS,
                              (uint8_t *)hdrPlus, size) < 0) {
    av_free(hdrPlus);
    return NO;
  }
  return YES;
}

- (BOOL)getHDR10PlusPeakNits:(double *)peakNits averageNits:(double *)averageNits {
  if (_nativeHDR)
    return FFmpegHDR10PlusNits(_nativeHDR, peakNits, averageNits);
  if (!_backingPacket)
    return NO;
  size_t size = 0;
  const uint8_t *data = av_packet_get_side_data(_backingPacket, AV_PKT_DATA_DYNAMIC_HDR10_PLUS, &size);
  if (!data || size < sizeof(AVDynamicHDRPlus))
    return NO;
  return FFmpegHDR10PlusNits(reinterpret_cast<const AVDynamicHDRPlus *>(data), peakNits, averageNits);
}

- (nullable void *)mutablePayload {
  return _fieldsFromProperties && _backingPacket ? _backingPacket->data : NULL;
}

- (instancetype)init {
  self = [super init];
  if (self) {
    _backingPacket = NULL;
  }
  return self;
}

- (void)dealloc {
  av_free(_nativeHDR);
  if (_backingPacket) {
    av_packet_free(&_backingPacket);
    _backingPacket = NULL;
  }
}

- (void)setBackingPacket:(AVPacket *)packet {
  if (_backingPacket) {
    av_packet_free(&_backingPacket);
    _backingPacket = NULL;
  }
  _backingPacket = packet;
}

- (nullable CMBlockBufferRef)createCMBlockBuffer {
  NSData *payload = self.data;
  if (!payload.length) {
    return nil;
  }

  CMBlockBufferCustomBlockSource blockSource = {
      .version = kCMBlockBufferCustomBlockSourceVersion,
      .AllocateBlock = NULL,
      .FreeBlock = ReleasePacketBackedBlockMemory,
      .refCon = (void *)CFBridgingRetain(_backingPacket ? (id)self : (id)payload),
  };

  CMBlockBufferRef blockBuffer = NULL;
  OSStatus status = CMBlockBufferCreateWithMemoryBlock(
      kCFAllocatorDefault, (void *)payload.bytes, payload.length,
      kCFAllocatorNull, &blockSource, 0, payload.length, 0, &blockBuffer);
  if (status != noErr || !blockBuffer) {
    CFRelease(blockSource.refCon);
    return nil;
  }

  return blockBuffer;
}

- (BOOL)getClipStart:(double *)start end:(double *)end {
  DiscClipRange range;
  if (!_backingPacket || !readDiscClipRange(_backingPacket, &range))
    return NO;
  *start = (double)range.startUS / AV_TIME_BASE;
  *end = (double)range.endUS / AV_TIME_BASE;
  return YES;
}

- (BOOL)copyToAVPacket:(void *)outPacket {
  if (!outPacket) {
    return NO;
  }

  AVPacket *dst = (AVPacket *)outPacket;
  av_packet_unref(dst);

  if (_backingPacket) {
    if (av_packet_ref(dst, _backingPacket) < 0)
      return NO;
    if (!_fieldsFromProperties)
      return YES;
  } else {
    // Software decoders require AV_INPUT_BUFFER_PADDING_SIZE trailing zeroes.
    if (self.size < 0 || self.size > INT_MAX || (uint64_t)self.size != self.data.length)
      return NO;
    if (self.size > 0) {
      if (av_new_packet(dst, (int)self.size) < 0)
        return NO;
      memcpy(dst->data, self.data.bytes, (size_t)self.size);
    }
    if (_nativeHDR) {
      uint8_t *side = av_packet_new_side_data(dst, AV_PKT_DATA_DYNAMIC_HDR10_PLUS, _nativeHDRSize);
      if (!side) {
        av_packet_unref(dst);
        return NO;
      }
      memcpy(side, _nativeHDR, _nativeHDRSize);
    }
  }

  dst->stream_index = self.streamIndex;
  dst->pts = self.pts;
  dst->dts = self.dts;
  dst->duration = self.duration;
  dst->flags = (self.isKeyframe ? AV_PKT_FLAG_KEY : 0) | (self.isDiscarded ? AV_PKT_FLAG_DISCARD : 0);
  // Audio is trimmed by sample count; a discard flag would drop partly audible frames.
  if (self.isAudio && (self.leadingTrimSamples > 0 || self.trailingTrimSamples > 0)) {
    dst->flags &= ~AV_PKT_FLAG_DISCARD;
    uint8_t *skip = av_packet_new_side_data(dst, AV_PKT_DATA_SKIP_SAMPLES, 10);
    if (!skip) {
      av_packet_unref(dst);
      return NO;
    }
    memset(skip, 0, 10);
    AV_WL32(skip, FFMAX(0, self.leadingTrimSamples));
    AV_WL32(skip + 4, FFMAX(0, self.trailingTrimSamples));
  }
  return YES;
}
@end

#pragma mark - Private Interface

#include "HTTPByteSource.h"

@interface FFmpegDemuxer ()
@property(atomic, strong) VCHTTPSource *httpSource;
@property(nonatomic, assign) AVIOContext *httpIO;
@property(nonatomic, strong) NSProgress *openingProgress;
@property(nonatomic, assign) AVFormatContext *formatContext;
@property(nonatomic, assign) AVPacket *packet;
@property(nonatomic, assign) int videoStreamIndex;
@property(nonatomic, assign) int enhancementStreamIndex;
@property(nonatomic, assign) int audioStreamIndex;
@property(nonatomic, strong) NSMutableArray<NSNumber *> *audioStreamIndices;
@property(nonatomic, assign) int subtitleStreamIndex;
@property(nonatomic, assign) int secondarySubtitleStreamIndex;
@property(nonatomic, assign) BOOL subtitlesOnly;
@property(nonatomic, strong) NSMutableArray<NSNumber *> *subtitleStreamIndices;

@property(nonatomic, copy) NSString *filePath;
@property(nonatomic, readwrite) NSArray<DiscTitleDescriptor *> *discTitles;
@property(nonatomic, readwrite, nullable) NSString *selectedTitleID;
@property(nonatomic, readwrite) BOOL supportsDiscMenu;
@property(nonatomic) DiscTitleDescriptor *discTitle;
@property(nonatomic, nullable) DVDVideoSession *dvdSession;
@property(nonatomic, nullable) BluRayISOSession *blurayISOSession;
@property(nonatomic, assign) AVIOContext *dvdIOContext;
@property(nonatomic, assign) AVIOContext *networkIOContext;
@property(nonatomic) DiscSeekPoint *indexedPoint;
@property(nonatomic, assign) AVFormatContext *indexedClip;
@property(nonatomic) BOOL indexedEndOfTitle;

@property(nonatomic, strong) FFmpegDemuxerVideoInfo *videoInfo;
@property(nonatomic, assign) int64_t mediaOrigin;
@property(nonatomic, strong, nullable) NSMutableArray<FFmpegDemuxerPacket *> *startupPackets;
@property(nonatomic, assign) NSUInteger startupPacketIndex;

- (BOOL)openFile:(NSURL *)url videoStreamIndex:(int)streamIndex titleID:(NSString *)titleID options:(AVDictionary **)options error:(NSError **)error;
- (BOOL)shouldInterruptIO;
- (BOOL)attachNetworkIOForPath:(const char *)path;
- (void)updateStreamDiscard;
- (int)readTitlePacket:(AVPacket *)packet;

- (void)ensureExtradata;
@end

#define DEMUXER_SET_ERROR_AND_CLOSE(errorPtr, errorCode, errorMsg)             \
  do {                                                                         \
    if (errorPtr) {                                                            \
      *errorPtr =                                                              \
          [NSError errorWithDomain:@"FFmpegDemuxer"                            \
                              code:errorCode                                   \
                          userInfo:@{NSLocalizedDescriptionKey : errorMsg}];   \
    }                                                                          \
    [self close];                                                              \
    return NO;                                                                 \
  } while (0)

static BOOL applyDiscClipRange(AVPacket *packet, const AVStream *stream);

static int dvdReadPacket(void *opaque, uint8_t *buf, int buf_size) {
  DVDVideoSession *session = (__bridge DVDVideoSession *)opaque;
  return [session readBytes:buf maxLength:buf_size];
}

static int64_t dvdSeekPacket(void *opaque, int64_t offset, int whence) {
  DVDVideoSession *session = (__bridge DVDVideoSession *)opaque;
  if (whence == AVSEEK_SIZE || !session.allowAVIOSeek)
    return AVERROR(ENOSYS);
  return offset;
}

static int blurayReadPacket(void *opaque, uint8_t *buf, int buf_size) {
  BluRayISOSession *session = (__bridge BluRayISOSession *)opaque;
  return [session readBytes:buf maxLength:buf_size];
}

static int64_t bluraySeekPacket(void *opaque, int64_t offset, int whence) {
  BluRayISOSession *session = (__bridge BluRayISOSession *)opaque;
  if (whence == AVSEEK_SIZE || !session.allowAVIOSeek)
    return AVERROR(ENOSYS);
  return offset;
}

#pragma mark - Network volume I/O

// SMB/NFS/WebDAV: round trips make 32 KiB reads slow, so 1 MiB reads speed seeking; demuxer-owned, read-thread-only.
struct NetworkFileIO {
  int descriptor = -1;
  int64_t size = 0;
  int64_t position = 0;
  ~NetworkFileIO() {
    if (descriptor >= 0)
      close(descriptor);
  }
};

static int networkFileRead(void *opaque, uint8_t *buf, int buf_size) {
  NetworkFileIO *io = static_cast<NetworkFileIO *>(opaque);
  ssize_t count;
  do {
    count = pread(io->descriptor, buf, buf_size, io->position);
  } while (count < 0 && errno == EINTR);
  if (count < 0)
    return AVERROR(errno);
  if (count == 0)
    return AVERROR_EOF;
  io->position += count;
  return (int)count;
}

static int64_t networkFileSeek(void *opaque, int64_t offset, int whence) {
  NetworkFileIO *io = static_cast<NetworkFileIO *>(opaque);
  switch (whence & ~AVSEEK_FORCE) {
  case AVSEEK_SIZE: return io->size;
  case SEEK_SET: break;
  case SEEK_CUR: offset += io->position; break;
  case SEEK_END: offset += io->size; break;
  default: return AVERROR(EINVAL);
  }
  if (offset < 0)
    return AVERROR(EINVAL);
  io->position = offset;
  return offset;
}

static BOOL isOnNetworkVolume(NSURL *url) {
  NSNumber *isLocal = nil;
  [url getResourceValue:&isLocal forKey:NSURLVolumeIsLocalKey error:nil];
  return isLocal && !isLocal.boolValue;
}

// Measured over SMB: 32 KiB reads gave median 8 fps scrubbing, 256 KiB/1 MiB gave 16-18 fps (1 MiB fewer slow runs).
static const int kNetworkIOBufferSize = 1 << 20;

#pragma mark - Implementation

static bool isDTSHDMasterAudio(const AVCodecParameters *parameters) {
  return parameters->codec_id == AV_CODEC_ID_DTS &&
         (parameters->profile == AV_PROFILE_DTS_HD_MA ||
          parameters->profile == AV_PROFILE_DTS_HD_MA_X ||
          parameters->profile == AV_PROFILE_DTS_HD_MA_X_IMAX);
}

@implementation FFmpegDemuxer {
  /// Only streams whose every block is container-indexed; FFmpeg entries added while reading are partial.
  NSMutableIndexSet *_cueIndexedSubtitleStreams;
  /// Whether first seek (loads Matroska cues) was checked.
  BOOL _subtitleCuesChecked;
  atomic_bool _abortRequested;
  atomic_int_fast64_t _seekDeadline;
  std::unique_ptr<DolbyVisionLayerMuxer> _layerMuxer;
  std::deque<AVPacket *> _rawStartupPackets;
}

#pragma mark - Initialization

- (nullable instancetype)initWithURL:(NSURL *)url error:(NSError **)error {
  return [self initWithURL:url videoStreamIndex:-1 error:error];
}

- (nullable instancetype)initWithURL:(NSURL *)url
                   videoStreamIndex:(int)streamIndex
                              error:(NSError **)error {
  return [self initWithURL:url videoStreamIndex:streamIndex titleID:nil error:error];
}

- (nullable instancetype)initWithURL:(NSURL *)url
                   videoStreamIndex:(int)streamIndex
                         titleID:(NSString *)titleID
                              error:(NSError **)error {
  return [self initWithURL:url videoStreamIndex:streamIndex titleID:titleID
             subtitlesOnly:NO options:NULL error:error];
}

- (nullable instancetype)initWithSubtitleFileURL:(NSURL *)url
                                        frameRate:(double)frameRate
                                        companion:(NSURL *)companion
                                            error:(NSError **)error {
  AVDictionary *options = NULL;
  if ([url.pathExtension.lowercaseString isEqualToString:@"sub"] &&
      isfinite(frameRate) && frameRate > 0) {
    AVRational fps = av_d2q(frameRate, 100000);
    char rate[32];
    snprintf(rate, sizeof(rate), "%d/%d", fps.num, fps.den);
    av_dict_set(&options, "subfps", rate, 0);
  }
  if (companion) {
    av_dict_set(&options, "sub_name", companion.fileSystemRepresentation, 0);
  }
  self = [self initWithURL:url videoStreamIndex:-1 titleID:nil subtitlesOnly:YES options:&options error:error];
  av_dict_free(&options);
  return self;
}

- (nullable instancetype)initWithURL:(NSURL *)url
                   videoStreamIndex:(int)streamIndex
                         titleID:(NSString *)titleID
                      subtitlesOnly:(BOOL)subtitlesOnly
                            options:(AVDictionary **)options
                              error:(NSError **)error {
  self = [super init];
  if (self) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
      av_log_set_level(AV_LOG_ERROR);
    });

    _formatContext = NULL;
    _packet = NULL;
    _videoStreamIndex = -1;
    _enhancementStreamIndex = -1;
    _audioStreamIndex = -1;
    _subtitleStreamIndex = -1;
    _secondarySubtitleStreamIndex = -1;
    _subtitlesOnly = subtitlesOnly;
    _discTitles = @[];
    _subtitleStreamIndices = [NSMutableArray array];
    atomic_init(&_abortRequested, false);
    atomic_init(&_seekDeadline, 0);

    if (![self openFile:url videoStreamIndex:streamIndex titleID:titleID options:options error:error]) {
      return nil;
    }
  }
  return self;
}

- (void)dealloc {
  [self close];
}

#pragma mark - File Opening

static BOOL isVideoTrack(const AVStream *stream) {
  return stream->codecpar->codec_type == AVMEDIA_TYPE_VIDEO &&
         !(stream->disposition & AV_DISPOSITION_ATTACHED_PIC);
}

// MicroDVD probe needs several cues; detect short .sub by frame-number fields without claiming other .sub formats.
static const AVInputFormat *sidecarInputFormat(NSURL *url) {
  if ([url.pathExtension.lowercaseString isEqualToString:@"sup"])
    return av_find_input_format("sup");
  if (![url.pathExtension.lowercaseString isEqualToString:@"sub"])
    return NULL;
  FILE *file = fopen(url.fileSystemRepresentation, "rb");
  if (!file)
    return NULL;
  char prefix[256];
  size_t length = fread(prefix, 1, sizeof(prefix), file);
  fclose(file);
  size_t offset = length >= 3 && !memcmp(prefix, "\xef\xbb\xbf", 3) ? 3 : 0;
  NSString *text = [[NSString alloc] initWithBytes:prefix + offset length:length - offset
                                        encoding:NSISOLatin1StringEncoding];
  NSRange match = [text rangeOfString:@"^\\s*\\{[0-9]+\\}\\{[0-9]*\\}"
                               options:NSRegularExpressionSearch];
  return text.length && match.location != NSNotFound ? av_find_input_format("microdvd") : NULL;
}

- (BOOL)openFile:(NSURL *)url videoStreamIndex:(int)streamIndex titleID:(NSString *)titleID options:(AVDictionary **)options error:(NSError **)error {
  BOOL remote = !url.isFileURL;
  NSString *scheme = url.scheme.lowercaseString;
  BOOL rtsp = [scheme isEqual:@"rtsp"];
  if (remote && (!url.host.length || (!rtsp && ![scheme isEqual:@"http"] && ![scheme isEqual:@"https"]) ||
                 _subtitlesOnly || titleID))
    DEMUXER_SET_ERROR_AND_CLOSE(error, 1001, @"Unsupported network location");
  if (remote) _openingProgress = NSProgress.currentProgress;
  _filePath = remote ? url.absoluteString : url.path;
  const char *filename = [_filePath UTF8String];

  _formatContext = avformat_alloc_context();
  if (!_formatContext) {
    if (error) {
      *error = [NSError errorWithDomain:@"FFmpegDemuxer"
                                   code:1000
                               userInfo:@{
                                 NSLocalizedDescriptionKey :
                                     @"Failed to allocate format context"
                               }];
    }
    return NO;
  }

  _formatContext->interrupt_callback.opaque = (__bridge void *)self;
  _formatContext->interrupt_callback.callback = [](void *opaque) -> int {
    FFmpegDemuxer *demuxer = (__bridge FFmpegDemuxer *)opaque;
    return [demuxer shouldInterruptIO];
  };

  NSNumber *isDirectory = nil;
  if (!remote) [url getResourceValue:&isDirectory forKey:NSURLIsDirectoryKey error:nil];
  DiscTitleDescriptor *title = nil;
  NSURL *scriptURL = nil;
  AVDictionary *discOptions = NULL;
  if (!_subtitlesOnly && isDirectory.boolValue) {
    _discTitles = [DiscTitleDescriptor titlesInFolder:url includingTitle:titleID];
    if (_discTitles.count > 0) {
      if (titleID) {
        for (DiscTitleDescriptor *candidate in _discTitles) {
          if ([candidate.identifier caseInsensitiveCompare:titleID] == NSOrderedSame) {
            title = candidate;
            break;
          }
        }
      } else {
        for (DiscTitleDescriptor *candidate in _discTitles) {
          if (candidate.angle == 1 && (!title || candidate.duration > title.duration)) {
            title = candidate;
          }
        }
        if (!title) {
          title = _discTitles.firstObject;
        }
      }
      if (!title)
        DEMUXER_SET_ERROR_AND_CLOSE(error, 1001, @"No playable Blu-ray or AVCHD title in this folder");
      _selectedTitleID = title.identifier;
      _supportsDiscMenu = title.supportsHDMVMenu;
      _discTitle = title;
      scriptURL = [NSURL fileURLWithPath:[NSTemporaryDirectory()
          stringByAppendingPathComponent:[NSUUID.UUID.UUIDString stringByAppendingPathExtension:@"ffconcat"]]];
      if (![title.concatScript writeToURL:scriptURL atomically:YES encoding:NSUTF8StringEncoding error:error]) {
        [self close];
        return NO;
      }
      filename = scriptURL.fileSystemRepresentation;
      av_dict_set(&discOptions, "safe", "0", 0);
      av_dict_set(&discOptions, "protocol_whitelist", "file", 0);
    } else {
      NSError *dvdError = nil;
      _dvdSession = [DVDVideoSession openURL:url titleID:titleID error:&dvdError];
      if (!_dvdSession) {
        if (dvdError) {
          if (error) *error = dvdError;
          [self close];
          return NO;
        }
        DEMUXER_SET_ERROR_AND_CLOSE(error, 1001, @"No playable Blu-ray, AVCHD, or DVD-Video title in this folder");
      }
    }
  } else if (!remote && !_subtitlesOnly && !isDirectory.boolValue && [DVDVideoSession isDVDImageURL:url]) {
    NSError *bdError = nil;
    _blurayISOSession = [BluRayISOSession openURL:url titleID:titleID error:&bdError];
    if (bdError) {
      if (error) *error = bdError;
      [self close];
      return NO;
    }
    if (!_blurayISOSession) {
      NSError *dvdError = nil;
      _dvdSession = [DVDVideoSession openURL:url titleID:titleID error:&dvdError];
      if (!_dvdSession) {
        DEMUXER_SET_ERROR_AND_CLOSE(error, 1001,
                                    dvdError.localizedDescription ?: @"No playable Blu-ray or DVD-Video title in this disc image");
      }
    }
  }

  const AVInputFormat *inputFormat = _subtitlesOnly ? sidecarInputFormat(url) : NULL;
  if (title) {
    inputFormat = av_find_input_format("concat");
  } else if (_blurayISOSession) {
    _discTitles = _blurayISOSession.titles;
    _selectedTitleID = _blurayISOSession.selectedTitle.identifier;
    _supportsDiscMenu = _blurayISOSession.supportsDiscMenu;
    uint8_t *avioBuffer = static_cast<uint8_t *>(av_malloc(65536));
    if (!avioBuffer)
      DEMUXER_SET_ERROR_AND_CLOSE(error, 1000, @"Failed to allocate Blu-ray I/O buffer");
    _dvdIOContext = avio_alloc_context(avioBuffer, 65536, 0, (__bridge void *)_blurayISOSession,
                                       blurayReadPacket, NULL, bluraySeekPacket);
    if (!_dvdIOContext) {
      av_free(avioBuffer);
      DEMUXER_SET_ERROR_AND_CLOSE(error, 1000, @"Failed to allocate Blu-ray I/O context");
    }
    _formatContext->pb = _dvdIOContext;
    _formatContext->flags |= AVFMT_FLAG_CUSTOM_IO;
    inputFormat = av_find_input_format("mpegts");
    filename = "";
  } else if (_dvdSession) {
    _discTitles = _dvdSession.titles;
    _selectedTitleID = _dvdSession.selectedTitle.identifier;
    _supportsDiscMenu = _dvdSession.supportsDiscMenu;
    uint8_t *avioBuffer = static_cast<uint8_t *>(av_malloc(65536));
    if (!avioBuffer)
      DEMUXER_SET_ERROR_AND_CLOSE(error, 1000, @"Failed to allocate DVD I/O buffer");
    _dvdIOContext = avio_alloc_context(avioBuffer, 65536, 0, (__bridge void *)_dvdSession,
                                       dvdReadPacket, NULL, dvdSeekPacket);
    if (!_dvdIOContext) {
      av_free(avioBuffer);
      DEMUXER_SET_ERROR_AND_CLOSE(error, 1000, @"Failed to allocate DVD I/O context");
    }
    _formatContext->pb = _dvdIOContext;
    _formatContext->flags |= AVFMT_FLAG_CUSTOM_IO;
    inputFormat = av_find_input_format("mpeg");
    filename = "";
  } else if (remote) {
    av_dict_set(&discOptions, "protocol_whitelist", rtsp ? "rtp,tcp,udp" : "http,https,tcp,tls,crypto", 0);
    av_dict_set(&discOptions, "rw_timeout", "12000000", 0);
    av_dict_set(&discOptions, "tls_verify", "1", 0);
    if (rtsp) {
      av_dict_set(&discOptions, "rtsp_transport", "tcp", 0);
      av_dict_set(&discOptions, "timeout", "12000000", 0);
    } else if (![@[@"m3u8", @"m3u", @"mpd"] containsObject:url.pathExtension.lowercaseString]) {
      _httpSource = [[VCHTTPSource alloc] initWithURL:url];
      __weak FFmpegDemuxer *owner = self;
      _httpSource.interrupted = ^BOOL { return [owner shouldInterruptIO]; };
      uint8_t probe[512];
      int count = [_httpSource read:probe length:sizeof(probe)];
      if (count < 0 && !_httpSource.useNativeProtocol)
        DEMUXER_SET_ERROR_AND_CLOSE(error, 1001, @"Could not read the remote resource");
      if (count < 0 || memmem(probe, count, "#EXTM3U", 7) || memmem(probe, count, "<MPD", 4)) {
        [_httpSource stop];
        self.httpSource = nil;
      } else {
        [_httpSource seek:0 whence:SEEK_SET];
        const int capacity = 256 * 1024;
        uint8_t *buffer = (uint8_t *)av_malloc(capacity);
        if (buffer) _httpIO = avio_alloc_context(buffer, capacity, 0, (__bridge void *)_httpSource,
            [](void *ctx, uint8_t *bytes, int size) -> int {
              @autoreleasepool { return [(__bridge VCHTTPSource *)ctx read:bytes length:size]; }
            }, nullptr, [](void *ctx, int64_t offset, int whence) -> int64_t {
              return [(__bridge VCHTTPSource *)ctx seek:offset whence:whence];
            });
        if (!_httpIO) {
          av_free(buffer);
          DEMUXER_SET_ERROR_AND_CLOSE(error, 1001, @"Could not allocate network buffer");
        }
        _formatContext->pb = _httpIO;
        _formatContext->flags |= AVFMT_FLAG_CUSTOM_IO;
      }
    }
  } else if (!_subtitlesOnly && !isDirectory.boolValue && isOnNetworkVolume(url)) {
    if (![self attachNetworkIOForPath:filename])
      DEMUXER_SET_ERROR_AND_CLOSE(error, 1001, @"Failed to open media file");
  }
  if (!remote && !title) _formatContext->protocol_whitelist = av_strdup("file,pipe,crypto");
  int openResult = avformat_open_input(&_formatContext, filename, inputFormat, (title || remote) ? &discOptions : options);
  av_dict_free(&discOptions);
  if (scriptURL)
    [NSFileManager.defaultManager removeItemAtURL:scriptURL error:nil];
  if (openResult < 0) {
    if (error) {
      *error = [NSError
          errorWithDomain:@"FFmpegDemuxer"
                     code:1001
                 userInfo:@{
                   NSLocalizedDescriptionKey : @"Failed to open media file"
                 }];
    }
    [self close];
    return NO;
  }

  if (avformat_find_stream_info(_formatContext, NULL) < 0) {
    DEMUXER_SET_ERROR_AND_CLOSE(error, 1002,
                                @"Failed to find stream information");
  }

  if (_blurayISOSession) {
    [_blurayISOSession applyMetadataToFormatContext:_formatContext];
    _formatContext->duration = llround(_blurayISOSession.selectedTitle.duration * AV_TIME_BASE);
  } else if (_dvdSession) {
    [_dvdSession applyMetadataToFormatContext:_formatContext];
    _formatContext->duration = llround(_dvdSession.selectedTitle.duration * AV_TIME_BASE);
  } else if (title) {
    for (unsigned i = 0; i < _formatContext->nb_streams; ++i) {
      AVStream *stream = _formatContext->streams[i];
      NSString *language = title.languagesByPID[@(stream->id)];
      if (language)
        av_dict_set(&stream->metadata, "language", language.UTF8String, 0);
    }
  }
  // MP4 builds index on open; Matroska loads cues on first seek (see -seekToTime:).
  _cueIndexedSubtitleStreams = [NSMutableIndexSet indexSet];
  BOOL indexedAtOpen = _formatContext->iformat && strstr(_formatContext->iformat->name, "mp4");
  for (unsigned int i = 0; indexedAtOpen && i < _formatContext->nb_streams; i++) {
    AVStream *stream = _formatContext->streams[i];
    if (stream->codecpar->codec_type == AVMEDIA_TYPE_SUBTITLE &&
        avformat_index_get_entries_count(stream) > 0) {
      [_cueIndexedSubtitleStreams addIndex:i];
    }
  }
  _mediaOrigin = (title || _dvdSession || _blurayISOSession) ? 0 : _formatContext->start_time;
  if (_mediaOrigin == AV_NOPTS_VALUE) {
    for (unsigned int i = 0; i < _formatContext->nb_streams; i++) {
      AVStream *stream = _formatContext->streams[i];
      enum FFmpegAVMediaType type = stream->codecpar->codec_type;
      if ((type != AVMEDIA_TYPE_VIDEO && type != AVMEDIA_TYPE_AUDIO) ||
          stream->start_time == AV_NOPTS_VALUE ||
          (stream->disposition & AV_DISPOSITION_ATTACHED_PIC)) {
        continue;
      }
      int64_t start = av_rescale_q(stream->start_time, stream->time_base, AV_TIME_BASE_Q);
      if (_mediaOrigin == AV_NOPTS_VALUE || start < _mediaOrigin) {
        _mediaOrigin = start;
      }
    }
    if (_mediaOrigin == AV_NOPTS_VALUE) {
      _mediaOrigin = 0;
    }
  }

  if (_subtitlesOnly) {
    // Sidecar timestamps are relative to the video, including any initial gap.
    _mediaOrigin = 0;
  } else if (streamIndex >= 0) {
    if ((unsigned int)streamIndex >= _formatContext->nb_streams ||
        !isVideoTrack(_formatContext->streams[streamIndex])) {
      DEMUXER_SET_ERROR_AND_CLOSE(error, 1003, @"Invalid video track");
    }
    _videoStreamIndex = streamIndex;
  } else {
    _videoStreamIndex =
        av_find_best_stream(_formatContext, AVMEDIA_TYPE_VIDEO, -1, -1, NULL, 0);
    if (_videoStreamIndex >= 0 && !isVideoTrack(_formatContext->streams[_videoStreamIndex])) {
      _videoStreamIndex = -1;
      for (unsigned int i = 0; i < _formatContext->nb_streams; i++) {
        if (isVideoTrack(_formatContext->streams[i])) {
          _videoStreamIndex = i;
          break;
        }
      }
    }
  }

  _audioStreamIndices = [NSMutableArray array];
  int defaultAudioStream = -1;
  for (unsigned int i = 0; i < _formatContext->nb_streams; i++) {
    if (!_subtitlesOnly && _formatContext->streams[i]->codecpar->codec_type ==
        AVMEDIA_TYPE_AUDIO) {
      [_audioStreamIndices addObject:@(i)];
      // Several tracks can be flagged default; the first is the file's main one.
      if (defaultAudioStream < 0 &&
          (_formatContext->streams[i]->disposition & AV_DISPOSITION_DEFAULT)) {
        defaultAudioStream = i;
      }
    }
  }

  if (!_subtitlesOnly && _videoStreamIndex < 0 && _audioStreamIndices.count == 0) {
    DEMUXER_SET_ERROR_AND_CLOSE(error, 1003, @"No video or audio stream found");
  }
  if (defaultAudioStream >= 0) {
    _audioStreamIndex = defaultAudioStream;
  } else if (_audioStreamIndices.count > 0) {
    _audioStreamIndex = [_audioStreamIndices[0] intValue];
  } else {
    _audioStreamIndex = -1;
  }

  _subtitleStreamIndices = [NSMutableArray array];
  int defaultSubtitleStream = -1;
  for (unsigned int i = 0; i < _formatContext->nb_streams; i++) {
    if (_formatContext->streams[i]->codecpar->codec_type ==
        AVMEDIA_TYPE_SUBTITLE) {
      [_subtitleStreamIndices addObject:@(i)];
      if (defaultSubtitleStream < 0 &&
          (_formatContext->streams[i]->disposition & AV_DISPOSITION_DEFAULT)) {
        defaultSubtitleStream = i;
      }
    }
  }

  if (_subtitlesOnly && _subtitleStreamIndices.count == 0) {
    DEMUXER_SET_ERROR_AND_CLOSE(error, 1003, @"No subtitle stream found");
  }
  _subtitleStreamIndex = defaultSubtitleStream;

  _packet = av_packet_alloc();
  if (!_packet) {
    DEMUXER_SET_ERROR_AND_CLOSE(error, 1004, @"Failed to allocate packet");
  }

  _enhancementStreamIndex = [self enhancementStreamIndexForBaseStream:_videoStreamIndex];
  [self updateStreamDiscard];
  if (!_subtitlesOnly) {
    [self ensureExtradata];
    if (_enhancementStreamIndex >= 0 && _videoStreamIndex >= 0) {
      const AVStream *baseStream = _formatContext->streams[_videoStreamIndex];
      const AVStream *elStream = _formatContext->streams[_enhancementStreamIndex];
      int baseNALLength = _didSynthesizeExtradata
          ? 0
          : DolbyVisionHEVCNALLengthSize(baseStream->codecpar->extradata,
                                         baseStream->codecpar->extradata_size);
      int elNALLength = DolbyVisionHEVCNALLengthSize(elStream->codecpar->extradata,
                                                     elStream->codecpar->extradata_size);
      _layerMuxer = std::make_unique<DolbyVisionLayerMuxer>(
          baseStream->time_base, elStream->time_base, baseNALLength, elNALLength);
    }
    [self buildVideoInfo];
  }

  return YES;
}

static const AVDOVIDecoderConfigurationRecord *doviConfigForStream(const AVStream *stream) {
  if (!stream || !stream->codecpar)
    return NULL;
  const AVPacketSideData *sideData = av_packet_side_data_get(
      stream->codecpar->coded_side_data, stream->codecpar->nb_coded_side_data,
      AV_PKT_DATA_DOVI_CONF);
  if (!sideData || sideData->size < sizeof(AVDOVIDecoderConfigurationRecord))
    return NULL;
  const auto *config = reinterpret_cast<const AVDOVIDecoderConfigurationRecord *>(sideData->data);
  return config->dv_profile > 0 ? config : nullptr;
}

- (int)enhancementStreamIndexForBaseStream:(int)baseIndex {
  if (!_formatContext || baseIndex < 0 || (unsigned int)baseIndex >= _formatContext->nb_streams)
    return -1;
  const AVStream *baseStream = _formatContext->streams[baseIndex];
  if (!isVideoTrack(baseStream) || baseStream->codecpar->codec_id != AV_CODEC_ID_HEVC)
    return -1;
  const AVDOVIDecoderConfigurationRecord *baseConf = doviConfigForStream(baseStream);
  if (baseConf && baseConf->el_present_flag && baseConf->bl_present_flag)
    return -1;

  for (unsigned int i = 0; i < _formatContext->nb_streams; ++i) {
    if ((int)i == baseIndex)
      continue;
    const AVStream *stream = _formatContext->streams[i];
    if (!isVideoTrack(stream) || stream->codecpar->codec_id != AV_CODEC_ID_HEVC)
      continue;
    const AVDOVIDecoderConfigurationRecord *conf = doviConfigForStream(stream);
    if (conf && conf->dv_profile == 7 && conf->el_present_flag && !conf->bl_present_flag)
      return (int)i;
  }

  if (baseStream->id == 0x1011) {
    for (unsigned int i = 0; i < _formatContext->nb_streams; ++i) {
      if ((int)i == baseIndex)
        continue;
      const AVStream *stream = _formatContext->streams[i];
      if (isVideoTrack(stream) && stream->codecpar->codec_id == AV_CODEC_ID_HEVC &&
          stream->id == 0x1015) {
        return (int)i;
      }
    }
  }

  for (unsigned int i = 0; i < _formatContext->nb_streams; ++i) {
    if ((int)i == baseIndex)
      continue;
    const AVStream *stream = _formatContext->streams[i];
    if (!isVideoTrack(stream) || stream->codecpar->codec_id != AV_CODEC_ID_HEVC)
      continue;
    const AVDOVIDecoderConfigurationRecord *conf = doviConfigForStream(stream);
    if (conf && conf->dv_profile == 7 && conf->el_present_flag)
      return (int)i;
  }
  return -1;
}

#pragma mark - I/O Control

- (void)requestAbortIO {
  atomic_store_explicit(&_abortRequested, true, memory_order_relaxed);
}

- (void)clearAbortIO {
  atomic_store_explicit(&_abortRequested, false, memory_order_relaxed);
}

- (void)setSeekTimeout:(double)seconds {
  int64_t deadline = seconds > 0 ? av_gettime_relative() + seconds * AV_TIME_BASE : 0;
  atomic_store_explicit(&_seekDeadline, deadline, memory_order_relaxed);
}

- (BOOL)attachNetworkIOForPath:(const char *)path {
  auto io = std::make_unique<NetworkFileIO>();
  io->descriptor = open(path, O_RDONLY | O_CLOEXEC);
  struct stat info;
  if (io->descriptor < 0 || fstat(io->descriptor, &info) != 0)
    return NO;
  io->size = info.st_size;
  (void)fcntl(io->descriptor, F_RDAHEAD, 1);
  uint8_t *buffer = static_cast<uint8_t *>(av_malloc(kNetworkIOBufferSize));
  if (!buffer)
    return NO;
  _networkIOContext = avio_alloc_context(buffer, kNetworkIOBufferSize, 0, io.get(), networkFileRead, NULL, networkFileSeek);
  if (!_networkIOContext) {
    av_free(buffer);
    return NO;
  }
  io.release();
  _formatContext->pb = _networkIOContext;
  _formatContext->flags |= AVFMT_FLAG_CUSTOM_IO;
  return YES;
}

- (NSDictionary<NSString *, NSNumber *> *)httpStatistics {
  return self.httpSource.statistics;
}

- (BOOL)shouldInterruptIO {
  if (_openingProgress.isCancelled || atomic_load_explicit(&_abortRequested, memory_order_relaxed)) {
    return YES;
  }
  int64_t deadline = atomic_load_explicit(&_seekDeadline, memory_order_relaxed);
  return deadline && av_gettime_relative() >= deadline;
}

- (void)updateStreamDiscard {
  for (unsigned int i = 0; i < _formatContext->nb_streams; i++) {
    int index = (int)i;
    BOOL selected = index == _videoStreamIndex || index == _enhancementStreamIndex ||
                    index == _audioStreamIndex ||
                    index == _subtitleStreamIndex || index == _secondarySubtitleStreamIndex ||
                    (_subtitlesOnly && _formatContext->streams[i]->codecpar->codec_type == AVMEDIA_TYPE_SUBTITLE);
    _formatContext->streams[i]->discard = selected ? AVDISCARD_DEFAULT : AVDISCARD_ALL;
  }
}

- (void)ensureExtradata {
  if (!_formatContext || _videoStreamIndex < 0)
    return;

  AVCodecParameters *codecPar =
      _formatContext->streams[_videoStreamIndex]->codecpar;

  BOOL isHEVC = (codecPar->codec_id == AV_CODEC_ID_HEVC);

  // HEVC hvcC header is 23 bytes; size <= 23 typically has no NAL arrays.
  BOOL needsExtradata = NO;
  if (isHEVC && codecPar->extradata_size <= 23) {
    needsExtradata = YES;
  }

  if (!needsExtradata)
    return;

  // Convert length-prefixed HEVC to Annex B start codes to scan parameter sets.
  const AVBitStreamFilter *filter = av_bsf_get_by_name("hevc_mp4toannexb");
  if (!filter) {
    return;
  }

  __block AVBSFContext *bsfCtx = NULL;
  __block AVPacket *pkt = NULL;
  __block AVPacket *pktOut = NULL;

  void (^cleanup)(void) = ^{
    if (bsfCtx)
      av_bsf_free(&bsfCtx);
    if (pkt)
      av_packet_free(&pkt);
    if (pktOut)
      av_packet_free(&pktOut);
  };

  if (av_bsf_alloc(filter, &bsfCtx) < 0 ||
      avcodec_parameters_copy(bsfCtx->par_in, codecPar) < 0 ||
      av_bsf_init(bsfCtx) < 0) {
    cleanup();
    return;
  }

  pkt = av_packet_alloc();
  pktOut = av_packet_alloc();
  if (!pkt || !pktOut) {
    cleanup();
    return;
  }

  __block NSMutableData *vpsData = nil;
  __block NSMutableData *spsData = nil;
  __block NSMutableData *ppsData = nil;

  // Start with packets buffered by stream discovery, then replay selected packets; no rewind needed.
  _startupPackets = [NSMutableArray array];
  NSUInteger bytesRead = 0;
  BOOL foundAll = NO;
  const int64_t deadline = av_gettime_relative() + 150000;
  for (int i = 0; i < 256 && bytesRead < 16 * 1024 * 1024 &&
                  av_gettime_relative() < deadline; i++) {
    int ret = [self readTitlePacket:pkt];
    if (ret < 0)
      break;

    bytesRead += pkt->size;
    BOOL isVideo = pkt->stream_index == _videoStreamIndex;
    BOOL isEnhancement = pkt->stream_index == _enhancementStreamIndex;
    BOOL isAudio = pkt->stream_index == _audioStreamIndex;
    BOOL isSubtitle = pkt->stream_index == _subtitleStreamIndex ||
                      pkt->stream_index == _secondarySubtitleStreamIndex;
    BOOL inClip = !_selectedTitleID || applyDiscClipRange(pkt, _formatContext->streams[pkt->stream_index]);
    if (inClip && (isVideo || isEnhancement || isAudio || isSubtitle)) {
      if (_enhancementStreamIndex >= 0) {
        AVPacket *cloned = av_packet_clone(pkt);
        if (cloned)
          _rawStartupPackets.push_back(cloned);
      } else {
        [_startupPackets addObject:[self createPacketFromAV:pkt
                                                   isVideo:isVideo
                                                   isAudio:isAudio
                                                isSubtitle:isSubtitle]];
      }
    }

    if (isVideo) {
      ret = av_bsf_send_packet(bsfCtx, pkt);
      if (ret < 0) {
        av_packet_unref(pkt);
        break;
      }

      while (ret >= 0) {
        ret = av_bsf_receive_packet(bsfCtx, pktOut);
        if (ret == AVERROR(EAGAIN) || ret == AVERROR_EOF)
          break;
        if (ret < 0)
          break;

        uint8_t *data = pktOut->data;
        int size = pktOut->size;

        int i = 0;
        while (i < size - 4) {
          if (data[i] == 0 && data[i + 1] == 0) {
            int startCodeLen = 0;
            if (data[i + 2] == 1) {
              startCodeLen = 3;
            } else if (data[i + 2] == 0 && data[i + 3] == 1) {
              startCodeLen = 4;
            }

            if (startCodeLen > 0) {
              uint8_t nalHeader = data[i + startCodeLen];
              int nalType = (nalHeader & 0x7E) >> 1;

              int nextStart = i + startCodeLen + 1;
              while (nextStart < size - 3) {
                if (data[nextStart] == 0 && data[nextStart + 1] == 0 &&
                    (data[nextStart + 2] == 1 ||
                     (data[nextStart + 2] == 0 && data[nextStart + 3] == 1))) {
                  break;
                }
                nextStart++;
              }
              if (nextStart >= size - 3)
                nextStart = size;

              int nalSize = nextStart - (i + startCodeLen);
              if (nalType == 32 && !vpsData) { // VPS
                vpsData = [NSMutableData dataWithBytes:&data[i + startCodeLen] length:nalSize];
              } else if (nalType == 33 && !spsData) { // SPS
                spsData = [NSMutableData dataWithBytes:&data[i + startCodeLen] length:nalSize];
              } else if (nalType == 34 && !ppsData) { // PPS
                ppsData = [NSMutableData dataWithBytes:&data[i + startCodeLen] length:nalSize];
              }

              i = nextStart;
              continue;
            }
          }
          i++;
        }

        if (vpsData && spsData && ppsData) {
          foundAll = YES;
          break;
        }

        av_packet_unref(pktOut);
      }
    }

    av_packet_unref(pkt);
    if (foundAll)
      break;
  }

  if (foundAll) {
    const uint8_t *parameterSetPointers[3] = {(const uint8_t *)vpsData.bytes,
                                              (const uint8_t *)spsData.bytes,
                                              (const uint8_t *)ppsData.bytes};

    size_t parameterSetSizes[3] = {vpsData.length, spsData.length,
                                   ppsData.length};

    CMFormatDescriptionRef formatDescription = NULL;
    OSStatus status = CMVideoFormatDescriptionCreateFromHEVCParameterSets(
        kCFAllocatorDefault,
        3, // parameterSetCount
        parameterSetPointers, parameterSetSizes,
        4,    // NALUnitHeaderLength (standard for MP4/AVC/HEVC)
        NULL, // extensions
        &formatDescription);

    if (status == noErr && formatDescription) {
      CFDictionaryRef atoms = (CFDictionaryRef)CMFormatDescriptionGetExtension(
          formatDescription,
          kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms);

      NSData *hvcCData = nil;
      if (atoms) {
        hvcCData = (NSData *)CFDictionaryGetValue(atoms, CFSTR("hvcC"));
      }

      if (hvcCData.length > 0) {
        uint8_t *extradata = (uint8_t *)av_mallocz(hvcCData.length + AV_INPUT_BUFFER_PADDING_SIZE);
        if (extradata) {
          memcpy(extradata, hvcCData.bytes, hvcCData.length);
          av_free(codecPar->extradata);
          codecPar->extradata = extradata;
          codecPar->extradata_size = (int)hvcCData.length;
          _didSynthesizeExtradata = YES;
        }
      }

      CFRelease(formatDescription);
    }
  }

  cleanup();
}

- (double)playbackEndForStream:(AVStream *)stream {
  if (stream->duration <= 0) {
    return 0;
  }
  int64_t origin = av_rescale_q(_mediaOrigin, AV_TIME_BASE_Q, stream->time_base);
  int64_t start = stream->start_time == AV_NOPTS_VALUE ? origin : stream->start_time;
  return av_sat_add64(av_sat_sub64(start, origin), stream->duration) *
         av_q2d(stream->time_base);
}

- (void)buildVideoInfo {
  _videoInfo = [[FFmpegDemuxerVideoInfo alloc] init];
  _videoInfo.displayTransform = CGAffineTransformIdentity;

  if (_videoStreamIndex >= 0) {
    AVStream *videoStream = _formatContext->streams[_videoStreamIndex];
    AVCodecParameters *codecPars = videoStream->codecpar;
    const AVCodec *codec = avcodec_find_decoder(codecPars->codec_id);

    _videoInfo.width = codecPars->width;
    _videoInfo.height = codecPars->height;
    _videoInfo.codecName =
        codec ? [NSString stringWithUTF8String:codec->name] : @"unknown";

    const AVPacketSideData *displayMatrix = av_packet_side_data_get(
        codecPars->coded_side_data, codecPars->nb_coded_side_data,
        AV_PKT_DATA_DISPLAYMATRIX);
    if (displayMatrix && displayMatrix->size >= 9 * sizeof(int32_t)) {
      int32_t matrix[9];
      memcpy(matrix, displayMatrix->data, sizeof(matrix));
      // The renderer fits the transformed picture, so its absolute translation is irrelevant.
      double a = matrix[0] / 65536.0, b = matrix[1] / 65536.0;
      double c = matrix[3] / 65536.0, d = matrix[4] / 65536.0;
      if (matrix[2] == 0 && matrix[5] == 0 && matrix[8] != 0 && a * d != b * c) {
        double w = matrix[8] / 1073741824.0;
        _videoInfo.displayTransform = CGAffineTransformMake(a / w, b / w, c / w, d / w, 0, 0);
      }
    }

    _videoInfo.colorPrimaries = codecPars->color_primaries;
    _videoInfo.colorTransfer = codecPars->color_trc;
    _videoInfo.colorSpace = codecPars->color_space;
    _videoInfo.colorRange = codecPars->color_range;
    _videoInfo.chromaLocation = codecPars->chroma_location;
    switch (codecPars->field_order) {
    case AV_FIELD_TT:
    case AV_FIELD_BB:
    case AV_FIELD_TB:
    case AV_FIELD_BT:
      _videoInfo.isInterlaced = YES;
      break;
    default:
      _videoInfo.isInterlaced = NO;
      break;
    }

    const AVDOVIDecoderConfigurationRecord *doviConf = doviConfigForStream(videoStream);
    if (doviConf) {
      _videoInfo.isDolbyVision = YES;
      _videoInfo.doviProfile = doviConf->dv_profile;
      _videoInfo.doviCompatibilityID = doviConf->dv_bl_signal_compatibility_id;
    } else if (_enhancementStreamIndex >= 0) {
      const AVDOVIDecoderConfigurationRecord *elConf =
          doviConfigForStream(_formatContext->streams[_enhancementStreamIndex]);
      _videoInfo.isDolbyVision = YES;
      _videoInfo.doviProfile = elConf ? elConf->dv_profile : 7;
      _videoInfo.doviCompatibilityID = elConf ? elConf->dv_bl_signal_compatibility_id : 6;
    }

    const AVPacketSideData *cllSideData = av_packet_side_data_get(
        codecPars->coded_side_data, codecPars->nb_coded_side_data,
        AV_PKT_DATA_CONTENT_LIGHT_LEVEL);
    if (cllSideData && cllSideData->size >= sizeof(AVContentLightMetadata)) {
      const AVContentLightMetadata *cll =
          (const AVContentLightMetadata *)cllSideData->data;
      _videoInfo.maxContentLightLevel = cll->MaxCLL;
      _videoInfo.maxFrameAverageLightLevel = cll->MaxFALL;
    }

    const AVPacketSideData *mdSideData = av_packet_side_data_get(
        codecPars->coded_side_data, codecPars->nb_coded_side_data,
        AV_PKT_DATA_MASTERING_DISPLAY_METADATA);
    if (mdSideData && mdSideData->size >= sizeof(AVMasteringDisplayMetadata)) {
      const AVMasteringDisplayMetadata *md =
          (const AVMasteringDisplayMetadata *)mdSideData->data;
      if (md->has_luminance) {
        _videoInfo.masteringDisplayMaxLuminance =
            (double)av_q2d(md->max_luminance);
        _videoInfo.masteringDisplayMinLuminance =
            (double)av_q2d(md->min_luminance);
      }
    }

    const AVPixFmtDescriptor *pixFmtDesc =
        av_pix_fmt_desc_get((enum AVPixelFormat)codecPars->format);
    _videoInfo.bitsPerComponent = pixFmtDesc ? pixFmtDesc->comp[0].depth : 8;

    AVRational frameRate =
        av_guess_frame_rate(_formatContext, videoStream, NULL);
    if (frameRate.num && frameRate.den) {
      _videoInfo.frameRate = (double)frameRate.num / (double)frameRate.den;
    } else {
      _videoInfo.frameRate = 30.0;
    }

    _videoInfo.duration = [self playbackEndForStream:videoStream];

    AVRational sar = videoStream->sample_aspect_ratio;
    if (sar.num == 0 || sar.den == 0) {
      sar = codecPars->sample_aspect_ratio;
    }
    if (_dvdSession) {
      [_dvdSession sampleAspectRatioForWidth:codecPars->width
                                      height:codecPars->height
                                      outNum:&sar.num
                                      outDen:&sar.den];
    }
    _videoInfo.sampleAspectRatioNum = sar.num;
    _videoInfo.sampleAspectRatioDen = sar.den;
  } else {
    _videoInfo.width = 0;
    _videoInfo.height = 0;
    _videoInfo.codecName = @"none";
    _videoInfo.frameRate = 0;
    _videoInfo.duration = 0;
  }

  if (_discTitle || _blurayISOSession || _dvdSession) {
    // Disc titles reach FFmpeg as a concat script or a custom I/O stream; name the disc instead.
    BOOL camcorder = [_discTitle.identifier.pathExtension.lowercaseString isEqualToString:@"mpl"] ||
                     [_discTitle.concatScript.lowercaseString containsString:@"/avchd/"];
    _videoInfo.formatName = _dvdSession ? @"DVD-Video" : camcorder ? @"AVCHD" : @"Blu-ray";
  } else if (_formatContext->iformat) {
    const char *name = _formatContext->iformat->long_name
                           ? _formatContext->iformat->long_name
                           : _formatContext->iformat->name;
    _videoInfo.formatName = [NSString stringWithUTF8String:name];
  } else {
    _videoInfo.formatName = @"Unknown";
  }

  _videoInfo.containerBitRate = MAX(_formatContext->bit_rate, 0);
  _videoInfo.videoBitRate = _videoStreamIndex >= 0
      ? MAX(_formatContext->streams[_videoStreamIndex]->codecpar->bit_rate, 0) : 0;
  _videoInfo.audioBitRate = _audioStreamIndex >= 0
      ? MAX(_formatContext->streams[_audioStreamIndex]->codecpar->bit_rate, 0) : 0;

  if (_formatContext->duration > 0) {
    _videoInfo.duration = fmax(_videoInfo.duration, (double)_formatContext->duration / AV_TIME_BASE);
  }

  if (_audioStreamIndex >= 0) {
    AVStream *audioStream = _formatContext->streams[_audioStreamIndex];
    const AVCodec *audioCodec =
        avcodec_find_decoder(audioStream->codecpar->codec_id);
    if (audioCodec) {
      _videoInfo.audioCodecName =
          [NSString stringWithUTF8String:audioCodec->name];
    }
    _videoInfo.duration = fmax(_videoInfo.duration, [self playbackEndForStream:audioStream]);
    _videoInfo.audioSampleRate = audioStream->codecpar->sample_rate;
    _videoInfo.audioChannels = audioStream->codecpar->ch_layout.nb_channels;
  }
  const char *format = _formatContext->iformat->name;
  _videoInfo.networkSeekable = _videoInfo.duration > 0 &&
      ((_formatContext->pb && (_formatContext->pb->seekable & AVIO_SEEKABLE_NORMAL)) ||
       !strcmp(format, "hls") || !strcmp(format, "dash"));
}

#pragma mark - Metadata

- (nullable FFmpegDemuxerVideoInfo *)getVideoInfo {
  return _videoInfo;
}

- (NSDictionary<NSNumber *, NSNumber *> *)streamIndicesByTransportPID {
  NSMutableDictionary *indices = [NSMutableDictionary dictionary];
  if ((_discTitle || _blurayISOSession || _dvdSession) && _formatContext) {
    for (unsigned i = 0; i < _formatContext->nb_streams; ++i) {
      const AVStream *stream = _formatContext->streams[i];
      if (stream->id > 0)
        indices[@(stream->id)] = @(i);
    }
  }
  return indices;
}

- (NSArray<FFmpegVideoTrackInfo *> *)getVideoTracks {
  if (!_formatContext)
    return @[];

  NSMutableArray<FFmpegVideoTrackInfo *> *tracks = [NSMutableArray array];
  for (unsigned int i = 0; i < _formatContext->nb_streams; i++) {
    const AVStream *stream = _formatContext->streams[i];
    if (!isVideoTrack(stream))
      continue;
    if ((int)i == _enhancementStreamIndex ||
        ((int)i != _videoStreamIndex && [self enhancementStreamIndexForBaseStream:_videoStreamIndex] == (int)i))
      continue;
    const AVDOVIDecoderConfigurationRecord *streamConf = doviConfigForStream(stream);
    if (streamConf && streamConf->dv_profile == 7 && streamConf->el_present_flag && !streamConf->bl_present_flag)
      continue;

    FFmpegVideoTrackInfo *track = [[FFmpegVideoTrackInfo alloc] init];
    track.streamIndex = i;
    if (streamConf) {
      track.doviProfile = streamConf->dv_profile;
      track.doviCompatibilityID = streamConf->dv_bl_signal_compatibility_id;
    } else if ((int)i == _videoStreamIndex && _enhancementStreamIndex >= 0) {
      const AVDOVIDecoderConfigurationRecord *elConf =
          doviConfigForStream(_formatContext->streams[_enhancementStreamIndex]);
      track.doviProfile = elConf ? elConf->dv_profile : 7;
      track.doviCompatibilityID = elConf ? elConf->dv_bl_signal_compatibility_id : 6;
    }
    track.width = stream->codecpar->width;
    track.height = stream->codecpar->height;
    track.codecName = @(avcodec_get_name(stream->codecpar->codec_id));
    const AVDictionaryEntry *title = av_dict_get(stream->metadata, "title", NULL, 0);
    if (title)
      track.title = @(title->value);
    [tracks addObject:track];
  }
  return tracks;
}

- (NSArray<FFmpegChapterInfo *> *)getChapters {
  if (_blurayISOSession)
    return _blurayISOSession.chapters;
  if (_dvdSession)
    return _dvdSession.chapters;
  if (!_formatContext)
    return @[];

  NSMutableArray<FFmpegChapterInfo *> *chapters = [NSMutableArray array];
  double origin = (double)_mediaOrigin / AV_TIME_BASE;
  for (unsigned int i = 0; i < _formatContext->nb_chapters; i++) {
    const AVChapter *chapter = _formatContext->chapters[i];
    if (!chapter || chapter->start == AV_NOPTS_VALUE ||
        chapter->time_base.num <= 0 || chapter->time_base.den <= 0) {
      continue;
    }

    double units = av_q2d(chapter->time_base);
    double start = chapter->start * units - origin;
    if (start < 0 && chapter->end != AV_NOPTS_VALUE &&
        chapter->end * units <= origin) {
      continue;
    }

    FFmpegChapterInfo *info = [[FFmpegChapterInfo alloc] init];
    info.chapterID = chapter->id;
    info.startTime = MAX(0, start);
    const AVDictionaryEntry *title = av_dict_get(chapter->metadata, "title", NULL, 0);
    if (title)
      info.title = [NSString stringWithUTF8String:title->value];
    [chapters addObject:info];
  }
  return chapters;
}

- (NSArray<FFmpegFontAttachment *> *)getFontAttachments {
  if (!_formatContext)
    return @[];

  NSMutableArray<FFmpegFontAttachment *> *fonts = [NSMutableArray array];
  for (unsigned int i = 0; i < _formatContext->nb_streams; i++) {
    const AVStream *stream = _formatContext->streams[i];
    const AVCodecParameters *parameters = stream->codecpar;
    if (parameters->codec_type != AVMEDIA_TYPE_ATTACHMENT ||
        (parameters->codec_id != AV_CODEC_ID_TTF &&
         parameters->codec_id != AV_CODEC_ID_OTF) ||
        !parameters->extradata || parameters->extradata_size <= 0) {
      continue;
    }

    const AVDictionaryEntry *entry =
        av_dict_get(stream->metadata, "filename", NULL, 0);
    NSString *filename =
        entry ? [NSString stringWithUTF8String:entry->value] : nil;
    if (filename.length == 0) {
      NSString *extension = parameters->codec_id == AV_CODEC_ID_OTF ? @"otf" : @"ttf";
      filename = [NSString stringWithFormat:@"attachment-%u.%@", i, extension];
    }

    NSData *data = [NSData dataWithBytes:parameters->extradata
                                  length:parameters->extradata_size];
    [fonts addObject:[[FFmpegFontAttachment alloc] initWithFilename:filename
                                                              data:data]];
  }
  return fonts;
}

- (int)videoCodecId {
  if (!_formatContext || _videoStreamIndex < 0)
    return 0;
  return _formatContext->streams[_videoStreamIndex]->codecpar->codec_id;
}

- (int32_t)timeBaseNum {
  if (!_formatContext || _videoStreamIndex < 0)
    return 1;
  return _formatContext->streams[_videoStreamIndex]->time_base.num;
}

- (int32_t)timeBaseDen {
  if (!_formatContext || _videoStreamIndex < 0)
    return 1;
  return _formatContext->streams[_videoStreamIndex]->time_base.den;
}

- (nullable NSDictionary<NSString *, id> *)getDecoderConfig {
  if (!_formatContext) {
    return nil;
  }

  NSMutableDictionary *config = [NSMutableDictionary dictionary];

  if (_discTitle)
    config[@"discClipRanges"] = @YES;

  if (_videoStreamIndex >= 0) {
    AVStream *videoStream = _formatContext->streams[_videoStreamIndex];
    AVCodecParameters *codecPars = videoStream->codecpar;

    config[@"videoCodecId"] = @(codecPars->codec_id);
    config[@"width"] = @(codecPars->width);
    config[@"height"] = @(codecPars->height);
    config[@"pixelFormat"] = @(codecPars->format);
    config[@"videoTimeBaseNum"] = @(videoStream->time_base.num);
    config[@"videoTimeBaseDen"] = @(videoStream->time_base.den);

    if (codecPars->extradata && codecPars->extradata_size > 0) {
      config[@"videoExtradata"] =
          [NSData dataWithBytes:codecPars->extradata
                         length:codecPars->extradata_size];
    }

    const AVPacketSideData *enhancement = av_packet_side_data_get(
        codecPars->coded_side_data, codecPars->nb_coded_side_data, AV_PKT_DATA_HEVC_CONF);
    if (enhancement && enhancement->size > 0) {
      config[@"enhancementExtradata"] =
          [NSData dataWithBytes:enhancement->data length:enhancement->size];
    } else if (_enhancementStreamIndex >= 0) {
      const AVCodecParameters *elPars = _formatContext->streams[_enhancementStreamIndex]->codecpar;
      if (elPars->extradata && elPars->extradata_size > 0) {
        config[@"enhancementExtradata"] =
            [NSData dataWithBytes:elPars->extradata length:elPars->extradata_size];
      }
    }

    config[@"colorPrimaries"] = @(codecPars->color_primaries);
    config[@"colorTransfer"] = @(codecPars->color_trc);
    config[@"colorSpace"] = @(codecPars->color_space);
    config[@"colorRange"] = @(codecPars->color_range);
    config[@"chromaLocation"] = @(codecPars->chroma_location);
    config[@"sampleAspectRatioNum"] = @(_videoInfo.sampleAspectRatioNum);
    config[@"sampleAspectRatioDen"] = @(_videoInfo.sampleAspectRatioDen);

    // Use the same validated record for stream information and decoder setup.
    const AVDOVIDecoderConfigurationRecord *doviConf = doviConfigForStream(videoStream);
    if (!doviConf && _enhancementStreamIndex >= 0)
      doviConf = doviConfigForStream(_formatContext->streams[_enhancementStreamIndex]);
    if (doviConf) {
      config[@"dolbyVisionConfig"] = [NSData dataWithBytes:doviConf length:sizeof(*doviConf)];
      config[@"isDolbyVision"] = @YES;
      config[@"doviProfile"] = @(doviConf->dv_profile);
    } else if (_enhancementStreamIndex >= 0) {
      config[@"isDolbyVision"] = @YES;
      config[@"doviProfile"] = @(7);
    }

    const AVPacketSideData *ambient = av_packet_side_data_get(
        codecPars->coded_side_data, codecPars->nb_coded_side_data,
        AV_PKT_DATA_AMBIENT_VIEWING_ENVIRONMENT);
    if (ambient && ambient->size >= sizeof(AVAmbientViewingEnvironment)) {
      config[@"ambientViewingEnvironment"] =
          [NSData dataWithBytes:ambient->data length:ambient->size];
    }

    AVRational frameRate =
        av_guess_frame_rate(_formatContext, videoStream, NULL);
    if (frameRate.num && frameRate.den) {
      config[@"frameRate"] = @((double)frameRate.num / (double)frameRate.den);
    }

    if (videoStream->duration != AV_NOPTS_VALUE) {
      config[@"duration"] =
          @((double)videoStream->duration * av_q2d(videoStream->time_base));
    }
  }

  if (_audioStreamIndex >= 0) {
    AVStream *audioStream = _formatContext->streams[_audioStreamIndex];
    AVCodecParameters *audioPars = audioStream->codecpar;

    config[@"audioCodecId"] = @(audioPars->codec_id);
    config[@"audioCodecName"] = @(avcodec_get_name(audioPars->codec_id));
    config[@"audioDTSHDMA"] = @(isDTSHDMasterAudio(audioPars));
    config[@"audioTrueHDAtmos"] = @(audioPars->codec_id == AV_CODEC_ID_TRUEHD &&
                               audioPars->profile == AV_PROFILE_TRUEHD_ATMOS);
    config[@"audioStreamIndex"] = @(_audioStreamIndex);
    config[@"audioSampleRate"] = @(audioPars->sample_rate);
    config[@"audioChannels"] = @(audioPars->ch_layout.nb_channels);
    config[@"audioTimeBaseNum"] = @(audioStream->time_base.num);
    config[@"audioTimeBaseDen"] = @(audioStream->time_base.den);

    if (audioPars->extradata && audioPars->extradata_size > 0) {
      config[@"audioExtradata"] =
          [NSData dataWithBytes:audioPars->extradata
                         length:audioPars->extradata_size];
    }
  }

  if (_subtitleStreamIndex >= 0) {
    AVStream *subStream = _formatContext->streams[_subtitleStreamIndex];
    AVCodecParameters *subPars = subStream->codecpar;

    config[@"subtitleCodecId"] = @(subPars->codec_id);
    config[@"subtitleStreamIndex"] = @(_subtitleStreamIndex);
    config[@"subtitleTimeBaseNum"] = @(subStream->time_base.num);
    config[@"subtitleTimeBaseDen"] = @(subStream->time_base.den);

    if (subPars->extradata && subPars->extradata_size > 0) {
      config[@"subtitleExtradata"] =
          [NSData dataWithBytes:subPars->extradata
                         length:subPars->extradata_size];
    }
  }

  if (!config[@"duration"] && _formatContext->duration != AV_NOPTS_VALUE) {
    config[@"duration"] = @((double)_formatContext->duration / AV_TIME_BASE);
  }

  return config;
}

- (nullable NSDictionary<NSString *, id> *)getAudioDecoderConfigForStream:
    (int)streamIndex {
  if (!_formatContext) {
    return nil;
  }

  if (streamIndex < 0 ||
      (unsigned int)streamIndex >= _formatContext->nb_streams) {
    return nil;
  }

  AVStream *stream = _formatContext->streams[streamIndex];
  AVCodecParameters *codecPars = stream->codecpar;

  if (codecPars->codec_type != AVMEDIA_TYPE_AUDIO) {
    return nil;
  }

  NSMutableDictionary *config = [NSMutableDictionary dictionary];

  config[@"audioCodecId"] = @(codecPars->codec_id);
  config[@"audioCodecName"] = @(avcodec_get_name(codecPars->codec_id));
  config[@"audioDTSHDMA"] = @(isDTSHDMasterAudio(codecPars));
  config[@"audioTrueHDAtmos"] = @(codecPars->codec_id == AV_CODEC_ID_TRUEHD &&
                             codecPars->profile == AV_PROFILE_TRUEHD_ATMOS);
  config[@"audioSampleRate"] = @(codecPars->sample_rate);
  config[@"audioChannels"] = @(codecPars->ch_layout.nb_channels);
  config[@"audioTimeBaseNum"] = @(stream->time_base.num);
  config[@"audioTimeBaseDen"] = @(stream->time_base.den);
  config[@"audioStreamIndex"] = @(streamIndex);

  if (codecPars->extradata && codecPars->extradata_size > 0) {
    config[@"audioExtradata"] =
        [NSData dataWithBytes:codecPars->extradata
                       length:codecPars->extradata_size];
  }

  return config;
}

- (nullable NSDictionary<NSString *, id> *)getSubtitleDecoderConfigForStream:
    (int)streamIndex {
  if (!_formatContext) {
    return nil;
  }

  if (streamIndex < 0 ||
      (unsigned int)streamIndex >= _formatContext->nb_streams) {
    return nil;
  }

  AVStream *stream = _formatContext->streams[streamIndex];
  AVCodecParameters *codecPars = stream->codecpar;

  if (codecPars->codec_type != AVMEDIA_TYPE_SUBTITLE) {
    return nil;
  }

  NSMutableDictionary *config = [NSMutableDictionary dictionary];

  config[@"subtitleCodecId"] = @(codecPars->codec_id);
  config[@"subtitleStreamIndex"] = @(streamIndex);
  config[@"subtitleWidth"] = @(codecPars->width);
  config[@"subtitleHeight"] = @(codecPars->height);
  config[@"subtitleTimeBaseNum"] = @(stream->time_base.num);
  config[@"subtitleTimeBaseDen"] = @(stream->time_base.den);

  if (codecPars->extradata && codecPars->extradata_size > 0) {
    config[@"subtitleExtradata"] =
        [NSData dataWithBytes:codecPars->extradata
                       length:codecPars->extradata_size];
  }

  return config;
}

#pragma mark - Demuxing

// Keep reference pictures from outside the edit range available to the decoder.
static BOOL applyDiscClipRange(AVPacket *packet, const AVStream *stream) {
  DiscClipRange range;
  if (!readDiscClipRange(packet, &range))
    return YES;
  int64_t preroll = av_rescale_q(range.prerollUS, AV_TIME_BASE_Q, stream->time_base);
  if (packet->dts != AV_NOPTS_VALUE)
    packet->dts = av_sat_sub64(packet->dts, preroll);
  if (packet->pts == AV_NOPTS_VALUE)
    return YES;
  packet->pts = av_sat_sub64(packet->pts, preroll);
  int64_t start = av_rescale_q(range.startUS, AV_TIME_BASE_Q, stream->time_base);
  int64_t end = av_rescale_q(range.endUS, AV_TIME_BASE_Q, stream->time_base);
  if (stream->codecpar->codec_type == AVMEDIA_TYPE_VIDEO) {
    if (packet->pts < start || packet->pts >= end)
      packet->flags |= AV_PKT_FLAG_DISCARD;
    return YES;
  }

  if (stream->codecpar->codec_type != AVMEDIA_TYPE_AUDIO)
    return packet->pts < end;
  int64_t packetEnd = av_sat_add64(packet->pts, packet->duration);
  if (packet->pts >= end || (packet->duration > 0 && packetEnd <= start))
    return NO;
  int rate = stream->codecpar->sample_rate;
  if (rate <= 0 || packet->duration <= 0 || (packet->pts >= start && packetEnd <= end))
    return YES;

  AVRational samples = {1, rate};
  int64_t leading = av_rescale_q_rnd(FFMAX(0, av_sat_sub64(start, packet->pts)),
                                    stream->time_base, samples, AV_ROUND_UP);
  int64_t trailing = av_rescale_q_rnd(FFMAX(0, av_sat_sub64(packetEnd, end)),
                                     stream->time_base, samples, AV_ROUND_UP);
  size_t size = 0;

  uint8_t *skip = av_packet_get_side_data(packet, AV_PKT_DATA_SKIP_SAMPLES, &size);
  if (!skip || size < 10) {
    skip = av_packet_new_side_data(packet, AV_PKT_DATA_SKIP_SAMPLES, 10);
    if (!skip)
      return YES;
    memset(skip, 0, 10);
  }
  AV_WL32(skip, FFMIN(UINT32_MAX, FFMAX(AV_RL32(skip), leading)));
  AV_WL32(skip + 4, FFMIN(UINT32_MAX, FFMAX(AV_RL32(skip + 4), trailing)));
  return YES;
}

// FFmpeg keeps an I/O context's last error and reports it again at the real end of the file.
- (void)forgetIOErrorIfInterruptedOnly:(BOOL)interruptedOnly {
  for (AVFormatContext *context : {_formatContext, _indexedClip}) {
    AVIOContext *io = context ? context->pb : NULL;
    if (io && io->error < 0 && (!interruptedOnly || io->error == AVERROR_EXIT)) {
      io->error = 0;
      io->eof_reached = 0;
    }
  }
}

// The concat demuxer takes a clip it can no longer read for a finished one, as when a network volume goes away.
- (int)statusAtTitleEnd {
  int failure = _discTitle ? [_discTitle finalClipError] : 0;
  return failure ? AVERROR(failure) : AVERROR_EOF;
}

// Separate MPEG-TS demuxer for indexed clip, resuming title after edit; stream indices stay title's.
- (int)readTitlePacket:(AVPacket *)packet {
  if (_indexedEndOfTitle)
    return AVERROR_EOF;
  if (![self shouldInterruptIO])
    [self forgetIOErrorIfInterruptedOnly:YES];
  if (!_indexedClip) {
    int result = av_read_frame(_formatContext, packet);
    if (result == AVERROR_EOF)
      result = [self statusAtTitleEnd];
    if (result >= 0 && _blurayISOSession) {
      [_blurayISOSession rebasePacket:packet stream:_formatContext->streams[packet->stream_index]];
    } else if (result >= 0 && _dvdSession) {
      [_dvdSession rebasePacket:packet stream:_formatContext->streams[packet->stream_index]];
    }
    return result;
  }

  int result = av_read_frame(_indexedClip, packet);
  if (result >= 0) {
    const AVStream *source = _indexedClip->streams[packet->stream_index];
    int64_t time = packet->dts == AV_NOPTS_VALUE ? packet->pts : packet->dts;
    int64_t out = av_rescale_q(_indexedPoint.sourceEndUS, AV_TIME_BASE_Q, source->time_base);
    if (time != AV_NOPTS_VALUE && time >= out) {
      av_packet_unref(packet);
      result = AVERROR_EOF;
    } else {
      for (unsigned i = 0; i < _formatContext->nb_streams; ++i) {
        const AVStream *stream = _formatContext->streams[i];
        if (stream->id != source->id || stream->codecpar->codec_id != source->codecpar->codec_id)
          continue;
        av_packet_rescale_ts(packet, source->time_base, stream->time_base);
        int64_t shift = av_rescale_q(_indexedPoint.titleStartUS - _indexedPoint.sourceStartUS,
                                     AV_TIME_BASE_Q, stream->time_base);
        if (packet->pts != AV_NOPTS_VALUE) packet->pts = av_sat_add64(packet->pts, shift);
        if (packet->dts != AV_NOPTS_VALUE) packet->dts = av_sat_add64(packet->dts, shift);
        packet->stream_index = i;
        AVDictionary *metadata = NULL;
        av_dict_set_int(&metadata, "player.clip_start", _indexedPoint.titleStartUS, 0);
        av_dict_set_int(&metadata, "player.clip_duration", _indexedPoint.titleEndUS - _indexedPoint.titleStartUS, 0);
        av_dict_set_int(&metadata, "player.clip_preroll", 0, 0);
        size_t size = 0;
        uint8_t *data = av_packet_pack_dictionary(metadata, &size);
        av_dict_free(&metadata);
        if (!data || av_packet_add_side_data(packet, AV_PKT_DATA_STRINGS_METADATA, data, size) < 0) {
          av_free(data);
          av_packet_unref(packet);
          return AVERROR(ENOMEM);
        }
        return 0;
      }
      av_packet_unref(packet);
      return AVERROR(EAGAIN);
    }
  }
  if (result != AVERROR_EOF)
    return result;
  int64_t next = _indexedPoint.titleEndUS;
  BOOL ended = next >= llround(_discTitle.duration * AV_TIME_BASE);
  // Keep the clip until the title has moved past it, or a read after a failed seek would resume at the wrong place.
  result = ended ? [self statusAtTitleEnd]
                 : avformat_seek_file(_formatContext, -1, INT64_MIN, next, next, 0);
  if (result < 0 && result != AVERROR_EOF)
    return result;
  avformat_close_input(&_indexedClip);
  _indexedPoint = nil;
  if (_layerMuxer)
    _layerMuxer->reset();
  if (result == AVERROR_EOF) {
    _indexedEndOfTitle = YES;
    return AVERROR_EOF;
  }
  return av_read_frame(_formatContext, packet);
}

- (BOOL)openIndexedClip:(DiscSeekPoint *)point reference:(int)reference {
  NSNumber *size;
  if (![point.clipURL getResourceValue:&size forKey:NSURLFileSizeKey error:nil] ||
      point.byteOffset < 0 || point.byteOffset >= size.longLongValue)
    return NO;

  // A CPI packet number addresses a 192-byte M2TS packet, including its prefix.
  FILE *file = fopen(point.clipURL.fileSystemRepresentation, "rb");
  if (!file)
    return NO;
  uint8_t header[192 + 5];
  BOOL aligned = fseeko(file, point.byteOffset, SEEK_SET) == 0 &&
      fread(header, 1, sizeof(header), file) == sizeof(header) &&
      header[4] == 0x47 && header[196] == 0x47;
  fclose(file);
  if (!aligned)
    return NO;

  AVFormatContext *input = avformat_alloc_context();
  if (!input)
    return NO;
  input->interrupt_callback = _formatContext->interrupt_callback;
  input->skip_initial_bytes = point.byteOffset;
  const AVInputFormat *format = av_find_input_format("mpegts");
  int result = avformat_open_input(&input, point.clipURL.fileSystemRepresentation, format, NULL);
  if (result >= 0)
    result = avformat_find_stream_info(input, NULL);
  if (result >= 0) {
    const AVStream *video = _formatContext->streams[reference];
    for (unsigned i = 0; i < input->nb_streams; ++i) {
      const AVStream *candidate = input->streams[i];
      if (candidate->id == video->id && candidate->codecpar->codec_id == video->codecpar->codec_id) {
        _indexedClip = input;
        _indexedPoint = point;
        return YES;
      }
    }
  }
  avformat_close_input(&input);
  return NO;
}

- (void)clearRawStartupPackets {
  for (AVPacket *pkt : _rawStartupPackets)
    av_packet_free(&pkt);
  _rawStartupPackets.clear();
}

- (nullable FFmpegDemuxerPacket *)readPacketWithStatus:(FFmpegDemuxReadStatus *)status
                                                 code:(int *)code
                                            videoOnly:(BOOL)videoOnly
                                            skipAudio:(BOOL)skipAudio
                                         audioEndFloor:(double)audioEndFloor {
  if (!_formatContext) {
    *status = FFmpegDemuxReadStatusEndOfFile;
    *code = AVERROR_EOF;
    return nil;
  }

  if ([self shouldInterruptIO]) {
    *code = AVERROR_EXIT;
    *status = FFmpegDemuxReadStatusInterrupted;
    return nil;
  }

  if (_layerMuxer && _layerMuxer->pop(_packet, false)) {
    FFmpegDemuxerPacket *packet = [self createPacketFromAV:_packet
                                                   isVideo:YES
                                                   isAudio:NO
                                                isSubtitle:NO];
    av_packet_unref(_packet);
    *code = 0;
    *status = FFmpegDemuxReadStatusPacket;
    return packet;
  }

  while (_startupPacketIndex < _startupPackets.count) {
    FFmpegDemuxerPacket *packet = _startupPackets[_startupPacketIndex++];
    if (_startupPacketIndex == _startupPackets.count) {
      _startupPackets = nil;
      _startupPacketIndex = 0;
    }
    if (packet.streamIndex == _videoStreamIndex ||
        (!videoOnly && ((!skipAudio && packet.streamIndex == _audioStreamIndex) ||
                        packet.streamIndex == _subtitleStreamIndex ||
                        packet.streamIndex == _secondarySubtitleStreamIndex))) {
      *code = 0;
      *status = FFmpegDemuxReadStatusPacket;
      return packet;
    }
  }

  // Yield after a batch of skipped packets so cancellation and track changes can run.
  for (int i = 0; i < 128; i++) {
    int result = 0;
    BOOL fromStartup = NO;
    if (!_rawStartupPackets.empty()) {
      AVPacket *raw = _rawStartupPackets.front();
      _rawStartupPackets.pop_front();
      av_packet_move_ref(_packet, raw);
      av_packet_free(&raw);
      fromStartup = YES;
    } else {
      result = [self shouldInterruptIO] ? AVERROR_EXIT
                                         : [self readTitlePacket:_packet];
    }
    if (result < 0) {
      if (result == AVERROR_EOF && _layerMuxer && _layerMuxer->pop(_packet, true)) {
        FFmpegDemuxerPacket *packet = [self createPacketFromAV:_packet
                                                       isVideo:YES
                                                       isAudio:NO
                                                    isSubtitle:NO];
        av_packet_unref(_packet);
        *code = 0;
        *status = FFmpegDemuxReadStatusPacket;
        return packet;
      }
      *code = result;
      if (result == AVERROR_EXIT || [self shouldInterruptIO]) {
        *status = FFmpegDemuxReadStatusInterrupted;
      } else if (result == AVERROR_EOF) {
        *status = FFmpegDemuxReadStatusEndOfFile;
      } else if (result == AVERROR(EAGAIN)) {
        *status = FFmpegDemuxReadStatusRetry;
      } else {
        *status = FFmpegDemuxReadStatusFailed;
      }
      return nil;
    }

    BOOL isVideo = _packet->stream_index == _videoStreamIndex;
    BOOL isEnhancement = _packet->stream_index == _enhancementStreamIndex;
    BOOL isAudio = _packet->stream_index == _audioStreamIndex;
    BOOL isSubtitle = _packet->stream_index == _subtitleStreamIndex ||
                      _packet->stream_index == _secondarySubtitleStreamIndex ||
                      (_subtitlesOnly && _formatContext->streams[_packet->stream_index]->codecpar->codec_type ==
                                             AVMEDIA_TYPE_SUBTITLE);
    if (!fromStartup && _discTitle && (isVideo || isEnhancement || isAudio || isSubtitle) &&
        !applyDiscClipRange(_packet, _formatContext->streams[_packet->stream_index])) {
      av_packet_unref(_packet);
      continue;
    }
    if (_layerMuxer && (isVideo || isEnhancement)) {
      if (isVideo)
        _layerMuxer->pushBase(_packet);
      else
        _layerMuxer->pushEnhancement(_packet);
      av_packet_unref(_packet);
      if (_layerMuxer->pop(_packet, false)) {
        FFmpegDemuxerPacket *packet = [self createPacketFromAV:_packet
                                                       isVideo:YES
                                                       isAudio:NO
                                                    isSubtitle:NO];
        av_packet_unref(_packet);
        *code = 0;
        *status = FFmpegDemuxReadStatusPacket;
        return packet;
      }
      continue;
    }
    // Match the Swift seek filter before allocating wrappers for old audio.
    if (!videoOnly && !skipAudio && isAudio && isfinite(audioEndFloor) && _packet->pts != AV_NOPTS_VALUE) {
      AVRational timeBase = _formatContext->streams[_audioStreamIndex]->time_base;
      int64_t origin = av_rescale_q(_mediaOrigin, AV_TIME_BASE_Q, timeBase);
      double secondsPerTick = av_q2d(timeBase);
      double start = av_sat_sub64(_packet->pts, origin) * secondsPerTick;
      double duration = fmax(0, _packet->duration * secondsPerTick);
      if (start + duration < audioEndFloor) {
        av_packet_unref(_packet);
        continue;
      }
    }
    if (isVideo || (!videoOnly && (isSubtitle || (isAudio && !skipAudio)))) {
      FFmpegDemuxerPacket *packet = [self createPacketFromAV:_packet
                                                     isVideo:isVideo
                                                     isAudio:isAudio
                                                  isSubtitle:isSubtitle];
      av_packet_unref(_packet);
      *code = 0;
      *status = FFmpegDemuxReadStatusPacket;
      return packet;
    }
    av_packet_unref(_packet);
  }

  *code = 0;
  *status = FFmpegDemuxReadStatusSkipped;
  return nil;
}

#pragma mark - Seeking

- (int)seekToTime:(double)seconds {
  int reference = _videoStreamIndex >= 0 ? _videoStreamIndex : _audioStreamIndex;
  if (!_formatContext || reference < 0 || !isfinite(seconds) ||
      fabs(seconds) >= INT64_MAX / (double)AV_TIME_BASE) {
    return AVERROR(EINVAL);
  }
  if ([self shouldInterruptIO]) {
    return AVERROR_EXIT;
  }
  [self forgetIOErrorIfInterruptedOnly:NO];

  if (_blurayISOSession || _dvdSession) {
    avformat_flush(_formatContext);
    int64_t flushPos = (_formatContext->pb ? _formatContext->pb->pos : 0) + 131072;
    if (_formatContext->pb) {
      if (_blurayISOSession) _blurayISOSession.allowAVIOSeek = YES;
      if (_dvdSession) _dvdSession.allowAVIOSeek = YES;
      int64_t seeked = avio_seek(_formatContext->pb, flushPos, SEEK_SET);
      if (_blurayISOSession) _blurayISOSession.allowAVIOSeek = NO;
      if (_dvdSession) _dvdSession.allowAVIOSeek = NO;
      if (seeked >= 0)
        flushPos = seeked;
    }
    BOOL ok = _blurayISOSession
        ? [_blurayISOSession seekToTime:seconds nextVirtualPos:flushPos]
        : [_dvdSession seekToTime:seconds nextVirtualPos:flushPos];
    if (!ok)
      return AVERROR(EINVAL);
    _startupPackets = nil;
    _startupPacketIndex = 0;
    [self clearRawStartupPackets];
    if (_layerMuxer)
      _layerMuxer->reset();
    return 0;
  }

  avformat_close_input(&_indexedClip);
  _indexedPoint = nil;
  _indexedEndOfTitle = NO;
  DiscSeekPoint *point = _videoStreamIndex >= 0
      ? [_discTitle seekPointAtTime:seconds videoPID:_formatContext->streams[reference]->id] : nil;
  if (point && [self openIndexedClip:point reference:reference]) {
    _startupPackets = nil;
    _startupPacketIndex = 0;
    [self clearRawStartupPackets];
    if (_layerMuxer)
      _layerMuxer->reset();
    return 0;
  }
  if ([self shouldInterruptIO])
    return AVERROR_EXIT;
  AVRational timeBase = _formatContext->streams[reference]->time_base;
  int64_t origin = av_rescale_q(_mediaOrigin, AV_TIME_BASE_Q, timeBase);
  int64_t elapsed = av_rescale_q_rnd((int64_t)floor(seconds * AV_TIME_BASE),
                                     AV_TIME_BASE_Q, timeBase, AV_ROUND_DOWN);
  int64_t target = av_sat_add64(origin, elapsed);
  // First Matroska seek loads cues; streams whose index grows are cue-indexed, others have partial entries.
  BOOL checksCues = !_subtitleCuesChecked && _formatContext->iformat &&
                    strstr(_formatContext->iformat->name, "matroska");
  std::vector<int> entriesBefore;
  if (checksCues) {
    for (unsigned int i = 0; i < _formatContext->nb_streams; i++)
      entriesBefore.push_back(avformat_index_get_entries_count(_formatContext->streams[i]));
  }
  int result = avformat_seek_file(_formatContext, reference, INT64_MIN, target, target, 0);
  if (checksCues && result >= 0) {
    _subtitleCuesChecked = YES;
    for (unsigned int i = 0; i < _formatContext->nb_streams && i < entriesBefore.size(); i++) {
      AVStream *stream = _formatContext->streams[i];
      if (stream->codecpar->codec_type == AVMEDIA_TYPE_SUBTITLE &&
          avformat_index_get_entries_count(stream) > entriesBefore[i]) {
        [_cueIndexedSubtitleStreams addIndex:i];
      }
    }
  }
  if (result >= 0) {
    _startupPackets = nil;
    _startupPacketIndex = 0;
    [self clearRawStartupPackets];
    if (_layerMuxer)
      _layerMuxer->reset();
  }
  return result;
}

- (double)nextKeyframeTimeAfter:(double)seconds {
  if (!_formatContext || _videoStreamIndex < 0 || !isfinite(seconds) ||
      _blurayISOSession || _dvdSession || _discTitle || _indexedClip) {
    return NAN;
  }
  AVStream *stream = _formatContext->streams[_videoStreamIndex];
  if (avformat_index_get_entries_count(stream) <= 0) {
    return NAN;
  }
  AVRational timeBase = stream->time_base;
  int64_t origin = av_rescale_q(_mediaOrigin, AV_TIME_BASE_Q, timeBase);
  int64_t elapsed = av_rescale_q_rnd((int64_t)ceil((seconds + 0.001) * AV_TIME_BASE),
                                     AV_TIME_BASE_Q, timeBase, AV_ROUND_UP);
  int64_t wanted = av_sat_add64(origin, elapsed);
  int idx = av_index_search_timestamp(stream, wanted, 0);
  if (idx < 0) {
    return NAN;
  }
  const AVIndexEntry *entry = avformat_index_get_entry(stream, idx);
  if (!entry || !(entry->flags & AVINDEX_KEYFRAME)) {
    return NAN;
  }
  double time = av_sat_sub64(entry->timestamp, origin) * av_q2d(timeBase);
  return isfinite(time) && time > seconds ? time : NAN;
}

/// Preroll scan start from cue index: before latest two blocks at/before seconds; -INFINITY if none, NAN if unindexed.
- (double)subtitleIndexedScanStartForStream:(int)index time:(double)seconds lookback:(double)lookback {
  if (index < 0 || !_formatContext || index >= (int)_formatContext->nb_streams || _discTitle ||
      _blurayISOSession || _dvdSession || _indexedClip) {
    return NAN;
  }
  AVStream *stream = _formatContext->streams[index];
  if (![_cueIndexedSubtitleStreams containsIndex:index] ||
      avformat_index_get_entries_count(stream) <= 0) {
    return NAN;
  }
  AVRational timeBase = stream->time_base;
  int64_t origin = av_rescale_q(_mediaOrigin, AV_TIME_BASE_Q, timeBase);
  int64_t wanted = av_sat_add64(origin, av_rescale_q((int64_t)floor((seconds + 0.25) * AV_TIME_BASE),
                                                     AV_TIME_BASE_Q, timeBase));
  int latest = av_index_search_timestamp(stream, wanted, AVSEEK_FLAG_BACKWARD);
  if (latest < 0) return -INFINITY;
  const AVIndexEntry *entry = avformat_index_get_entry(stream, latest > 0 ? latest - 1 : latest);
  if (!entry) return NAN;
  double time = av_sat_sub64(entry->timestamp, origin) * av_q2d(timeBase);
  if (!isfinite(time)) return NAN;
  const AVIndexEntry *last = avformat_index_get_entry(stream, latest);
  double lastTime = last ? av_sat_sub64(last->timestamp, origin) * av_q2d(timeBase) : time;
  if (lastTime < seconds - lookback) return -INFINITY;
  return fmax(time, seconds - lookback) - 0.5;
}

- (NSArray<FFmpegDemuxerPacket *> *)subtitlePrerollForTime:(double)seconds lookback:(double)lookback {
  return [self subtitlePacketsFrom:seconds to:seconds lookback:lookback byteLimit:96 * 1024 * 1024];
}

- (NSArray<FFmpegDemuxerPacket *> *)subtitlePacketsFrom:(double)start to:(double)end lookback:(double)lookback {
  return [self subtitlePacketsFrom:start to:end lookback:lookback byteLimit:INT64_MAX];
}

- (BOOL)isSubtitleStreamIndexed:(int)streamIndex {
  if (!_formatContext || streamIndex < 0 || streamIndex >= (int)_formatContext->nb_streams) return NO;
  if (!_subtitleCuesChecked && _formatContext->iformat && strstr(_formatContext->iformat->name, "matroska") &&
      [self seekToTime:0] < 0) {
    return NO;
  }
  return !isnan([self subtitleIndexedScanStartForStream:streamIndex time:0 lookback:0]);
}

/// Subtitle packets from start - lookback (or cue scan start) beginning by end; stop past end or byteLimit.
- (NSArray<FFmpegDemuxerPacket *> *)subtitlePacketsFrom:(double)seconds
                                                     to:(double)end
                                               lookback:(double)lookback
                                              byteLimit:(int64_t)byteLimit {
  if (!_formatContext || (_subtitleStreamIndex < 0 && _secondarySubtitleStreamIndex < 0)) return @[];
  // Indexed tracks scan from cues still showing rather than the whole video lookback.
  double scanStart = seconds - lookback;
  // The scan seeks anyway; seeking first loads Matroska's cues, so the index can be used.
  BOOL cuesPending = !_subtitleCuesChecked && _formatContext->iformat &&
                     strstr(_formatContext->iformat->name, "matroska");
  if (cuesPending && [self seekToTime:fmax(-1, scanStart)] < 0) return @[];
  BOOL indexed = YES;
  double earliest = INFINITY;
  for (int stream : {_subtitleStreamIndex, _secondarySubtitleStreamIndex}) {
    if (stream < 0) continue;
    double start = [self subtitleIndexedScanStartForStream:stream time:seconds lookback:lookback];
    if (isnan(start)) {
      indexed = NO;
      break;
    }
    if (isfinite(start)) earliest = fmin(earliest, start);
  }
  if (indexed) {
    // No indexed block in lookback: only blocks after seconds are wanted (for a range).
    if (!isfinite(earliest)) {
      if (end <= seconds) return @[];
      earliest = seconds - 0.5;
    }
    scanStart = fmax(scanStart, earliest);
  }
  if ([self seekToTime:fmax(-1, scanStart)] < 0) return @[];

  int reference = _videoStreamIndex >= 0 ? _videoStreamIndex : _audioStreamIndex;
  NSMutableArray<FFmpegDemuxerPacket *> *packets = [NSMutableArray array];
  int64_t bytes = 0;
  for (int attempts = 0; attempts < 100000 && bytes < byteLimit && ![self shouldInterruptIO]; ++attempts) {
    int result = [self readTitlePacket:_packet];
    if (result == AVERROR(EAGAIN)) continue;
    if (result < 0) break;
    bytes += _packet->size;
    int index = _packet->stream_index;
    if (_discTitle && !applyDiscClipRange(_packet, _formatContext->streams[index])) {
      av_packet_unref(_packet);
      continue;
    }
    BOOL isSubtitle = index == _subtitleStreamIndex || index == _secondarySubtitleStreamIndex;
    if (isSubtitle || index == reference) {
      AVRational timeBase = _formatContext->streams[index]->time_base;
      int64_t timestamp = isSubtitle || _packet->dts == AV_NOPTS_VALUE
                              ? _packet->pts : _packet->dts;
      double time = timestamp == AV_NOPTS_VALUE ? NAN
                    : timestamp * av_q2d(timeBase) - (double)_mediaOrigin / AV_TIME_BASE;
      if (isSubtitle && (!isfinite(time) || time <= end + 0.25)) {
        [packets addObject:[self createPacketFromAV:_packet isVideo:NO isAudio:NO isSubtitle:YES]];
      } else if (index == reference && time > end + 0.5) {
        av_packet_unref(_packet);
        break;
      }
    }
    av_packet_unref(_packet);
  }
  return packets;
}

- (NSArray<FFmpegDemuxerPacket *> *)allSubtitlePacketsForStream:(int)streamIndex error:(NSError **)error {
  if (!_formatContext || streamIndex < 0 || streamIndex >= (int)_formatContext->nb_streams) return @[];
  if (_formatContext->streams[streamIndex]->codecpar->codec_type != AVMEDIA_TYPE_SUBTITLE) return @[];

  for (unsigned int i = 0; i < _formatContext->nb_streams; i++) {
    _formatContext->streams[i]->discard = ((int)i == streamIndex) ? AVDISCARD_DEFAULT : AVDISCARD_ALL;
  }

  NSMutableArray<FFmpegDemuxerPacket *> *packets = [NSMutableArray array];
  int failure = [self seekToTime:0];
  if (failure >= 0) {
    while (![self shouldInterruptIO]) {
      int result = [self readTitlePacket:_packet];
      if (result == AVERROR(EAGAIN)) continue;
      if (result < 0) {
        // Some demuxers report a failed read as the end of the file; the I/O context keeps the cause.
        const AVIOContext *io = _indexedClip ? _indexedClip->pb : _formatContext->pb;
        if (io) {
          if (io->error < 0 && io->error != AVERROR_EOF) failure = io->error;
        } else if (result != AVERROR_EOF && result != AVERROR_INVALIDDATA) {
          failure = result;
        }
        break;
      }
      if (_packet->stream_index == streamIndex) {
        if (_discTitle && !applyDiscClipRange(_packet, _formatContext->streams[streamIndex])) {
          av_packet_unref(_packet);
          continue;
        }
        [packets addObject:[self createPacketFromAV:_packet isVideo:NO isAudio:NO isSubtitle:YES]];
      }
      av_packet_unref(_packet);
    }
  }

  [self updateStreamDiscard];
  if ([self shouldInterruptIO]) failure = AVERROR_EXIT;
  if (failure < 0) {
    if (error)
      *error = [NSError errorWithDomain:@"FFmpegDemuxer"
                                   code:failure
                               userInfo:@{NSLocalizedDescriptionKey : [NSString
                                   stringWithFormat:@"The subtitles could not be read: %@",
                                                    [FFmpegDemuxer messageForErrorCode:failure]]}];
    return nil;
  }
  return packets;
}

- (double)audioSeekPreroll {
  if (!_formatContext || _audioStreamIndex < 0) {
    return 0;
  }
  const AVCodecParameters *audio = _formatContext->streams[_audioStreamIndex]->codecpar;
  double declaredPreroll = audio->sample_rate > 0
      ? (double)audio->seek_preroll / audio->sample_rate
      : 0;
  double minPreroll = (audio->codec_id == AV_CODEC_ID_TRUEHD ||
                       audio->codec_id == AV_CODEC_ID_MLP)
      ? 0.25
      : 0.1;
  return fmax(minPreroll, declaredPreroll);
}

+ (NSString *)messageForErrorCode:(int)code {
  char message[AV_ERROR_MAX_STRING_SIZE];
  av_strerror(code, message, sizeof(message));
  return [NSString stringWithUTF8String:message];
}

#pragma mark - Utilities

- (NSDictionary<NSString *, NSString *> *)getContainerMetadata {
  if (!_formatContext || _blurayISOSession || _dvdSession)
    return @{};
  NSMutableDictionary<NSString *, NSString *> *metadata = [NSMutableDictionary dictionary];
  const AVDictionaryEntry *entry = NULL;
  while ((entry = av_dict_iterate(_formatContext->metadata, entry))) {
    if (!entry->key || !entry->value || !entry->value[0])
      continue;
    NSString *key = [[NSString stringWithUTF8String:entry->key] uppercaseString];
    NSString *value = [NSString stringWithUTF8String:entry->value];
    if (key.length > 0 && value && !metadata[key])
      metadata[key] = value;
  }
  return metadata;
}

- (nullable NSData *)extractCoverImage {
  if (!_formatContext) {
    return nil;
  }

  for (unsigned int i = 0; i < _formatContext->nb_streams; i++) {
    AVStream *stream = _formatContext->streams[i];
    enum AVCodecID codecId = stream->codecpar->codec_id;

    // Attachment streams (MP4, M4A)
    if (stream->codecpar->codec_type == AVMEDIA_TYPE_ATTACHMENT) {
      if (codecId != AV_CODEC_ID_MJPEG && codecId != AV_CODEC_ID_PNG &&
          codecId != AV_CODEC_ID_BMP) {
        continue;
      }
      if (stream->codecpar->extradata && stream->codecpar->extradata_size > 0) {
        return [NSData dataWithBytes:stream->codecpar->extradata
                              length:stream->codecpar->extradata_size];
      }
    }

    // Attached pic streams (MKV)
    if (stream->codecpar->codec_type == AVMEDIA_TYPE_VIDEO &&
        (stream->disposition & AV_DISPOSITION_ATTACHED_PIC)) {
      if (codecId != AV_CODEC_ID_MJPEG && codecId != AV_CODEC_ID_PNG &&
          codecId != AV_CODEC_ID_BMP && codecId != AV_CODEC_ID_WEBP) {
        continue;
      }
      if (stream->attached_pic.data && stream->attached_pic.size > 0) {
        return [NSData dataWithBytes:stream->attached_pic.data
                              length:stream->attached_pic.size];
      }
    }
  }

  return nil;
}

- (nullable NSArray<FFmpegAudioTrackInfo *> *)getAudioTracks {
  if (_audioStreamIndices.count == 0) {
    return nil;
  }

  NSMutableArray<FFmpegAudioTrackInfo *> *tracks = [NSMutableArray array];

  for (NSNumber *streamIndexNum in _audioStreamIndices) {
    int streamIndex = [streamIndexNum intValue];
    AVStream *stream = _formatContext->streams[streamIndex];
    AVCodecParameters *codecPars = stream->codecpar;
    const AVCodec *codec = avcodec_find_decoder(codecPars->codec_id);

    FFmpegAudioTrackInfo *track = [[FFmpegAudioTrackInfo alloc] init];
    track.streamIndex = streamIndex;
    track.codecName =
        codec ? [NSString stringWithUTF8String:codec->name] : @"unknown";
    track.sampleRate = codecPars->sample_rate;
    track.channels = codecPars->ch_layout.nb_channels;
    track.hasJointObjectCoding = codecPars->codec_id == AV_CODEC_ID_EAC3 &&
                                 codecPars->profile == AV_PROFILE_EAC3_DDP_ATMOS;
    track.probedAACProfile = -1;
    if (codecPars->codec_id == AV_CODEC_ID_AAC) {
      track.probedAACProfile = codecPars->profile;
      if (codecPars->extradata && codecPars->extradata_size > 0) {
        track.audioSpecificConfig =
            [NSData dataWithBytes:codecPars->extradata
                           length:(NSUInteger)codecPars->extradata_size];
      }
    }
    track.isDefault = (streamIndex == _audioStreamIndex);

    AVDictionaryEntry *lang =
        av_dict_get(stream->metadata, "language", NULL, 0);
    if (lang && lang->value) {
      track.language = [NSString stringWithUTF8String:lang->value];
    }

    AVDictionaryEntry *title = av_dict_get(stream->metadata, "title", NULL, 0);
    if (title && title->value) {
      track.title = [NSString stringWithUTF8String:title->value];
    }

    [tracks addObject:track];
  }

  return tracks;
}

- (BOOL)selectAudioStream:(int)streamIndex {
  if (_formatContext && streamIndex == -1) {
    // Audio comes from elsewhere, such as an external file.
    _audioStreamIndex = -1;
    [self updateStreamDiscard];
    return YES;
  }
  if (!_formatContext || streamIndex < 0 ||
      (unsigned int)streamIndex >= _formatContext->nb_streams) {
    return NO;
  }

  if (_formatContext->streams[streamIndex]->codecpar->codec_type !=
      AVMEDIA_TYPE_AUDIO) {
    return NO;
  }

  _audioStreamIndex = streamIndex;
  [self updateStreamDiscard];
  return YES;
}

- (int)selectedAudioStreamIndex {
  return _audioStreamIndex;
}

- (void)close {
  avformat_close_input(&_indexedClip);
  _indexedPoint = nil;
  _indexedEndOfTitle = NO;
  _discTitle = nil;
  if (_packet) {
    av_packet_free(&_packet);
    _packet = NULL;
  }

  if (_formatContext) {
    avformat_close_input(&_formatContext);
    _formatContext = NULL;
  }

  if (_dvdIOContext) {
    av_freep(&_dvdIOContext->buffer);
    avio_context_free(&_dvdIOContext);
  }
  [_httpSource stop];
  self.httpSource = nil;
  if (_httpIO) {
    av_freep(&_httpIO->buffer);
    avio_context_free(&_httpIO);
  }
  if (_networkIOContext) {
    delete static_cast<NetworkFileIO *>(_networkIOContext->opaque);
    av_freep(&_networkIOContext->buffer);
    avio_context_free(&_networkIOContext);
  }
  [_blurayISOSession close];
  _blurayISOSession = nil;
  [_dvdSession close];
  _dvdSession = nil;

  _startupPackets = nil;
  _startupPacketIndex = 0;
  [self clearRawStartupPackets];
  _layerMuxer.reset();
  [_audioStreamIndices removeAllObjects];
  [_subtitleStreamIndices removeAllObjects];
  _videoStreamIndex = -1;
  _enhancementStreamIndex = -1;
  _audioStreamIndex = -1;
  _subtitleStreamIndex = -1;
  _secondarySubtitleStreamIndex = -1;
}

- (nullable NSArray<FFmpegSubtitleTrackInfo *> *)getSubtitleTracks {
  if (_subtitleStreamIndices.count == 0) {
    return nil;
  }

  NSMutableArray<FFmpegSubtitleTrackInfo *> *tracks = [NSMutableArray array];

  for (NSNumber *streamIndexNum in _subtitleStreamIndices) {
    int streamIndex = [streamIndexNum intValue];
    AVStream *stream = _formatContext->streams[streamIndex];
    AVCodecParameters *codecPars = stream->codecpar;
    const AVCodec *codec = avcodec_find_decoder(codecPars->codec_id);

    FFmpegSubtitleTrackInfo *track = [[FFmpegSubtitleTrackInfo alloc] init];
    track.streamIndex = streamIndex;
    track.codecName =
        codec ? [NSString stringWithUTF8String:codec->name] : @"unknown";
    track.isDefault = (streamIndex == _subtitleStreamIndex);

    track.isBitmap = (codecPars->codec_id == AV_CODEC_ID_DVD_SUBTITLE ||
                      codecPars->codec_id == AV_CODEC_ID_HDMV_PGS_SUBTITLE ||
                      codecPars->codec_id == AV_CODEC_ID_DVB_SUBTITLE ||
                      codecPars->codec_id == AV_CODEC_ID_XSUB);
    track.isForced = (stream->disposition & AV_DISPOSITION_FORCED) != 0;
    track.isHearingImpaired = (stream->disposition & AV_DISPOSITION_HEARING_IMPAIRED) != 0;

    AVDictionaryEntry *lang =
        av_dict_get(stream->metadata, "language", NULL, 0);
    if (lang && lang->value) {
      track.language = [NSString stringWithUTF8String:lang->value];
    }

    AVDictionaryEntry *title = av_dict_get(stream->metadata, "title", NULL, 0);
    if (title && title->value) {
      track.title = [NSString stringWithUTF8String:title->value];
    }

    [tracks addObject:track];
  }

  return tracks;
}

- (BOOL)isSubtitleStream:(int)streamIndex {
  return streamIndex == -1 ||
         (streamIndex >= 0 && (unsigned int)streamIndex < _formatContext->nb_streams &&
          _formatContext->streams[streamIndex]->codecpar->codec_type == AVMEDIA_TYPE_SUBTITLE);
}

- (BOOL)selectSubtitleStream:(int)streamIndex {
  return [self selectSubtitleStream:streamIndex secondaryStream:-1];
}

- (BOOL)selectSubtitleStream:(int)streamIndex secondaryStream:(int)secondaryIndex {
  if (!_formatContext || ![self isSubtitleStream:streamIndex] ||
      ![self isSubtitleStream:secondaryIndex] ||
      (streamIndex >= 0 && streamIndex == secondaryIndex))
    return NO;
  _subtitleStreamIndex = streamIndex;
  _secondarySubtitleStreamIndex = secondaryIndex;
  [self updateStreamDiscard];
  return YES;
}

- (int)selectedSubtitleStreamIndex {
  return _subtitleStreamIndex;
}

#pragma mark - Private Helpers

- (FFmpegDemuxerPacket *)createPacketFromAV:(AVPacket *)pkt
                                    isVideo:(BOOL)isVideo
                                    isAudio:(BOOL)isAudio
                                 isSubtitle:(BOOL)isSubtitle {
  FFmpegDemuxerPacket *packet = [[FFmpegDemuxerPacket alloc] init];
  AVStream *stream = _formatContext->streams[pkt->stream_index];
  int64_t origin = av_rescale_q(_mediaOrigin, AV_TIME_BASE_Q, stream->time_base);
  if (pkt->pts != AV_NOPTS_VALUE) {
    pkt->pts = av_sat_sub64(pkt->pts, origin);
  }
  if (pkt->dts != AV_NOPTS_VALUE) {
    pkt->dts = av_sat_sub64(pkt->dts, origin);
  }
  double secondsPerTick = av_q2d(stream->time_base);
  packet.presentationTime = pkt->pts == AV_NOPTS_VALUE ? NAN : pkt->pts * secondsPerTick;
  packet.durationSeconds = pkt->duration * secondsPerTick;
  AVPacket *packetRef = av_packet_alloc();
  if (packetRef && av_packet_ref(packetRef, pkt) == 0) {
    [packet setBackingPacket:packetRef];
  } else if (packetRef) {
    av_packet_free(&packetRef);
  }

  packet.streamIndex = pkt->stream_index;
  packet.pts = pkt->pts;
  packet.dts = pkt->dts;
  packet.duration = pkt->duration;
  packet.isVideo = isVideo;
  packet.isAudio = isAudio;
  packet.isSubtitle = isSubtitle;
  packet.isKeyframe = (pkt->flags & AV_PKT_FLAG_KEY) != 0;

  if (packetRef && packetRef->data && packetRef->size > 0) {
    packet.data =
        [NSData dataWithBytesNoCopy:packetRef->data
                             length:packetRef->size
                       freeWhenDone:NO];
    packet.size = packetRef->size;
  } else if (pkt->data && pkt->size > 0) {
    packet.data = [NSData dataWithBytes:pkt->data length:pkt->size];
    packet.size = pkt->size;
  } else {
    packet.data = [NSData data];
    packet.size = 0;
  }

  return packet;
}

@end
