#define AVMediaType FFmpegAVMediaType
#import "FFmpegBridge.h"
#undef AVMediaType

#import "FFmpegMuxer.h"
#import <cstring>
#import <memory>

/// Implemented in FFmpegMuxer.mm.
@interface FFmpegMuxer (TextSubtitleInternals)
- (AVFormatContext *)vc_outputContext;
- (BOOL)vc_headerWritten;
@end

namespace {

struct PacketDeleter {
  void operator()(AVPacket *packet) const { av_packet_free(&packet); }
};
using PacketPointer = std::unique_ptr<AVPacket, PacketDeleter>;

/// Cue times are written in milliseconds.
constexpr AVRational TextTimeBase{1, 1000};

BOOL textFail(NSError **error, int code, NSString *message) {
  if (error) {
    NSString *detail = message;
    if (code < 0) {
      char buffer[AV_ERROR_MAX_STRING_SIZE] = {0};
      av_strerror(code, buffer, sizeof(buffer));
      detail = [NSString stringWithFormat:@"%@ (%s)", message, buffer];
    }
    *error = [NSError errorWithDomain:@"FFmpegMuxer" code:code userInfo:@{NSLocalizedDescriptionKey : detail}];
  }
  return NO;
}

/// A `tx3g` sample description: bottom-centred white text in a default font, as FFmpeg's
/// mov_text encoder writes. Players style the text themselves; this only has to be valid.
const uint8_t TextSampleEntry[] = {
    0x00, 0x00, 0x00, 0x00,              // displayFlags
    0x01,                                // horizontal justification: centre
    0xFF,                                // vertical justification: bottom
    0x00, 0x00, 0x00, 0x00,              // background colour (RGBA)
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, // default text box
    0x00, 0x00, 0x00, 0x00,              // style record: start and end character
    0x00, 0x01,                          // font ID
    0x00,                                // face style
    0x12,                                // font size
    0xFF, 0xFF, 0xFF, 0xFF,              // text colour (RGBA)
    0x00, 0x00, 0x00, 0x12, 'f', 't', 'a', 'b', // font table box
    0x00, 0x01,                          // one entry
    0x00, 0x01, 0x05, 'S', 'e', 'r', 'i', 'f',
};

bool isMatroska(AVFormatContext *output) { return strcmp(output->oformat->name, "matroska") == 0; }

} // namespace

@implementation FFmpegMuxer (TextSubtitles)

- (nullable NSNumber *)addTextSubtitleStreamWithLanguage:(nullable NSString *)language
                                                   title:(nullable NSString *)title
                                                   error:(NSError **)error {
  AVFormatContext *output = [self vc_outputContext];
  if (!output || [self vc_headerWritten]) {
    textFail(error, AVERROR(EINVAL), @"Subtitle streams must be added before the header");
    return nil;
  }
  AVStream *stream = avformat_new_stream(output, nullptr);
  if (!stream) {
    textFail(error, AVERROR(ENOMEM), @"Could not add a subtitle stream");
    return nil;
  }
  AVCodecParameters *par = stream->codecpar;
  par->codec_type = AVMEDIA_TYPE_SUBTITLE;
  if (isMatroska(output)) {
    par->codec_id = AV_CODEC_ID_SUBRIP;
  } else {
    par->codec_id = AV_CODEC_ID_MOV_TEXT;
    par->extradata = (uint8_t *)av_mallocz(sizeof(TextSampleEntry) + AV_INPUT_BUFFER_PADDING_SIZE);
    if (!par->extradata) {
      textFail(error, AVERROR(ENOMEM), @"Out of memory");
      return nil;
    }
    memcpy(par->extradata, TextSampleEntry, sizeof(TextSampleEntry));
    par->extradata_size = (int)sizeof(TextSampleEntry);
  }
  stream->time_base = TextTimeBase;
  if (language.length > 0) av_dict_set(&stream->metadata, "language", language.UTF8String, 0);
  if (title.length > 0) {
    av_dict_set(&stream->metadata, "title", title.UTF8String, 0);
    av_dict_set(&stream->metadata, "handler_name", title.UTF8String, 0);
  }
  return @(stream->index);
}

- (BOOL)writeTextSubtitle:(NSString *)text
                    start:(double)start
                 duration:(double)duration
                   stream:(NSInteger)streamIndex
                    error:(NSError **)error {
  AVFormatContext *output = [self vc_outputContext];
  if (!output || ![self vc_headerWritten] || streamIndex < 0 || streamIndex >= (NSInteger)output->nb_streams) {
    return textFail(error, AVERROR(EINVAL), @"No such subtitle stream");
  }
  AVStream *stream = output->streams[streamIndex];
  NSData *utf8 = [text dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data];
  // tx3g samples start with the text's length; SubRip packets are the text alone.
  const bool prefixed = stream->codecpar->codec_id == AV_CODEC_ID_MOV_TEXT;
  const NSUInteger length = MIN(utf8.length, (NSUInteger)UINT16_MAX);
  const int size = (int)length + (prefixed ? 2 : 0);

  PacketPointer packet(av_packet_alloc());
  if (!packet || av_new_packet(packet.get(), size) < 0) return textFail(error, AVERROR(ENOMEM), @"Out of memory");
  uint8_t *bytes = packet->data;
  if (prefixed) {
    bytes[0] = (uint8_t)(length >> 8);
    bytes[1] = (uint8_t)(length & 0xFF);
    bytes += 2;
  }
  memcpy(bytes, utf8.bytes, length);
  packet->stream_index = (int)streamIndex;
  packet->pts = packet->dts = llround(MAX(start, 0) * 1000);
  packet->duration = MAX(llround(duration * 1000), 1);
  packet->flags |= AV_PKT_FLAG_KEY;
  av_packet_rescale_ts(packet.get(), TextTimeBase, stream->time_base);
  const int status = av_interleaved_write_frame(output, packet.get());
  if (status < 0) return textFail(error, status, @"Could not write a subtitle");
  return YES;
}

@end
