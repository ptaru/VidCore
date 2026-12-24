#define AVMediaType FFmpegAVMediaType
#import "FFmpegBridge.h"
#undef AVMediaType

extern "C" {
#include <libavutil/mathematics.h>
#include <libbluray/bluray.h>
}

#import "BluRayISO.h"
#import "DiscTitleDescriptor.h"
#import "FFmpegDemuxer.h"

#include <algorithm>
#include <cmath>
#include <deque>
#include <unordered_map>
#include <vector>

namespace {

constexpr uint64_t kBDTimeBase = 90000;

struct BDClipByteSpan {
  uint64_t bdByteStart = 0;
  uint64_t bdByteEnd = 0;
  uint64_t startTime90k = 0;
  uint64_t inTime90k = 0;
  uint64_t outTime90k = 0;
};

struct BDVirtualClipSpan {
  int64_t virtualByteStart = 0;
  int64_t virtualByteEnd = 0;
  int64_t shift90k = 0;
};

void parsePlaylistIdentifier(NSString *identifier, uint32_t &outPlaylistNum, unsigned &outAngle) {
  outPlaylistNum = UINT32_MAX;
  outAngle = 1;
  if (!identifier.length)
    return;
  NSArray<NSString *> *parts = [identifier componentsSeparatedByString:@"#"];
  NSString *base = [parts.firstObject stringByDeletingPathExtension];
  if (base.length > 0) {
    char *end = nullptr;
    unsigned long val = strtoul(base.UTF8String, &end, 10);
    if (end && *end == '\0' && val <= 99999)
      outPlaylistNum = static_cast<uint32_t>(val);
  }
  if (parts.count > 1) {
    long a = parts[1].integerValue;
    if (a >= 1)
      outAngle = static_cast<unsigned>(a);
  }
}

void collectLanguages(const BLURAY_STREAM_INFO *streams, uint8_t count,
                      std::unordered_map<int, NSString *> &languages) {
  if (!streams)
    return;
  for (uint8_t i = 0; i < count; ++i) {
    const BLURAY_STREAM_INFO &s = streams[i];
    if (s.pid <= 0 || s.lang[0] == '\0')
      continue;
    if (languages.find(s.pid) != languages.end())
      continue;
    NSString *lang = [[NSString alloc] initWithBytes:s.lang
                                              length:strnlen(reinterpret_cast<const char *>(s.lang), 3)
                                            encoding:NSASCIIStringEncoding];
    if (lang.length > 0)
      languages[s.pid] = lang;
  }
}

}

@interface BluRayISOSession ()
@property(nonatomic, readwrite) NSArray<DiscTitleDescriptor *> *titles;
@property(nonatomic, readwrite) DiscTitleDescriptor *selectedTitle;
@property(nonatomic, readwrite) NSArray<FFmpegChapterInfo *> *chapters;
@property(nonatomic, readwrite) BOOL supportsDiscMenu;
@end

@implementation BluRayISOSession {
  BLURAY *_bd;
  std::vector<BDClipByteSpan> _clips;
  std::unordered_map<int, NSString *> _languagesByPID;
  std::deque<BDVirtualClipSpan> _virtualSpans;
  int64_t _virtualPos;
}

