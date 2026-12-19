#import "MPEG2PictureHeader.h"

namespace {

constexpr uint8_t kSequenceHeader = 0xB3;
constexpr uint8_t kExtensionStartCode = 0xB5;
constexpr uint8_t kSequenceExtensionID = 0x1;
constexpr uint8_t kPictureCodingExtensionID = 0x8;

bool isSliceStartCode(uint8_t code) { return code >= 0x01 && code <= 0xAF; }

/// Whether a picture coding extension repeats the first field as libavcodec's decoder does.
bool repeatsFirstField(bool repeatFirstField, bool progressiveSequence, bool progressiveFrame) {
  if (!repeatFirstField) return false;
  return progressiveSequence || progressiveFrame;
}

} // namespace

MPEG2SequenceInfo MPEG2ParseSequenceInfo(const uint8_t *data, size_t size) {
  MPEG2SequenceInfo info = {0, YES, NO};
  if (!data) return info;
  for (size_t i = 0; i + 4 <= size; ++i) {
    if (data[i] != 0 || data[i + 1] != 0 || data[i + 2] != 1) continue;
    const uint8_t code = data[i + 3];
    if (isSliceStartCode(code)) break;
    if (code != kExtensionStartCode || i + 10 > size) continue;
    if ((data[i + 4] >> 4) != kSequenceExtensionID) continue;
    const uint8_t flags = data[i + 5];
    info.hasSequenceExtension = YES;
    info.progressiveSequence = (flags & 0x08) != 0;
    info.chromaFormat = (flags >> 1) & 0x03;
    return info;
  }
  return info;
}

MPEG2HeaderState MPEG2DefaultHeaderState(MPEG2SequenceInfo sequence) {
  MPEG2HeaderState state;
  state.progressiveSequence = sequence.hasSequenceExtension ? sequence.progressiveSequence : YES;
  state.progressiveFrame = YES;
  return state;
}

MPEG2PacketInfo MPEG2ParsePacketInfo(const uint8_t *data, size_t size, MPEG2HeaderState *state) {
  MPEG2PacketInfo packet = {};
  if (!data || !state) return packet;

  bool hasPictureCoding = false;
  int pictureExtensions = 0;
  bool firstTopFieldFirst = false;
  bool firstRepeatFirstField = false;
  bool firstProgressiveFrame = true;
  int firstPictureStructure = 3;

  for (size_t i = 0; i + 4 <= size; ++i) {
    if (data[i] != 0 || data[i + 1] != 0 || data[i + 2] != 1) continue;
    const uint8_t code = data[i + 3];
    if (isSliceStartCode(code)) break;
    if (code == kSequenceHeader) {
      packet.containsSequenceHeader = YES;
      continue;
    }
    if (code != kExtensionStartCode || i + 5 > size) continue;
    if ((data[i + 4] >> 4) == kSequenceExtensionID && i + 10 <= size) {
      state->progressiveSequence = (data[i + 5] & 0x08) != 0;
      continue;
    }
    if ((data[i + 4] >> 4) != kPictureCodingExtensionID || i + 9 > size) continue;
    if (!hasPictureCoding) {
      firstTopFieldFirst = (data[i + 7] & 0x80) != 0;
      firstRepeatFirstField = (data[i + 7] & 0x02) != 0;
      firstProgressiveFrame = (data[i + 8] & 0x80) != 0;
      firstPictureStructure = data[i + 6] & 0x03;
      state->progressiveFrame = firstProgressiveFrame;
      hasPictureCoding = true;
    }
    ++pictureExtensions;
  }

  if (!hasPictureCoding) {
    packet.picture.interlaced = !state->progressiveFrame && !state->progressiveSequence;
    return packet;
  }

  if (pictureExtensions > 1) {
    // Two field pictures share an access unit; the first field decides dominance.
    packet.picture.interlaced = !state->progressiveSequence || !firstProgressiveFrame;
    packet.picture.topFieldFirst =
        firstPictureStructure == 1 ||
        (firstPictureStructure == 3 && firstTopFieldFirst);
    packet.picture.repeatsFirstField = repeatsFirstField(
        firstRepeatFirstField, state->progressiveSequence, firstProgressiveFrame);
    return packet;
  }

  packet.picture.interlaced = !firstProgressiveFrame && !state->progressiveSequence;
  if (firstPictureStructure == 1) {
    packet.picture.topFieldFirst = YES;
  } else if (firstPictureStructure == 2) {
    packet.picture.topFieldFirst = NO;
  } else {
    packet.picture.topFieldFirst = firstTopFieldFirst;
  }
  packet.picture.repeatsFirstField = repeatsFirstField(
      firstRepeatFirstField, state->progressiveSequence, firstProgressiveFrame);
  return packet;
}
