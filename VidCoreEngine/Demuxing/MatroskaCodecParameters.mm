// Avoid AVMediaType collision between AVFoundation and FFmpeg.
#define AVMediaType FFmpegAVMediaType
#import "FFmpegBridge.h"
#undef AVMediaType

extern "C" {
#include <libavutil/dovi_meta.h>
#include <libavformat/avformat.h>
#include <libavutil/intreadwrite.h>
#include <libavutil/display.h>
}

#import "MatroskaCodecParameters.h"

namespace {

struct CodecMapping {
  const char *matroska;
  enum AVCodecID codec;
  /// Matches every CodecID starting with `matroska` (A_AAC/MPEG4/LC, V_MPEG4/ISO/ASP…).
  bool prefix;
};

// Mappings from libavformat's Matroska demuxer for codecs VidCore plays; others fall back to libavformat.
constexpr CodecMapping kCodecMappings[] = {
    {"V_MPEG4/ISO/AVC", AV_CODEC_ID_H264, false},
    {"V_MPEGH/ISO/HEVC", AV_CODEC_ID_HEVC, false},
    {"V_AV1", AV_CODEC_ID_AV1, false},
    {"V_VP9", AV_CODEC_ID_VP9, false},
    {"V_VP8", AV_CODEC_ID_VP8, false},
    {"V_MPEG2", AV_CODEC_ID_MPEG2VIDEO, false},
    {"V_MPEG1", AV_CODEC_ID_MPEG1VIDEO, false},
    {"V_MPEG4/ISO/", AV_CODEC_ID_MPEG4, true},
    {"A_AAC", AV_CODEC_ID_AAC, true},
    {"A_AC3", AV_CODEC_ID_AC3, false},
    {"A_EAC3", AV_CODEC_ID_EAC3, false},
    {"A_DTS", AV_CODEC_ID_DTS, true},
    {"A_TRUEHD", AV_CODEC_ID_TRUEHD, false},
    {"A_MLP", AV_CODEC_ID_MLP, false},
    {"A_OPUS", AV_CODEC_ID_OPUS, false},
    {"A_FLAC", AV_CODEC_ID_FLAC, false},
    {"A_VORBIS", AV_CODEC_ID_VORBIS, false},
    {"A_ALAC", AV_CODEC_ID_ALAC, false},
    {"A_MPEG/L3", AV_CODEC_ID_MP3, false},
    {"A_MPEG/L2", AV_CODEC_ID_MP2, false},
    {"A_MPEG/L1", AV_CODEC_ID_MP1, false},
    {"S_TEXT/UTF8", AV_CODEC_ID_SUBRIP, false},
    {"S_TEXT/ASS", AV_CODEC_ID_ASS, false},
    {"S_TEXT/SSA", AV_CODEC_ID_ASS, false},
    {"S_ASS", AV_CODEC_ID_ASS, false},
    {"S_SSA", AV_CODEC_ID_ASS, false},
    {"S_HDMV/PGS", AV_CODEC_ID_HDMV_PGS_SUBTITLE, false},
    {"S_VOBSUB", AV_CODEC_ID_DVD_SUBTITLE, false},
    {"S_DVBSUB", AV_CODEC_ID_DVB_SUBTITLE, false},
    {"S_TEXT/WEBVTT", AV_CODEC_ID_WEBVTT, false},
    {"D_WEBVTT/", AV_CODEC_ID_WEBVTT, true},
    {"V_THEORA", AV_CODEC_ID_THEORA, false},
    {"V_PRORES", AV_CODEC_ID_PRORES, false},
    // ISO base media codecs without a Matroska CodecID of their own, for `ISOBMFFDemuxer`.
    {"V_MJPEG", AV_CODEC_ID_MJPEG, false},
    {"V_H263", AV_CODEC_ID_H263, false},
    {"V_DV", AV_CODEC_ID_DVVIDEO, false},
    {"V_DNXHD", AV_CODEC_ID_DNXHD, false},
    {"S_TEXT/TX3G", AV_CODEC_ID_MOV_TEXT, false},
    {"A_TTA1", AV_CODEC_ID_TTA, false},
};

// Video for Windows: CodecPrivate is a BITMAPINFOHEADER (40 bytes) then extradata.
constexpr NSUInteger kBitmapInfoHeaderSize = 40;
// ACM: CodecPrivate is a WAVEFORMATEX (18 bytes, cbSize at 16) then extradata.
constexpr NSUInteger kWaveFormatExSize = 18;

bool isVFW(const char *codec) { return !strcmp(codec, "V_MS/VFW/FOURCC"); }
bool isACM(const char *codec) { return !strcmp(codec, "A_MS/ACM"); }

enum AVCodecID vfwCodec(NSData *codecPrivate) {
  if (codecPrivate.length < kBitmapInfoHeaderSize)
    return AV_CODEC_ID_NONE;
  const AVCodecTag *const tags[] = {avformat_get_riff_video_tags(), nullptr};
  return av_codec_get_id(tags, AV_RL32((const uint8_t *)codecPrivate.bytes + 16));
}

/// The WAVEFORMATEX format tag; for WAVE_FORMAT_EXTENSIBLE, the sub-format GUID's tag.
unsigned acmFormatTag(NSData *codecPrivate) {
  const uint8_t *bytes = (const uint8_t *)codecPrivate.bytes;
  unsigned tag = AV_RL16(bytes);
  if (tag == 0xFFFE && codecPrivate.length >= kWaveFormatExSize + 22 && AV_RL16(bytes + 16) >= 22)
    tag = AV_RL16(bytes + kWaveFormatExSize + 6);
  return tag;
}

enum AVCodecID pcmCodec(const char *codec, int bitDepth);

enum AVCodecID acmCodec(NSData *codecPrivate) {
  if (codecPrivate.length < kWaveFormatExSize)
    return AV_CODEC_ID_NONE;
  unsigned tag = acmFormatTag(codecPrivate);
  int bits = AV_RL16((const uint8_t *)codecPrivate.bytes + 14);
  // As libavformat's ff_wav_codec_get_id: PCM's sample format follows the bit depth.
  if (tag == 0x0001)
    return pcmCodec("A_PCM/INT/LIT", bits);
  if (tag == 0x0003)
    return pcmCodec("A_PCM/FLOAT/IEEE", bits);
  const AVCodecTag *const tags[] = {avformat_get_riff_audio_tags(), nullptr};
  return av_codec_get_id(tags, tag);
}

enum AVCodecID pcmCodec(const char *codec, int bitDepth) {
  if (!strcmp(codec, "A_PCM/INT/LIT")) {
    switch (bitDepth) {
    case 8: return AV_CODEC_ID_PCM_U8;
    case 16: return AV_CODEC_ID_PCM_S16LE;
    case 24: return AV_CODEC_ID_PCM_S24LE;
    case 32: return AV_CODEC_ID_PCM_S32LE;
    default: return AV_CODEC_ID_NONE;
    }
  }
  if (!strcmp(codec, "A_PCM/INT/BIG")) {
    switch (bitDepth) {
    case 16: return AV_CODEC_ID_PCM_S16BE;
    case 24: return AV_CODEC_ID_PCM_S24BE;
    case 32: return AV_CODEC_ID_PCM_S32BE;
    default: return AV_CODEC_ID_NONE;
    }
  }
  if (!strcmp(codec, "A_PCM/FLOAT/IEEE")) {
    switch (bitDepth) {
    case 32: return AV_CODEC_ID_PCM_F32LE;
    case 64: return AV_CODEC_ID_PCM_F64LE;
    default: return AV_CODEC_ID_NONE;
    }
  }
  return AV_CODEC_ID_NONE;
}

}

