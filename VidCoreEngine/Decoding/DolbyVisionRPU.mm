#import "DolbyVisionRPU.h"
#import "BitstreamIO.h"

#include <algorithm>
#include <array>
#include <bit>
#include <optional>
#include <cmath>
#include <span>
#include <vector>

extern "C" {
#include <libavutil/dovi_meta.h>
#include <libavutil/mem.h>
}

namespace {

using Bytes = std::span<const uint8_t>;

enum class SourceProfile { P5, P7 };
/// What the output RPU tells the display to do with the picture it is attached to.
enum class Mapping {
  /// The picture is already reshaped (and has any residual applied).
  Identity,
  /// The picture is the untouched base layer: keep the source curves.
  Source,
};

struct Conversion {
  SourceProfile source;
  Mapping mapping;
  /// FFmpeg's resolution of the RPU being converted, P7 only.
  const AVDOVIMetadata *metadata;
};

using bitstream::BitReader;
using bitstream::BitWriter;

uint32_t CRC32(Bytes bytes) {
  // CRC-32/MPEG-2, excluding the RPU prefix.
  uint32_t crc = 0xffffffff;
  for (uint8_t byte : bytes) {
    crc ^= uint32_t{byte} << 24;
    for (int bit = 0; bit < 8; ++bit) {
      crc = (crc << 1) ^ ((crc & 0x80000000) ? 0x04c11db7 : 0);
    }
  }
  return crc;
}

void copyBits(Bytes bytes, size_t start, size_t end, BitWriter &output) {
  BitReader reader(bytes, start);
  while (start < end) {
    size_t width = std::min<size_t>(32, end - start);
    output.write(reader.read(width), width);
    start += width;
  }
}

/// Reads one component set of pivots, curves and (when present) residual parameters;
/// `preserved` receives pivots/curves in P8.1 layout (one partition, no residual).
bool skipCurves(Bytes payload, BitReader &input, uint32_t fractionBits, BitWriter *preserved,
                bool hasResidual) {
  const size_t pivotsStart = input.offset();
  std::array<uint32_t, 3> pieces;
  for (uint32_t &count : pieces) {
    uint32_t extraPivots = input.readUE();
    if (!input.isValid() || extraPivots > 7) return false;
    for (uint32_t i = 0; i < extraPivots + 2; ++i) input.read(10);
    count = extraPivots + 1;
  }
  if (preserved) {
    copyBits(payload, pivotsStart, input.offset(), *preserved);
  }
  if (hasResidual) {
    if (input.read(3) != 0) return false; // Linear deadzone NLQ
    input.read(10);
    input.read(10);
  }
  if (preserved) {
    preserved->writeUE(0); // One partition on each axis in P8.1
    preserved->writeUE(0);
  }
  input.readUE(); // Horizontal partitions
  input.readUE(); // Vertical partitions

  const size_t curvesStart = input.offset();
  for (uint32_t count : pieces) {
    for (uint32_t i = 0; i < count; ++i) {
      uint32_t method = input.readUE();
      uint32_t coefficients;
      if (method == 0) {
        uint32_t order = input.readUE();
        if (order > 1 || (order == 0 && input.read(1))) return false;
        coefficients = order + 2;
      } else if (method == 1) {
        uint32_t order = input.read(2);
        if (order > 2) return false;
        coefficients = 1 + 7 * (order + 1);
      } else {
        return false;
      }
      for (uint32_t j = 0; j < coefficients; ++j) {
        input.readUE(); // Signed Exp-Golomb uses the same code length.
        input.read(fractionBits);
      }
    }
  }
  if (!input.isValid()) return false;
  if (preserved) {
    copyBits(payload, curvesStart, input.offset(), *preserved);
  }
  if (hasResidual) {
    for (int component = 0; component < 3; ++component) {
      input.read(10); // Offset
      for (int value = 0; value < 3; ++value) { // Maximum, slope and threshold
        input.readUE();
        input.read(fractionBits);
      }
    }
  }
  return input.isValid();
}

void writeIdentityCurves(BitWriter &output, uint32_t fractionBits) {
  for (int component = 0; component < 3; ++component) {
    output.writeUE(0); // Two pivots spanning the 10-bit signal
    output.write(0, 10);
    output.write(1023, 10);
  }
  output.writeUE(0);
  output.writeUE(0);
  for (int component = 0; component < 3; ++component) {
    output.writeUE(0); // Polynomial
    output.writeUE(0); // First order
    output.write(0, 1); // Coefficients instead of interpolation
    output.writeUE(0); // Constant coefficient 0
    output.write(0, fractionBits);
    output.writeUE(1); // Signed Exp-Golomb for slope +1
    output.write(0, fractionBits);
  }
}

bool writeCoefficient(BitWriter &output, int64_t value, uint32_t fractionBits) {
  // FFmpeg stores integer * 2^fractionBits + fraction, with the fraction unsigned.
  const int64_t integer = value >> fractionBits;
  const int64_t fraction = value - integer * (int64_t{1} << fractionBits);
  if (integer < -(int64_t{1} << 30) || integer > (int64_t{1} << 30)) return false;
  output.writeSE(static_cast<int32_t>(integer));
  output.write(static_cast<uint32_t>(fraction), fractionBits);
  return true;
}

/// Writes a resolved mapping in P8.1 layout: one partition and no residual parameters.
bool writeMapping(BitWriter &output, const AVDOVIDataMapping &mapping, uint32_t fractionBits) {
  output.writeUE(mapping.vdr_rpu_id);
  output.writeUE(mapping.mapping_color_space);
  output.writeUE(mapping.mapping_chroma_format_idc);
  for (const AVDOVIReshapingCurve &curve : mapping.curves) {
    if (curve.num_pivots < 2 || curve.num_pivots > AV_DOVI_MAX_PIECES + 1) return false;
    output.writeUE(curve.num_pivots - 2);
    uint32_t previous = 0;
    for (int i = 0; i < curve.num_pivots; ++i) {
      // Pivots are coded as differences from the previous one.
      if (curve.pivots[i] < previous || curve.pivots[i] - previous > 1023) return false;
      output.write(curve.pivots[i] - previous, 10);
      previous = curve.pivots[i];
    }
  }
  output.writeUE(0);
  output.writeUE(0);
  for (const AVDOVIReshapingCurve &curve : mapping.curves) {
    for (int i = 0; i < curve.num_pivots - 1; ++i) {
      output.writeUE(curve.mapping_idc[i]);
      if (curve.mapping_idc[i] == AV_DOVI_MAPPING_POLYNOMIAL) {
        const int order = curve.poly_order[i];
        if (order < 1 || order > 2) return false;
        output.writeUE(order - 1);
        if (order == 1) output.write(0, 1); // Coefficients instead of interpolation
        for (int k = 0; k <= order; ++k) {
          if (!writeCoefficient(output, curve.poly_coef[i][k], fractionBits)) return false;
        }
      } else if (curve.mapping_idc[i] == AV_DOVI_MAPPING_MMR) {
        const int order = curve.mmr_order[i];
        if (order < 1 || order > 3) return false;
        output.write(order - 1, 2);
        if (!writeCoefficient(output, curve.mmr_constant[i], fractionBits)) return false;
        for (int j = 0; j < order; ++j) {
          for (int k = 0; k < 7; ++k) {
            if (!writeCoefficient(output, curve.mmr_coef[i][j][k], fractionBits)) return false;
          }
        }
      } else {
        return false;
      }
    }
  }
  return true;
}

// Replacement coefficients and P8.1 mapping adapted from libdovi 3.4.0 (MIT);
// see VidCore/Licenses/libdovi.txt for attribution.
void rewriteDisplayMetadata(BitReader &input, BitWriter &output, bool compressed) {
  for (int i = 0; i < 3; ++i) output.writeUE(input.readUE());
  if (!compressed) {
    constexpr int16_t yccToRGB[] = {9574, 0, 13802, 9574, -1540, -5348, 9574, 17610, 0};
    constexpr uint32_t offsets[] = {16777216, 134217728, 134217728};
    constexpr int16_t rgbToLMS[] = {7222, 8771, 390, 2654, 12430, 1300, 0, 422, 15962};
    for (int16_t value : yccToRGB) {
      input.read(16);
      output.write(static_cast<uint16_t>(value), 16);
    }
    for (uint32_t value : offsets) {
      input.read(32);
      output.write(value, 32);
    }
    for (int16_t value : rgbToLMS) {
      input.read(16);
      output.write(static_cast<uint16_t>(value), 16);
    }
    // EOTF and parameters, signal bit depth, chroma/range and source levels.
    for (size_t width : {16, 16, 16, 32, 5}) output.write(input.read(width), width);
    input.read(2); // signal_color_space
    output.write(0, 2);
    for (size_t width : {2, 2, 12, 12, 10}) output.write(input.read(width), width);
  }
  output.writeUE(input.readUE()); // CM v2.9 extension count before byte alignment
}

bool rewritePayload(Bytes payload, BitWriter &output, const Conversion &conversion) {
  const bool p7 = conversion.source == SourceProfile::P7;
  const bool preserveMapping = conversion.mapping == Mapping::Source;
  BitReader input(payload);
  if (input.read(8) != 0x19 || input.read(6) != 2) return false;
  uint32_t format = input.read(11);
  if ((format & 0x700) != 0 || input.read(4) != (p7 ? 1 : 0) || input.read(4) != 0 ||
      input.read(1) != 1) return false;
  uint32_t chromaFilter = input.read(1);
  if (input.read(2) != 0) return false; // Fixed-point coefficients
  uint32_t fractionBits = input.readUE();
  uint32_t normalized = input.read(2);
  if (fractionBits > 23 || input.read(1) != (p7 ? 0 : 1) || input.readUE() != 2) return false;
  uint32_t elDepthAndMapping = input.readUE();
  uint32_t vdrDepth = input.readUE();
  uint32_t spatialFilter = input.read(1);
  uint32_t reserved = input.read(3);
  input.read(1); // el_spatial_resampling_filter_flag
  // P5 never has a residual; P7 can switch it off for a single RPU.
  const bool hasResidual = !input.read(1);
  if ((elDepthAndMapping & 0xff) != 2 || elDepthAndMapping > 0xffff || vdrDepth > 6 ||
      (p7 && vdrDepth != 4) || (!p7 && hasResidual)) return false;
  bool hasDisplayMetadata = input.read(1);
  bool reusesMapping = input.read(1);
  if (!input.isValid()) return false;

  // Samples reach the display in presentation order, so a P7 RPU never refers to an earlier
  // mapping: its definer may not be shown yet, may be shown in the other form, or may have
  // been dropped by a seek.
  const AVDOVIDataMapping *resolved = nullptr;
  if (conversion.metadata) {
    if (av_dovi_get_header(conversion.metadata)->coef_log2_denom != fractionBits) return false;
    resolved = av_dovi_get_mapping(conversion.metadata);
  }

  output.write(0x19, 8);
  output.write(2, 6);
  output.write(format, 11);
  output.write(1, 4); // P8 RPU profile
  output.write(0, 4);
  output.write(1, 1);
  output.write(chromaFilter, 1);
  output.write(0, 2);
  output.writeUE(fractionBits);
  output.write(normalized, 2);
  output.write(0, 1); // Limited-range base layer
  output.writeUE(2);
  output.writeUE(elDepthAndMapping);
  output.writeUE(vdrDepth);
  output.write(spatialFilter, 1);
  output.write(reserved, 3);
  output.write(0, 1); // No EL spatial filter
  output.write(1, 1); // No residual
  output.write(hasDisplayMetadata, 1);
  output.write(reusesMapping && !p7, 1);

  if (reusesMapping) {
    uint32_t mappingID = input.readUE();
    if (!input.isValid()) return false;
    if (!p7) {
      output.writeUE(mappingID);
    } else if (preserveMapping) {
      // FFmpeg substitutes mapping 0 for an ID it has not seen. Only the real one will do here.
      if (!resolved || resolved->vdr_rpu_id != mappingID ||
          !writeMapping(output, *resolved, fractionBits)) return false;
    } else {
      output.writeUE(mappingID);
      output.writeUE(resolved ? resolved->mapping_color_space : 0);
      output.writeUE(resolved ? resolved->mapping_chroma_format_idc : 0);
      writeIdentityCurves(output, fractionBits);
    }
  } else {
    for (int i = 0; i < 3; ++i) output.writeUE(input.readUE());
    if (!skipCurves(payload, input, fractionBits, preserveMapping ? &output : nullptr,
                    p7 && hasResidual)) return false;
    if (!preserveMapping) writeIdentityCurves(output, fractionBits);
  }
  if (hasDisplayMetadata) rewriteDisplayMetadata(input, output, reserved == 1);

  // Both streams are at the same syntax boundary; preserve extension blocks and opaque
  // trailing data without interpreting them.
  if (!input.alignZero()) return false;
  output.align();
  output.appendAligned(payload.subspan(input.offset() / 8));
  return true;
}

/// Rewrites every Level 5 block's offsets (left, right, top, bottom) with `transform`.
/// Level 5 belongs to the CM v2.9 extension set; other fields and extensions are copied
/// verbatim, including the optional CM v4 payload after that set.
template <typename Transform>
bool rewriteLevel5(Bytes payload, BitWriter &output, Transform transform) {
  BitReader input(payload);
  if (input.read(8) != 0x19 || input.read(6) != 2 || (input.read(11) & 0x700) != 0 ||
      input.read(4) != 1 || input.read(4) != 0 || input.read(1) != 1) return false;
  input.read(1); // Chroma filter flag
  if (input.read(2) != 0) return false; // Fixed-point mapping
  const uint32_t fractionBits = input.readUE();
  input.skip(3); // Normalization and full-range flag
  if (fractionBits > 32 || input.readUE() != 2) return false;
  if ((input.readUE() & 0xff) != 2) return false;
  input.readUE(); // VDR depth
  input.read(1); // spatial_resampling_filter_flag
  const uint32_t compression = input.read(3);
  input.read(1); // el_spatial_resampling_filter_flag
  if (input.read(1) != 1 || compression > 1) return false;
  const bool hasDisplayMetadata = input.read(1) != 0;
  const bool reusesMapping = input.read(1) != 0;
  if (reusesMapping) {
    input.readUE();
  } else {
    for (int i = 0; i < 3; ++i) input.readUE();
    if (!skipCurves(payload, input, fractionBits, nullptr, false)) return false;
  }

  size_t copied = 0;
  if (hasDisplayMetadata) {
    for (int i = 0; i < 3; ++i) input.readUE();
    if (compression == 0) {
      constexpr size_t matrixBits = 9 * 16 + 3 * 32 + 9 * 16;
      constexpr size_t signalBits = 16 + 16 + 16 + 32 + 5 + 2 + 2 + 2 + 12 + 12 + 10;
      if (!input.skip(matrixBits + signalBits)) return false;
    }
    const uint32_t blockCount = input.readUE();
    if (!input.alignZero() || blockCount > payload.size()) return false;
    for (uint32_t block = 0; block < blockCount; ++block) {
      const size_t length = input.readUE();
      const uint32_t level = input.read(8);
      if (!input.isValid() || length > payload.size()) return false;
      if (level != 5) {
        if (!input.skip(length * 8)) return false;
        continue;
      }
      if (length != 7) return false;
      const size_t start = input.offset();
      std::array<uint32_t, 4> offsets;
      for (auto &offset : offsets) offset = input.read(13);
      if (!input.isValid() || !input.skip(4)) return false;
      copyBits(payload, copied, start, output);
      for (uint32_t offset : transform(offsets)) output.write(std::min<uint32_t>(offset, 0x1FFF), 13);
      copied = start + 52;
    }
  }
  if (!input.isValid()) return false;
  copyBits(payload, copied, payload.size() * 8, output);
  return true;
}

std::vector<uint8_t> unescapeRPU(Bytes escaped) {
  std::vector<uint8_t> raw;
  raw.reserve(escaped.size());
  for (size_t i = 0; i < escaped.size(); ++i) {
    if (i >= 2 && escaped[i - 2] == 0 && escaped[i - 1] == 0 && escaped[i] == 3) continue;
    raw.push_back(escaped[i]);
  }
  return raw;
}

/// The unescaped RPU and body length (prefix to before CRC), or zero if malformed or CRC fails.
std::pair<std::vector<uint8_t>, size_t> verifiedRPU(NSData *payload) {
  Bytes escaped(static_cast<const uint8_t *>(payload.bytes), payload.length);
  if (escaped.size() < 7 || escaped.front() != 0x19) return {};

  auto raw = unescapeRPU(escaped);
  size_t end = raw.size();
  while (end > 0 && raw[end - 1] == 0) --end;
  if (end < 7 || raw[end - 1] != 0x80) return {};
  const size_t crcOffset = end - 5;
  BitReader trailer(Bytes(raw).subspan(crcOffset, 4));
  if (CRC32(Bytes(raw.data() + 1, crcOffset - 1)) != trailer.read(32)) return {};
  return {std::move(raw), crcOffset};
}

template <typename Rewrite>
NSData *rewriteRPU(NSData *payload, Rewrite rewrite) {
  const auto [raw, bodySize] = verifiedRPU(payload);
  if (bodySize == 0) return nil;
  size_t end = raw.size();
  while (end > 0 && raw[end - 1] == 0) --end;
  Bytes body(raw.data(), bodySize);

  BitWriter output;
  if (!rewrite(body, output)) return nil;
  if (std::ranges::equal(body, output.bytes)) return payload;
  output.write(CRC32(Bytes(output.bytes).subspan(1)), 32);
  output.write(0x80, 8);
  output.bytes.resize(output.bytes.size() + raw.size() - end, 0);

  std::vector<uint8_t> result;
  result.reserve(output.bytes.size());
  for (uint8_t byte : output.bytes) {
    size_t size = result.size();
    if (size >= 2 && result[size - 2] == 0 && result[size - 1] == 0 && byte <= 3) {
      result.push_back(3);
    }
    result.push_back(byte);
  }
  return [NSData dataWithBytes:result.data() length:result.size()];
}

NSData *convert(NSData *payload, const Conversion &conversion) {
  return rewriteRPU(payload, [&](Bytes body, BitWriter &output) {
    return rewritePayload(body, output, conversion);
  });
}

} // namespace

