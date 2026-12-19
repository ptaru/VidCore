#import "DolbyVisionEnhancementDecoder.h"
#import "BitstreamIO.h"

#import <CoreMedia/CoreMedia.h>
#import <VideoToolbox/VideoToolbox.h>

#include <algorithm>
#include <array>
#include <cstdlib>
#include <map>
#include <memory>
#include <mutex>
#include <optional>
#include <set>
#include <vector>

namespace {

constexpr int kSequenceParameterSet = 33;
constexpr int kPictureParameterSet = 34;
constexpr int kEndOfSequence = 36;
constexpr int kEnhancementLayer = 63;
/// A display slot further than this from its access unit is further than any DPB allows.
constexpr int64_t kMaximumSlotDistance = 16;
/// Keys of pictures paired with the base picture of their own access unit, kept apart
/// from display slots.
constexpr int64_t kAccessUnitKey = int64_t{1} << 48;
constexpr size_t kTrackedPictures = 96;
constexpr NSUInteger kStoredPictures = 24;

/// Enhancement pictures emitted by VideoToolbox and not yet collected; output handlers
/// append on its threads and the owning decoder takes them.
struct EnhancementOutputs {
  struct Picture {
    int64_t key;
    bool keep;
    /// Retained, or NULL when the picture failed to decode.
    CVPixelBufferRef pixels;
  };
  std::mutex mutex;
  std::vector<Picture> pictures;

  ~EnhancementOutputs() {
    for (const Picture &picture : pictures) CVPixelBufferRelease(picture.pixels);
  }
};

int nalType(const uint8_t *nal) { return (nal[0] >> 1) & 63; }
bool baseLayerNAL(const uint8_t *nal) { return (nal[0] & 1) == 0 && (nal[1] >> 3) == 0; }

/// Visits each NAL unit, header included, in length-prefixed or Annex B framing.
template <typename Visit>
void forEachNAL(const uint8_t *data, size_t size, int lengthSize, Visit &&visit) {
  if (!data) return;
  if (lengthSize > 0) {
    size_t offset = 0;
    while (size - offset >= static_cast<size_t>(lengthSize)) {
      size_t length = 0;
      for (int i = 0; i < lengthSize; ++i) length = (length << 8) | data[offset++];
      if (length > size - offset) return;
      if (length >= 2) visit(data + offset, length);
      offset += length;
    }
    return;
  }
  auto findStartCode = [&](size_t from) {
    for (size_t i = from; i + 3 <= size; ++i) {
      if (data[i] == 0 && data[i + 1] == 0 && data[i + 2] == 1) return i;
    }
    return size;
  };
  for (size_t start = findStartCode(0); start < size;) {
    const size_t begin = start + 3;
    const size_t next = findStartCode(begin);
    size_t end = next;
    while (end > begin && data[end - 1] == 0) --end;
    if (end - begin >= 2) visit(data + begin, end - begin);
    start = next;
  }
}

struct Picture {
  int32_t order;
  bool randomAccess;
  /// Decoding can start here (an IRAP picture with NoRaslOutputFlag set).
  bool opensSequence;
  /// A RADL or RASL picture: shown before its IRAP picture, decoded after it.
  bool leading;
  /// Whether a decoder that started at the last sequence opener outputs this picture.
  bool output;
};

struct Placement {
  std::optional<int64_t> slot;
  /// How far the pictures already placed in the current opening run moved.
  int64_t shift = 0;
};

/// Follows one HEVC layer's POC (ITU-T H.265 clause 8.3.1) and places its pictures in
/// display slots counted in access units since the last reset.
class PictureOrder {
public:
  /// After a seek, decoding restarts at the layer's next IRAP picture.
  void reset() {
    awaitingStart = true;
    offset.reset();
    openingRun = false;
  }

  void feedParameterSets(const uint8_t *data, int size) {
    if (!data || size <= 0) return;
    const size_t length = static_cast<size_t>(size);
    if (length < 23 || data[0] != 1) {
      forEachNAL(data, length, 0, [&](const uint8_t *nal, size_t nalSize) { feedNAL(nal, nalSize); });
      return;
    }
    size_t position = 23;
    for (int array = 0; array < data[22] && position + 3 <= length; ++array) {
      const int count = (data[position + 1] << 8) | data[position + 2];
      position += 3;
      for (int i = 0; i < count && position + 2 <= length; ++i) {
        const size_t nalSize = (size_t{data[position]} << 8) | data[position + 1];
        position += 2;
        if (nalSize > length - position) return;
        feedNAL(data + position, nalSize);
        position += nalSize;
      }
    }
  }

