#define AVMediaType FFmpegAVMediaType
#import "FFmpegBridge.h"
#undef AVMediaType

#import "FFmpegMuxer.h"
#import <algorithm>
#import <cmath>
#import <memory>
#import <vector>

namespace {

struct PacketDeleter {
  void operator()(AVPacket *packet) const { av_packet_free(&packet); }
};
using PacketPointer = std::unique_ptr<AVPacket, PacketDeleter>;

} // namespace

@implementation FFmpegMuxer (Probing)

+ (BOOL)format:(NSString *)formatName supportsCodecNamed:(NSString *)codecName {
  const AVOutputFormat *format = av_guess_format(formatName.UTF8String, nullptr, nullptr);
  if (!format) return NO;
  // Track names are decoder names, which can differ from the codec's ("dca" decodes "dts",
  // and "srt" decodes "subrip" while a separate legacy "srt" descriptor exists).
  const char *name = codecName.UTF8String;
  if (const AVCodecDescriptor *descriptor = avcodec_descriptor_get_by_name(name)) {
    if (avformat_query_codec(format, descriptor->id, FF_COMPLIANCE_EXPERIMENTAL) == 1) return YES;
  }
  if (const AVCodec *decoder = avcodec_find_decoder_by_name(name)) {
    if (avformat_query_codec(format, decoder->id, FF_COMPLIANCE_EXPERIMENTAL) == 1) return YES;
  }
  return NO;
}

+ (NSArray<NSNumber *> *)keyframeTimestampsForURL:(NSURL *)url streamIndex:(int)streamIndex {
  NSArray<NSArray<NSNumber *> *> *entries = [self keyframeIndexForURL:url streamIndex:streamIndex];
  NSMutableArray<NSNumber *> *times = [NSMutableArray arrayWithCapacity:entries.count];
  for (NSArray<NSNumber *> *entry in entries) {
    [times addObject:entry[0]];
  }
  return times;
}

/// Calls `visit` with each NAL unit's first header byte (and second, 0 when absent), with
/// `lengthSize`-byte lengths or Annex B start codes when 0; false when malformed.
template <typename Visit> static bool forEachNAL(const uint8_t *data, int size, int lengthSize, Visit visit) {
  if (!data || size <= 0) return false;
  if (lengthSize == 0) {
    bool found = false;
    for (int i = 0; i + 3 < size; ++i) {
      if (data[i] == 0 && data[i + 1] == 0 && data[i + 2] == 1) {
        found = true;
        if (!visit(data[i + 3], i + 4 < size ? data[i + 4] : 0)) return true;
        i += 2;
      }
    }
    return found;
  }
  int position = 0;
  bool found = false;
  while (position + lengthSize < size) {
    int64_t length = 0;
    for (int i = 0; i < lengthSize; ++i) length = length << 8 | data[position + i];
    position += lengthSize;
    if (length <= 0 || position + length > size) return false;
    found = true;
    if (!visit(data[position], length > 1 ? data[position + 1] : 0)) return true;
    position += (int)length;
  }
  return found;
}

/// The first VCL NAL unit type in a packet: 1–5 for H.264, 0–31 for HEVC; -1 when none.
static int firstSliceType(const AVPacket *packet, int lengthSize, AVCodecID codec) {
  int type = -1;
  const bool ok = forEachNAL(packet->data, packet->size, lengthSize, [&](uint8_t first, uint8_t) {
    const int nal = codec == AV_CODEC_ID_H264 ? (first & 0x1F) : ((first >> 1) & 0x3F);
    const bool isSlice = codec == AV_CODEC_ID_H264 ? (nal >= 1 && nal <= 5) : nal <= 31;
    if (isSlice) type = nal;
    return !isSlice;
  });
  return ok ? type : -1;
}

/// The NAL length size from an avcC or hvcC record; 0 for Annex B (transport streams).
static int nalLengthSize(const AVCodecParameters *par) {
  if (par->extradata_size < 1 || par->extradata[0] != 1) return 0;
  if (par->codec_id == AV_CODEC_ID_H264) return par->extradata_size > 4 ? (par->extradata[4] & 0x03) + 1 : 0;
  return par->extradata_size > 21 ? (par->extradata[21] & 0x03) + 1 : 0;
}