NSData *OrientDolbyVisionRPU(NSData *payload, uint8_t left, uint8_t right, uint8_t top, uint8_t bottom) {
  const std::array<uint8_t, 4> edges{left, right, top, bottom};
  for (uint8_t edge : edges) {
    if (edge >= edges.size()) return nil;
  }
  return rewriteRPU(payload, [&](Bytes body, BitWriter &output) {
    return rewriteLevel5(body, output, [&](const std::array<uint32_t, 4> &offsets) {
      std::array<uint32_t, 4> oriented;
      for (size_t i = 0; i < edges.size(); ++i) oriented[i] = offsets[edges[i]];
      return oriented;
    });
  });
}

NSData *ScaleDolbyVisionRPUActiveArea(NSData *payload, double scaleX, double scaleY) {
  if (!(scaleX > 0) || !(scaleY > 0)) return nil;
  return rewriteRPU(payload, [&](Bytes body, BitWriter &output) {
    return rewriteLevel5(body, output, [&](const std::array<uint32_t, 4> &offsets) {
      const double scales[4] = {scaleX, scaleX, scaleY, scaleY};
      std::array<uint32_t, 4> scaled;
      for (size_t i = 0; i < offsets.size(); ++i) {
        scaled[i] = static_cast<uint32_t>(std::lround(offsets[i] * scales[i]));
      }
      return scaled;
    });
  });
}