  void feedNAL(const uint8_t *nal, size_t size) {
    if (size < 3 || !baseLayerNAL(nal)) return;
    switch (nalType(nal)) {
    case kSequenceParameterSet: parseSequenceParameterSet(nal, size); break;
    case kPictureParameterSet: parsePictureParameterSet(nal, size); break;
    case kEndOfSequence: afterEndOfSequence = true; break;
    }
  }

  std::optional<Picture> picture(const uint8_t *nal, size_t size) {
    if (size < 3 || !baseLayerNAL(nal)) return std::nullopt;
    const int type = nalType(nal);
    const int temporalID = (nal[1] & 7) - 1;
    bitstream::BitReader reader({nal + 2, size - 2}, 0, true);
    if (!reader.read(1)) return std::nullopt; // Not the first slice segment of the picture
    const bool randomAccess = type >= 16 && type <= 23;
    if (randomAccess) reader.read(1); // no_output_of_prior_pics_flag
    const uint32_t pictureParametersID = reader.readUE();
    if (!reader.isValid() || pictureParametersID >= pictureParameters.size() ||
        !pictureParameters[pictureParametersID].valid) return std::nullopt;
    const PictureParameters &pps = pictureParameters[pictureParametersID];
    const SequenceParameters &sps = sequences[pps.sequence];
    if (!sps.valid) return std::nullopt;
    reader.skip(pps.extraSliceHeaderBits);
    reader.readUE(); // slice_type
    bool output = !pps.outputFlagPresent || reader.read(1);
    if (sps.separateColourPlanes) reader.read(2);
    const bool idr = type == 19 || type == 20;
    const int32_t lsb = idr ? 0 : static_cast<int32_t>(reader.read(sps.log2MaxOrderLSB));
    if (!reader.isValid()) return std::nullopt;

    const bool opensSequence =
        randomAccess && (idr || type <= 18 || awaitingStart || afterEndOfSequence);
    int32_t msb = 0;
    if (!opensSequence) {
      const int32_t maximumLSB = int32_t{1} << sps.log2MaxOrderLSB;
      const int32_t previousLSB = previousOrder & (maximumLSB - 1);
      const int32_t previousMSB = previousOrder - previousLSB;
      if (lsb < previousLSB && previousLSB - lsb >= maximumLSB / 2) msb = previousMSB + maximumLSB;
      else if (lsb > previousLSB && lsb - previousLSB > maximumLSB / 2) msb = previousMSB - maximumLSB;
      else msb = previousMSB;
    }
    const int32_t order = msb + lsb;
    const bool leading = type >= 6 && type <= 9;
    const bool subLayerNonReference = type <= 14 && type % 2 == 0;
    if (temporalID == 0 && !leading && !subLayerNonReference) previousOrder = order;
    // RASL pictures of a picture that opens a sequence reference pictures before it.
    if (randomAccess) skipsLeadingPictures = opensSequence;
    if ((type == 8 || type == 9) && skipsLeadingPictures) output = false;
    if (opensSequence) {
      awaitingStart = false;
      afterEndOfSequence = false;
    }
    return Picture{order, randomAccess, opensSequence, leading, output};
  }

  /// Pictures decoded before a sequence opens are shown before it, so its earliest picture takes
  /// the opening IRAP's access unit and others follow by POC. Until leading pictures are read
  /// the slot is provisional: an earlier one moves the run up.
  Placement place(const Picture &picture, int64_t unit) {
    if (picture.opensSequence) {
      offset = unit - picture.order;
      openingRun = true;
      runEarliestOrder = picture.order;
      return {unit, 0};
    }
    if (!offset) return {};
    int64_t shift = 0;
    if (openingRun && picture.leading) {
      if (picture.order < runEarliestOrder) {
        shift = runEarliestOrder - picture.order;
        *offset += shift;
        runEarliestOrder = picture.order;
      }
    } else {
      openingRun = false;
    }
    const int64_t slot = *offset + picture.order;
    if (std::llabs(slot - unit) > kMaximumSlotDistance) {
      // The order count does not step once per picture. Wait for the next sequence.
      offset.reset();
      openingRun = false;
      return {};
    }
    return {slot, shift};
  }

