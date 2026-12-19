#pragma once

#import <Foundation/Foundation.h>
#import <stdint.h>

NS_ASSUME_NONNULL_BEGIN

/// MPEG-2 sequence extension fields needed before opening VideoToolbox.
typedef struct {
  /// 0 unknown, 1 4:2:0, 2 4:2:2, 3 4:4:4.
  int chromaFormat;
  BOOL progressiveSequence;
  BOOL hasSequenceExtension;
} MPEG2SequenceInfo;

/// State carried across pictures in decode order.
typedef struct {
  BOOL progressiveSequence;
  BOOL progressiveFrame;
} MPEG2HeaderState;

/// Per-picture flags matching libavcodec's MPEG-2 frame flags.
typedef struct {
  BOOL interlaced;
  BOOL topFieldFirst;
  BOOL repeatsFirstField;
} MPEG2PictureInfo;

typedef struct {
  MPEG2PictureInfo picture;
  BOOL containsSequenceHeader;
} MPEG2PacketInfo;

/// Parses the sequence header/extension carried in CodecPrivate or extradata.
FOUNDATION_EXPORT MPEG2SequenceInfo MPEG2ParseSequenceInfo(
    const uint8_t *_Nullable data, size_t size);

FOUNDATION_EXPORT MPEG2HeaderState MPEG2DefaultHeaderState(MPEG2SequenceInfo sequence);

/// Parses one access unit's picture coding extension and updates sequence state.
FOUNDATION_EXPORT MPEG2PacketInfo MPEG2ParsePacketInfo(
    const uint8_t *_Nullable data, size_t size, MPEG2HeaderState *state);

NS_ASSUME_NONNULL_END
