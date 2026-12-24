#import "DiscTitleDescriptor.h"

#include <algorithm>
#include <cerrno>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>
#include <vector>

namespace {
constexpr uint64_t ticksPerSecond = 45000;

uint16_t read16(const uint8_t *p) {
  return (uint16_t(p[0]) << 8) | p[1];
}

uint32_t read32(const uint8_t *p) {
  return (uint32_t(read16(p)) << 16) | read16(p + 2);
}

struct Clip {
  uint32_t inTime;
  uint32_t outTime;
  uint64_t titleStart;
};

uint64_t microseconds(uint64_t ticks) {
  return (ticks / ticksPerSecond) * 1000000 +
      ((ticks % ticksPerSecond) * 1000000 + ticksPerSecond / 2) / ticksPerSecond;
}

NSString *decimalTime(uint64_t us) {
  // Build locale-independent seconds for the concat script.
  return [NSString stringWithFormat:@"%llu.%06llu", us / 1000000, us % 1000000];
}

void readLanguages(const uint8_t *item, size_t length,
                   NSMutableDictionary<NSNumber *, NSString *> *languages,
                   NSMutableOrderedSet<NSNumber *> *pids) {
  size_t stn = 32;
  if (item[10] & 0x10) {
    if (length < 34 || item[32] == 0)
      return;
    stn += 2 + 10 * (item[32] - 1);
  }
  if (stn + 16 > length)
    return;
  size_t end = stn + 2 + read16(item + stn);
  if (end > length || end < stn + 16)
    return;
  unsigned video = item[stn + 4];
  unsigned audio = item[stn + 5];
  unsigned graphics = item[stn + 6];
  size_t pos = stn + 16;
  for (unsigned i = 0; i < video + audio + graphics; ++i) {
    if (pos == end)
      return;
    size_t entryLength = item[pos++];
    if (entryLength + 1 > end - pos)
      return;
    const uint8_t *entry = item + pos;
    pos += entryLength;
    size_t attrLength = item[pos++];
    if (attrLength > end - pos)
      return;
    if (entryLength >= 3 && entry[0] == 1)
      [pids addObject:@(read16(entry + 1))];
    size_t languageOffset = i < video + audio ? 2 : 1;
    if (i >= video && entryLength >= 3 && entry[0] == 1 &&
        attrLength >= languageOffset + 3 &&
        (i < video + audio || item[pos] == 0x90)) {
      NSString *language = [[NSString alloc] initWithBytes:item + pos + languageOffset
                                                   length:3 encoding:NSASCIIStringEncoding];
      NSNumber *pid = @(read16(entry + 1));
      if (language && !languages[pid])
        languages[pid] = language;
    }
    pos += attrLength;
  }
}
}

@interface DiscSeekPoint ()
@property(nonatomic, readwrite) NSURL *clipURL;
@property(nonatomic, readwrite) int64_t byteOffset;
@property(nonatomic, readwrite) int64_t titleStartUS;
@property(nonatomic, readwrite) int64_t titleEndUS;
@property(nonatomic, readwrite) int64_t sourceStartUS;
@property(nonatomic, readwrite) int64_t sourceEndUS;
@end

@implementation DiscSeekPoint
@end

@interface DiscPlayItem : NSObject
@property(nonatomic) NSURL *url;
@property(nonatomic) NSURL *clipInfo;
@property(nonatomic) uint32_t inTime;
@property(nonatomic) uint32_t outTime;
@property(nonatomic) uint64_t titleStart;
@property(nonatomic) uint8_t clockID;
@end

@implementation DiscPlayItem
@end