  /// Whether the last placed picture belongs to the run of an IRAP picture and its leading pictures.
  bool inOpeningRun() const { return openingRun; }

private:
  struct SequenceParameters {
    bool valid = false;
    int log2MaxOrderLSB = 4;
    bool separateColourPlanes = false;
  };
  struct PictureParameters {
    bool valid = false;
    uint32_t sequence = 0;
    bool outputFlagPresent = false;
    int extraSliceHeaderBits = 0;
  };

  void parseSequenceParameterSet(const uint8_t *nal, size_t size) {
    bitstream::BitReader reader({nal + 2, size - 2}, 0, true);
    reader.read(4); // sps_video_parameter_set_id
    const int subLayers = static_cast<int>(reader.read(3));
    reader.read(1);
    reader.skip(96); // General profile, tier and level
    bool profilePresent[8] = {}, levelPresent[8] = {};
    for (int i = 0; i < subLayers; ++i) {
      profilePresent[i] = reader.read(1);
      levelPresent[i] = reader.read(1);
    }
    if (subLayers > 0) reader.skip(2 * (8 - subLayers));
    for (int i = 0; i < subLayers; ++i) {
      if (profilePresent[i]) reader.skip(88);
      if (levelPresent[i]) reader.skip(8);
    }
    const uint32_t id = reader.readUE();
    const bool separateColourPlanes = reader.readUE() == 3 && reader.read(1);
    reader.readUE(); // Width
    reader.readUE(); // Height
    if (reader.read(1)) {
      for (int i = 0; i < 4; ++i) reader.readUE(); // Conformance window
    }
    reader.readUE(); // Luma bit depth
    reader.readUE(); // Chroma bit depth
    const uint32_t log2MaxOrderLSB = reader.readUE() + 4;
    if (!reader.isValid() || id >= sequences.size() || log2MaxOrderLSB > 16) return;
    sequences[id] = {true, static_cast<int>(log2MaxOrderLSB), separateColourPlanes};
  }

  void parsePictureParameterSet(const uint8_t *nal, size_t size) {
    bitstream::BitReader reader({nal + 2, size - 2}, 0, true);
    const uint32_t id = reader.readUE();
    const uint32_t sequence = reader.readUE();
    reader.read(1); // dependent_slice_segments_enabled_flag
    const bool outputFlagPresent = reader.read(1);
    const int extraSliceHeaderBits = static_cast<int>(reader.read(3));
    if (!reader.isValid() || id >= pictureParameters.size() || sequence >= sequences.size()) return;
    pictureParameters[id] = {true, sequence, outputFlagPresent, extraSliceHeaderBits};
  }

  std::array<SequenceParameters, 16> sequences;
  std::array<PictureParameters, 64> pictureParameters;
  bool awaitingStart = true;
  bool afterEndOfSequence = false;
  bool skipsLeadingPictures = false;
  int32_t previousOrder = 0;
  std::optional<int64_t> offset;
  bool openingRun = false;
  int32_t runEarliestOrder = 0;
};

/// Reads an access unit's picture and applies its parameter sets and end-of-sequence marker
/// in bitstream order.
template <typename Accepts>
std::optional<Picture> scanPicture(PictureOrder &order, const uint8_t *data, size_t size,
                                   int lengthSize, Accepts &&accepts) {
  std::optional<Picture> picture;
  bool sawPicture = false;
  forEachNAL(data, size, lengthSize, [&](const uint8_t *nal, size_t nalSize) {
    if (!accepts(nal)) return;
    if (nalType(nal) >= 32) {
      order.feedNAL(nal, nalSize);
    } else if (!sawPicture) {
      sawPicture = true;
      picture = order.picture(nal, nalSize);
    }
  });
  return picture;
}

} // namespace

int FFmpegHEVCNALLengthSize(const uint8_t *extradata, size_t size) {
  return extradata && size >= 23 && extradata[0] == 1 ? (extradata[21] & 3) + 1 : 0;
}

int FFmpegHEVCTemporalLayerCount(const uint8_t *extradata, size_t size) {
  return extradata && size >= 23 && extradata[0] == 1 ? (extradata[21] >> 3) & 7 : 0;
}

