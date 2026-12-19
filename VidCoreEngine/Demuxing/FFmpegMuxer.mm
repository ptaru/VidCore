#define AVMediaType FFmpegAVMediaType
#import "FFmpegBridge.h"
#undef AVMediaType

#import "FFmpegMuxer.h"
#import "FFmpegMuxerBoxes.h"
#import <algorithm>
#import <cmath>
#import <deque>
#import <vector>

namespace {

NSString *const ErrorDomain = @"FFmpegMuxer";

BOOL fail(NSError **error, int code, NSString *message) {
  if (error) {
    NSString *detail = message;
    if (code < 0) {
      char buffer[AV_ERROR_MAX_STRING_SIZE] = {0};
      av_strerror(code, buffer, sizeof(buffer));
      detail = [NSString stringWithFormat:@"%@ (%s)", message, buffer];
    }
    *error = [NSError errorWithDomain:ErrorDomain
                                 code:code
                             userInfo:@{NSLocalizedDescriptionKey : detail}];
  }
  return NO;
}

struct PacketDeleter {
  void operator()(AVPacket *packet) const { av_packet_free(&packet); }
};
using PacketPointer = std::unique_ptr<AVPacket, PacketDeleter>;

struct CopiedStream {
  int inputIndex = -1;
  AVStream *output = nullptr;
  bool isVideo = false;
  bool finished = false;
  /// The last decode time written, in the input's time base; AV_NOPTS_VALUE before any.
  int64_t lastDTS = AV_NOPTS_VALUE;
};

static int writeMemoryPacket(void *opaque, const uint8_t *buf, int buf_size) {
  if (buf_size <= 0) return 0;
  NSMutableData *buffer = (__bridge NSMutableData *)opaque;
  [buffer appendBytes:buf length:(NSUInteger)buf_size];
  return buf_size;
}


} // namespace

@implementation FFmpegMuxerVideoFormat
@end

@implementation FFmpegMuxerAudioFormat
@end

@implementation FFmpegMuxer {
  AVFormatContext *_output;
  AVFormatContext *_input;
  NSURL *_url;
  AVStream *_videoStream;
  AVRational _videoTimeBase;
  AVStream *_audioStream;
  AVRational _audioTimeBase;
  BOOL _fragmented;
  BOOL _delayedMoov;
  NSMutableData *_memoryBuffer;
  NSMutableData *_capturedInitSegment;
  std::vector<int64_t> _firstPacketDTS;
  std::vector<CopiedStream> _copied;
  /// Packets read ahead of the copy position, in read order.
  std::deque<PacketPointer> _pending;
  /// Packets at or past `_copyEnd` saved for the next `advanceCopyEndTo:` segment.
  std::deque<PacketPointer> _deferred;
  /// Source elapsed origin in AV_TIME_BASE units (the container start time).
  int64_t _inputOrigin;
  double _copyStart;
  double _copyEnd;
  /// Start of the range being copied: `_copyStart`, moved to the previous end by each
  /// `advanceCopyEndTo:`.
  double _rangeStart;
  /// Extra rotation/flip for the copied video, row-vector a, b, c, d.
  double _orientation[4];
  BOOL _hasOrientation;
  /// With `copiesKeyframesOnly`, whether this range's keyframe has been written.
  BOOL _rangeKeyframeWritten;
  BOOL _inputEnded;
  BOOL _headerWritten;
  BOOL _closed;
}

- (nullable instancetype)initWithURL:(NSURL *)url
                          formatName:(NSString *)formatName
                               error:(NSError **)error {
  self = [super init];
  if (!self) return nil;
  _url = url;
  int status = avformat_alloc_output_context2(&_output, nullptr, formatName.UTF8String,
                                              url.fileSystemRepresentation);
  if (status < 0 || !_output) {
    fail(error, status, [NSString stringWithFormat:@"No %@ muxer", formatName]);
    return nil;
  }
  // Dolby Vision configuration boxes and TrueHD in MP4 need relaxed compliance.
  _output->strict_std_compliance = FF_COMPLIANCE_EXPERIMENTAL;
  return self;
}

- (nullable instancetype)initFragmentedMP4WithError:(NSError **)error {
  self = [super init];
  if (!self) return nil;
  int status = avformat_alloc_output_context2(&_output, nullptr, "mp4", nullptr);
  if (status < 0 || !_output) {
    fail(error, status, @"No mp4 muxer");
    return nil;
  }
  _output->strict_std_compliance = FF_COMPLIANCE_EXPERIMENTAL;
  _fragmented = YES;
  _memoryBuffer = [NSMutableData data];
  constexpr int kIOBufferSize = 32768;
  uint8_t *ioBuffer = static_cast<uint8_t *>(av_malloc(kIOBufferSize));
  if (!ioBuffer) {
    avformat_free_context(_output);
    _output = nullptr;
    fail(error, AVERROR(ENOMEM), @"Out of memory");
    return nil;
  }
  AVIOContext *pb = avio_alloc_context(
      ioBuffer, kIOBufferSize, 1, (__bridge void *)_memoryBuffer, nullptr, writeMemoryPacket, nullptr);
  if (!pb) {
    av_free(ioBuffer);
    avformat_free_context(_output);
    _output = nullptr;
    fail(error, AVERROR(ENOMEM), @"Out of memory");
    return nil;
  }
  pb->seekable = 0;
  _output->pb = pb;
  _output->flags |= AVFMT_FLAG_CUSTOM_IO;
  return self;
}