// Resolve a CPI entry point in the play item's selected STC sequence.
static int64_t clipPacketForTime(NSData *data, uint8_t clockID, int pid, uint32_t time) {
  const auto *bytes = static_cast<const uint8_t *>(data.bytes);
  size_t length = data.length;
  if (length < 60 || memcmp(bytes, "HDMV", 4))
    return -1;
  uint32_t packetCount = read32(bytes + 56);
  size_t sequence = read32(bytes + 8);
  size_t cpi = read32(bytes + 16);
  if (sequence > length - 6 || cpi > length - 8)
    return -1;
  size_t sequenceSize = read32(bytes + sequence);
  size_t cpiSize = read32(bytes + cpi);
  if (sequenceSize < 2 || sequenceSize > length - sequence - 4 ||
      cpiSize < 4 || cpiSize > length - cpi - 4)
    return -1;
  size_t sequenceEnd = sequence + 4 + sequenceSize;
  size_t cpiEnd = cpi + 4 + cpiSize;
  size_t cursor = sequence + 6;
  uint32_t first = packetCount, last = packetCount;
  bool foundClock = false;
  for (unsigned i = 0; i < bytes[sequence + 5]; ++i) {
    if (sequenceEnd - cursor < 6)
      return -1;
    unsigned count = bytes[cursor + 4], firstID = bytes[cursor + 5];
    cursor += 6;
    if (count > (sequenceEnd - cursor) / 14)
      return -1;
    for (unsigned j = 0; j < count; ++j, cursor += 14) {
      uint32_t start = read32(bytes + cursor + 2);
      if (foundClock && start > first)
        last = std::min(last, start);
      if (firstID + j == clockID) {
        if (foundClock || time < read32(bytes + cursor + 6) ||
            time > read32(bytes + cursor + 10))
          return -1;
        foundClock = true;
        first = start;
      }
    }
  }
  if (!foundClock || first >= last)
    return -1;
  size_t epBase = cpi + 6;
  unsigned streams = bytes[epBase + 1];
  if (streams > (cpiEnd - epBase - 2) / 12)
    return -1;
  for (unsigned i = 0; i < streams; ++i) {
    const uint8_t *entry = bytes + epBase + 2 + 12 * i;
    if (read16(entry) != pid)
      continue;
    uint64_t fields = (uint64_t(read16(entry + 2)) << 32) | read32(entry + 4);
    unsigned coarseCount = (fields >> 18) & 0xffff;
    unsigned fineCount = fields & 0x3ffff;
    size_t offset = read32(entry + 8);
    if (offset > cpiEnd - epBase || cpiEnd - epBase - offset < 4)
      return -1;
    size_t map = epBase + offset;
    size_t fineOffset = read32(bytes + map);
    if (coarseCount > (cpiEnd - map - 4) / 8 || fineOffset < 4 + 8 * coarseCount ||
        fineOffset > cpiEnd - map || fineCount > (cpiEnd - map - fineOffset) / 4)
      return -1;
    int64_t best = -1;
    uint64_t bestTime = 0;
    for (unsigned j = 0; j < coarseCount; ++j) {
      const uint8_t *coarse = bytes + map + 4 + j * 8;
      uint32_t word = read32(coarse);
      unsigned begin = word >> 14;
      unsigned end = j + 1 == coarseCount ? fineCount : read32(coarse + 8) >> 14;
      if (begin > end || end > fineCount)
        return -1;
      uint64_t ptsBase = uint64_t(word & 0x3ffe) << 18;
      uint32_t packetBase = read32(coarse + 4) & ~0x1ffffu;
      for (unsigned k = begin; k < end; ++k) {
        uint32_t fine = read32(bytes + map + fineOffset + 4 * k);
        uint64_t pts = ptsBase + (((fine >> 17) & 0x7ff) << 8);
        uint32_t packet = packetBase + (fine & 0x1ffff);
        if (packet >= first && packet < last && pts <= time && (best < 0 || pts >= bestTime)) {
          best = packet;
          bestTime = pts;
        }
      }
    }
    return best;
  }
  return -1;
}

@interface DiscTitleDescriptor ()
@property(nonatomic, readwrite) NSString *identifier;
@property(nonatomic, readwrite) double duration;
@property(nonatomic, readwrite) NSString *titleName;
@property(nonatomic, readwrite) NSInteger angle;
@property(nonatomic) NSInteger angleCount;
@property(nonatomic) NSArray<DiscPlayItem *> *playItems;
@property(nonatomic, copy) NSData *clipSignature;
@property(nonatomic, readwrite) NSString *concatScript;
@property(nonatomic, readwrite) NSDictionary<NSNumber *, NSString *> *languagesByPID;
@property(nonatomic, readwrite) BOOL supportsHDMVMenu;
@end

@implementation DiscTitleDescriptor

- (instancetype)initWithIdentifier:(NSString *)identifier
                      titleName:(NSString *)titleName
                          duration:(double)duration
                             angle:(NSInteger)angle {
  self = [super init];
  if (self) {
    _identifier = [identifier copy];
    _titleName = [titleName copy];
    _duration = duration;
    _angle = angle;
    _angleCount = 1;
    _languagesByPID = @{};
    _concatScript = @"";
    _supportsHDMVMenu = NO;
  }
  return self;
}

