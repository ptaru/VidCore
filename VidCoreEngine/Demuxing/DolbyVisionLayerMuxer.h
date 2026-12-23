#pragma once

#ifdef __cplusplus
extern "C" {
#include <libavcodec/avcodec.h>
#include <libavutil/rational.h>
}

#include <cstdint>
#include <deque>

/// Pairs P7 base/enhancement packets from shared IRAPs into access units: base NALs, EL as type 63 (0x7E
/// 0x01), RPU as type 62 (0x7C 0x01).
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