+ (nullable instancetype)fragmentedMP4WithError:(NSError **)error {
  return [[self alloc] initFragmentedMP4WithError:error];
}

- (void)dealloc {
  [self closeKeepingFile:YES];
}

#pragma mark - Streams

- (BOOL)addVideoStream:(FFmpegMuxerVideoFormat *)format error:(NSError **)error {
  if (_headerWritten || _videoStream) return fail(error, AVERROR(EINVAL), @"Video stream already added");
  if (format.timescale <= 0) return fail(error, AVERROR(EINVAL), @"Invalid video timescale");
  AVStream *stream = avformat_new_stream(_output, nullptr);
  if (!stream) return fail(error, AVERROR(ENOMEM), @"Could not add the video stream");

  AVCodecParameters *par = stream->codecpar;
  par->codec_type = AVMEDIA_TYPE_VIDEO;
  par->width = format.width;
  par->height = format.height;
  par->bits_per_raw_sample = format.bitDepth;
  par->color_primaries = (AVColorPrimaries)format.colorPrimaries;
  par->color_trc = (AVColorTransferCharacteristic)format.colorTransfer;
  par->color_space = (AVColorSpace)format.colorSpace;
  par->color_range = format.fullRange ? AVCOL_RANGE_JPEG : AVCOL_RANGE_MPEG;
  par->chroma_location = (AVChromaLocation)format.chromaLocation;
  par->sample_aspect_ratio = AVRational{1, 1};
  if (format.frameRateNumerator > 0 && format.frameRateDenominator > 0) {
    par->framerate = AVRational{format.frameRateNumerator, format.frameRateDenominator};
    stream->avg_frame_rate = par->framerate;
  }

  const bool isMatroska = strcmp(_output->oformat->name, "matroska") == 0;
  switch (format.codec) {
  case FFmpegMuxerVideoCodecHEVC:
    par->codec_id = AV_CODEC_ID_HEVC;
    if (!isMatroska) {
      par->codec_tag = format.dolbyVisionConfiguration && !_tagsDolbyVisionAsHEVC ? MKTAG('d', 'v', 'h', '1')
                                                       : MKTAG('h', 'v', 'c', '1');
    }
    break;
  case FFmpegMuxerVideoCodecH264:
    par->codec_id = AV_CODEC_ID_H264;
    break;
  case FFmpegMuxerVideoCodecProRes422HQ:
    par->codec_id = AV_CODEC_ID_PRORES;
    par->profile = AV_PROFILE_PRORES_HQ;
    if (!isMatroska) par->codec_tag = MKTAG('a', 'p', 'c', 'h');
    break;
  }

  if (NSData *extradata = format.extradata; extradata.length > 0) {
    par->extradata = (uint8_t *)av_mallocz(extradata.length + AV_INPUT_BUFFER_PADDING_SIZE);
    if (!par->extradata) return fail(error, AVERROR(ENOMEM), @"Out of memory");
    memcpy(par->extradata, extradata.bytes, extradata.length);
    par->extradata_size = (int)extradata.length;
  }

  if (![self addDolbyVisionConfiguration:format.dolbyVisionConfiguration to:par error:error] ||
      ![self addStaticHDRMetadata:format to:par error:error]) {
    return NO;
  }

  _videoTimeBase = AVRational{1, format.timescale};
  stream->time_base = _videoTimeBase;
  _videoStream = stream;
  return YES;
}

- (BOOL)addAudioStream:(FFmpegMuxerAudioFormat *)format error:(NSError **)error {
  if (_headerWritten || _audioStream) return fail(error, AVERROR(EINVAL), @"Audio stream already added");
  if (format.timescale <= 0 || format.sampleRate <= 0 || format.channelCount <= 0) {
    return fail(error, AVERROR(EINVAL), @"Invalid audio stream parameters");
  }
  AVStream *stream = avformat_new_stream(_output, nullptr);
  if (!stream) return fail(error, AVERROR(ENOMEM), @"Could not add the audio stream");

  AVCodecParameters *par = stream->codecpar;
  par->codec_type = AVMEDIA_TYPE_AUDIO;
  switch (format.codec) {
  case FFmpegMuxerAudioCodecAAC:
    par->codec_id = AV_CODEC_ID_AAC;
    break;
  }
  par->sample_rate = format.sampleRate;
  par->bit_rate = format.bitrate;
  av_channel_layout_default(&par->ch_layout, format.channelCount);

  if (NSData *extradata = format.extradata; extradata.length > 0) {
    par->extradata = (uint8_t *)av_mallocz(extradata.length + AV_INPUT_BUFFER_PADDING_SIZE);
    if (!par->extradata) return fail(error, AVERROR(ENOMEM), @"Out of memory");
    memcpy(par->extradata, extradata.bytes, extradata.length);
    par->extradata_size = (int)extradata.length;
  }

  _audioTimeBase = AVRational{1, format.timescale};
  stream->time_base = _audioTimeBase;
  _audioStream = stream;
  return YES;
}