+ (instancetype)readPlaylist:(NSURL *)url streams:(NSDictionary<NSString *, NSURL *> *)streams angle:(NSInteger)angle {
  NSNumber *regular;
  NSNumber *size;
  if (![url getResourceValue:&regular forKey:NSURLIsRegularFileKey error:nil] ||
      !regular.boolValue || ![url getResourceValue:&size forKey:NSURLFileSizeKey error:nil] ||
      size.unsignedLongLongValue > 16 * 1024 * 1024)
    return nil;
  NSData *data = [NSData dataWithContentsOfURL:url];
  const uint8_t *bytes = (const uint8_t *)data.bytes;
  size_t length = data.length;
  if (length < 20 || memcmp(bytes, "MPLS", 4))
    return nil;
  size_t playlist = read32(bytes + 8);
  size_t marks = read32(bytes + 12);
  if (playlist > length - 10)
    return nil;
  size_t listLength = read32(bytes + playlist);
  if (listLength < 6 || listLength > length - playlist - 4)
    return nil;

  uint16_t count = read16(bytes + playlist + 6);
  size_t pos = playlist + 10;
  size_t listEnd = playlist + 4 + listLength;
  uint64_t total = 0;
  NSInteger angleCount = 1;
  std::vector<Clip> clips;
  NSMutableArray<DiscPlayItem *> *playItems = [NSMutableArray array];
  NSMutableData *signature = [NSMutableData data];
  NSMutableDictionary<NSNumber *, NSString *> *languages = [NSMutableDictionary dictionary];
  NSMutableOrderedSet<NSNumber *> *pids = [NSMutableOrderedSet orderedSet];
  NSMutableString *script = [NSMutableString stringWithString:@"ffconcat version 1.0\n"];
  for (uint16_t i = 0; i < count; ++i) {
    if (listEnd - pos < 2)
      return nil;
    size_t itemLength = read16(bytes + pos);
    pos += 2;
    if (itemLength < 32 || itemLength > listEnd - pos)
      return nil;
    const uint8_t *item = bytes + pos;
    pos += itemLength;
    size_t angleBytes = 0;
    if (item[10] & 0x10) {
      if (itemLength < 34 || item[32] == 0)
        return nil;
      angleCount = MAX(angleCount, item[32]);
      angleBytes = 2 + 10 * (item[32] - 1);
      if (angleBytes > itemLength - 32)
        return nil;
    }
    [signature appendBytes:item length:20];
    if (angleBytes)
      [signature appendBytes:item + 32 length:angleBytes];
    if (memcmp(item + 5, "M2TS", 4))
      return nil;

    const uint8_t *selectedClip = item;
    if (angleBytes && angle > 1 && angle <= item[32])
      selectedClip = item + 34 + (angle - 2) * 10;
    if (memcmp(selectedClip + 5, "M2TS", 4))
      return nil;
    NSString *clipID = [[NSString alloc] initWithBytes:selectedClip length:5 encoding:NSASCIIStringEncoding];
    if (!clipID)
      return nil;
    NSURL *clipURL = streams[clipID];
    NSString *path = clipURL.path;
    uint32_t inTime = read32(item + 12);
    uint32_t outTime = read32(item + 16);
    if (!path || [path rangeOfCharacterFromSet:NSCharacterSet.newlineCharacterSet].location != NSNotFound ||
        outTime <= inTime)
      return nil;

    NSString *quotedPath = [path stringByReplacingOccurrencesOfString:@"'" withString:@"'\\''"];
    // Leave time to decode GOP containing playlist's first picture; packet offset restores edit point.
    uint32_t decodeStart = inTime - std::min<uint32_t>(inTime, 2 * ticksPerSecond);
    uint64_t prerollUS = microseconds(inTime) - microseconds(decodeStart);
    uint64_t durationUS = microseconds(total + outTime - inTime) - microseconds(total);
    [script appendFormat:@"file 'file:%@'\ninpoint %@\noutpoint %@\nduration %@\n"
                          "option format_whitelist mpegts\n"
                          "file_packet_meta player.clip_preroll %llu\n"
                          "file_packet_meta player.clip_start %llu\n"
                          "file_packet_meta player.clip_duration %llu\n",
        quotedPath, decimalTime(microseconds(decodeStart)), decimalTime(microseconds(outTime)),
        decimalTime(durationUS), prerollUS, microseconds(total), durationUS];
    DiscPlayItem *playItem = [DiscPlayItem new];
    playItem.url = clipURL;
    NSURL *root = clipURL.URLByDeletingLastPathComponent.URLByDeletingLastPathComponent;
    NSURL *info = [root URLByAppendingPathComponent:@"CLIPINF" isDirectory:YES];
    NSString *extension = [clipURL.pathExtension.lowercaseString isEqualToString:@"mts"] ? @"CPI" : @"clpi";
    playItem.clipInfo = [info URLByAppendingPathComponent:[clipID stringByAppendingPathExtension:extension]];
    playItem.inTime = inTime;
    playItem.outTime = outTime;
    playItem.titleStart = total;
    playItem.clockID = selectedClip == item ? item[11] : selectedClip[9];
    [playItems addObject:playItem];
    readLanguages(item, itemLength, languages, pids);
    clips.push_back({inTime, outTime, total});
    total += outTime - inTime;
  }
  if (clips.empty())
    return nil;

  std::vector<uint64_t> chapters;
  if (marks && marks <= length - 6) {
    size_t markLength = read32(bytes + marks);
    unsigned count = read16(bytes + marks + 4);
    if (markLength <= length - marks - 4 && markLength >= 2 + count * 14) {
      for (unsigned i = 0; i < count; ++i) {
        const uint8_t *mark = bytes + marks + 6 + i * 14;
        unsigned index = read16(mark + 2);
        if (mark[1] != 1 || index >= clips.size())
          continue;
        const Clip &clip = clips[index];
        uint32_t time = read32(mark + 4);
        if (time >= clip.inTime && time < clip.outTime)
          chapters.push_back(clip.titleStart + time - clip.inTime);
      }
    }
  }
  std::sort(chapters.begin(), chapters.end());
  chapters.erase(std::unique(chapters.begin(), chapters.end()), chapters.end());
  for (size_t i = 0; i < chapters.size(); ++i) {
    uint64_t end = i + 1 < chapters.size() ? chapters[i + 1] : total;
    [script appendFormat:@"chapter %zu %@ %@\n", i + 1, decimalTime(microseconds(chapters[i])), decimalTime(microseconds(end))];
  }
  DiscTitleDescriptor *title = [DiscTitleDescriptor new];
  // Match by transport PID so a different PMT order does not switch tracks.
  for (NSNumber *pid in pids)
    [script appendFormat:@"stream\nexact_stream_id %@\n", pid];
  title.concatScript = script;
  title.playItems = playItems;
  title.languagesByPID = languages;
  title.titleName = url.lastPathComponent;
  title.angle = angle;
  title.angleCount = angleCount;
  title.identifier = angle == 1 ? title.titleName :
      [NSString stringWithFormat:@"%@#%ld", title.titleName, (long)angle];
  title.duration = (double)total / ticksPerSecond;
  title.clipSignature = signature;
  title.supportsHDMVMenu = ![url.path.lowercaseString containsString:@"/avchd/"] &&
                           ![title.titleName.pathExtension.lowercaseString isEqualToString:@"mpl"];
  return title;
}