+ (nullable instancetype)openURL:(NSURL *)url
                      titleID:(nullable NSString *)titleID
                           error:(NSError **)error {
  BLURAY *bd = bd_open(url.fileSystemRepresentation, nullptr);
  if (!bd)
    return nil;

  const BLURAY_DISC_INFO *discInfo = bd_get_disc_info(bd);
  if (!discInfo || !discInfo->bluray_detected) {
    bd_close(bd);
    return nil;
  }

  if (discInfo->aacs_detected && !discInfo->aacs_handled) {
    bd_close(bd);
    if (error) {
      *error = [NSError errorWithDomain:@"BluRayISO"
                                   code:1001
                               userInfo:@{NSLocalizedDescriptionKey : @"This Blu-ray disc image is encrypted with AACS."}];
    }
    return nil;
  }

  uint32_t titleCount = bd_get_titles(bd, TITLES_RELEVANT, 0);
  NSMutableArray<DiscTitleDescriptor *> *titles = [NSMutableArray array];
  NSMutableSet<NSString *> *seenIdentifiers = [NSMutableSet set];

  for (uint32_t i = 0; i < titleCount; ++i) {
    BLURAY_TITLE_INFO *info = bd_get_title_info(bd, i, 0);
    if (!info)
      continue;
    NSString *titleName = [NSString stringWithFormat:@"%05u.mpls", info->playlist];
    double duration = static_cast<double>(info->duration) / kBDTimeBase;
    unsigned angleCount = std::max<unsigned>(1, info->angle_count);
    for (unsigned a = 1; a <= angleCount; ++a) {
      NSString *identifier = a == 1 ? titleName : [NSString stringWithFormat:@"%@#%u", titleName, a];
      if (![seenIdentifiers containsObject:identifier]) {
        [seenIdentifiers addObject:identifier];
        DiscTitleDescriptor *pl = [[DiscTitleDescriptor alloc] initWithIdentifier:identifier
                                                       titleName:titleName
                                                           duration:duration
                                                              angle:static_cast<NSInteger>(a)];
        [titles addObject:pl];
      }
    }
    bd_free_title_info(info);
  }

  uint32_t reqPlaylistNum = UINT32_MAX;
  unsigned reqAngle = 1;
  if (titleID) {
    parsePlaylistIdentifier(titleID, reqPlaylistNum, reqAngle);
    if (reqPlaylistNum != UINT32_MAX && ![seenIdentifiers containsObject:titleID]) {
      BLURAY_TITLE_INFO *extra = bd_get_playlist_info(bd, reqPlaylistNum, reqAngle - 1);
      if (extra) {
        NSString *titleName = [NSString stringWithFormat:@"%05u.mpls", extra->playlist];
        double duration = static_cast<double>(extra->duration) / kBDTimeBase;
        NSString *identifier = reqAngle == 1 ? titleName : [NSString stringWithFormat:@"%@#%u", titleName, reqAngle];
        DiscTitleDescriptor *pl = [[DiscTitleDescriptor alloc] initWithIdentifier:identifier
                                                       titleName:titleName
                                                           duration:duration
                                                              angle:static_cast<NSInteger>(reqAngle)];
        [titles addObject:pl];
        bd_free_title_info(extra);
      }
    }
  }

  if (titles.count == 0) {
    bd_close(bd);
    return nil;
  }

  double maxDuration = 0;
  for (DiscTitleDescriptor *t in titles)
    maxDuration = std::max(maxDuration, t.duration);
  if (maxDuration >= 10.0) {
    [titles filterUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(DiscTitleDescriptor *t, NSDictionary *bindings) {
      return t.duration >= 10.0 ||
          (titleID && [t.identifier caseInsensitiveCompare:titleID] == NSOrderedSame);
    }]];
  }

  DiscTitleDescriptor *selected = nil;
  if (titleID) {
    for (DiscTitleDescriptor *t in titles) {
      if ([t.identifier caseInsensitiveCompare:titleID] == NSOrderedSame) {
        selected = t;
        break;
      }
    }
  }
  if (!selected) {
    for (DiscTitleDescriptor *t in titles) {
      if (t.angle == 1 && (!selected || t.duration > selected.duration))
        selected = t;
    }
    if (!selected)
      selected = titles.firstObject;
  }

  uint32_t selectedNum = UINT32_MAX;
  unsigned selectedAngle = 1;
  parsePlaylistIdentifier(selected.identifier, selectedNum, selectedAngle);
  if (selectedNum == UINT32_MAX || !bd_select_playlist(bd, selectedNum)) {
    bd_close(bd);
    return nil;
  }
  if (selectedAngle > 1)
    bd_select_angle(bd, selectedAngle - 1);

  BLURAY_TITLE_INFO *activeInfo = bd_get_playlist_info(bd, selectedNum, selectedAngle - 1);
  if (!activeInfo) {
    bd_close(bd);
    return nil;
  }

  std::vector<BDClipByteSpan> clips;
  std::unordered_map<int, NSString *> languages;
  uint64_t bdOffset = 0;
  for (uint32_t c = 0; c < activeInfo->clip_count; ++c) {
    const BLURAY_CLIP_INFO &clip = activeInfo->clips[c];
    uint64_t byteLen = uint64_t(clip.pkt_count) * 192ULL;
    BDClipByteSpan span;
    span.bdByteStart = bdOffset;
    span.bdByteEnd = bdOffset + byteLen;
    span.startTime90k = clip.start_time;
    span.inTime90k = clip.in_time;
    span.outTime90k = clip.out_time;
    clips.push_back(span);
    bdOffset += byteLen;
    collectLanguages(clip.audio_streams, clip.audio_stream_count, languages);
    collectLanguages(clip.pg_streams, clip.pg_stream_count, languages);
  }

  NSMutableArray<FFmpegChapterInfo *> *chapters = [NSMutableArray array];
  for (uint32_t k = 0; k < activeInfo->chapter_count; ++k) {
    const BLURAY_TITLE_CHAPTER &ch = activeInfo->chapters[k];
    FFmpegChapterInfo *info = [FFmpegChapterInfo new];
    info.chapterID = static_cast<int64_t>(k + 1);
    info.startTime = static_cast<double>(ch.start) / kBDTimeBase;
    if (ch.chapter_name && ch.chapter_name[0] != '\0')
      info.title = [NSString stringWithUTF8String:ch.chapter_name];
    [chapters addObject:info];
  }

  bd_free_title_info(activeInfo);

  BluRayISOSession *session = [[BluRayISOSession alloc] init];
  session->_bd = bd;
  session->_clips = std::move(clips);
  session->_languagesByPID = std::move(languages);
  session->_virtualPos = 0;
  session.titles = titles;
  session.selectedTitle = selected;
  session.chapters = chapters;
  session.supportsDiscMenu = discInfo->top_menu_supported &&
                             discInfo->num_hdmv_titles > 0 &&
                             !(discInfo->top_menu && discInfo->top_menu->bdj);
  return session;
}

