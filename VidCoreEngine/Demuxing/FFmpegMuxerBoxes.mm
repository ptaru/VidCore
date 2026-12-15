#define AVMediaType FFmpegAVMediaType
#import "FFmpegBridge.h"
#undef AVMediaType

#import "FFmpegMuxerBoxes.h"
#import <algorithm>
#import <cmath>

static uint32_t readBE32(const uint8_t *p) {
  return (uint32_t(p[0]) << 24) | (uint32_t(p[1]) << 16) | (uint32_t(p[2]) << 8) | uint32_t(p[3]);
}

static uint64_t readBE64(const uint8_t *p) {
  return (uint64_t(readBE32(p)) << 32) | uint64_t(readBE32(p + 4));
}

static void writeBE32(uint8_t *p, uint32_t v) {
  p[0] = uint8_t(v >> 24);
  p[1] = uint8_t(v >> 16);
  p[2] = uint8_t(v >> 8);
  p[3] = uint8_t(v);
}

static void writeBE64(uint8_t *p, uint64_t v) {
  writeBE32(p, uint32_t(v >> 32));
  writeBE32(p + 4, uint32_t(v & 0xFFFFFFFF));
}

/// Adds each track's first packet DTS (or fallback `offsetSeconds`) to every `tfdt` in
/// `moof`s. The muxer pads later tracks to start at the earliest first DTS, so when all start
/// after zero offset all by that earliest DTS (own DTS would shift late by padding, e.g. reordered video).
void adjustFragmentTFDT(
    NSMutableData *buffer,
    AVFormatContext *fmt,
    const std::vector<int64_t> &firstPacketDTS,
    double fallbackOffsetSeconds
) {
  if (!fmt) return;
  const int64_t fallbackUS = (int64_t)llround(fallbackOffsetSeconds * AV_TIME_BASE);
  int64_t earliestUS = INT64_MAX;
  int recorded = 0;
  bool allPositive = true;
  for (size_t i = 0; i < firstPacketDTS.size() && i < fmt->nb_streams; ++i) {
    if (firstPacketDTS[i] == AV_NOPTS_VALUE) continue;
    ++recorded;
    allPositive &= firstPacketDTS[i] > 0;
    earliestUS = std::min(earliestUS, av_rescale_q(firstPacketDTS[i], fmt->streams[i]->time_base, AV_TIME_BASE_Q));
  }
  const bool useEarliest = recorded > 1 && allPositive;
  uint8_t *bytes = static_cast<uint8_t *>(buffer.mutableBytes);
  const size_t total = buffer.length;
  size_t pos = 0;
  while (pos + 8 <= total) {
    const uint32_t boxSize = readBE32(bytes + pos);
    if (boxSize < 8 || pos + boxSize > total) break;
    if (memcmp(bytes + pos + 4, "moof", 4) == 0) {
      size_t moofEnd = pos + boxSize;
      size_t child = pos + 8;
      while (child + 8 <= moofEnd) {
        const uint32_t childSize = readBE32(bytes + child);
        if (childSize < 8 || child + childSize > moofEnd) break;
        if (memcmp(bytes + child + 4, "traf", 4) == 0) {
          size_t trafEnd = child + childSize;
          uint32_t trackID = 0;
          size_t leaf = child + 8;
          while (leaf + 8 <= trafEnd) {
            const uint32_t leafSize = readBE32(bytes + leaf);
            if (leafSize < 8 || leaf + leafSize > trafEnd) break;
            if (memcmp(bytes + leaf + 4, "tfhd", 4) == 0 && leafSize >= 16) {
              trackID = readBE32(bytes + leaf + 12);
            } else if (memcmp(bytes + leaf + 4, "tfdt", 4) == 0 && trackID > 0 &&
                       trackID <= fmt->nb_streams) {
              const size_t streamIdx = trackID - 1;
              int64_t delta = 0;
              if (useEarliest && streamIdx < firstPacketDTS.size() &&
                  firstPacketDTS[streamIdx] != AV_NOPTS_VALUE) {
                delta = av_rescale_q(earliestUS, AV_TIME_BASE_Q, fmt->streams[streamIdx]->time_base);
              } else if (streamIdx < firstPacketDTS.size() && firstPacketDTS[streamIdx] != AV_NOPTS_VALUE &&
                  firstPacketDTS[streamIdx] > 0) {
                delta = firstPacketDTS[streamIdx];
              } else if (fallbackOffsetSeconds > 0) {
                delta = av_rescale_q(fallbackUS, AV_TIME_BASE_Q, fmt->streams[streamIdx]->time_base);
              }
              if (delta > 0) {
                const uint8_t version = bytes[leaf + 8];
                if (version == 1 && leafSize >= 20) {
                  uint64_t cur = readBE64(bytes + leaf + 12);
                  writeBE64(bytes + leaf + 12, cur + (uint64_t)delta);
                } else if (version == 0 && leafSize >= 16) {
                  uint32_t cur = readBE32(bytes + leaf + 12);
                  writeBE32(bytes + leaf + 12, cur + (uint32_t)delta);
                }
              }
            }
            leaf += leafSize;
          }
        }
        child += childSize;
      }
    }
    pos += boxSize;
  }
}