BOOL FFmpegHEVCAccessUnitIsUnreferenced(const uint8_t *data, size_t size, int nalLengthSize,
                                        int highestTemporalID) {
  // Sub-layer non-reference types: TRAIL_N, TSA_N, STSA_N, RADL_N, RASL_N and reserved
  // RSV_VCL_N10/12/14. Only higher temporal layers can reference them, so none does in the highest.
  auto unreferenced = [highestTemporalID](const uint8_t *nal) {
    const int type = nalType(nal);
    const int temporalID = (nal[1] & 7) - 1;
    return type <= 14 && type % 2 == 0 && temporalID == highestTemporalID;
  };
  bool sawBasePicture = false;
  bool discardable = true;
  forEachNAL(data, size, nalLengthSize, [&](const uint8_t *nal, size_t nalSize) {
    if (!discardable) return;
    const int type = nalType(nal);
    if (type == kEnhancementLayer) {
      // A Profile 7 enhancement layer NAL, wrapped behind a two-byte header.
      if (nalSize < 4) return;
      const int inner = nalType(nal + 2);
      if (inner < 32) {
        discardable = unreferenced(nal + 2);
      } else if (inner == kEndOfSequence || inner == 37) {
        discardable = false;
      }
      return;
    }
    if (!baseLayerNAL(nal)) return;
    if (type < 32) {
      sawBasePicture = true;
      discardable = unreferenced(nal);
    } else if (type == kEndOfSequence || type == 37) {
      // A sequence end changes how the pictures that follow are decoded.
      discardable = false;
    }
  });
  return sawBasePicture && discardable;
}

void FFmpegHEVCForEachParameterSet(const uint8_t *data, size_t size, int nalLengthSize,
                                   void (^NS_NOESCAPE visit)(const uint8_t *nal, size_t size)) {
  auto isParameterSet = [](int type) {
    return type == 32 || type == kSequenceParameterSet || type == kPictureParameterSet;
  };
  forEachNAL(data, size, nalLengthSize, [&](const uint8_t *nal, size_t nalSize) {
    const int type = nalType(nal);
    if (type == kEnhancementLayer ? nalSize >= 4 && isParameterSet(nalType(nal + 2))
                                  : baseLayerNAL(nal) && isParameterSet(type)) {
      visit(nal, nalSize);
    }
  });
}

FFmpegEnhancementLayerEntry FFmpegEnhancementLayerEntryForAccessUnit(const uint8_t *data, size_t size,
                                                                    int nalLengthSize) {
  FFmpegEnhancementLayerEntry entry = FFmpegEnhancementLayerEntryNone;
  forEachNAL(data, size, nalLengthSize, [&](const uint8_t *nal, size_t nalSize) {
    if (entry != FFmpegEnhancementLayerEntryNone || nalType(nal) != kEnhancementLayer || nalSize < 4) return;
    const int type = nalType(nal + 2);
    if (type >= 32) return;
    entry = type >= 16 && type <= 23 ? FFmpegEnhancementLayerEntryRandomAccess
                                     : FFmpegEnhancementLayerEntryDependent;
  });
  return entry;
}

namespace {

constexpr int kVideoParameterSet = 32;

/// Unwraps enhancement layer NAL units (each behind a two-byte header) and frames them with
/// four-byte lengths.
std::vector<uint8_t> enhancementAccessUnit(const uint8_t *data, size_t size, int lengthSize) {
  std::vector<uint8_t> unit;
  forEachNAL(data, size, lengthSize, [&](const uint8_t *nal, size_t nalSize) {
    if (nalType(nal) != kEnhancementLayer || nalSize < 4) return;
    const size_t inner = nalSize - 2;
    for (int shift = 24; shift >= 0; shift -= 8) unit.push_back(static_cast<uint8_t>(inner >> shift));
    unit.insert(unit.end(), nal + 2, nal + nalSize);
  });
  return unit;
}

/// The ID of a VPS, SPS or PPS, or nothing when it cannot be read.
std::optional<uint32_t> parameterSetID(const uint8_t *nal, size_t size) {
  bitstream::BitReader reader({nal + 2, size - 2}, 0, true);
  uint32_t id = 0;
  switch (nalType(nal)) {
  case kVideoParameterSet:
    id = reader.read(4);
    break;
  case kSequenceParameterSet: {
    reader.read(4); // sps_video_parameter_set_id
    const int subLayers = static_cast<int>(reader.read(3));
    reader.read(1);
    reader.skip(96); // General profile, tier and level
    bool profilePresent[8] = {}, levelPresent[8] = {};
    for (int i = 0; i < subLayers; ++i) {
      profilePresent[i] = reader.read(1);
      levelPresent[i] = reader.read(1);
    }
    if (subLayers > 0) reader.skip(2 * (8 - subLayers));
    for (int i = 0; i < subLayers; ++i) {
      if (profilePresent[i]) reader.skip(88);
      if (levelPresent[i]) reader.skip(8);
    }
    id = reader.readUE();
    break;
  }
  case kPictureParameterSet:
    id = reader.readUE();
    break;
  default:
    return std::nullopt;
  }
  if (!reader.isValid() || id > 63) return std::nullopt;
  return id;
}

} // namespace