NSData *ConvertProfile5RPUToProfile81(NSData *payload) {
  return convert(payload, {SourceProfile::P5, Mapping::Identity, nullptr});
}

BOOL Profile7RPUHasResolvedMapping(NSData *payload, const AVDOVIMetadata *metadata) {
  const auto raw = unescapeRPU(Bytes(static_cast<const uint8_t *>(payload.bytes), payload.length));
  BitReader input(raw);
  if (input.read(8) != 0x19 || input.read(6) != 2 || (input.read(11) & 0x700) != 0 ||
      input.read(4) != 1) return NO;
  input.skip(4); // RPU level
  if (input.read(1) != 1) return NO; // VDR sequence information
  input.skip(1); // Chroma filter flag
  if (input.read(2) != 0) return NO; // FEL compute uses fixed-point coefficients
  if (input.readUE() != av_dovi_get_header(metadata)->coef_log2_denom) return NO;
  input.skip(3); // Normalization and full-range flag
  for (int depth = 0; depth < 3; ++depth) input.readUE();
  input.skip(7); // Resampling flags, compression, residual and display metadata flags
  const bool reusesMapping = input.read(1);
  const uint32_t mappingID = input.readUE();
  // FFmpeg may substitute mapping 0 if the referenced mapping is unavailable.
  return input.isValid() && (!reusesMapping || mappingID == av_dovi_get_mapping(metadata)->vdr_rpu_id);
}

