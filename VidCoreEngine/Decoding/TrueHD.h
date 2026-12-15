#pragma once
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct VCTrueHD VCTrueHD;
// 12 or 16 channels in Core Audio Atmos order. One owner per timeline.
VCTrueHD *vc_dts_create(uint32_t channels);
VCTrueHD *vc_thd_create(uint32_t channels);
// One access unit, or NULL to drain. Output holds capacity * channels floats.
// Returns frames written (possibly zero) or a negative value for bed fallback.
int32_t vc_thd_render(VCTrueHD *session, const uint8_t *bytes, size_t length,
                      float *output, size_t capacity);
void vc_thd_normalise_dialogue(VCTrueHD *session);
size_t vc_thd_recovery_events(const VCTrueHD *session);
size_t vc_thd_longest_loss(const VCTrueHD *session);
size_t vc_thd_concealed(const VCTrueHD *session);
// Session maxima, metered energy since last read, and current metadata.
typedef struct {
    double peak, reduction, energy, heightEnergy;
    size_t activeObjects, objects;
} VCSpatialMetrics;
VCSpatialMetrics vc_thd_metrics(VCTrueHD *session);
void vc_thd_destroy(VCTrueHD *session);

#ifdef __cplusplus
}
#endif