@implementation DolbyVisionEnhancementDecoder {
  int _baseNALLengthSize;
  PictureOrder _baseOrder;
  PictureOrder _enhancementOrder;
  /// The enhancement layer's latest parameter set of each ID, by NAL type.
  std::array<std::map<uint32_t, std::vector<uint8_t>>, 3> _parameterSets;
  bool _parameterSetsChanged;
  CMVideoFormatDescriptionRef _formatDescription;
  VTDecompressionSessionRef _session;
  /// Access units since the last reset.
  int64_t _unit;
  /// Whether the enhancement layer has reached a picture it can start decoding at.
  bool _started;
  /// The earliest display slot an enhancement picture can fill since the last reset.
  int64_t _startSlot;
  /// Pictures placed in each layer's current opening run, whose slots move with it.
  std::vector<int64_t> _baseRun;
  std::vector<std::pair<int64_t, int64_t>> _enhancementRun;
  /// Cleared once layers' pictures in one access unit belong to different display slots; until
  /// then, an access unit with no enhancement picture means its base picture has none.
  bool _layersShareAccessUnits;
  /// Pairing key of each access unit's base picture, by picture ID.
  std::map<int64_t, int64_t> _baseKeys;
  std::set<int64_t> _withoutEnhancement;
  /// Keys whose enhancement picture will not be decoded. Slots and picture IDs only grow,
  /// so the smallest keys are the oldest.
  std::set<int64_t> _unavailableKeys;
  NSMutableDictionary<NSNumber *, id> *_pictures;
  NSMutableArray<NSNumber *> *_order;
  /// Keys of kept pictures submitted for asynchronous decode and not yet collected from `_outputs`.
  std::multiset<int64_t> _inFlightKeys;
  std::shared_ptr<EnhancementOutputs> _outputs;
}

- (instancetype)initWithBaseExtraData:(NSData *)baseExtraData enhancementExtraData:(NSData *)enhancementExtraData {
  if (!(self = [super init])) return nil;
  const auto *base = static_cast<const uint8_t *>(baseExtraData.bytes);
  _baseNALLengthSize = FFmpegHEVCNALLengthSize(base, baseExtraData.length);
  _baseOrder.feedParameterSets(base, static_cast<int>(baseExtraData.length));
  if (enhancementExtraData.length > 0) {
    const auto *enhancement = static_cast<const uint8_t *>(enhancementExtraData.bytes);
    _enhancementOrder.feedParameterSets(enhancement, static_cast<int>(enhancementExtraData.length));
    [self collectParameterSetsFromRecord:enhancement size:enhancementExtraData.length];
  }
  _pictures = [NSMutableDictionary dictionary];
  _order = [NSMutableArray array];
  _layersShareAccessUnits = true;
  _outputs = std::make_shared<EnhancementOutputs>();
  return self;
}

- (void)dealloc {
  [self invalidateSession];
}

- (void)invalidateSession {
  [self finishDecoding];
  if (_session) {
    VTDecompressionSessionInvalidate(_session);
    CFRelease(_session);
    _session = NULL;
  }
  if (_formatDescription) {
    CFRelease(_formatDescription);
    _formatDescription = NULL;
  }
}

- (void)collectParameterSetsFromRecord:(const uint8_t *)data size:(size_t)length {
  if (length < 23 || data[0] != 1) return;
  size_t position = 23;
  for (int array = 0; array < data[22] && position + 3 <= length; ++array) {
    const int count = (data[position + 1] << 8) | data[position + 2];
    position += 3;
    for (int i = 0; i < count && position + 2 <= length; ++i) {
      const size_t nalSize = (size_t{data[position]} << 8) | data[position + 1];
      position += 2;
      if (nalSize > length - position) return;
      [self collectParameterSet:data + position size:nalSize];
      position += nalSize;
    }
  }
}

