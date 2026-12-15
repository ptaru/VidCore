#import "SoftwarePlanarFormat.h"
extern "C" {
#include <libavutil/pixfmt.h>
}
#include <algorithm>
#include <iterator>

namespace {
constexpr SoftwarePlanarFormat formats[] = {
    {AV_PIX_FMT_YUV420P, 8, 2, 2, kCVPixelFormatType_420YpCbCr8Planar,
     kCVPixelFormatType_420YpCbCr8PlanarFullRange,
     kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange},
    {AV_PIX_FMT_YUV420P10LE, 10, 2, 2, 'VC10', 'VF10',
     kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr10BiPlanarFullRange},
    {AV_PIX_FMT_YUV420P12LE, 12, 2, 2, 'VC12', 'VF12',
     kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr10BiPlanarFullRange},
    {AV_PIX_FMT_YUV422P, 8, 2, 1, 'V208', 'F208',
     kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_422YpCbCr8BiPlanarFullRange},
    {AV_PIX_FMT_YUV422P10LE, 10, 2, 1, 'V210', 'F210',
     kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_422YpCbCr10BiPlanarFullRange},
    {AV_PIX_FMT_YUV422P12LE, 12, 2, 1, 'V212', 'F212',
     kCVPixelFormatType_422YpCbCr16BiPlanarVideoRange, kCVPixelFormatType_422YpCbCr10BiPlanarFullRange},
    {AV_PIX_FMT_YUV444P, 8, 1, 1, 'V408', 'F408',
     kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_444YpCbCr8BiPlanarFullRange},
    {AV_PIX_FMT_YUV444P10LE, 10, 1, 1, 'V410', 'F410',
     kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_444YpCbCr10BiPlanarFullRange},
    {AV_PIX_FMT_YUV444P12LE, 12, 1, 1, 'V412', 'F412',
     kCVPixelFormatType_444YpCbCr16BiPlanarVideoRange, kCVPixelFormatType_444YpCbCr10BiPlanarFullRange},
};

bool registerType(const SoftwarePlanarFormat &layout, OSType type, bool full) {
  if (CFBridgingRelease(CVPixelFormatDescriptionCreateWithPixelFormatType(NULL, type))) return false;
  OSType baseType = full ? formats[0].full : formats[0].video;
  NSDictionary *base = CFBridgingRelease(CVPixelFormatDescriptionCreateWithPixelFormatType(NULL, baseType));
  NSMutableDictionary *description = [base mutableCopy];
  NSMutableArray *planes = [NSMutableArray array];
  for (NSDictionary *plane in base[(id)kCVPixelFormatPlanes]) {
    bool chroma = planes.count != 0;
    NSMutableDictionary *item = [plane mutableCopy];
    int bytes = layout.depth == 8 ? 1 : 2;
    item[(id)kCVPixelFormatBitsPerBlock] = @(bytes * 8);
    item[(id)kCVPixelFormatHorizontalSubsampling] = @(chroma ? layout.horizontal : 1);
    item[(id)kCVPixelFormatVerticalSubsampling] = @(chroma ? layout.vertical : 1);
    uint16_t black = (chroma ? 128 : full ? 0 : 16) << (layout.depth - 8);
    item[(id)kCVPixelFormatBlackBlock] = [NSData dataWithBytes:&black length:bytes];
    [planes addObject:item];
  }
  if (planes.count != 3) return false;
  description[(id)kCVPixelFormatPlanes] = planes;
  description[(id)kCVPixelFormatConstant] = @(type);
  if (@available(macOS 15.0, *)) description[(id)kCVPixelFormatBitsPerComponent] = @(layout.depth);
  CVPixelFormatDescriptionRegisterDescriptionWithPixelFormatType((__bridge CFDictionaryRef)description, type);
  return true;
}
} // namespace

const SoftwarePlanarFormat *SoftwarePlanarFormat::forFrame(int format) {
  switch (format) {
    case AV_PIX_FMT_YUVJ420P: format = AV_PIX_FMT_YUV420P; break;
    case AV_PIX_FMT_YUVJ422P: format = AV_PIX_FMT_YUV422P; break;
    case AV_PIX_FMT_YUVJ444P: format = AV_PIX_FMT_YUV444P; break;
    default: break;
  }
  for (const auto &layout : formats)
    if (format == layout.avFormat) return &layout;
  return nullptr;
}