@implementation MatroskaCodecParameters

+ (int)codecIDForMatroskaCodec:(NSString *)codecID
                     bitDepth:(int)bitDepth
                 codecPrivate:(nullable NSData *)codecPrivate {
  const char *codec = codecID.UTF8String;
  if (!codec)
    return AV_CODEC_ID_NONE;
  if (isVFW(codec))
    return vfwCodec(codecPrivate);
  if (isACM(codec))
    return acmCodec(codecPrivate);
  for (const CodecMapping &mapping : kCodecMappings) {
    size_t length = strlen(mapping.matroska);
    if (mapping.prefix ? !strncmp(codec, mapping.matroska, length) : !strcmp(codec, mapping.matroska))
      return mapping.codec;
  }
  return pcmCodec(codec, bitDepth);
}

+ (NSString *)nameForCodecID:(int)codecID {
  return @(avcodec_get_name((enum AVCodecID)codecID));
}

+ (NSString *)decoderNameForCodecID:(int)codecID {
  const AVCodec *codec = avcodec_find_decoder((enum AVCodecID)codecID);
  return codec ? @(codec->name) : @"unknown";
}

+ (nullable NSData *)extradataForMatroskaCodec:(NSString *)codecID
                                  codecPrivate:(nullable NSData *)codecPrivate {
  if (codecPrivate.length == 0)
    return nil;
  if ([codecID isEqualToString:@"V_MS/VFW/FOURCC"]) {
    if (codecPrivate.length <= kBitmapInfoHeaderSize)
      return nil;
    return [codecPrivate subdataWithRange:NSMakeRange(kBitmapInfoHeaderSize, codecPrivate.length - kBitmapInfoHeaderSize)];
  }
  if ([codecID isEqualToString:@"A_MS/ACM"]) {
    if (codecPrivate.length <= kWaveFormatExSize)
      return nil;
    NSUInteger declared = AV_RL16((const uint8_t *)codecPrivate.bytes + 16);
    NSUInteger length = MIN(declared, codecPrivate.length - kWaveFormatExSize);
    return length ? [codecPrivate subdataWithRange:NSMakeRange(kWaveFormatExSize, length)] : nil;
  }
  if ([codecID isEqualToString:@"A_ALAC"]) {
    // libavcodec's ALAC decoder reads the full `alac` atom, as in MP4.
    NSMutableData *atom = [NSMutableData dataWithLength:12];
    uint8_t *bytes = (uint8_t *)atom.mutableBytes;
    AV_WB32(bytes, (uint32_t)(12 + codecPrivate.length));
    memcpy(bytes + 4, "alac", 4);
    [atom appendData:codecPrivate];
    return atom;
  }
  return codecPrivate;
}

