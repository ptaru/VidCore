// Project header, included only from Objective-C++ sources.
#pragma once

#include <algorithm>
extern "C" {
#include <libavutil/hdr_dynamic_metadata.h>
}
#include <objc/objc.h>

/// Window-0 peak and average luminance in cd/m² from HDR10+ metadata, clamped for Dolby
/// Vision 8.1 synthesis: peak 100–10,000, average 0–peak (peak/4 when absent). Peak is
/// MaxSCL, else the highest MaxRGB percentile.
static inline BOOL FFmpegHDR10PlusNits(const AVDynamicHDRPlus *hdrPlus, double *peakNits,
                                       double *averageNits) {
  if (!hdrPlus || hdrPlus->num_windows == 0)
    return NO;
  const auto &window = hdrPlus->params[0];
  double maxScl = 0.0;
  for (int c = 0; c < 3; ++c) {
    if (window.maxscl[c].den > 0)
      maxScl = std::max(maxScl, av_q2d(window.maxscl[c]));
  }
  if (maxScl <= 0.0) {
    for (int p = 0; p < window.num_distribution_maxrgb_percentiles; ++p) {
      const auto &distribution = window.distribution_maxrgb[p];
      if (distribution.percentile.den > 0)
        maxScl = std::max(maxScl, av_q2d(distribution.percentile));
    }
  }
  const double peak = std::clamp(maxScl * 10000.0, 100.0, 10000.0);
  *peakNits = peak;
  *averageNits = window.average_maxrgb.den > 0
      ? std::clamp(av_q2d(window.average_maxrgb) * 10000.0, 0.0, peak)
      : peak * 0.25;
  return YES;
}