- (DiscSeekPoint *)seekPointAtTime:(double)seconds videoPID:(int)pid {
  if (!isfinite(seconds) || seconds < 0 || seconds >= self.duration || pid <= 0)
    return nil;
  uint64_t target = (uint64_t)floor(seconds * ticksPerSecond + 1e-6);
  for (DiscPlayItem *item in self.playItems) {
    uint64_t end = item.titleStart + item.outTime - item.inTime;
    if (target >= end)
      continue;
    NSNumber *size, *regular;
    NSURL *info = item.clipInfo;
    if (![info getResourceValue:&regular forKey:NSURLIsRegularFileKey error:nil] || !regular.boolValue) {
      NSString *alternate = [info.pathExtension isEqualToString:@"CPI"] ? @"clpi" : @"CPI";
      info = [info.URLByDeletingPathExtension URLByAppendingPathExtension:alternate];
      if (![info getResourceValue:&regular forKey:NSURLIsRegularFileKey error:nil] || !regular.boolValue)
        return nil;
    }
    if (![info getResourceValue:&size forKey:NSURLFileSizeKey error:nil] ||
        size.unsignedLongLongValue > 16 * 1024 * 1024)
      return nil;
    NSData *data = [NSData dataWithContentsOfURL:info options:NSDataReadingMappedIfSafe error:nil];
    int64_t packet = clipPacketForTime(data, item.clockID, pid,
                                      item.inTime + (uint32_t)(target - item.titleStart));
    if (packet < 0)
      return nil;
    DiscSeekPoint *point = [DiscSeekPoint new];
    point.clipURL = item.url;
    point.byteOffset = packet * 192;
    point.titleStartUS = microseconds(item.titleStart);
    point.titleEndUS = microseconds(end);
    point.sourceStartUS = microseconds(item.inTime);
    point.sourceEndUS = microseconds(item.outTime);
    return point;
  }
  return nil;
}