- (BOOL)addDolbyVisionConfiguration:(nullable NSData *)record
                                 to:(AVCodecParameters *)par
                              error:(NSError **)error {
  if (record == nil) return YES;
  if (record.length < 5) return fail(error, AVERROR(EINVAL), @"Invalid Dolby Vision configuration");
  const uint8_t *bytes = static_cast<const uint8_t *>(record.bytes);
  size_t size = 0;
  AVDOVIDecoderConfigurationRecord *dovi = av_dovi_alloc(&size);
  if (!dovi) return fail(error, AVERROR(ENOMEM), @"Out of memory");
  // The 24-byte record layout, as MediaCore's DolbyVisionConfiguration writes it.
  dovi->dv_version_major = bytes[0];
  dovi->dv_version_minor = bytes[1];
  dovi->dv_profile = bytes[2] >> 1;
  dovi->dv_level = (uint8_t)(((bytes[2] & 1) << 5) | (bytes[3] >> 3));
  dovi->rpu_present_flag = (bytes[3] >> 2) & 1;
  dovi->el_present_flag = (bytes[3] >> 1) & 1;
  dovi->bl_present_flag = bytes[3] & 1;
  dovi->dv_bl_signal_compatibility_id = bytes[4] >> 4;
  if (!av_packet_side_data_add(&par->coded_side_data, &par->nb_coded_side_data,
                               AV_PKT_DATA_DOVI_CONF, dovi, size, 0)) {
    av_free(dovi);
    return fail(error, AVERROR(ENOMEM), @"Out of memory");
  }
  return YES;
}

- (BOOL)addStaticHDRMetadata:(FFmpegMuxerVideoFormat *)format
                          to:(AVCodecParameters *)par
                       error:(NSError **)error {
  if (format.masteringDisplayMaxLuminance > 0) {
    size_t size = 0;
    AVMasteringDisplayMetadata *mastering = av_mastering_display_metadata_alloc_size(&size);
    if (!mastering) return fail(error, AVERROR(ENOMEM), @"Out of memory");
    // Source mastering primaries aren't carried through; P3-D65 is by far the most common
    // mastering display for HDR10 and Dolby Vision content.
    const double primaries[3][2] = {{0.680, 0.320}, {0.265, 0.690}, {0.150, 0.060}};
    for (int i = 0; i < 3; ++i) {
      mastering->display_primaries[i][0] = av_d2q(primaries[i][0], 50000);
      mastering->display_primaries[i][1] = av_d2q(primaries[i][1], 50000);
    }
    mastering->white_point[0] = av_d2q(0.3127, 50000);
    mastering->white_point[1] = av_d2q(0.3290, 50000);
    mastering->max_luminance = av_d2q(format.masteringDisplayMaxLuminance, 10000);
    mastering->min_luminance = av_d2q(format.masteringDisplayMinLuminance, 10000);
    mastering->has_primaries = 1;
    mastering->has_luminance = 1;
    if (!av_packet_side_data_add(&par->coded_side_data, &par->nb_coded_side_data,
                                 AV_PKT_DATA_MASTERING_DISPLAY_METADATA, mastering, size, 0)) {
      av_free(mastering);
      return fail(error, AVERROR(ENOMEM), @"Out of memory");
    }
  }
  if (format.maxContentLightLevel > 0) {
    size_t size = 0;
    AVContentLightMetadata *light = av_content_light_metadata_alloc(&size);
    if (!light) return fail(error, AVERROR(ENOMEM), @"Out of memory");
    light->MaxCLL = format.maxContentLightLevel;
    light->MaxFALL = format.maxFrameAverageLightLevel;
    if (!av_packet_side_data_add(&par->coded_side_data, &par->nb_coded_side_data,
                                 AV_PKT_DATA_CONTENT_LIGHT_LEVEL, light, size, 0)) {
      av_free(light);
      return fail(error, AVERROR(ENOMEM), @"Out of memory");
    }
  }
  return YES;
}

- (void)setCopiedVideoOrientationA:(double)a b:(double)b c:(double)c d:(double)d {
  _orientation[0] = a;
  _orientation[1] = b;
  _orientation[2] = c;
  _orientation[3] = d;
  _hasOrientation = !(a == 1 && b == 0 && c == 0 && d == 1);
}

