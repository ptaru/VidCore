#import "UnreferencedPictures.h"

#import "BitstreamIO.h"

#include <array>
#include <optional>

namespace {

/// Visits each length-prefixed NAL unit, header included.
template <typename Visit>
void forEachLengthPrefixedNAL(const uint8_t *data, size_t size, int lengthSize, Visit &&visit) {
  if (!data || lengthSize < 1 || lengthSize > 4) return;
  size_t offset = 0;
  while (size - offset >= static_cast<size_t>(lengthSize)) {
    size_t length = 0;
    for (int i = 0; i < lengthSize; ++i) length = (length << 8) | data[offset++];
    if (length > size - offset) return;
    if (length >= 1) visit(data + offset, length);
    offset += length;
  }
}

// MARK: - H.264

constexpr int kH264SliceNonIDR = 1;
constexpr int kH264SliceIDR = 5;
constexpr int kH264SPS = 7;
constexpr int kH264PPS = 8;
constexpr int kH264EndOfSequence = 10;
constexpr int kH264EndOfStream = 11;
constexpr int kH264SPSExtension = 13;

// MARK: - AV1

enum AV1OBUType : int {
  kOBUSequenceHeader = 1,
  kOBUFrameHeader = 3,
  kOBUFrame = 6,
};

enum AV1FrameType : uint32_t {
  kKeyFrame = 0,
  kIntraOnlyFrame = 2,
  kSwitchFrame = 3,
};

constexpr uint32_t kSelect = 2;

/// Sequence header fields an uncompressed frame header depends on, up to refresh_frame_flags.
struct AV1Sequence {
  bool reducedStillPicture = false;
  bool decoderModelInfoPresent = false;
  bool equalPictureInterval = false;
  uint32_t framePresentationTimeLength = 0;
  uint32_t bufferRemovalTimeLength = 0;
  uint32_t operatingPoints = 0;
  std::array<uint32_t, 32> operatingPointIdc{};
  std::array<bool, 32> decoderModelPresent{};
  bool frameIDNumbersPresent = false;
  uint32_t frameIDLength = 0;
  uint32_t forceScreenContentTools = kSelect;
  uint32_t forceIntegerMV = kSelect;
  uint32_t orderHintBits = 0;
};

/// uvlc(): skips the value, failing on 32 or more leading zeros.
void skipUVLC(bitstream::BitReader &reader) {
  size_t leadingZeros = 0;
  while (reader.isValid() && reader.read(1) == 0) {
    if (++leadingZeros == 32) return;
  }
  reader.skip(leadingZeros);
}

std::optional<AV1Sequence> parseSequenceHeader(bitstream::Bytes payload) {
  bitstream::BitReader reader(payload);
  AV1Sequence sequence;
  reader.skip(3);  // seq_profile
  reader.skip(1);  // still_picture
  sequence.reducedStillPicture = reader.read(1);
  if (sequence.reducedStillPicture) {
    sequence.operatingPoints = 1;
    reader.skip(5);  // seq_level_idx[0]
  } else {
    if (reader.read(1)) {  // timing_info_present_flag
      reader.skip(32);     // num_units_in_display_tick
      reader.skip(32);     // time_scale
      sequence.equalPictureInterval = reader.read(1);
      if (sequence.equalPictureInterval) skipUVLC(reader);
      sequence.decoderModelInfoPresent = reader.read(1);
    }
    uint32_t bufferDelayLength = 0;
    if (sequence.decoderModelInfoPresent) {
      bufferDelayLength = reader.read(5) + 1;
      reader.skip(32);  // num_units_in_decoding_tick
      sequence.bufferRemovalTimeLength = reader.read(5) + 1;
      sequence.framePresentationTimeLength = reader.read(5) + 1;
    }
    const bool initialDisplayDelayPresent = reader.read(1);
    sequence.operatingPoints = reader.read(5) + 1;
    for (uint32_t op = 0; op < sequence.operatingPoints; ++op) {
      sequence.operatingPointIdc[op] = reader.read(12);
      if (reader.read(5) > 7) reader.skip(1);  // seq_level_idx, seq_tier
      if (sequence.decoderModelInfoPresent) {
        sequence.decoderModelPresent[op] = reader.read(1);
        if (sequence.decoderModelPresent[op]) {
          reader.skip(bufferDelayLength);  // decoder_buffer_delay
          reader.skip(bufferDelayLength);  // encoder_buffer_delay
          reader.skip(1);                  // low_delay_mode_flag
        }
      }
      if (initialDisplayDelayPresent && reader.read(1)) reader.skip(4);
    }
  }
  const uint32_t widthBits = reader.read(4) + 1;
  const uint32_t heightBits = reader.read(4) + 1;
  reader.skip(widthBits);
  reader.skip(heightBits);
  if (!sequence.reducedStillPicture) sequence.frameIDNumbersPresent = reader.read(1);
  if (sequence.frameIDNumbersPresent) {
    const uint32_t deltaLength = reader.read(4) + 2;
    const uint32_t additionalLength = reader.read(3) + 1;
    sequence.frameIDLength = deltaLength + additionalLength;
  }
  reader.skip(3);  // use_128x128_superblock, enable_filter_intra, enable_intra_edge_filter
  if (!sequence.reducedStillPicture) {
    reader.skip(4);  // interintra and masked compound, warped motion, dual filter
    const bool orderHint = reader.read(1);
    if (orderHint) reader.skip(2);  // enable_jnt_comp, enable_ref_frame_mvs
    sequence.forceScreenContentTools = reader.read(1) ? kSelect : reader.read(1);
    if (sequence.forceScreenContentTools > 0) {
      sequence.forceIntegerMV = reader.read(1) ? kSelect : reader.read(1);
    }
    if (orderHint) sequence.orderHintBits = reader.read(3) + 1;
  }
  if (!reader.isValid()) return std::nullopt;
  return sequence;
}

/// Whether this frame header refreshes no reference slot; nil when it cannot tell.
std::optional<bool> frameRefreshesNothing(
    const AV1Sequence &sequence, bitstream::Bytes payload, uint32_t temporalID, uint32_t spatialID) {
  // A reduced still picture is a shown key frame, refreshing every slot.
  if (sequence.reducedStillPicture) return false;
  bitstream::BitReader reader(payload);
  // show_existing_frame: showing a key frame refreshes every slot; which kind it shows is
  // decoder state.
  if (reader.read(1)) return false;
  const uint32_t frameType = reader.read(2);
  const bool showFrame = reader.read(1);
  if (showFrame && sequence.decoderModelInfoPresent && !sequence.equalPictureInterval) {
    reader.skip(sequence.framePresentationTimeLength);
  }
  if (!showFrame) reader.skip(1);  // showable_frame
  if (frameType == kSwitchFrame || (frameType == kKeyFrame && showFrame)) return false;
  const bool errorResilient = reader.read(1);
  reader.skip(1);  // disable_cdf_update
  const uint32_t screenContentTools = sequence.forceScreenContentTools == kSelect
      ? reader.read(1) : sequence.forceScreenContentTools;
  if (screenContentTools && sequence.forceIntegerMV == kSelect) reader.skip(1);
  if (sequence.frameIDNumbersPresent) reader.skip(sequence.frameIDLength);
  reader.skip(1);  // frame_size_override_flag
  reader.skip(sequence.orderHintBits);
  const bool intra = frameType == kKeyFrame || frameType == kIntraOnlyFrame;
  if (!intra && !errorResilient) reader.skip(3);  // primary_ref_frame
  if (sequence.decoderModelInfoPresent && reader.read(1)) {
    for (uint32_t op = 0; op < sequence.operatingPoints; ++op) {
      if (!sequence.decoderModelPresent[op]) continue;
      const uint32_t idc = sequence.operatingPointIdc[op];
      const bool inTemporalLayer = (idc >> temporalID) & 1;
      const bool inSpatialLayer = (idc >> (spatialID + 8)) & 1;
      if (idc == 0 || (inTemporalLayer && inSpatialLayer)) reader.skip(sequence.bufferRemovalTimeLength);
    }
  }
  const uint32_t refreshFrameFlags = reader.read(8);
  if (!reader.isValid()) return std::nullopt;
  return refreshFrameFlags == 0;
}

/// Reads leb128() at `offset`, advancing it; nil past the end or beyond 8 bytes.
std::optional<uint64_t> readLEB128(const uint8_t *data, size_t size, size_t &offset) {
  uint64_t value = 0;
  for (int i = 0; i < 8; ++i) {
    if (offset >= size) return std::nullopt;
    const uint8_t byte = data[offset++];
    value |= uint64_t(byte & 0x7f) << (i * 7);
    if (!(byte & 0x80)) return value;
  }
  return std::nullopt;
}

/// Visits each OBU with type, temporal/spatial IDs and payload; false on a malformed unit.
template <typename Visit>
bool forEachOBU(const uint8_t *data, size_t size, Visit &&visit) {
  size_t offset = 0;
  while (offset < size) {
    const uint8_t header = data[offset++];
    if (header & 0x80) return false;  // obu_forbidden_bit
    const int type = (header >> 3) & 15;
    const bool hasExtension = header & 4;
    const bool hasSize = header & 2;
    uint32_t temporalID = 0, spatialID = 0;
    if (hasExtension) {
      if (offset >= size) return false;
      temporalID = data[offset] >> 5;
      spatialID = (data[offset] >> 3) & 3;
      ++offset;
    }
    size_t payloadSize = size - offset;
    if (hasSize) {
      const auto declared = readLEB128(data, size, offset);
      if (!declared || *declared > size - offset) return false;
      payloadSize = static_cast<size_t>(*declared);
    }
    if (!visit(type, temporalID, spatialID, bitstream::Bytes(data + offset, payloadSize))) return false;
    offset += payloadSize;
  }
  return true;
}

} // namespace