NSData *ConvertProfile7RPUToProfile81(NSData *payload, const AVDOVIMetadata *metadata) {
  return convert(payload, {SourceProfile::P7, Mapping::Source, metadata});
}

NSData *ConvertProfile7RPUToComposedProfile81(NSData *payload, const AVDOVIMetadata *metadata) {
  return convert(payload, {SourceProfile::P7, Mapping::Identity, metadata});
}

NSData *SynthesizeProfile81RPUFromHDR10Plus(uint16_t minPQ, uint16_t maxPQ, uint16_t avgPQ) {
  const uint16_t clampedMin = std::min<uint16_t>(minPQ, 4095);
  const uint16_t clampedMax = std::max<uint16_t>(clampedMin, std::min<uint16_t>(maxPQ, 4095));
  const uint16_t clampedAvg = std::clamp<uint16_t>(avgPQ, clampedMin, clampedMax);

  BitWriter output;
  // RPU prefix
  output.write(0x19, 8);
  // RPU header (Profile 8.1, BT.2020 PQ 10-bit, no residual, DM present)
  output.write(2, 6);    // rpu_type
  output.write(18, 11);  // rpu_format (Profile 8.1)
  output.write(1, 4);    // vdr_rpu_profile
  output.write(0, 4);    // vdr_rpu_level
  output.write(1, 1);    // vdr_seq_info_present_flag
  output.write(0, 1);    // chroma_resampling_explicit_filter_flag
  output.write(0, 2);    // coefficient_data_type (fixed-point)
  const uint32_t fractionBits = 14;
  output.writeUE(fractionBits); // coefficient_log2_denom
  output.write(1, 2);    // vdr_rpu_normalized_idc
  output.write(0, 1);    // bl_video_full_range_flag
  output.writeUE(2);     // bl_bit_depth_minus8 (10-bit)
  output.writeUE(2);     // el_bit_depth_minus8 (10-bit)
  output.writeUE(4);     // vdr_bit_depth_minus8 (12-bit)
  output.write(0, 1);    // spatial_resampling_filter_flag
  output.write(0, 3);    // reserved_zero_3bits
  output.write(0, 1);    // el_spatial_resampling_filter_flag
  output.write(1, 1);    // disable_residual_flag
  output.write(1, 1);    // vdr_dm_metadata_present_flag
  output.write(0, 1);    // use_prev_vdr_rpu_flag
  output.writeUE(0);     // vdr_rpu_id
  output.writeUE(0);     // mapping_color_space (YCbCr)
  output.writeUE(0);     // mapping_chroma_format_idc (4:2:0)

  // Identity reshaping curves for all 3 components
  writeIdentityCurves(output, fractionBits);

  // VDR DM Data (DM v2.9, BT.2020 PQ)
  output.writeUE(0); // affected_dm_metadata_id
  output.writeUE(0); // current_dm_metadata_id
  output.writeUE(0); // scene_refresh_flag

  // Standard BT.2020 YCbCr -> RGB matrix (Q13, matching dovi_tool Profile81)
  static constexpr int16_t kYccToRgb[9] = {
      9574, 0, 13802,
      9574, -1540, -5348,
      9574, 17610, 0
  };
  for (int16_t c : kYccToRgb) {
    output.write(static_cast<uint16_t>(c), 16);
  }
  output.write(16777216u, 32);  // ycc_to_rgb_offset0 (0x01000000)
  output.write(134217728u, 32); // ycc_to_rgb_offset1 (0x08000000)
  output.write(134217728u, 32); // ycc_to_rgb_offset2 (0x08000000)

  // Standard BT.2020 RGB -> LMS matrix (Q14)
  static constexpr int16_t kRgbToLms[9] = {
      7222, 8771, 390,
      2654, 12430, 1300,
      0, 422, 15962
  };
  for (int16_t c : kRgbToLms) {
    output.write(static_cast<uint16_t>(c), 16);
  }

  output.write(65535, 16); // signal_eotf (PQ)
  output.write(0, 16);     // signal_eotf_param0
  output.write(0, 16);     // signal_eotf_param1
  output.write(0, 32);     // signal_eotf_param2
  output.write(12, 5);     // signal_bit_depth
  output.write(0, 2);      // signal_color_space (YCbCr)
  output.write(0, 2);      // signal_chroma_format (4:2:0)
  output.write(1, 2);      // signal_full_range_flag (limited/video range)
  output.write(0, 12);     // source_min_PQ
  output.write(std::max<uint16_t>(3079, clampedMax), 12); // source_max_PQ (>= 1000 nits)
  output.write(42, 10);    // source_diagonal

  // Extension Block Level 1 (min/max/avg PQ)
  output.writeUE(1);       // num_ext_blocks
  output.align();
  output.writeUE(5);       // ext_block_length (5 bytes)
  output.write(1, 8);      // ext_block_level = 1
  output.write(clampedMin, 12);
  output.write(clampedMax, 12);
  output.write(clampedAvg, 12);
  output.write(0, 4);      // pad to 5 bytes

  // Byte-align, append CRC-32/MPEG-2 (excluding 0x19 prefix) and 0x80 terminator
  output.align();
  output.write(CRC32(Bytes(output.bytes).subspan(1)), 32);
  output.write(0x80, 8);

  // HEVC emulation prevention escaping
  std::vector<uint8_t> result;
  result.reserve(output.bytes.size());
  for (uint8_t byte : output.bytes) {
    size_t size = result.size();
    if (size >= 2 && result[size - 2] == 0 && result[size - 1] == 0 && byte <= 3) {
      result.push_back(3);
    }
    result.push_back(byte);
  }
  return [NSData dataWithBytes:result.data() length:result.size()];
}