- (void)collectParameterSet:(const uint8_t *)nal size:(size_t)size {
  const int type = nalType(nal);
  if (size < 3 || type < kVideoParameterSet || type > kPictureParameterSet) return;
  const std::optional<uint32_t> id = parameterSetID(nal, size);
  if (!id) return;
  std::vector<uint8_t> &stored = _parameterSets[type - kVideoParameterSet][*id];
  if (stored.size() == size && std::equal(stored.begin(), stored.end(), nal)) return;
  stored.assign(nal, nal + size);
  _parameterSetsChanged = true;
}

/// Makes a session for the parameter sets seen so far, keeping the current one if it can
/// decode them.
- (BOOL)prepareSession {
  if (_session && !_parameterSetsChanged) return YES;
  // Pictures in flight belong to the current session, which may be replaced.
  [self finishDecoding];
  std::vector<const uint8_t *> pointers;
  std::vector<size_t> sizes;
  for (const auto &sets : _parameterSets) {
    if (sets.empty()) return NO;
    for (const auto &[id, set] : sets) {
      pointers.push_back(set.data());
      sizes.push_back(set.size());
    }
  }
  CMVideoFormatDescriptionRef format = NULL;
  if (CMVideoFormatDescriptionCreateFromHEVCParameterSets(
          kCFAllocatorDefault, pointers.size(), pointers.data(), sizes.data(), 4, NULL, &format) != noErr ||
      !format) return NO;
  _parameterSetsChanged = false;
  if (_session && VTDecompressionSessionCanAcceptFormatDescription(_session, format)) {
    CFRelease(_formatDescription);
    _formatDescription = format;
    return YES;
  }
  [self invalidateSession];
  NSDictionary *attributes = @{
    (__bridge NSString *)kCVPixelBufferPixelFormatTypeKey : @(kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange),
    (__bridge NSString *)kCVPixelBufferMetalCompatibilityKey : @YES,
    (__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey : @{},
  };
  NSDictionary *specification = @{
    (__bridge NSString *)kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder : @YES,
  };
  VTDecompressionSessionRef session = NULL;
  if (VTDecompressionSessionCreate(kCFAllocatorDefault, format, (__bridge CFDictionaryRef)specification,
                                   (__bridge CFDictionaryRef)attributes, NULL, &session) != noErr || !session) {
    CFRelease(format);
    return NO;
  }
  _formatDescription = format;
  _session = session;
  return YES;
}

- (void)decodeAccessUnit:(const uint8_t *)data size:(size_t)size pictureID:(int64_t)pictureID {
  const int64_t unit = _unit++;
  const auto basePicture = scanPicture(_baseOrder, data, size, _baseNALLengthSize,
                                       [](const uint8_t *nal) { return nalType(nal) < 48; });
  std::optional<int64_t> baseSlot;
  if (basePicture) {
    const Placement placement = _baseOrder.place(*basePicture, unit);
    baseSlot = placement.slot;
    if (basePicture->opensSequence || !_baseOrder.inOpeningRun()) _baseRun.clear();
    for (int64_t earlier : _baseRun) {
      const auto entry = _baseKeys.find(earlier);
      if (entry != _baseKeys.end()) entry->second += placement.shift;
    }
    if (baseSlot && _baseOrder.inOpeningRun() && pictureID > 0) _baseRun.push_back(pictureID);
  }
  const int64_t baseKey = baseSlot ? *baseSlot : kAccessUnitKey + pictureID;
  if (pictureID > 0) _baseKeys[pictureID] = baseKey;

  const std::vector<uint8_t> enhancement = enhancementAccessUnit(data, size, _baseNALLengthSize);
  const bool carriedPicture =
      !enhancement.empty() && [self decodeEnhancement:enhancement pictureID:pictureID unit:unit
                                             baseSlot:baseSlot baseKey:baseKey];
  if (!carriedPicture && pictureID > 0) _withoutEnhancement.insert(pictureID);

  while (_baseKeys.size() > kTrackedPictures) _baseKeys.erase(_baseKeys.begin());
  while (_withoutEnhancement.size() > kTrackedPictures) _withoutEnhancement.erase(_withoutEnhancement.begin());
}

- (BOOL)decodeEnhancement:(const std::vector<uint8_t> &)unit
                pictureID:(int64_t)pictureID
                     unit:(int64_t)unitIndex
                 baseSlot:(std::optional<int64_t>)baseSlot
                  baseKey:(int64_t)baseKey {
  forEachNAL(unit.data(), unit.size(), 4, [&](const uint8_t *nal, size_t nalSize) {
    [self collectParameterSet:nal size:nalSize];
  });
  const auto picture = scanPicture(_enhancementOrder, unit.data(), unit.size(), 4,
                                   [](const uint8_t *) { return true; });
  if (!picture) return NO; // Parameter sets alone
  const Placement placement = _enhancementOrder.place(*picture, unitIndex);
  const std::optional<int64_t> slot = placement.slot;
  if (picture->opensSequence || !_enhancementOrder.inOpeningRun()) _enhancementRun.clear();
  if (placement.shift) [self shiftEnhancementRunBy:placement.shift];
  if (slot && baseSlot && *slot != *baseSlot) _layersShareAccessUnits = false;
  const int64_t key = slot && baseSlot ? *slot : baseKey;
  if (!_started && !picture->randomAccess) {
    // Container keyframes belong to the base layer; without its references this picture would
    // decode to garbage, so wait for the enhancement layer's own IRAP.
    [self markUnavailable:key];
    return YES;
  }
  if (!_started) {
    _started = true;
    _startSlot = slot.value_or(0);
  }
  if (slot && baseSlot && _enhancementOrder.inOpeningRun()) _enhancementRun.emplace_back(pictureID, key);
  if (!picture->output) {
    // Leading pictures skipped after a sequence opens reference pictures never decoded.
    [self markUnavailable:key];
    return YES;
  }
  if (![self submitPicture:unit key:key keep:pictureID > 0] && pictureID > 0) [self markUnavailable:key];
  return YES;
}

/// Submits one picture for asynchronous decoding alongside the base layer; output is collected
/// by `collectOutputs`. NO when it could not be submitted.
- (BOOL)submitPicture:(const std::vector<uint8_t> &)unit key:(int64_t)key keep:(bool)keep {
  if (![self prepareSession]) return NO;
  CMBlockBufferRef block = NULL;
  if (CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault, NULL, unit.size(), kCFAllocatorDefault, NULL,
                                         0, unit.size(), kCMBlockBufferAssureMemoryNowFlag, &block) != noErr ||
      CMBlockBufferReplaceDataBytes(unit.data(), block, 0, unit.size()) != noErr) {
    if (block) CFRelease(block);
    return NO;
  }
  const size_t sampleSize = unit.size();
  CMSampleBufferRef sample = NULL;
  const OSStatus status = CMSampleBufferCreateReady(kCFAllocatorDefault, block, _formatDescription, 1, 0, NULL,
                                                    1, &sampleSize, &sample);
  CFRelease(block);
  if (status != noErr || !sample) return NO;
  if (keep) _inFlightKeys.insert(key);
  std::shared_ptr<EnhancementOutputs> outputs = _outputs;
  const OSStatus decodeStatus = VTDecompressionSessionDecodeFrameWithOutputHandler(
      _session, sample, kVTDecodeFrame_EnableAsynchronousDecompression, NULL,
      ^(OSStatus frameStatus, VTDecodeInfoFlags flags, CVImageBufferRef image, CMTime, CMTime) {
        const bool decoded = frameStatus == noErr && image && !(flags & kVTDecodeInfo_FrameDropped);
        std::lock_guard<std::mutex> lock(outputs->mutex);
        outputs->pictures.push_back({key, keep, decoded ? CVPixelBufferRetain(image) : NULL});
      });
  CFRelease(sample);
  if (decodeStatus != noErr) {
    if (keep) {
      const auto it = _inFlightKeys.find(key);
      if (it != _inFlightKeys.end()) _inFlightKeys.erase(it);
    }
    if (decodeStatus == kVTInvalidSessionErr) [self invalidateSession];
    return NO;
  }
  return YES;
}