int FFmpegH264NALLengthSize(const uint8_t *extradata, size_t size) {
  return extradata && size >= 7 && extradata[0] == 1 ? (extradata[4] & 3) + 1 : 0;
}

BOOL FFmpegH264AccessUnitIsUnreferenced(const uint8_t *data, size_t size, int nalLengthSize) {
  bool sawSlice = false;
  bool unreferenced = true;
  forEachLengthPrefixedNAL(data, size, nalLengthSize, [&](const uint8_t *nal, size_t) {
    const int type = nal[0] & 31;
    const int referenceIDC = (nal[0] >> 5) & 3;
    if (type >= kH264SliceNonIDR && type <= kH264SliceIDR) {
      sawSlice = true;
      if (type == kH264SliceIDR || referenceIDC != 0) unreferenced = false;
    } else if (type == kH264EndOfSequence || type == kH264EndOfStream) {
      unreferenced = false;
    }
  });
  return sawSlice && unreferenced;
}

BOOL FFmpegH264AccessUnitIsIDR(const uint8_t *data, size_t size, int nalLengthSize) {
  bool idr = false;
  forEachLengthPrefixedNAL(data, size, nalLengthSize, [&](const uint8_t *nal, size_t) {
    if ((nal[0] & 31) == kH264SliceIDR) idr = true;
  });
  return idr;
}