// MARK: - RPU parsing

namespace {

/// A fixed-point coefficient: a signed integer part and `fractionBits` of fraction.
int64_t readCoefficient(BitReader &input, uint32_t fractionBits) {
  const int64_t integer = input.readSE();
  const int64_t fraction = input.read(fractionBits);
  return fraction + integer * (int64_t{1} << fractionBits);
}

/// An unsigned fixed-point coefficient: an unsigned integer part and `fractionBits` of fraction.
uint64_t readUnsignedCoefficient(BitReader &input, uint32_t fractionBits) {
  const uint64_t integer = input.readUE();
  return (integer << fractionBits) | input.read(fractionBits);
}

bool readMapping(BitReader &input, const AVDOVIRpuDataHeader &header, bool usesNLQ,
                 AVDOVIDataMapping &mapping) {
  mapping.mapping_color_space = static_cast<uint8_t>(input.readUE());
  mapping.mapping_chroma_format_idc = static_cast<uint8_t>(input.readUE());
  for (AVDOVIReshapingCurve &curve : mapping.curves) {
    const uint32_t extraPivots = input.readUE();
    if (!input.isValid() || extraPivots > AV_DOVI_MAX_PIECES - 1) return false;
    const uint32_t pivots = extraPivots + 2;
    curve.num_pivots = static_cast<uint8_t>(pivots);
    uint32_t pivot = 0;
    for (uint32_t i = 0; i < pivots; ++i) {
      pivot += input.read(header.bl_bit_depth);
      curve.pivots[i] = static_cast<uint16_t>(std::min<uint32_t>(pivot, UINT16_MAX));
    }
  }
  if (usesNLQ) {
    mapping.nlq_method_idc = static_cast<AVDOVINLQMethod>(input.read(3));
    uint32_t pivot = 0;
    for (uint16_t &nlqPivot : mapping.nlq_pivots) {
      pivot += input.read(header.bl_bit_depth);
      nlqPivot = static_cast<uint16_t>(std::min<uint32_t>(pivot, UINT16_MAX));
    }
    if (mapping.nlq_method_idc != AV_DOVI_NLQ_LINEAR_DZ) return false;
  } else {
    mapping.nlq_method_idc = AV_DOVI_NLQ_NONE;
  }
  mapping.num_x_partitions = input.readUE() + 1;
  mapping.num_y_partitions = input.readUE() + 1;

  const uint32_t fractionBits = header.coef_log2_denom;
  for (AVDOVIReshapingCurve &curve : mapping.curves) {
    for (int i = 0; i < curve.num_pivots - 1; ++i) {
      const uint32_t method = input.readUE();
      if (method == AV_DOVI_MAPPING_POLYNOMIAL) {
        curve.mapping_idc[i] = AV_DOVI_MAPPING_POLYNOMIAL;
        const uint32_t order = input.readUE() + 1;
        if (order > 2 || (order == 1 && input.read(1))) return false; // No linear interpolation
        curve.poly_order[i] = static_cast<uint8_t>(order);
        for (uint32_t k = 0; k <= order; ++k) curve.poly_coef[i][k] = readCoefficient(input, fractionBits);
      } else if (method == AV_DOVI_MAPPING_MMR) {
        curve.mapping_idc[i] = AV_DOVI_MAPPING_MMR;
        const uint32_t order = input.read(2) + 1;
        if (order > 3) return false;
        curve.mmr_order[i] = static_cast<uint8_t>(order);
        curve.mmr_constant[i] = readCoefficient(input, fractionBits);
        for (uint32_t j = 0; j < order; ++j) {
          for (int64_t &coefficient : curve.mmr_coef[i][j]) coefficient = readCoefficient(input, fractionBits);
        }
      } else {
        return false;
      }
    }
  }
  if (usesNLQ) {
    for (AVDOVINLQParams &nlq : mapping.nlq) {
      nlq.nlq_offset = static_cast<uint16_t>(input.read(header.el_bit_depth));
      nlq.vdr_in_max = readUnsignedCoefficient(input, fractionBits);
      nlq.linear_deadzone_slope = readUnsignedCoefficient(input, fractionBits);
      nlq.linear_deadzone_threshold = readUnsignedCoefficient(input, fractionBits);
    }
  }
  return input.isValid();
}

void readColor(BitReader &input, AVDOVIColorMetadata &color) {
  for (AVRational &value : color.ycc_to_rgb_matrix) {
    value = av_make_q(static_cast<int16_t>(input.read(16)), 1 << 13);
  }
  for (AVRational &value : color.ycc_to_rgb_offset) {
    // AVRational is 32-bit signed; FFmpeg keeps the same raw value.
    value = av_make_q(static_cast<int>(input.read(32)), 1 << 28);
  }
  for (AVRational &value : color.rgb_to_lms_matrix) {
    value = av_make_q(static_cast<int16_t>(input.read(16)), 1 << 14);
  }
  color.signal_eotf = static_cast<uint16_t>(input.read(16));
  color.signal_eotf_param0 = static_cast<uint16_t>(input.read(16));
  color.signal_eotf_param1 = static_cast<uint16_t>(input.read(16));
  color.signal_eotf_param2 = input.read(32);
  color.signal_bit_depth = static_cast<uint8_t>(input.read(5));
  color.signal_color_space = static_cast<uint8_t>(input.read(2));
  color.signal_chroma_format = static_cast<uint8_t>(input.read(2));
  color.signal_full_range_flag = static_cast<uint8_t>(input.read(2));
  color.source_min_pq = static_cast<uint16_t>(input.read(12));
  color.source_max_pq = static_cast<uint16_t>(input.read(12));
  color.source_diagonal = static_cast<uint16_t>(input.read(10));
}

/// Reads the CM v2.9 extension blocks, keeping Levels 1 and 5.
bool readExtensionBlocks(BitReader &input, std::vector<AVDOVIDmData> &blocks) {
  const uint32_t count = input.readUE();
  if (!input.isValid() || count > AV_DOVI_MAX_EXT_BLOCKS) return false;
  if (count == 0) return true;
  if (!input.alignZero()) return false;
  for (uint32_t i = 0; i < count; ++i) {
    const uint32_t length = input.readUE();
    const uint32_t level = input.read(8);
    if (!input.isValid() || length > 1024) return false;
    const size_t start = input.offset();
    AVDOVIDmData block = {};
    block.level = static_cast<uint8_t>(level);
    if (level == 1 && length >= 5) {
      block.l1.min_pq = static_cast<uint16_t>(input.read(12));
      block.l1.max_pq = static_cast<uint16_t>(input.read(12));
      block.l1.avg_pq = static_cast<uint16_t>(input.read(12));
      blocks.push_back(block);
    } else if (level == 5 && length >= 7) {
      block.l5.left_offset = static_cast<uint16_t>(input.read(13));
      block.l5.right_offset = static_cast<uint16_t>(input.read(13));
      block.l5.top_offset = static_cast<uint16_t>(input.read(13));
      block.l5.bottom_offset = static_cast<uint16_t>(input.read(13));
      blocks.push_back(block);
    }
    const size_t consumed = input.offset() - start;
    if (consumed > size_t{length} * 8 || !input.skip(size_t{length} * 8 - consumed)) return false;
  }
  return true;
}

} // namespace