/// Replaces `stream`'s display matrix with `source`'s followed by the extra orientation.
- (BOOL)applyOrientationTo:(AVStream *)stream from:(AVStream *)source error:(NSError **)error {
  double m[4] = {1, 0, 0, 1};
  const AVPacketSideData *existing = av_packet_side_data_get(
      source->codecpar->coded_side_data, source->codecpar->nb_coded_side_data, AV_PKT_DATA_DISPLAYMATRIX);
  if (existing && existing->size >= 9 * sizeof(int32_t)) {
    int32_t matrix[9];
    memcpy(matrix, existing->data, sizeof(matrix));
    if (matrix[8] != 0) {
      const double w = matrix[8] / 1073741824.0;
      m[0] = matrix[0] / 65536.0 / w;
      m[1] = matrix[1] / 65536.0 / w;
      m[2] = matrix[3] / 65536.0 / w;
      m[3] = matrix[4] / 65536.0 / w;
    }
  }
  // Row vectors: the source's matrix applies first, then the orientation.
  const double *o = _orientation;
  const double total[4] = {
      m[0] * o[0] + m[1] * o[2], m[0] * o[1] + m[1] * o[3],
      m[2] * o[0] + m[3] * o[2], m[2] * o[1] + m[3] * o[3]};
  av_packet_side_data_remove(stream->codecpar->coded_side_data, &stream->codecpar->nb_coded_side_data,
                             AV_PKT_DATA_DISPLAYMATRIX);
  const bool identity = total[0] == 1 && total[1] == 0 && total[2] == 0 && total[3] == 1;
  if (identity) return YES;
  AVPacketSideData *data = av_packet_side_data_new(&stream->codecpar->coded_side_data,
                                                   &stream->codecpar->nb_coded_side_data,
                                                   AV_PKT_DATA_DISPLAYMATRIX, 9 * sizeof(int32_t), 0);
  if (!data) return fail(error, AVERROR(ENOMEM), @"Could not set the video's orientation");
  int32_t matrix[9] = {
      (int32_t)lround(total[0] * 65536), (int32_t)lround(total[1] * 65536), 0,
      (int32_t)lround(total[2] * 65536), (int32_t)lround(total[3] * 65536), 0,
      0, 0, 1 << 30};
  memcpy(data->data, matrix, sizeof(matrix));
  return YES;
}

- (BOOL)addCopiedStreamsFromURL:(NSURL *)url
                  streamIndices:(NSArray<NSNumber *> *)streamIndices
                      startTime:(double)startTime
                        endTime:(double)endTime
                alignToKeyframe:(BOOL)alignToKeyframe
                          error:(NSError **)error {
  if (_headerWritten || _input) return fail(error, AVERROR(EINVAL), @"Copied streams already added");
  int status = avformat_open_input(&_input, url.fileSystemRepresentation, nullptr, nullptr);
  if (status < 0) return fail(error, status, @"Could not open the source for stream copy");
  status = avformat_find_stream_info(_input, nullptr);
  if (status < 0) return fail(error, status, @"Could not read the source's streams");
  _inputOrigin = _input->start_time == AV_NOPTS_VALUE ? 0 : _input->start_time;
  _copyStart = std::max(0.0, startTime);
  _copyEnd = endTime;
  _rangeStart = _copyStart;
  _copyOrigin = _copyStart;

  for (NSNumber *number in streamIndices) {
    const int index = number.intValue;
    if (index < 0 || index >= (int)_input->nb_streams) {
      return fail(error, AVERROR(EINVAL), [NSString stringWithFormat:@"No source stream %d", index]);
    }
    AVStream *source = _input->streams[index];
    AVStream *stream = avformat_new_stream(_output, nullptr);
    if (!stream) return fail(error, AVERROR(ENOMEM), @"Could not add a copied stream");
    status = avcodec_parameters_copy(stream->codecpar, source->codecpar);
    if (status < 0) return fail(error, status, @"Could not copy stream parameters");
    // Container-specific tags rarely carry over; let the muxer choose, except Apple players
    // need HEVC tagged hvc1 (dvh1 with Dolby Vision) in MP4 and MOV.
    stream->codecpar->codec_tag = 0;
    if (source->codecpar->codec_id == AV_CODEC_ID_HEVC && strcmp(_output->oformat->name, "matroska") != 0) {
      AVCodecParameters *par = stream->codecpar;
      const bool dolbyVision = av_packet_side_data_get(par->coded_side_data, par->nb_coded_side_data, AV_PKT_DATA_DOVI_CONF) != nullptr;
      stream->codecpar->codec_tag =
          dolbyVision && !_tagsDolbyVisionAsHEVC ? MKTAG('d', 'v', 'h', '1') : MKTAG('h', 'v', 'c', '1');
    }
    if (_hasOrientation && source->codecpar->codec_type == AVMEDIA_TYPE_VIDEO &&
        ![self applyOrientationTo:stream from:source error:error]) {
      return NO;
    }
    stream->time_base = source->time_base;
    stream->disposition = source->disposition;
    av_dict_copy(&stream->metadata, source->metadata, 0);
    CopiedStream copied;
    copied.inputIndex = index;
    copied.output = stream;
    copied.isVideo = source->codecpar->codec_type == AVMEDIA_TYPE_VIDEO;
    _copied.push_back(copied);
  }
  for (unsigned int i = 0; i < _input->nb_streams; ++i) {
    bool selected = false;
    for (const auto &copied : _copied) selected |= copied.inputIndex == (int)i;
    _input->streams[i]->discard = selected ? AVDISCARD_DEFAULT : AVDISCARD_ALL;
  }

  bool copiesVideo = false;
  for (const auto &copied : _copied) copiesVideo |= copied.isVideo;
  if (_copyStart > 0) {
    // Seeking lands on a video keyframe and containers interleave audio ahead of it, so
    // copies without video start a second early; earlier packets are dropped.
    const double seekStart = copiesVideo ? _copyStart : std::max(0.0, _copyStart - 1.0);
    const int64_t target = _inputOrigin + (int64_t)(seekStart * AV_TIME_BASE);
    status = av_seek_frame(_input, -1, target, AVSEEK_FLAG_BACKWARD);
    if (status < 0) return fail(error, status, @"Could not seek the source");
  }
  if (alignToKeyframe && ![self alignOriginToKeyframeWithError:error]) return NO;
  return [self completeParameterSetsWithError:error];
}