+ (FFmpegRandomAccessEvidence)randomAccessEvidenceForURL:(NSURL *)url
                                             streamIndex:(int)streamIndex
                                                 samples:(int)samples {
  AVFormatContext *ctx = nullptr;
  if (avformat_open_input(&ctx, url.fileSystemRepresentation, nullptr, nullptr) < 0 || !ctx) {
    return FFmpegRandomAccessEvidenceInconclusive;
  }
  FFmpegRandomAccessEvidence result = FFmpegRandomAccessEvidenceInconclusive;
  if (avformat_find_stream_info(ctx, nullptr) >= 0 && streamIndex >= 0 && streamIndex < (int)ctx->nb_streams) {
    AVStream *st = ctx->streams[streamIndex];
    const AVCodecParameters *par = st->codecpar;
    const AVCodecID codec = par->codec_id;
    if (codec != AV_CODEC_ID_H264 && codec != AV_CODEC_ID_HEVC) {
      avformat_close_input(&ctx);
      return FFmpegRandomAccessEvidenceNotApplicable;
    }
    for (unsigned i = 0; i < ctx->nb_streams; ++i) {
      if ((int)i != streamIndex) ctx->streams[i]->discard = AVDISCARD_ALL;
    }
    const int lengthSize = nalLengthSize(par);
    av_seek_frame(ctx, streamIndex, 0, AVSEEK_FLAG_BACKWARD); // loads Matroska Cues
    std::vector<int64_t> keyframes;
    const int count = avformat_index_get_entries_count(st);
    for (int i = 0; i < count; ++i) {
      const AVIndexEntry *entry = avformat_index_get_entry(st, i);
      if (entry && (entry->flags & AVINDEX_KEYFRAME)) keyframes.push_back(entry->timestamp);
    }
    const int checks = std::min<int>(std::max(1, samples), (int)keyframes.size());
    PacketPointer pkt(av_packet_alloc());
    // Verified only once every sample is positive; anything unread leaves it inconclusive.
    int verified = 0;
    bool rejected = false;
    for (int n = 0; pkt && n < checks && !rejected; ++n) {
      const int64_t target = keyframes[(size_t)((keyframes.size() - 1) * n / std::max(1, checks - 1))];
      if (av_seek_frame(ctx, streamIndex, target, AVSEEK_FLAG_BACKWARD) < 0) break;
      bool decided = false;
      for (int reads = 0; reads < 256 && !decided && av_read_frame(ctx, pkt.get()) >= 0; ++reads) {
        if (pkt->stream_index != streamIndex || !(pkt->flags & AV_PKT_FLAG_KEY)) {
          av_packet_unref(pkt.get());
          continue;
        }
        // A backward seek can land on an earlier keyframe (MP4 seeks by presentation time,
        // its index holds decode times); read on to the sampled one.
        const bool isTarget = pkt->dts == target || pkt->pts == target;
        const int64_t time = pkt->dts != AV_NOPTS_VALUE ? pkt->dts : pkt->pts;
        const int type = isTarget ? firstSliceType(pkt.get(), lengthSize, codec) : -1;
        av_packet_unref(pkt.get());
        if (!isTarget && time != AV_NOPTS_VALUE && time < target) continue;
        if (!isTarget || type < 0) break;
        // H.264: IDR only. HEVC: any IRAP picture (BLA 16-18, IDR 19-20, CRA 21).
        const bool randomAccess = codec == AV_CODEC_ID_H264 ? type == 5 : (type >= 16 && type <= 21);
        if (randomAccess) ++verified;
        else rejected = true;
        decided = true;
      }
      if (!decided) break;
    }
    if (rejected) result = FFmpegRandomAccessEvidenceRejected;
    else if (checks > 0 && verified == checks) result = FFmpegRandomAccessEvidenceVerified;
  }
  avformat_close_input(&ctx);
  return result;
}

+ (int64_t)declaredBitRateForURL:(NSURL *)url streamIndex:(int)streamIndex {
  AVFormatContext *ctx = nullptr;
  if (avformat_open_input(&ctx, url.fileSystemRepresentation, nullptr, nullptr) < 0 || !ctx) return 0;
  int64_t rate = 0;
  if (avformat_find_stream_info(ctx, nullptr) >= 0 && streamIndex >= 0 && streamIndex < (int)ctx->nb_streams) {
    rate = std::max<int64_t>(0, ctx->streams[streamIndex]->codecpar->bit_rate);
  }
  avformat_close_input(&ctx);
  return rate;
}