- (void)dealloc {
  [self close];
}

- (int)readBytes:(uint8_t *)buffer maxLength:(int)length {
  if (!_bd || length <= 0)
    return AVERROR_EOF;

  uint64_t bdPos = static_cast<uint64_t>(bd_tell(_bd));
  const BDClipByteSpan *activeClip = nullptr;
  int toRead = length;
  for (const auto &clip : _clips) {
    if (bdPos >= clip.bdByteStart && bdPos < clip.bdByteEnd) {
      activeClip = &clip;
      uint64_t remain = clip.bdByteEnd - bdPos;
      if (remain < static_cast<uint64_t>(toRead))
        toRead = static_cast<int>(remain);
      break;
    }
  }

  int n = bd_read(_bd, buffer, toRead);
  if (n < 0)
    return AVERROR(EIO);
  if (n == 0)
    return AVERROR_EOF;

  if (activeClip) {
    int64_t shift = static_cast<int64_t>(activeClip->startTime90k) -
                    static_cast<int64_t>(activeClip->inTime90k);
    if (!_virtualSpans.empty() &&
        _virtualSpans.back().virtualByteEnd == _virtualPos &&
        _virtualSpans.back().shift90k == shift) {
      _virtualSpans.back().virtualByteEnd += n;
    } else {
      BDVirtualClipSpan vspan;
      vspan.virtualByteStart = _virtualPos;
      vspan.virtualByteEnd = _virtualPos + n;
      vspan.shift90k = shift;
      _virtualSpans.push_back(vspan);
      if (_virtualSpans.size() > 4096)
        _virtualSpans.pop_front();
    }
  }
  _virtualPos += n;
  return n;
}

- (BOOL)seekToTime:(double)seconds nextVirtualPos:(int64_t)virtualPos {
  if (!_bd)
    return NO;
  double clamped = std::max(0.0, std::min(seconds, self.selectedTitle.duration));
  // libbluray ignores a seek to the title's end or beyond, so stop one of its 45 kHz ticks short.
  int64_t last = std::llround(self.selectedTitle.duration * kBDTimeBase) - 2;
  uint64_t ticks = static_cast<uint64_t>(std::max<int64_t>(0, std::min<int64_t>(std::llround(clamped * kBDTimeBase), last)));
  int64_t res = bd_seek_time(_bd, ticks);
  _virtualSpans.clear();
  _virtualPos = virtualPos;
  return res >= 0;
}

- (void)rebasePacket:(struct AVPacket *)packet stream:(const struct AVStream *)stream {
  if (!packet || !stream || _virtualSpans.empty())
    return;

  const BDVirtualClipSpan *matched = &_virtualSpans.back();
  if (packet->pos >= 0) {
    for (auto it = _virtualSpans.rbegin(); it != _virtualSpans.rend(); ++it) {
      if (packet->pos >= it->virtualByteStart && packet->pos < it->virtualByteEnd) {
        matched = &(*it);
        break;
      }
    }
  }

  int64_t shiftStream = av_rescale_q(matched->shift90k, (AVRational){1, kBDTimeBase}, stream->time_base);
  if (packet->pts != AV_NOPTS_VALUE)
    packet->pts = av_sat_add64(packet->pts, shiftStream);
  if (packet->dts != AV_NOPTS_VALUE)
    packet->dts = av_sat_add64(packet->dts, shiftStream);
}

- (void)applyMetadataToFormatContext:(struct AVFormatContext *)ctx {
  if (!ctx)
    return;
  for (unsigned i = 0; i < ctx->nb_streams; ++i) {
    AVStream *st = ctx->streams[i];
    auto it = _languagesByPID.find(st->id);
    if (it != _languagesByPID.end())
      av_dict_set(&st->metadata, "language", it->second.UTF8String, 0);
  }
}

- (void)close {
  if (_bd) {
    bd_close(_bd);
    _bd = nullptr;
  }
  _clips.clear();
  _virtualSpans.clear();
}

@end