+ (int)pixelFormatForBitDepth:(int)bitDepth chromaFormat:(int)chromaFormat {
  switch (bitDepth) {
  case 8:
    switch (chromaFormat) {
    case 0: return AV_PIX_FMT_GRAY8;
    case 1: return AV_PIX_FMT_YUV420P;
    case 2: return AV_PIX_FMT_YUV422P;
    case 3: return AV_PIX_FMT_YUV444P;
    }
    break;
  case 10:
    switch (chromaFormat) {
    case 0: return AV_PIX_FMT_GRAY10LE;
    case 1: return AV_PIX_FMT_YUV420P10LE;
    case 2: return AV_PIX_FMT_YUV422P10LE;
    case 3: return AV_PIX_FMT_YUV444P10LE;
    }
    break;
  case 12:
    switch (chromaFormat) {
    case 0: return AV_PIX_FMT_GRAY12LE;
    case 1: return AV_PIX_FMT_YUV420P12LE;
    case 2: return AV_PIX_FMT_YUV422P12LE;
    case 3: return AV_PIX_FMT_YUV444P12LE;
    }
    break;
  }
  return AV_PIX_FMT_NONE;
}

+ (nullable NSData *)doviRecordFromConfiguration:(NSData *)configuration {
  // ETSI GS CCM 001 / Dolby's ISOBMFF spec: the dvcC/dvvC/dvwC payload.
  if (configuration.length < 5)
    return nil;
  const uint8_t *bytes = (const uint8_t *)configuration.bytes;
  AVDOVIDecoderConfigurationRecord record = {};
  record.dv_version_major = bytes[0];
  record.dv_version_minor = bytes[1];
  record.dv_profile = (bytes[2] >> 1) & 0x7f;
  record.dv_level = ((bytes[2] & 1) << 5) | ((bytes[3] >> 3) & 0x1f);
  record.rpu_present_flag = (bytes[3] >> 2) & 1;
  record.el_present_flag = (bytes[3] >> 1) & 1;
  record.bl_present_flag = bytes[3] & 1;
  record.dv_bl_signal_compatibility_id = (bytes[4] >> 4) & 0x0f;
  record.dv_md_compression = (bytes[4] >> 2) & 0x03;
  if (record.dv_profile == 0)
    return nil;
  return [NSData dataWithBytes:&record length:sizeof(record)];
}

