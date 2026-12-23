#pragma once
#import <CoreVideo/CoreVideo.h>

struct AVFrame;

/// Single source of truth for FFmpeg storage, CV registration and Metal sampling; subsampling divides luma.
struct SoftwarePlanarFormat {
  int avFormat;
  int depth, horizontal, vertical;
  OSType video, full;
  OSType standardVideo, standardFull;

  static const SoftwarePlanarFormat *forFrame(int format);
  static const SoftwarePlanarFormat *forPrivateType(OSType type);
  OSType registeredType(bool fullRange) const;
  CVPixelBufferRef copyStandard(CVPixelBufferRef source, bool fullRange) const CF_RETURNS_RETAINED;
};