const SoftwarePlanarFormat *SoftwarePlanarFormat::forPrivateType(OSType type) {
  for (size_t i = 1; i < std::size(formats); ++i)
    if (type == formats[i].video || type == formats[i].full) return &formats[i];
  return nullptr;
}

OSType SoftwarePlanarFormat::registeredType(bool fullRange) const {
  OSType type = fullRange ? full : video;
  if (this == formats) return type;
  static dispatch_once_t once[std::size(formats)][2];
  static bool available[std::size(formats)][2];
  size_t index = this - formats;
  dispatch_once(&once[index][fullRange], ^{
    available[index][fullRange] = registerType(*this, type, fullRange);
  });
  return available[index][fullRange] ? type : 0;
}

// Only consumers needing conventional MSB-aligned planes pay for packing. Core Video offers
// 16-bit video-range 422/444; where the deepest standard layout is 10-bit, round 12-bit
// codes and saturate the upper endpoint.
template<typename Sample>
static void pack(CVPixelBufferRef source, CVPixelBufferRef target, int depth, bool narrow) {
  auto row = [](CVPixelBufferRef pixels, size_t plane, size_t y) {
    auto *base = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pixels, plane);
    return reinterpret_cast<Sample *>(base + y * CVPixelBufferGetBytesPerRowOfPlane(pixels, plane));
  };
  auto code = [=](Sample value) -> Sample {
    if (narrow) return std::min(1023, (value + 2) >> 2) << 6;
    return value << (sizeof(Sample) * 8 - depth);
  };
  // Bands run concurrently: 4K pictures are tens of MB and consumers
  // (VideoToolbox enhancement, neural input) wait for them.
  size_t lumaWidth = CVPixelBufferGetWidthOfPlane(source, 0);
  size_t lumaHeight = CVPixelBufferGetHeightOfPlane(source, 0);
  size_t chromaWidth = CVPixelBufferGetWidthOfPlane(source, 1);
  size_t chromaHeight = CVPixelBufferGetHeightOfPlane(source, 1);
  size_t bands = std::clamp<size_t>(lumaHeight / 64, 1, 16);
  dispatch_apply(bands, DISPATCH_APPLY_AUTO, ^(size_t band) {
    for (size_t y = lumaHeight * band / bands; y < lumaHeight * (band + 1) / bands; ++y) {
      const Sample *luma = row(source, 0, y);
      Sample *out = row(target, 0, y);
      for (size_t x = 0; x < lumaWidth; ++x) out[x] = code(luma[x]);
    }
    for (size_t y = chromaHeight * band / bands; y < chromaHeight * (band + 1) / bands; ++y) {
      const Sample *u = row(source, 1, y), *v = row(source, 2, y);
      Sample *out = row(target, 1, y);
      for (size_t x = 0; x < chromaWidth; ++x) {
        out[2 * x] = code(u[x]);
        out[2 * x + 1] = code(v[x]);
      }
    }
  });
}

CVPixelBufferRef SoftwarePlanarFormat::copyStandard(CVPixelBufferRef source, bool fullRange) const {
  OSType target = fullRange ? standardFull : standardVideo;
  NSDictionary *options = @{(id)kCVPixelBufferIOSurfacePropertiesKey: @{},
                            (id)kCVPixelBufferMetalCompatibilityKey: @YES};
  CVPixelBufferRef output = NULL;
  if (CVPixelBufferCreate(NULL, CVPixelBufferGetWidth(source), CVPixelBufferGetHeight(source),
                          target, (__bridge CFDictionaryRef)options, &output)) return NULL;
  if (CVPixelBufferGetPlaneCount(output) != 2 ||
      CVPixelBufferGetWidthOfPlane(output, 1) != CVPixelBufferGetWidthOfPlane(source, 1) ||
      CVPixelBufferGetHeightOfPlane(output, 1) != CVPixelBufferGetHeightOfPlane(source, 1) ||
      CVPixelBufferLockBaseAddress(output, 0)) {
    CVPixelBufferRelease(output);
    return NULL;
  }
  if (depth == 8) pack<uint8_t>(source, output, depth, false);
  else pack<uint16_t>(source, output, depth, depth == 12 && (fullRange || vertical == 2));
  CVPixelBufferUnlockBaseAddress(output, 0);
  return output;
}