void FFmpegH264ForEachParameterSet(const uint8_t *data, size_t size, int nalLengthSize,
                                   void (^NS_NOESCAPE visit)(const uint8_t *nal, size_t size)) {
  forEachLengthPrefixedNAL(data, size, nalLengthSize, [&](const uint8_t *nal, size_t nalSize) {
    const int type = nal[0] & 31;
    if (type == kH264SPS || type == kH264PPS || type == kH264SPSExtension) visit(nal, nalSize);
  });
}

@implementation FFmpegAV1ReferenceTracker {
  std::optional<AV1Sequence> _sequence;
}

- (instancetype)initWithExtradata:(NSData *)extradata {
  if ((self = [super init])) {
    const auto *bytes = static_cast<const uint8_t *>(extradata.bytes);
    size_t size = extradata.length;
    // av1C carries a 4-byte header, marked by its top bit, before configOBUs.
    if (bytes && size > 4 && (bytes[0] & 0x80)) {
      bytes += 4;
      size -= 4;
    }
    if (bytes && size > 0) [self isTemporalUnitUnreferenced:bytes size:size];
  }
  return self;
}

- (BOOL)isTemporalUnitUnreferenced:(const uint8_t *)data size:(size_t)size {
  if (!data || size == 0) return NO;
  bool sawSequenceHeader = false;
  bool sawFrame = false;
  bool unreferenced = true;
  const bool parsed = forEachOBU(data, size, [&](int type, uint32_t temporalID, uint32_t spatialID,
                                                 bitstream::Bytes payload) {
    if (type == kOBUSequenceHeader) {
      sawSequenceHeader = true;
      _sequence = parseSequenceHeader(payload);
    } else if (type == kOBUFrameHeader || type == kOBUFrame) {
      sawFrame = true;
      if (!_sequence) return false;
      const auto refreshesNothing = frameRefreshesNothing(*_sequence, payload, temporalID, spatialID);
      if (!refreshesNothing) return false;
      if (!*refreshesNothing) unreferenced = false;
    }
    return true;
  });
  return parsed && sawFrame && unreferenced && !sawSequenceHeader;
}

@end