/// Some Matroska files carry HEVC parameter sets only in the stream, with an empty hvcC
/// record. MP4's hvc1 (and Apple players) need them there, so take them from the first keyframe.
- (BOOL)completeParameterSetsWithError:(NSError **)error {
  for (const auto &copied : _copied) {
    AVCodecParameters *par = copied.output->codecpar;
    if (!copied.isVideo || par->codec_id != AV_CODEC_ID_HEVC) continue;
    // hvcC: 22 bytes of header, then the number of NAL unit arrays.
    if (par->extradata_size < 23 || par->extradata[0] != 1 || par->extradata[22] != 0) continue;
    const int lengthSize = (par->extradata[21] & 3) + 1;
    std::vector<uint8_t> sets;
    for (size_t index = 0; sets.empty() && index < 512; ++index) {
      if (index >= _pending.size()) {
        PacketPointer next(av_packet_alloc());
        if (!next) return fail(error, AVERROR(ENOMEM), @"Out of memory");
        const int status = av_read_frame(_input, next.get());
        if (status == AVERROR_EOF) break;
        if (status < 0) return fail(error, status, @"Could not read the source");
        _pending.push_back(std::move(next));
      }
      const AVPacket *packet = _pending[index].get();
      if (packet->stream_index == copied.inputIndex && (packet->flags & AV_PKT_FLAG_KEY)) {
        sets = hevcParameterSets(packet, lengthSize);
      }
    }
    if (sets.empty()) continue;
    const size_t size = 23 + sets.size();
    uint8_t *extradata = (uint8_t *)av_mallocz(size + AV_INPUT_BUFFER_PADDING_SIZE);
    if (!extradata) return fail(error, AVERROR(ENOMEM), @"Out of memory");
    memcpy(extradata, par->extradata, 22);
    extradata[22] = 3;
    memcpy(extradata + 23, sets.data(), sets.size());
    av_freep(&par->extradata);
    par->extradata = extradata;
    par->extradata_size = (int)size;
  }
  return YES;
}

/// Reads ahead to the copied video's last keyframe at/before start (or first after it)
/// and makes that output time zero.
- (BOOL)alignOriginToKeyframeWithError:(NSError **)error {
  int videoIndex = -1;
  for (const auto &copied : _copied) {
    if (copied.isVideo) videoIndex = copied.inputIndex;
  }
  if (videoIndex < 0) return fail(error, AVERROR(EINVAL), @"Keyframe alignment needs a video stream");
  const double tolerance = 1e-6;
  bool found = false;
  while (true) {
    PacketPointer packet(av_packet_alloc());
    if (!packet) return fail(error, AVERROR(ENOMEM), @"Out of memory");
    const int status = av_read_frame(_input, packet.get());
    if (status == AVERROR_EOF) break;
    if (status < 0) return fail(error, status, @"Could not read the source");
    const bool isTimedVideo = packet->stream_index == videoIndex && packet->pts != AV_NOPTS_VALUE;
    const double time = isTimedVideo ? [self elapsedTime:packet->pts stream:videoIndex] : 0;
    const bool isKeyframe = isTimedVideo && (packet->flags & AV_PKT_FLAG_KEY);
    if (isKeyframe && (time <= _copyStart + tolerance || !found)) {
      // Keep non-video packets already read at/after this keyframe's time, since containers
      // often interleave audio ahead of the video keyframe.
      std::deque<PacketPointer> kept;
      for (auto &p : _pending) {
        if (p->stream_index != videoIndex) {
          const int64_t ts = p->pts != AV_NOPTS_VALUE ? p->pts : p->dts;
          if (ts != AV_NOPTS_VALUE && [self elapsedTime:ts stream:p->stream_index] >= time - 0.05) {
            kept.push_back(std::move(p));
          }
        }
      }
      _pending = std::move(kept);
      _copyOrigin = time;
      found = true;
    }
    _pending.push_back(std::move(packet));
    if (found && isTimedVideo && time > _copyStart + tolerance) break;
  }
  if (!found) return fail(error, AVERROR(EINVAL), @"No keyframe in the selected range");
  return YES;
}

- (double)elapsedTime:(int64_t)timestamp stream:(int)index {
  const int64_t elapsed =
      av_rescale_q(timestamp, _input->streams[index]->time_base, AV_TIME_BASE_Q) - _inputOrigin;
  return (double)elapsed / AV_TIME_BASE;
}

#pragma mark - Writing

