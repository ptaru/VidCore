#define AVMediaType FFmpegAVMediaType
#import "FFmpegBridge.h"
#undef AVMediaType

#import "DolbyVisionLayerMuxer.h"

#include <algorithm>
#include <cstdlib>
#include <cstring>
#include <limits>
#include <vector>

namespace {

constexpr int64_t kSyncToleranceUS = 25000;
constexpr int64_t kDiscontinuityUS = 100000;
constexpr size_t kMaxUnsyncedBasePackets = 12;

int nalType(const uint8_t *nal) { return (nal[0] >> 1) & 63; }

bool hasValidLengthPrefix(const uint8_t *data, size_t size, int lengthSize) {
  if (!data || lengthSize <= 0 || lengthSize > 4 || size < static_cast<size_t>(lengthSize))
    return false;
  size_t offset = 0;
  size_t count = 0;
  while (size - offset >= static_cast<size_t>(lengthSize)) {
    size_t length = 0;
    for (int i = 0; i < lengthSize; ++i)
      length = (length << 8) | data[offset++];
    if (length == 0 || length > size - offset)
      return false;
    offset += length;
    ++count;
  }
  return offset == size && count > 0;
}

template <typename Visit>
void forEachNAL(const uint8_t *data, size_t size, int lengthSize, Visit &&visit) {
  if (!data || size < 2)
    return;
  if (lengthSize > 0 && hasValidLengthPrefix(data, size, lengthSize)) {
    size_t offset = 0;
    while (size - offset >= static_cast<size_t>(lengthSize)) {
      size_t length = 0;
      for (int i = 0; i < lengthSize; ++i)
        length = (length << 8) | data[offset++];
      if (length > size - offset)
        return;
      if (length >= 2)
        visit(data + offset, length);
      offset += length;
    }
    return;
  }
  auto findStartCode = [&](size_t from) {
    for (size_t i = from; i + 3 <= size; ++i) {
      if (data[i] == 0 && data[i + 1] == 0 && data[i + 2] == 1)
        return i;
    }
    return size;
  };
  for (size_t start = findStartCode(0); start < size;) {
    const size_t begin = start + 3;
    const size_t next = findStartCode(begin);
    size_t end = next;
    while (end > begin && data[end - 1] == 0)
      --end;
    if (end - begin >= 2)
      visit(data + begin, end - begin);
    start = next;
  }
}

bool isIRAP(const uint8_t *data, size_t size, int nalLengthSize) {
  bool irap = false;
  forEachNAL(data, size, nalLengthSize, [&](const uint8_t *nal, size_t) {
    const int type = nalType(nal);
    if (type >= 16 && type <= 23)
      irap = true;
  });
  return irap;
}

struct NALSpan {
  const uint8_t *data;
  size_t size;
  const uint8_t *header;
  bool deferred;
};

void writeNAL(uint8_t *&out, const NALSpan &nal, int lengthSize) {
  const size_t total = nal.size + (nal.header ? 2 : 0);
  if (lengthSize > 0) {
    for (int i = lengthSize - 1; i >= 0; --i)
      *out++ = static_cast<uint8_t>((total >> (i * 8)) & 0xFF);
  } else {
    constexpr uint8_t startCode[] = {0, 0, 0, 1};
    memcpy(out, startCode, sizeof(startCode));
    out += sizeof(startCode);
  }
  if (nal.header) {
    memcpy(out, nal.header, 2);
    out += 2;
  }
  memcpy(out, nal.data, nal.size);
  out += nal.size;
}

void freeQueue(std::deque<AVPacket *> &queue) {
  for (AVPacket *pkt : queue)
    av_packet_free(&pkt);
  queue.clear();
}

} // namespace

int DolbyVisionHEVCNALLengthSize(const uint8_t *extradata, int size) {
  return extradata && size >= 23 && extradata[0] == 1 ? (extradata[21] & 3) + 1 : 0;
}

DolbyVisionLayerMuxer::DolbyVisionLayerMuxer(AVRational baseTimeBase, AVRational elTimeBase,
                                             int baseNALLengthSize, int elNALLengthSize)
    : baseTimeBase(baseTimeBase), elTimeBase(elTimeBase),
      baseNALLengthSize(baseNALLengthSize), elNALLengthSize(elNALLengthSize) {}

DolbyVisionLayerMuxer::~DolbyVisionLayerMuxer() { reset(); }

void DolbyVisionLayerMuxer::reset() {
  freeQueue(baseQueue);
  freeQueue(elQueue);
  synced = false;
}

void DolbyVisionLayerMuxer::pushBase(const AVPacket *packet) {
  if (!packet)
    return;
  AVPacket *copy = av_packet_clone(packet);
  if (copy)
    baseQueue.push_back(copy);
}

void DolbyVisionLayerMuxer::pushEnhancement(const AVPacket *packet) {
  if (!packet)
    return;
  AVPacket *copy = av_packet_clone(packet);
  if (copy)
    elQueue.push_back(copy);
}

int64_t DolbyVisionLayerMuxer::timestampUS(const AVPacket *packet, AVRational timeBase) const {
  int64_t ts = packet->dts != AV_NOPTS_VALUE ? packet->dts : packet->pts;
  if (ts == AV_NOPTS_VALUE || timeBase.num <= 0 || timeBase.den <= 0)
    return AV_NOPTS_VALUE;
  return av_rescale_q(ts, timeBase, AV_TIME_BASE_Q);
}