+ (double)firstPacketTimeForURL:(NSURL *)url
                    streamIndex:(int)streamIndex
                      startTime:(double)startTime
                          limit:(double)limit {
  AVFormatContext *ctx = nullptr;
  if (avformat_open_input(&ctx, url.fileSystemRepresentation, nullptr, nullptr) < 0 || !ctx) return -1;
  double found = -1;
  if (avformat_find_stream_info(ctx, nullptr) >= 0 && streamIndex >= 0 && streamIndex < (int)ctx->nb_streams) {
    const int64_t origin = ctx->start_time == AV_NOPTS_VALUE ? 0 : ctx->start_time;
    if (startTime > 0) {
      av_seek_frame(ctx, -1, origin + (int64_t)llround(startTime * AV_TIME_BASE), AVSEEK_FLAG_BACKWARD);
    }
    AVPacket *packet = av_packet_alloc();
    // Bounded by time, and by packet count for streams without timestamps.
    for (int count = 0; packet && count < 200000 && av_read_frame(ctx, packet) >= 0; ++count) {
      const int64_t timestamp = packet->pts != AV_NOPTS_VALUE ? packet->pts : packet->dts;
      const int index = packet->stream_index;
      if (timestamp != AV_NOPTS_VALUE) {
        const double time =
            (double)(av_rescale_q(timestamp, ctx->streams[index]->time_base, AV_TIME_BASE_Q) - origin) / AV_TIME_BASE;
        if (index == streamIndex && time >= startTime - 0.5) {
          found = time;
        } else if (time > startTime + limit) {
          av_packet_unref(packet);
          break;
        }
      }
      av_packet_unref(packet);
      if (found >= 0) break;
    }
    av_packet_free(&packet);
  }
  avformat_close_input(&ctx);
  return found;
}

+ (NSArray<NSNumber *> *)earliestPresentationTimesForURL:(NSURL *)url
                                             streamIndex:(int)streamIndex
                                           keyframeTimes:(NSArray<NSNumber *> *)keyframeTimes {
  NSMutableArray<NSNumber *> *result = [NSMutableArray arrayWithArray:keyframeTimes];
  AVFormatContext *ctx = nullptr;
  if (avformat_open_input(&ctx, url.fileSystemRepresentation, nullptr, nullptr) < 0 || !ctx) return result;
  if (avformat_find_stream_info(ctx, nullptr) < 0 || streamIndex < 0 || streamIndex >= (int)ctx->nb_streams) {
    avformat_close_input(&ctx);
    return result;
  }
  for (unsigned int i = 0; i < ctx->nb_streams; ++i) {
    if ((int)i != streamIndex) ctx->streams[i]->discard = AVDISCARD_ALL;
  }
  const int64_t origin = ctx->start_time == AV_NOPTS_VALUE ? 0 : ctx->start_time;
  const AVStream *stream = ctx->streams[streamIndex];
  AVPacket *packet = av_packet_alloc();
  for (NSUInteger index = 0; packet && index < keyframeTimes.count; ++index) {
    const double keyTime = keyframeTimes[index].doubleValue;
    const int64_t target = av_rescale_q(origin + (int64_t)llround(keyTime * AV_TIME_BASE), AV_TIME_BASE_Q, stream->time_base);
    if (avformat_seek_file(ctx, streamIndex, INT64_MIN, target, target, 0) < 0) continue;
    bool atKeyframe = false;
    double earliest = keyTime;
    for (int count = 0; count < 64 && av_read_frame(ctx, packet) >= 0; ++count) {
      if (packet->stream_index != streamIndex) {
        av_packet_unref(packet);
        continue;
      }
      const bool isKey = packet->flags & AV_PKT_FLAG_KEY;
      const int64_t pts = packet->pts;
      av_packet_unref(packet);
      if (pts == AV_NOPTS_VALUE) continue;
      const double time = (double)(av_rescale_q(pts, stream->time_base, AV_TIME_BASE_Q) - origin) / AV_TIME_BASE;
      if (!atKeyframe) {
        // The seek lands on the keyframe, or before it with no index entry for it.
        if (isKey && std::fabs(time - keyTime) < 0.002) atKeyframe = true;
        else if (time > keyTime + 1) break;
        continue;
      }
      if (time > keyTime) break;
      earliest = std::min(earliest, time);
    }
    result[index] = @(earliest);
  }
  av_packet_free(&packet);
  avformat_close_input(&ctx);
  return result;
}

+ (NSArray<NSArray<NSNumber *> *> *)keyframeIndexForURL:(NSURL *)url streamIndex:(int)streamIndex {
  return [self keyframeIndexForURL:url streamIndex:streamIndex otherStreamsBitRate:nullptr];
}