- (BOOL)writeHeaderWithError:(NSError **)error {
  if (_headerWritten) return YES;
  if (!_fragmented && !(_output->oformat->flags & AVFMT_NOFILE)) {
    const int status = avio_open(&_output->pb, _url.fileSystemRepresentation, AVIO_FLAG_WRITE);
    if (status < 0) return fail(error, status, @"Could not create the output file");
  }
  AVDictionary *options = nullptr;
  if (_fragmented) {
    bool needsDelayedMoov = false;
    for (unsigned int i = 0; i < _output->nb_streams; ++i) {
      const AVCodecID codecID = _output->streams[i]->codecpar->codec_id;
      if (codecID == AV_CODEC_ID_EAC3 || codecID == AV_CODEC_ID_AC3) {
        needsDelayedMoov = true;
        break;
      }
    }
    _delayedMoov = needsDelayedMoov ? YES : NO;
    if (_delayedMoov) {
      _capturedInitSegment = [NSMutableData data];
      av_dict_set(&options, "movflags", "frag_custom+delay_moov+default_base_moof", 0);
    } else {
      av_dict_set(&options, "movflags", "frag_custom+empty_moov+default_base_moof", 0);
    }
    av_dict_set(&options, "use_editlist", "0", 0);
  } else if (strcmp(_output->oformat->name, "matroska") != 0) {
    // Index at the front, so the file starts playing before it is fully read.
    av_dict_set(&options, "movflags", "+faststart", 0);
  }
  const int status = avformat_write_header(_output, &options);
  av_dict_free(&options);
  if (status < 0) return fail(error, status, @"The output format can't store these streams");
  _headerWritten = YES;
  _firstPacketDTS.assign(_output->nb_streams, AV_NOPTS_VALUE);
  return YES;
}

- (nullable NSData *)drainInitSegmentWithError:(NSError **)error {
  if (!_fragmented || !_headerWritten) {
    fail(error, AVERROR(EINVAL), @"Fragmented muxer header not written");
    return nil;
  }
  avio_flush(_output->pb);
  if (_delayedMoov) {
    if (_memoryBuffer.length > 0) {
      [_capturedInitSegment appendData:_memoryBuffer];
      [_memoryBuffer setLength:0];
    }
    if (hasTopLevelBox(_capturedInitSegment, "moov")) {
      NSData *data = [_capturedInitSegment copy];
      [_capturedInitSegment setLength:0];
      return data;
    }
    return [NSData data];
  }
  NSData *data = [_memoryBuffer copy];
  [_memoryBuffer setLength:0];
  return data;
}

- (nullable NSData *)flushFragmentWithError:(NSError **)error {
  if (!_fragmented || !_headerWritten) {
    fail(error, AVERROR(EINVAL), @"Fragmented muxer header not written");
    return nil;
  }
  // Drain FFmpeg's interleaving queue before flushing the custom fragment.
  int status = av_interleaved_write_frame(_output, nullptr);
  if (status < 0) {
    fail(error, status, @"Could not flush interleaved packets");
    return nil;
  }
  status = av_write_frame(_output, nullptr);
  if (status < 0) {
    fail(error, status, @"Could not flush media fragment");
    return nil;
  }
  avio_flush(_output->pb);
  if (_delayedMoov) {
    extractInitBoxesBeforeMoof(_memoryBuffer, _capturedInitSegment);
    // The flush that writes a delayed moov writes only that; the samples stay queued
    // for the next one. Flush again so this fragment carries them rather than the next.
    if (_memoryBuffer.length == 0 && hasTopLevelBox(_capturedInitSegment, "moov")) {
      status = av_write_frame(_output, nullptr);
      if (status < 0) {
        fail(error, status, @"Could not flush media fragment");
        return nil;
      }
      avio_flush(_output->pb);
      extractInitBoxesBeforeMoof(_memoryBuffer, _capturedInitSegment);
    }
  }
  adjustFragmentTFDT(_memoryBuffer, _output, _firstPacketDTS, _fragmentBaseTimeOffset);
  NSData *data = [_memoryBuffer copy];
  [_memoryBuffer setLength:0];
  return data;
}

- (BOOL)writeVideoPacket:(NSData *)data
                     pts:(int64_t)pts
                     dts:(int64_t)dts
                duration:(int64_t)duration
                keyframe:(BOOL)keyframe
                   error:(NSError **)error {
  if (!_headerWritten || !_videoStream) return fail(error, AVERROR(EINVAL), @"No video stream");
  PacketPointer packet(av_packet_alloc());
  if (!packet || av_new_packet(packet.get(), (int)data.length) < 0) {
    return fail(error, AVERROR(ENOMEM), @"Out of memory");
  }
  memcpy(packet->data, data.bytes, data.length);
  packet->stream_index = _videoStream->index;
  packet->pts = pts;
  packet->dts = dts;
  packet->duration = duration;
  if (keyframe) packet->flags |= AV_PKT_FLAG_KEY;
  av_packet_rescale_ts(packet.get(), _videoTimeBase, _videoStream->time_base);
  if (_fragmented && (size_t)packet->stream_index < _firstPacketDTS.size() &&
      _firstPacketDTS[packet->stream_index] == AV_NOPTS_VALUE && packet->dts != AV_NOPTS_VALUE) {
    _firstPacketDTS[packet->stream_index] = packet->dts;
  }
  const int status = av_interleaved_write_frame(_output, packet.get());
  if (status < 0) return fail(error, status, @"Could not write a video packet");
  return YES;
}

