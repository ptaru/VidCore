#import "FFmpegSpdifPacker.h"
// Avoid AVMediaType collision between AVFoundation and FFmpeg.
#define AVMediaType FFmpegAVMediaType
#import "FFmpegBridge.h"
#undef AVMediaType
#import "FFmpegDemuxer.h"

@interface FFmpegSpdifBurst ()
- (instancetype)initWithData:(NSData *)data presentationTime:(double)time;
@end

@implementation FFmpegSpdifBurst
- (instancetype)initWithData:(NSData *)data presentationTime:(double)time {
  if ((self = [super init])) {
    _data = data;
    _presentationTime = time;
  }
  return self;
}
@end

static int WriteBurstBytes(void *opaque, const uint8_t *buf, int size);

@implementation FFmpegSpdifPacker {
  NSDictionary<NSString *, id> *_config;
  AVFormatContext *_context;
  AVPacket *_packet;
  NSMutableData *_output;
  /// Time of the first packet not yet carried by an emitted burst.
  double _pendingStart;
  int64_t _nextTimestamp;
}

- (instancetype)initWithAudioConfig:(NSDictionary<NSString *, id> *)config error:(NSError **)error {
  if ((self = [super init])) {
    _config = [config copy];
    _output = [NSMutableData data];
    _packet = av_packet_alloc();
    if (!_packet || ![self openContext]) {
      if (error) {
        *error = [NSError errorWithDomain:@"FFmpegSpdifPacker"
                                     code:-1
                                 userInfo:@{NSLocalizedDescriptionKey : @"Could not start the spdif muxer"}];
      }
      return nil;
    }
  }
  return self;
}

- (void)dealloc {
  [self closeContext];
  av_packet_free(&_packet);
}

- (BOOL)openContext {
  _pendingStart = NAN;
  _nextTimestamp = 0;
  if (avformat_alloc_output_context2(&_context, NULL, "spdif", NULL) < 0 || !_context) {
    return NO;
  }

  AVStream *stream = avformat_new_stream(_context, NULL);
  if (!stream) {
    return NO;
  }
  AVCodecParameters *par = stream->codecpar;
  par->codec_type = AVMEDIA_TYPE_AUDIO;
  par->codec_id = (enum AVCodecID)[_config[@"audioCodecId"] intValue];
  par->sample_rate = [_config[@"audioSampleRate"] intValue];
  av_channel_layout_default(&par->ch_layout, MAX(1, [_config[@"audioChannels"] intValue]));
  NSData *extradata = _config[@"audioExtradata"];
  if (extradata.length > 0) {
    par->extradata = (uint8_t *)av_mallocz(extradata.length + AV_INPUT_BUFFER_PADDING_SIZE);
    if (!par->extradata) {
      return NO;
    }
    memcpy(par->extradata, extradata.bytes, extradata.length);
    par->extradata_size = (int)extradata.length;
  }
  // Packets are re-stamped with a private monotonic clock, so seeks never upset the muxer.
  stream->time_base = (AVRational){1, 1000000};

  const int bufferSize = 64 * 1024;
  uint8_t *buffer = (uint8_t *)av_malloc(bufferSize);
  if (!buffer) {
    return NO;
  }
  _context->pb = avio_alloc_context(buffer, bufferSize, 1, (__bridge void *)self, NULL, WriteBurstBytes, NULL);
  if (!_context->pb) {
    av_free(buffer);
    return NO;
  }
  _context->flags |= AVFMT_FLAG_CUSTOM_IO;
  if (avformat_write_header(_context, NULL) < 0) {
    return NO;
  }
  avio_flush(_context->pb);
  [_output setLength:0];  // The spdif muxer writes no header, but stay safe.
  return YES;
}

- (void)closeContext {
  if (!_context) {
    return;
  }
  if (_context->pb) {
    av_freep(&_context->pb->buffer);
    avio_context_free(&_context->pb);
  }
  avformat_free_context(_context);
  _context = NULL;
}

- (BOOL)reset {
  [self closeContext];
  [_output setLength:0];
  return [self openContext];
}

- (void)appendBytes:(const uint8_t *)bytes length:(int)length {
  [_output appendBytes:bytes length:length];
}

- (FFmpegSpdifBurst *)packPacket:(FFmpegDemuxerPacket *)packet {
  if (!_context || ![packet copyToAVPacket:_packet]) {
    return nil;
  }
  if (isnan(_pendingStart) && isfinite(packet.presentationTime)) {
    _pendingStart = packet.presentationTime;
  }

  int64_t duration = packet.durationSeconds > 0 ? (int64_t)llround(packet.durationSeconds * 1e6) : 1;
  _packet->stream_index = 0;
  _packet->pts = _nextTimestamp;
  _packet->dts = _nextTimestamp;
  _packet->duration = duration;
  _nextTimestamp += MAX(duration, 1);

  int status = av_write_frame(_context, _packet);
  av_packet_unref(_packet);
  if (status < 0) {
    return nil;
  }
  avio_flush(_context->pb);
  if (_output.length == 0) {
    return nil;
  }

  FFmpegSpdifBurst *burst = [[FFmpegSpdifBurst alloc] initWithData:[_output copy]
                                                  presentationTime:_pendingStart];
  [_output setLength:0];
  // A TrueHD access unit that completed a MAT frame may also start the next; its time is
  // the closest available start for the following burst.
  _pendingStart = NAN;
  return burst;
}

@end

static int WriteBurstBytes(void *opaque, const uint8_t *buf, int size) {
  FFmpegSpdifPacker *packer = (__bridge FFmpegSpdifPacker *)opaque;
  [packer appendBytes:buf length:size];
  return size;
}