+ (BOOL)displayTransformForProjectionYaw:(double)yaw
                                   pitch:(double)pitch
                                    roll:(double)roll
                               transform:(CGAffineTransform *)transform {
  // As libavformat's mkv_create_display_matrix.
  if (pitch == 0.0 && yaw == 0.0 && roll == 0.0)
    return NO;
  if (pitch != 0.0 || (yaw != 0.0 && yaw != 180.0 && yaw != -180.0) || isnan(roll))
    return NO;
  int32_t matrix[9];
  const int hflip = yaw != 0.0;
  // Roll is counter-clockwise; av_display_rotation_set is clockwise, and yaw applies first.
  av_display_rotation_set(matrix, roll * (2 * hflip - 1));
  av_display_matrix_flip(matrix, hflip, 0);
  // The same reading of the matrix as FFmpegDemuxer's.
  double a = matrix[0] / 65536.0, b = matrix[1] / 65536.0;
  double c = matrix[3] / 65536.0, d = matrix[4] / 65536.0;
  if (matrix[2] != 0 || matrix[5] != 0 || matrix[8] == 0 || a * d == b * c)
    return NO;
  double w = matrix[8] / 1073741824.0;
  *transform = CGAffineTransformMake(a / w, b / w, c / w, d / w, 0, 0);
  return YES;
}

+ (nullable NSNumber *)probeVideoInterlacedForCodecID:(int)codecID
                                            extradata:(nullable NSData *)extradata
                                               packet:(NSData *)packet {
  AVCodecParserContext *parser = av_parser_init((enum AVCodecID)codecID);
  if (!parser)
    return nil;
  AVCodecContext *context = avcodec_alloc_context3(NULL);
  NSNumber *result = nil;
  if (context) {
    context->codec_id = (enum AVCodecID)codecID;
    if (extradata.length > 0) {
      context->extradata = (uint8_t *)av_mallocz(extradata.length + AV_INPUT_BUFFER_PADDING_SIZE);
      if (context->extradata) {
        memcpy(context->extradata, extradata.bytes, extradata.length);
        context->extradata_size = (int)extradata.length;
      }
    }
    const uint8_t *data = (const uint8_t *)packet.bytes;
    int remaining = (int)packet.length;
    while (remaining > 0) {
      uint8_t *output = NULL;
      int outputSize = 0;
      int used = av_parser_parse2(parser, context, &output, &outputSize, data, remaining,
                                  AV_NOPTS_VALUE, AV_NOPTS_VALUE, 0);
      if (used <= 0)
        break;
      data += used;
      remaining -= used;
    }
    // Flush parser so this packet's MPEG-2 picture coding extension sets field order (it holds until next start code).
    if (parser->field_order == AV_FIELD_UNKNOWN) {
      uint8_t *output = NULL;
      int outputSize = 0;
      av_parser_parse2(parser, context, &output, &outputSize, NULL, 0, AV_NOPTS_VALUE,
                       AV_NOPTS_VALUE, 0);
    }
    switch (parser->field_order) {
    case AV_FIELD_PROGRESSIVE: result = @NO; break;
    case AV_FIELD_TT: case AV_FIELD_BB: case AV_FIELD_TB: case AV_FIELD_BT: result = @YES; break;
    default: break;
    }
    avcodec_free_context(&context);
  }
  av_parser_close(parser);
  return result;
}