- (BOOL)writeAudioPacket:(NSData *)data
                     pts:(int64_t)pts
                     dts:(int64_t)dts
                duration:(int64_t)duration
                   error:(NSError **)error {
  if (!_headerWritten || !_audioStream) return fail(error, AVERROR(EINVAL), @"No audio stream");
  PacketPointer packet(av_packet_alloc());
  if (!packet || av_new_packet(packet.get(), (int)data.length) < 0) {
    return fail(error, AVERROR(ENOMEM), @"Out of memory");
  }
  memcpy(packet->data, data.bytes, data.length);
  packet->stream_index = _audioStream->index;
  packet->pts = pts;
  packet->dts = dts;
  packet->duration = duration;
  packet->flags |= AV_PKT_FLAG_KEY;
  av_packet_rescale_ts(packet.get(), _audioTimeBase, _audioStream->time_base);
  if (_fragmented && (size_t)packet->stream_index < _firstPacketDTS.size() &&
      _firstPacketDTS[packet->stream_index] == AV_NOPTS_VALUE && packet->dts != AV_NOPTS_VALUE) {
    _firstPacketDTS[packet->stream_index] = packet->dts;
  }
  const int status = av_interleaved_write_frame(_output, packet.get());
  if (status < 0) return fail(error, status, @"Could not write an audio packet");
  return YES;
}

/// Gives a copied video packet without a decode time one. Demuxers leave it unset after a seek
/// (Matroska stores none); MP4 would use PTS, which for an open-GOP keyframe lies after leading
/// decode times and breaks order. Steps a frame back per packet between, kept after last written.
- (BOOL)fillDecodeTime:(AVPacket *)packet copied:(CopiedStream *)copied error:(NSError **)error {
  if (packet->dts != AV_NOPTS_VALUE) return YES;
  const int stream = packet->stream_index;
  const AVStream *source = _input->streams[stream];
  AVRational rate = source->avg_frame_rate.num > 0 && source->avg_frame_rate.den > 0
      ? source->avg_frame_rate : source->r_frame_rate;
  if (rate.num <= 0 || rate.den <= 0) rate = AVRational{24, 1};
  const int64_t frame = std::max<int64_t>(1, av_rescale_q(1, av_inv_q(rate), source->time_base));

  int64_t dts = AV_NOPTS_VALUE;
  int64_t between = 0;
  for (size_t index = 0; dts == AV_NOPTS_VALUE && index < 256; ++index) {
    if (index >= _pending.size()) {
      PacketPointer next(av_packet_alloc());
      if (!next) return fail(error, AVERROR(ENOMEM), @"Out of memory");
      const int status = av_read_frame(_input, next.get());
      if (status == AVERROR_EOF) break;
      if (status < 0) return fail(error, status, @"Could not read the source");
      _pending.push_back(std::move(next));
    }
    const AVPacket *ahead = _pending[index].get();
    if (ahead->stream_index != stream) continue;
    ++between;
    if (ahead->dts != AV_NOPTS_VALUE) dts = ahead->dts - between * frame;
  }
  if (dts == AV_NOPTS_VALUE) dts = packet->pts != AV_NOPTS_VALUE ? packet->pts : copied->lastDTS;
  if (dts != AV_NOPTS_VALUE && packet->pts != AV_NOPTS_VALUE) dts = std::min(dts, packet->pts);
  if (copied->lastDTS != AV_NOPTS_VALUE && dts != AV_NOPTS_VALUE) dts = std::max(dts, copied->lastDTS + 1);
  packet->dts = dts;
  return YES;
}

- (CopiedStream *)copiedStreamForInput:(int)index {
  for (auto &copied : _copied) {
    if (copied.inputIndex == index) return &copied;
  }
  return nullptr;
}

- (BOOL)copyFinished {
  if (_copied.empty() || _inputEnded) return YES;
  for (const auto &copied : _copied) {
    if (!copied.finished) return NO;
  }
  return YES;
}

- (void)advanceCopyEndTo:(double)endTime {
  _rangeStart = _copyEnd;
  _copyEnd = endTime;
  _rangeKeyframeWritten = NO;
  if (!_deferred.empty()) {
    _pending.insert(_pending.begin(),
                    std::make_move_iterator(_deferred.begin()),
                    std::make_move_iterator(_deferred.end()));
    _deferred.clear();
  }
  for (auto &copied : _copied) {
    copied.finished = false;
  }
}