static uint64_t readBoxSize(const uint8_t *bytes, size_t pos, size_t total) {
  if (pos + 8 > total) return 0;
  uint64_t size = readBE32(bytes + pos);
  if (size == 1) {
    if (pos + 16 > total) return 0;
    size = readBE64(bytes + pos + 8);
  }
  return size;
}

bool hasTopLevelBox(NSData *data, const char fourCC[4]) {
  if (!data || data.length < 8) return false;
  const uint8_t *bytes = static_cast<const uint8_t *>(data.bytes);
  const size_t total = data.length;
  size_t pos = 0;
  while (pos + 8 <= total) {
    const uint64_t boxSize = readBoxSize(bytes, pos, total);
    if (boxSize < 8 || pos + boxSize > total) break;
    if (memcmp(bytes + pos + 4, fourCC, 4) == 0) return true;
    pos += (size_t)boxSize;
  }
  return false;
}

void extractInitBoxesBeforeMoof(NSMutableData *buffer, NSMutableData *initOut) {
  if (!buffer || buffer.length < 8) return;
  const uint8_t *bytes = static_cast<const uint8_t *>(buffer.bytes);
  const size_t total = buffer.length;
  size_t pos = 0;
  while (pos + 8 <= total) {
    const uint64_t boxSize = readBoxSize(bytes, pos, total);
    if (boxSize < 8 || pos + boxSize > total) break;
    if (memcmp(bytes + pos + 4, "moof", 4) == 0 || memcmp(bytes + pos + 4, "styp", 4) == 0) {
      break;
    }
    pos += (size_t)boxSize;
  }
  if (pos > 0) {
    if (initOut) {
      [initOut appendBytes:bytes length:pos];
    }
    [buffer replaceBytesInRange:NSMakeRange(0, pos) withBytes:nullptr length:0];
  }
}

std::vector<uint8_t> hevcParameterSets(const AVPacket *packet, int lengthSize) {
  std::vector<uint8_t> arrays[3];
  bool seen[3] = {false, false, false};
  const uint8_t *data = packet->data;
  const int size = packet->size;
  int offset = 0;
  while (offset + lengthSize <= size) {
    uint32_t length = 0;
    for (int i = 0; i < lengthSize; ++i) length = (length << 8) | data[offset + i];
    offset += lengthSize;
    if (length == 0 || length > (uint32_t)(size - offset)) break;
    const int type = (data[offset] >> 1) & 0x3f;
    if (type >= 32 && type <= 34 && !seen[type - 32] && length <= 0xffff) {
      seen[type - 32] = true;
      // array_completeness, type; one NAL unit; its length; the unit.
      const uint8_t header[5] = {(uint8_t)(0x80 | type), 0, 1, (uint8_t)(length >> 8), (uint8_t)length};
      arrays[type - 32].insert(arrays[type - 32].end(), header, header + 5);
      arrays[type - 32].insert(arrays[type - 32].end(), data + offset, data + offset + length);
    }
    offset += (int)length;
  }
  if (!(seen[0] && seen[1] && seen[2])) return {};
  std::vector<uint8_t> result;
  for (const auto &array : arrays) result.insert(result.end(), array.begin(), array.end());
  return result;
}