/// Moves the pictures VideoToolbox has emitted into the pairing tables.
- (void)collectOutputs {
  std::vector<EnhancementOutputs::Picture> pictures;
  {
    std::lock_guard<std::mutex> lock(_outputs->mutex);
    pictures.swap(_outputs->pictures);
  }
  for (const auto &picture : pictures) {
    if (picture.keep) {
      const auto inFlight = _inFlightKeys.find(picture.key);
      if (inFlight != _inFlightKeys.end()) _inFlightKeys.erase(inFlight);
      if (picture.pixels) {
        [self storePicture:picture.pixels key:picture.key];
      } else {
        [self markUnavailable:picture.key];
      }
    }
    CVPixelBufferRelease(picture.pixels);
  }
}

/// Waits for every submitted picture and collects it; any still unaccounted for will not arrive.
- (void)finishDecoding {
  if (_session) VTDecompressionSessionWaitForAsynchronousFrames(_session);
  [self collectOutputs];
  for (const int64_t key : _inFlightKeys) [self markUnavailable:key];
  _inFlightKeys.clear();
}

- (void)storePicture:(CVPixelBufferRef)pixels key:(int64_t)key {
  NSNumber *number = @(key);
  if (!_pictures[number]) [_order addObject:number];
  _pictures[number] = (__bridge id)pixels;
  _unavailableKeys.erase(key);
  if (_order.count > kStoredPictures) {
    [_pictures removeObjectForKey:_order.firstObject];
    [_order removeObjectAtIndex:0];
  }
}