- (int)finalClipError {
  NSURL *url = self.playItems.lastObject.url;
  if (!url)
    return 0;
  int descriptor = open(url.fileSystemRepresentation, O_RDONLY | O_CLOEXEC);
  if (descriptor < 0)
    return errno;
  struct stat info;
  uint8_t byte;
  int failure = fstat(descriptor, &info) != 0 ||
      (info.st_size > 0 && pread(descriptor, &byte, 1, info.st_size - 1) < 0) ? errno : 0;
  close(descriptor);
  return failure;
}

+ (NSArray<DiscTitleDescriptor *> *)titlesInFolder:(NSURL *)folder includingTitle:(NSString *)identifier {
  NSFileManager *files = NSFileManager.defaultManager;
  for (NSString *relative in @[@"", @"BDMV", @"AVCHD/BDMV", @"PRIVATE/AVCHD/BDMV"]) {
    NSURL *root = relative.length ? [folder URLByAppendingPathComponent:relative] : folder;
    NSArray<NSURL *> *playlists = [files contentsOfDirectoryAtURL:[root URLByAppendingPathComponent:@"PLAYLIST"]
                                      includingPropertiesForKeys:nil options:NSDirectoryEnumerationSkipsHiddenFiles error:nil];
    if (!playlists.count)
      continue;
    NSArray<NSURL *> *clips = [files contentsOfDirectoryAtURL:[root URLByAppendingPathComponent:@"STREAM"]
                                  includingPropertiesForKeys:@[NSURLIsRegularFileKey]
                                                     options:NSDirectoryEnumerationSkipsHiddenFiles error:nil];
    NSMutableDictionary<NSString *, NSURL *> *streams = [NSMutableDictionary dictionary];
    for (NSURL *clip in clips) {
      NSString *ext = clip.pathExtension.lowercaseString;
      if (![ext isEqualToString:@"m2ts"] && ![ext isEqualToString:@"mts"])
        continue;
      NSNumber *regular;
      if ([clip getResourceValue:&regular forKey:NSURLIsRegularFileKey error:nil] && regular.boolValue)
        streams[clip.URLByDeletingPathExtension.lastPathComponent] = clip;
    }
    NSMutableArray<DiscTitleDescriptor *> *titles = [NSMutableArray array];
    NSMutableSet<NSData *> *seen = [NSMutableSet set];
    for (NSURL *playlist in [playlists sortedArrayUsingComparator:^NSComparisonResult(NSURL *a, NSURL *b) {
      return [a.lastPathComponent compare:b.lastPathComponent options:NSLiteralSearch];
    }]) {
      @autoreleasepool {
        NSString *ext = playlist.pathExtension.lowercaseString;
        if (![ext isEqualToString:@"mpls"] && ![ext isEqualToString:@"mpl"])
          continue;
        DiscTitleDescriptor *title = [self readPlaylist:playlist streams:streams angle:1];
        BOOL explicitlySelected = title && identifier &&
            [[identifier componentsSeparatedByString:@"#"].firstObject caseInsensitiveCompare:title.titleName] == NSOrderedSame;
        if (title && (explicitlySelected || ![seen containsObject:title.clipSignature])) {
          [seen addObject:title.clipSignature];
          [titles addObject:title];
          for (NSInteger angle = 2; angle <= title.angleCount; ++angle) {
            DiscTitleDescriptor *alternate = [self readPlaylist:playlist streams:streams angle:angle];
            if (alternate) [titles addObject:alternate];
          }
        }
      }
    }
    if (titles.count) {
      // Short AVCHD recordings are titles in their own right.
      double maxDuration = 0;
      for (DiscTitleDescriptor *title in titles)
        maxDuration = std::max(maxDuration, title.duration);
      BOOL camcorder = [root.path.lowercaseString containsString:@"/avchd/"] ||
                       [titles.firstObject.identifier.pathExtension.lowercaseString isEqualToString:@"mpl"];
      if (!camcorder && maxDuration >= 10)
        [titles filterUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(DiscTitleDescriptor *title, NSDictionary *bindings) {
          return title.duration >= 10 || (identifier && [title.identifier caseInsensitiveCompare:identifier] == NSOrderedSame);
        }]];
      return titles;
    }
  }
  return @[];
}
@end