+ (NSDictionary<NSString *, NSNumber *> *)probeAudioCodecID:(int)codecID
                                                  extradata:(nullable NSData *)extradata
                                                 sampleRate:(int)sampleRate
                                                   channels:(int)channels
                                                    packets:(NSArray<NSData *> *)packets {
  NSMutableDictionary<NSString *, NSNumber *> *result = [NSMutableDictionary dictionary];
  if (sampleRate > 0)
    result[@"sampleRate"] = @(sampleRate);
  if (channels > 0)
    result[@"channels"] = @(channels);

  const AVCodec *codec = avcodec_find_decoder((enum AVCodecID)codecID);
  AVCodecContext *context = codec ? avcodec_alloc_context3(codec) : NULL;
  if (!context)
    return result;
  context->sample_rate = sampleRate;
  if (channels > 0)
    av_channel_layout_default(&context->ch_layout, channels);
  if (extradata.length > 0) {
    context->extradata = (uint8_t *)av_mallocz(extradata.length + AV_INPUT_BUFFER_PADDING_SIZE);
    if (context->extradata) {
      memcpy(context->extradata, extradata.bytes, extradata.length);
      context->extradata_size = (int)extradata.length;
    }
  }

  int profile = AV_PROFILE_UNKNOWN;
  if (avcodec_open2(context, codec, NULL) == 0 && packets.count > 0) {
    // Parser reports header-only facts (TrueHD Atmos substream); decoding fills the rest like libavformat's probe.
    AVCodecParserContext *parser = av_parser_init((enum AVCodecID)codecID);
    if (parser) {
      for (NSData *packet in packets) {
        const uint8_t *data = (const uint8_t *)packet.bytes;
        int remaining = (int)packet.length;
        while (remaining > 0) {
          uint8_t *output = NULL;
          int outputSize = 0;
          int used = av_parser_parse2(parser, context, &output, &outputSize, data, remaining,
                                      AV_NOPTS_VALUE, AV_NOPTS_VALUE, 0);
          if (used <= 0)
            break;
          data += used;
          remaining -= used;
        }
        if (context->profile != AV_PROFILE_UNKNOWN)
          break;
      }
      av_parser_close(parser);
      profile = context->profile;
    }
    AVPacket *avPacket = av_packet_alloc();
    AVFrame *frame = av_frame_alloc();
    if (avPacket && frame) {
      for (NSData *packet in packets) {
        if (av_new_packet(avPacket, (int)packet.length) != 0)
          break;
        memcpy(avPacket->data, packet.bytes, packet.length);
        const int sent = avcodec_send_packet(context, avPacket);
        av_packet_unref(avPacket);
        if (sent == 0 && avcodec_receive_frame(context, frame) == 0)
          break;
      }
    }
    av_frame_free(&frame);
    av_packet_free(&avPacket);
    if (context->profile != AV_PROFILE_UNKNOWN)
      profile = context->profile;
    if (context->sample_rate > 0)
      result[@"sampleRate"] = @(context->sample_rate);
    if (context->ch_layout.nb_channels > 0)
      result[@"channels"] = @(context->ch_layout.nb_channels);
  }
  avcodec_free_context(&context);

  result[@"jointObjectCoding"] = @(codecID == AV_CODEC_ID_EAC3 && profile == AV_PROFILE_EAC3_DDP_ATMOS);
  result[@"dtsHDMasterAudio"] = @(codecID == AV_CODEC_ID_DTS &&
                                  (profile == AV_PROFILE_DTS_HD_MA || profile == AV_PROFILE_DTS_HD_MA_X ||
                                   profile == AV_PROFILE_DTS_HD_MA_X_IMAX));
  result[@"trueHDAtmos"] = @(codecID == AV_CODEC_ID_TRUEHD && profile == AV_PROFILE_TRUEHD_ATMOS);
  return result;
}

+ (int)errorEndOfFile {
  return AVERROR_EOF;
}

+ (int)errorExit {
  return AVERROR_EXIT;
}

+ (int)errorInvalidData {
  return AVERROR_INVALIDDATA;
}

+ (int)errorInvalidArgument {
  return AVERROR(EINVAL);
}

+ (int64_t)noTimestamp {
  return AV_NOPTS_VALUE;
}

@end
