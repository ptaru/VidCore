#pragma once

#ifdef __cplusplus
extern "C" {
#include <libavcodec/avcodec.h>
#include <libavutil/rational.h>
}

#include <cstdint>
#include <deque>

/// Pairs separate Dolby Vision Profile 7 base/enhancement packets in decode order from a
/// shared IRAP and assembles single-track access units: base NALs, enhancement NALs wrapped
/// as type 63 (0x7E 0x01), and the RPU as type 62 (0x7C 0x01).
class DolbyVisionLayerMuxer {
public:
  DolbyVisionLayerMuxer(AVRational baseTimeBase, AVRational elTimeBase,
                        int baseNALLengthSize, int elNALLengthSize);
  ~DolbyVisionLayerMuxer();

  DolbyVisionLayerMuxer(const DolbyVisionLayerMuxer &) = delete;
  DolbyVisionLayerMuxer &operator=(const DolbyVisionLayerMuxer &) = delete;

  void pushBase(const AVPacket *packet);
  void pushEnhancement(const AVPacket *packet);
  bool pop(AVPacket *out, bool draining);
  void reset();

private:
  AVRational baseTimeBase;
  AVRational elTimeBase;
  int baseNALLengthSize;
  int elNALLengthSize;
  std::deque<AVPacket *> baseQueue;
  std::deque<AVPacket *> elQueue;
  bool synced = false;

  int64_t timestampUS(const AVPacket *packet, AVRational timeBase) const;
  bool assemble(const AVPacket *base, const AVPacket *el, AVPacket *out) const;
};

int DolbyVisionHEVCNALLengthSize(const uint8_t *extradata, int size);
#endif