@implementation DolbyVisionRPUParser {
  std::array<std::optional<AVDOVIDataMapping>, 16> _mappings;
  std::optional<AVDOVIColorMetadata> _color;
}

- (nullable NSData *)metadataFromRPU:(NSData *)payload {
  const auto [raw, bodySize] = verifiedRPU(payload);
  if (bodySize == 0) return nil;
  BitReader input(Bytes(raw.data(), bodySize));
  input.read(8); // Prefix

  AVDOVIRpuDataHeader header = {};
  header.rpu_type = static_cast<uint8_t>(input.read(6));
  header.rpu_format = static_cast<uint16_t>(input.read(11));
  header.vdr_rpu_profile = static_cast<uint8_t>(input.read(4));
  header.vdr_rpu_level = static_cast<uint8_t>(input.read(4));
  // HEVC RPUs (profiles 5, 7 and 8) carry sequence information and fixed-point coefficients.
  if (header.rpu_type != 2 || (header.rpu_format & 0x700) != 0 || header.vdr_rpu_profile > 1 ||
      input.read(1) != 1) return nil;
  header.chroma_resampling_explicit_filter_flag = static_cast<uint8_t>(input.read(1));
  header.coef_data_type = static_cast<uint8_t>(input.read(2));
  if (header.coef_data_type != 0) return nil;
  const uint32_t fractionBits = input.readUE();
  if (fractionBits > 23) return nil;
  header.coef_log2_denom = static_cast<uint8_t>(fractionBits);
  header.vdr_rpu_normalized_idc = static_cast<uint8_t>(input.read(2));
  header.bl_video_full_range_flag = static_cast<uint8_t>(input.read(1));
  const uint32_t blDepthMinus8 = input.readUE();
  const uint32_t elDepthAndMapping = input.readUE();
  const uint32_t vdrDepthMinus8 = input.readUE();
  if (blDepthMinus8 > 8 || (elDepthAndMapping & 0xff) > 8 || vdrDepthMinus8 > 8) return nil;
  header.bl_bit_depth = static_cast<uint8_t>(blDepthMinus8 + 8);
  header.el_bit_depth = static_cast<uint8_t>((elDepthAndMapping & 0xff) + 8);
  header.ext_mapping_idc_0_4 = static_cast<uint8_t>((elDepthAndMapping >> 8) & 0x1f);
  header.ext_mapping_idc_5_7 = static_cast<uint8_t>((elDepthAndMapping >> 13) & 0x7);
  header.vdr_bit_depth = static_cast<uint8_t>(vdrDepthMinus8 + 8);
  header.spatial_resampling_filter_flag = static_cast<uint8_t>(input.read(1));
  const bool compressedDisplayMetadata = input.read(3) == 1;
  header.el_spatial_resampling_filter_flag = static_cast<uint8_t>(input.read(1));
  header.disable_residual_flag = static_cast<uint8_t>(input.read(1));
  const bool usesNLQ = !header.disable_residual_flag;
  if (usesNLQ && header.vdr_rpu_profile == 0) return nil;
  const bool hasDisplayMetadata = input.read(1);
  const bool reusesMapping = input.read(1);
  if (!input.isValid()) return nil;

  AVDOVIDataMapping mapping = {};
  const uint32_t mappingID = input.readUE();
  if (!input.isValid() || mappingID >= _mappings.size()) return nil;
  if (reusesMapping) {
    // As FFmpeg does, an unknown mapping falls back to the first one.
    const uint32_t reusedID = _mappings[mappingID] ? mappingID : 0;
    if (!_mappings[reusedID]) return nil;
    mapping = *_mappings[reusedID];
  } else {
    mapping.vdr_rpu_id = static_cast<uint8_t>(mappingID);
    if (!readMapping(input, header, usesNLQ, mapping)) return nil;
  }

  // Parse into locals and commit to caches only once the whole RPU is read, so a malformed RPU
  // leaves the mapping and colour state as the last valid one left it.
  std::vector<AVDOVIDmData> blocks;
  std::optional<AVDOVIColorMetadata> color = _color;
  if (hasDisplayMetadata) {
    const uint32_t affectedID = input.readUE();
    input.readUE(); // current_dm_metadata_id
    const uint32_t sceneRefresh = input.readUE();
    if (!input.isValid() || affectedID > 15) return nil;
    if (compressedDisplayMetadata) {
      if (!color) return nil;
    } else {
      color.emplace();
      readColor(input, *color);
    }
    color->dm_metadata_id = static_cast<uint8_t>(affectedID);
    color->scene_refresh_flag = static_cast<uint8_t>(sceneRefresh);
    if (!readExtensionBlocks(input, blocks) || !input.isValid()) return nil;
  } else if (!color) {
    return nil;
  }

  size_t size = 0;
  AVDOVIMetadata *metadata = av_dovi_metadata_alloc(&size);
  if (!metadata) return nil;
  if (!reusesMapping) _mappings[mappingID] = mapping;
  _color = color;
  *av_dovi_get_header(metadata) = header;
  *av_dovi_get_mapping(metadata) = mapping;
  *av_dovi_get_color(metadata) = *color;
  metadata->num_ext_blocks = static_cast<int>(blocks.size());
  for (size_t i = 0; i < blocks.size(); ++i) *av_dovi_get_ext(metadata, static_cast<int>(i)) = blocks[i];
  NSData *result = [NSData dataWithBytes:metadata length:size];
  av_free(metadata);
  return result;
}

- (void)reset {
  _mappings.fill(std::nullopt);
  _color.reset();
}

@end
