#pragma once

#ifdef __cplusplus

#include <algorithm>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <span>
#include <vector>

namespace bitstream {

using Bytes = std::span<const uint8_t>;

/// With `skipEmulationPrevention`, a 0x03 after two zero bytes is skipped so escaped
/// H.264/H.265 NAL payloads can be read directly. Any read past the end, wider than 32 bits,
/// or an Exp-Golomb code of 32+ leading zeros returns 0 and invalidates the reader.
class BitReader {
public:
  explicit BitReader(Bytes bytes, size_t bitOffset = 0, bool skipEmulationPrevention = false)
      : bytes(bytes), position(bitOffset), unescape(skipEmulationPrevention) {}

  uint32_t read(size_t width) {
    if (!valid || width > 32 || (!unescape && width > bytes.size() * 8 - position)) {
      valid = false;
      return 0;
    }
    uint32_t value = 0;
    for (size_t i = 0; i < width; ++i) {
      if (unescape && position % 8 == 0) {
        if (zeros >= 2 && position / 8 < bytes.size() && bytes[position / 8] == 3) {
          position += 8;
          zeros = 0;
        }
        if (position / 8 >= bytes.size()) {
          valid = false;
          return 0;
        }
      }
      value = (value << 1) | ((bytes[position / 8] >> (7 - position % 8)) & 1);
      if (++position % 8 == 0 && unescape) {
        zeros = bytes[position / 8 - 1] == 0 ? zeros + 1 : 0;
      }
    }
    return value;
  }

  uint32_t readUE() {
    size_t leadingZeros = 0;
    while (read(1) == 0) {
      if (!valid || ++leadingZeros == 32) {
        valid = false;
        return 0;
      }
    }
    return (uint32_t{1} << leadingZeros) - 1 + read(leadingZeros);
  }

  int32_t readSE() {
    const uint32_t code = readUE();
    return (code & 1) ? static_cast<int32_t>((code + 1) / 2) : -static_cast<int32_t>(code / 2);
  }

  bool skip(size_t width) {
    if (unescape) {
      for (; width > 0 && valid; width -= std::min<size_t>(width, 32)) {
        read(std::min<size_t>(width, 32));
      }
      return valid;
    }
    if (!valid || width > bytes.size() * 8 - position) {
      valid = false;
      return false;
    }
    position += width;
    return true;
  }

  bool alignZero() { return read((8 - position % 8) % 8) == 0 && valid; }
  bool isValid() const { return valid; }
  /// Position in bits from the start of the input, counting any skipped escape bytes.
  size_t offset() const { return position; }

private:
  Bytes bytes;
  size_t position = 0;
  bool unescape = false;
  int zeros = 0;
  bool valid = true;
};

class BitWriter {
public:
  void write(uint32_t value, size_t width) {
    for (size_t i = width; i > 0; --i) {
      if (position % 8 == 0) bytes.push_back(0);
      bytes.back() |= ((value >> (i - 1)) & 1) << (7 - position % 8);
      ++position;
    }
  }

  void writeUE(uint32_t value) {
    uint32_t code = value + 1;
    size_t width = std::bit_width(code);
    write(0, width - 1);
    write(code, width);
  }

  void writeSE(int32_t value) {
    writeUE(value > 0 ? 2 * static_cast<uint32_t>(value) - 1
                      : 2 * static_cast<uint32_t>(-static_cast<int64_t>(value)));
  }

  void align() { write(0, (8 - position % 8) % 8); }

  /// Appends whole bytes; the writer must be byte-aligned.
  void appendAligned(Bytes tail) {
    bytes.insert(bytes.end(), tail.begin(), tail.end());
    position += tail.size() * 8;
  }

  std::vector<uint8_t> bytes;

private:
  size_t position = 0;
};

} // namespace bitstream

#endif