bool DolbyVisionLayerMuxer::assemble(const AVPacket *base, const AVPacket *el, AVPacket *out) const {
  av_packet_unref(out);
  if (!el) {
    return av_packet_ref(out, base) == 0;
  }

  const int outLengthSize =
      hasValidLengthPrefix(base->data, static_cast<size_t>(std::max(0, base->size)), baseNALLengthSize)
          ? baseNALLengthSize
          : 0;

  // The input packets own the NAL bytes until assembly finishes.
  std::vector<NALSpan> nals;
  size_t packetSize = 0;
  const size_t prefixSize = outLengthSize > 0 ? outLengthSize : 4;
  auto appendNAL = [&](const uint8_t *nal, size_t length, const uint8_t *header, bool deferred) {
    nals.push_back({nal, length, header, deferred});
    packetSize += prefixSize + (header ? 2 : 0) + length;
  };

  forEachNAL(base->data, static_cast<size_t>(std::max(0, base->size)), baseNALLengthSize,
             [&](const uint8_t *nal, size_t length) {
               appendNAL(nal, length, nullptr, false);
             });

  static constexpr uint8_t kUNSPEC63Header[2] = {0x7E, 0x01};
  static constexpr uint8_t kUNSPEC62Header[2] = {0x7C, 0x01};
  forEachNAL(el->data, static_cast<size_t>(std::max(0, el->size)), elNALLengthSize,
             [&](const uint8_t *nal, size_t length) {
               const int type = nalType(nal);
               if (type == 62) {
                 const bool hasStandardHeader = nal[0] == 0x7C && nal[1] == 0x01;
                 appendNAL(nal, length, hasStandardHeader ? nullptr : kUNSPEC62Header, true);
               } else {
                 appendNAL(nal, length, type == 63 ? nullptr : kUNSPEC63Header, false);
               }
             });

  if (packetSize > static_cast<size_t>(std::numeric_limits<int>::max()) ||
      av_new_packet(out, static_cast<int>(packetSize)) < 0)
    return false;

  uint8_t *destination = out->data;
  for (const auto &nal : nals) {
    if (!nal.deferred)
      writeNAL(destination, nal, outLengthSize);
  }
  for (const auto &nal : nals) {
    if (nal.deferred)
      writeNAL(destination, nal, outLengthSize);
  }
  if (av_packet_copy_props(out, base) < 0) {
    av_packet_unref(out);
    return false;
  }
  out->stream_index = base->stream_index;
  return true;
}

bool DolbyVisionLayerMuxer::pop(AVPacket *out, bool draining) {
  if (baseQueue.empty())
    return false;

  if (synced) {
    if (!elQueue.empty()) {
      AVPacket *base = baseQueue.front();
      AVPacket *el = elQueue.front();
      const int64_t blUS = timestampUS(base, baseTimeBase);
      const int64_t elUS = timestampUS(el, elTimeBase);
      if (blUS != AV_NOPTS_VALUE && elUS != AV_NOPTS_VALUE && std::llabs(blUS - elUS) > kDiscontinuityUS) {
        synced = false;
      } else {
        baseQueue.pop_front();
        elQueue.pop_front();
        const bool ok = assemble(base, el, out);
        av_packet_free(&base);
        av_packet_free(&el);
        return ok;
      }
    } else if (!draining) {
      return false;
    } else {
      AVPacket *base = baseQueue.front();
      baseQueue.pop_front();
      const bool ok = assemble(base, nullptr, out);
      av_packet_free(&base);
      return ok;
    }
  }

  // Unsynced: drop leading enhancement packets strictly earlier than baseQueue.front().
  const int64_t blUS = timestampUS(baseQueue.front(), baseTimeBase);
  while (!elQueue.empty() && blUS != AV_NOPTS_VALUE) {
    const int64_t elUS = timestampUS(elQueue.front(), elTimeBase);
    if (elUS != AV_NOPTS_VALUE && elUS < blUS - kSyncToleranceUS) {
      AVPacket *stale = elQueue.front();
      elQueue.pop_front();
      av_packet_free(&stale);
    } else {
      break;
    }
  }

  if (!elQueue.empty()) {
    AVPacket *base = baseQueue.front();
    AVPacket *el = elQueue.front();
    const int64_t elUS = timestampUS(el, elTimeBase);
    const bool aligned = blUS == AV_NOPTS_VALUE || elUS == AV_NOPTS_VALUE ||
                         std::llabs(blUS - elUS) <= kSyncToleranceUS;
    if (aligned &&
        isIRAP(base->data, static_cast<size_t>(std::max(0, base->size)), baseNALLengthSize) &&
        isIRAP(el->data, static_cast<size_t>(std::max(0, el->size)), elNALLengthSize)) {
      synced = true;
      baseQueue.pop_front();
      elQueue.pop_front();
      const bool ok = assemble(base, el, out);
      av_packet_free(&base);
      av_packet_free(&el);
      return ok;
    }

    const bool elAhead = blUS != AV_NOPTS_VALUE && elUS != AV_NOPTS_VALUE && elUS > blUS + kSyncToleranceUS;
    if (draining || baseQueue.size() >= kMaxUnsyncedBasePackets || elAhead) {
      baseQueue.pop_front();
      AVPacket *matchedEL = nullptr;
      if (aligned) {
        matchedEL = el;
        elQueue.pop_front();
      }
      const bool ok = assemble(base, matchedEL, out);
      av_packet_free(&base);
      if (matchedEL)
        av_packet_free(&matchedEL);
      return ok;
    }
    return false;
  }

  if (draining || baseQueue.size() >= kMaxUnsyncedBasePackets) {
    AVPacket *base = baseQueue.front();
    baseQueue.pop_front();
    const bool ok = assemble(base, nullptr, out);
    av_packet_free(&base);
    return ok;
  }

  return false;
}