- (BOOL)copyPacketsThroughTime:(double)seconds error:(NSError **)error {
  if (!_headerWritten) return fail(error, AVERROR(EINVAL), @"Header not written");
  while (!self.copyFinished) {
    if (_pending.empty()) {
      PacketPointer packet(av_packet_alloc());
      if (!packet) return fail(error, AVERROR(ENOMEM), @"Out of memory");
      const int status = av_read_frame(_input, packet.get());
      if (status == AVERROR_EOF) {
        _inputEnded = YES;
        break;
      }
      if (status < 0) return fail(error, status, @"Could not read the source");
      _pending.push_back(std::move(packet));
    }
    AVPacket *packet = _pending.front().get();
    CopiedStream *copied = [self copiedStreamForInput:packet->stream_index];
    if (!copied) {
      _pending.pop_front();
      continue;
    }
    if (copied->finished) {
      if (_fragmented) {
        _deferred.push_back(std::move(_pending.front()));
      }
      _pending.pop_front();
      continue;
    }
    const int64_t timestamp = packet->pts != AV_NOPTS_VALUE ? packet->pts : packet->dts;
    if (timestamp == AV_NOPTS_VALUE) {
      _pending.pop_front();
      continue;
    }
    const double time = [self elapsedTime:timestamp stream:packet->stream_index];
    const double outputTime = time - _copyOrigin;
    if (outputTime > seconds) break;

    if (time >= _copyEnd) {
      // A copied video stream ends at a keyframe, so pictures before the end referencing
      // later ones in decode order keep them.
      if (!copied->isVideo || (packet->flags & AV_PKT_FLAG_KEY)) {
        copied->finished = true;
        if (_fragmented) {
          _deferred.push_back(std::move(_pending.front()));
        }
        _pending.pop_front();
        continue;
      }
    }
    if (_copiesKeyframesOnly && copied->isVideo && (_rangeKeyframeWritten || !(packet->flags & AV_PKT_FLAG_KEY))) {
      _pending.pop_front();
      continue;
    }
    if (_copiesKeyframesOnly && copied->isVideo) _rangeKeyframeWritten = YES;
    if (time < _copyOrigin - 1e-6 && !copied->isVideo) {
      // Audio and subtitles from before the start are dropped rather than retimed.
      _pending.pop_front();
      continue;
    }

    PacketPointer owned = std::move(_pending.front());
    _pending.pop_front();
    if (copied->isVideo && ![self fillDecodeTime:owned.get() copied:copied error:error]) return NO;
    if (owned->dts != AV_NOPTS_VALUE) copied->lastDTS = owned->dts;
    const AVRational inputBase = _input->streams[owned->stream_index]->time_base;
    const double shiftSeconds = _preserveCopiedTimestamps ? _copiedTimeOrigin : _copyOrigin;
    const int64_t shift =
        av_rescale_q(_inputOrigin + (int64_t)llround(shiftSeconds * AV_TIME_BASE), AV_TIME_BASE_Q, inputBase);
    if (owned->pts != AV_NOPTS_VALUE) owned->pts -= shift;
    if (owned->dts != AV_NOPTS_VALUE) owned->dts -= shift;
    if (_copiesKeyframesOnly && copied->isVideo && std::isfinite(_copyEnd) && _copyEnd > _rangeStart) {
      // The keyframe stands for its whole range, as EXTINF says: shown from range start to next.
      // A lone keyframe needs no reordering delay and a fragment's decode time continues from
      // the last sample's end, so one-frame or source times would put later keyframes early.
      const int64_t start =
          av_rescale_q(llround((_rangeStart - shiftSeconds) * AV_TIME_BASE), AV_TIME_BASE_Q, inputBase);
      owned->pts = start;
      owned->dts = start;
      owned->duration = av_rescale_q(llround((_copyEnd - _rangeStart) * AV_TIME_BASE), AV_TIME_BASE_Q, inputBase);
    }
    owned->stream_index = copied->output->index;
    owned->pos = -1;
    av_packet_rescale_ts(owned.get(), inputBase, copied->output->time_base);
    if (_fragmented && (size_t)owned->stream_index < _firstPacketDTS.size() &&
        _firstPacketDTS[owned->stream_index] == AV_NOPTS_VALUE && owned->dts != AV_NOPTS_VALUE) {
      _firstPacketDTS[owned->stream_index] = owned->dts;
    }
    _copiedTime = std::max(_copiedTime, outputTime);
    const int status = av_interleaved_write_frame(_output, owned.get());
    if (status < 0) return fail(error, status, @"Could not write a copied packet");
  }
  return YES;
}

// For FFmpegMuxer+TextSubtitles.mm.
- (AVFormatContext *)vc_outputContext { return _output; }
- (BOOL)vc_headerWritten { return _headerWritten; }

- (BOOL)finishWithError:(NSError **)error {
  if (_closed) return YES;
  if (!_headerWritten) {
    [self abort];
    return fail(error, AVERROR(EINVAL), @"Nothing was written");
  }
  const int status = av_write_trailer(_output);
  [self closeKeepingFile:YES];
  if (status < 0) return fail(error, status, @"Could not finish the output file");
  return YES;
}

- (void)abort {
  [self closeKeepingFile:NO];
}

- (void)closeKeepingFile:(BOOL)keep {
  if (_closed) return;
  _closed = YES;
  _pending.clear();
  _deferred.clear();
  if (_input) avformat_close_input(&_input);
  if (_output) {
    if (_fragmented) {
      if (_output->pb) {
        av_freep(&_output->pb->buffer);
        avio_context_free(&_output->pb);
      }
    } else if (_output->pb && !(_output->oformat->flags & AVFMT_NOFILE)) {
      avio_closep(&_output->pb);
    }
    avformat_free_context(_output);
    _output = nullptr;
  }
  _memoryBuffer = nil;
  _capturedInitSegment = nil;
  if (!keep && _url) [[NSFileManager defaultManager] removeItemAtURL:_url error:nil];
}

@end