+ (NSArray<NSArray<NSNumber *> *> *)keyframeIndexForURL:(NSURL *)url
                                             streamIndex:(int)streamIndex
                                     otherStreamsBitRate:(int64_t *)otherStreamsBitRate {
  if (otherStreamsBitRate) *otherStreamsBitRate = -1;
  AVFormatContext *ctx = nullptr;
  if (avformat_open_input(&ctx, url.fileSystemRepresentation, nullptr, nullptr) < 0 || !ctx) {
    return @[];
  }
  if (avformat_find_stream_info(ctx, nullptr) < 0 || streamIndex < 0 || streamIndex >= (int)ctx->nb_streams) {
    avformat_close_input(&ctx);
    return @[];
  }
  AVStream *st = ctx->streams[streamIndex];
  if (otherStreamsBitRate) {
    // Every other audio/video stream's declared rate; -1 if any declares none.
    int64_t total = 0;
    for (unsigned i = 0; i < ctx->nb_streams; ++i) {
      if ((int)i == streamIndex) continue;
      const AVCodecParameters *par = ctx->streams[i]->codecpar;
      if (par->codec_type != AVMEDIA_TYPE_AUDIO && par->codec_type != AVMEDIA_TYPE_VIDEO) continue;
      if (par->bit_rate <= 0) {
        total = -1;
        break;
      }
      total += par->bit_rate;
    }
    *otherStreamsBitRate = total;
  }
  const int64_t ctxOrigin = ctx->start_time == AV_NOPTS_VALUE ? 0 : ctx->start_time;
  // Matroska loads Cues lazily on the first seek; reading packets first (a stream probe, say)
  // leaves only keyframes read so far in the index, which looks complete but ends minutes in.
  // Seek so the whole index loads.
  av_seek_frame(ctx, streamIndex, 0, AVSEEK_FLAG_BACKWARD);
  const int count = avformat_index_get_entries_count(st);
  NSMutableArray<NSArray<NSNumber *> *> *times = [NSMutableArray arrayWithCapacity:(NSUInteger)std::max(0, count)];
  // Measure offset between container index entries (DTS) and packet PTS (which includes
  // edit-list / ctts shifts) using the first keyframe packet.
  double ptsShift = 0.0;
  if (count > 0) {
    const AVIndexEntry *firstEntry = avformat_index_get_entry(st, 0);
    if (firstEntry) {
      const double index0 = (double)(av_rescale_q(firstEntry->timestamp, st->time_base, AV_TIME_BASE_Q) - ctxOrigin) / AV_TIME_BASE;
      PacketPointer pkt(av_packet_alloc());
      while (pkt && av_read_frame(ctx, pkt.get()) >= 0) {
        if (pkt->stream_index == streamIndex && (pkt->flags & AV_PKT_FLAG_KEY) && pkt->pts != AV_NOPTS_VALUE) {
          const double pkt0 = (double)(av_rescale_q(pkt->pts, st->time_base, AV_TIME_BASE_Q) - ctxOrigin) / AV_TIME_BASE;
          ptsShift = pkt0 - index0;
          break;
        }
        av_packet_unref(pkt.get());
      }
    }
  }
  // MP4/MOV index every sample with its size, so video bytes per GOP are exact; Matroska
  // Cues list keyframes only and sizes stay unknown (-1).
  int keyframes = 0;
  for (int i = 0; i < count; ++i) {
    const AVIndexEntry *entry = avformat_index_get_entry(st, i);
    if (entry && (entry->flags & AVINDEX_KEYFRAME)) ++keyframes;
  }
  const bool indexesEverySample = count > keyframes * 2;
  NSMutableArray<NSNumber *> *pending = nil;
  int64_t gopBytes = 0;
  for (int i = 0; i < count; ++i) {
    const AVIndexEntry *entry = avformat_index_get_entry(st, i);
    if (!entry) continue;
    if (!(entry->flags & AVINDEX_KEYFRAME)) {
      gopBytes += entry->size;
      continue;
    }
    if (pending) {
      [times addObject:@[pending[0], pending[1], @(indexesEverySample ? gopBytes : -1)]];
      pending = nil;
    }
    gopBytes = entry->size;
    const int64_t elapsed = av_rescale_q(entry->timestamp, st->time_base, AV_TIME_BASE_Q) - ctxOrigin;
    const double seconds = (double)elapsed / AV_TIME_BASE + ptsShift;
    if (seconds >= -0.001) {
      pending = [NSMutableArray arrayWithObjects:@(std::max(0.0, seconds)), @(entry->pos), nil];
    }
  }
  if (pending) {
    [times addObject:@[pending[0], pending[1], @(indexesEverySample ? gopBytes : -1)]];
  }
  avformat_close_input(&ctx);
  return times;
}

@end