/// Moves pictures of the enhancement layer's opening run to later slots, whether decoded or
/// known to be unavailable.
- (void)shiftEnhancementRunBy:(int64_t)shift {
  // Pictures in flight are stored under the key they were submitted with: settle them first.
  if (!_inFlightKeys.empty()) [self finishDecoding];
  // Every key moves by the same amount, so move the latest first.
  std::sort(_enhancementRun.begin(), _enhancementRun.end(),
            [](const auto &a, const auto &b) { return a.second > b.second; });
  for (auto &[pictureID, key] : _enhancementRun) {
    const int64_t moved = key + shift;
    NSNumber *from = @(key), *to = @(moved);
    id picture = _pictures[from];
    if (picture) {
      _pictures[to] = picture;
      [_pictures removeObjectForKey:from];
      const NSUInteger index = [_order indexOfObject:from];
      if (index != NSNotFound) [_order replaceObjectAtIndex:index withObject:to];
    }
    if (_unavailableKeys.erase(key)) _unavailableKeys.insert(moved);
    key = moved;
  }
}

- (void)markUnavailable:(int64_t)key {
  if (_pictures[@(key)]) return;
  _unavailableKeys.insert(key);
  while (_unavailableKeys.size() > kTrackedPictures) _unavailableKeys.erase(_unavailableKeys.begin());
}

- (DolbyVisionEnhancementPictureStatus)takePictureForBasePicture:(int64_t)pictureID
                                                     pixelBuffer:(CVPixelBufferRef *)pixelBuffer {
  *pixelBuffer = NULL;
  const auto entry = _baseKeys.find(pictureID);
  if (entry == _baseKeys.end()) return DolbyVisionEnhancementPictureUnavailable;
  const int64_t key = entry->second;
  [self collectOutputs];
  // The base picture is out: its partner, submitted before it, finishes in parallel.
  if (_inFlightKeys.count(key)) [self finishDecoding];
  NSNumber *number = @(key);
  id picture = _pictures[number];
  if (picture) {
    *pixelBuffer = CVPixelBufferRetain((__bridge CVPixelBufferRef)picture);
    [_pictures removeObjectForKey:number];
    [_order removeObject:number];
    _baseKeys.erase(entry);
    return DolbyVisionEnhancementPictureReady;
  }
  // A base picture out before the enhancement layer starts, or shown before its first IRAP
  // and leading pictures, has no partner.
  const bool beforeEnhancement = key < kAccessUnitKey && (!_started || key < _startSlot);
  // While layers share access units, one without an enhancement picture leaves its base
  // picture without one.
  const bool missing = _layersShareAccessUnits && _withoutEnhancement.count(pictureID);
  if (_unavailableKeys.count(key) || beforeEnhancement || missing) {
    _baseKeys.erase(entry);
    return DolbyVisionEnhancementPictureUnavailable;
  }
  return DolbyVisionEnhancementPicturePending;
}

- (void)reset {
  [self finishDecoding];
  _unit = 0;
  _started = false;
  _startSlot = 0;
  _baseOrder.reset();
  _enhancementOrder.reset();
  _baseRun.clear();
  _enhancementRun.clear();
  _baseKeys.clear();
  _withoutEnhancement.clear();
  _unavailableKeys.clear();
  // Decoding restarts at an IRAP picture, which needs no earlier reference.
  [_pictures removeAllObjects];
  [_order removeAllObjects];
}

@end
