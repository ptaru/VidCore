// Kernels of the picture-processing chain: separable resampling (optionally linear light),
// sharpening, dynamic HDR peak histogram, chroma merge for plane hooks and black-bar maxima.

#include <metal_stdlib>
using namespace metal;

#include "../Video/VideoShaderTypes.h"

constant uint kScaleTransfer [[function_constant(VIDEO_FC_SCALE_TRANSFER)]];
constant bool kScaleLinearIn [[function_constant(VIDEO_FC_SCALE_LINEAR_IN)]];
constant bool kScaleLinearOut [[function_constant(VIDEO_FC_SCALE_LINEAR_OUT)]];

// MARK: - Transfer Functions

constant float pp_m1 = 0.1593017578125;
constant float pp_m2 = 78.84375;
constant float pp_c1 = 0.8359375;
constant float pp_c2 = 18.8515625;
constant float pp_c3 = 18.6875;

constant float pp_hlg_a = 0.17883277;
constant float pp_hlg_b = 0.28466892;
constant float pp_hlg_c = 0.55991073;

/// Signal to relative linear light. PQ maps to [0, 1] over 0 to 10,000 nits.
static float3 signalToLinear(float3 v) {
    v = max(v, 0.0);
    if (kScaleTransfer == VIDEO_TRANSFER_PQ) {
        float3 p = pow(v, 1.0 / pp_m2);
        return pow(max(p - pp_c1, 0.0) / max(pp_c2 - pp_c3 * p, 1e-6), 1.0 / pp_m1);
    }
    if (kScaleTransfer == VIDEO_TRANSFER_HLG) {
        return mix(v * v / 3.0, (exp((v - pp_hlg_c) / pp_hlg_a) + pp_hlg_b) / 12.0, step(0.5, v));
    }
    return pow(v, 2.4);
}

static float3 linearToSignal(float3 v) {
    v = max(v, 0.0);
    if (kScaleTransfer == VIDEO_TRANSFER_PQ) {
        float3 y = pow(v, pp_m1);
        return pow((pp_c1 + pp_c2 * y) / (1.0 + pp_c3 * y), pp_m2);
    }
    if (kScaleTransfer == VIDEO_TRANSFER_HLG) {
        return select(sqrt(3.0 * v), pp_hlg_a * log(max(12.0 * v - pp_hlg_b, 1e-6)) + pp_hlg_c, v > 1.0 / 12.0);
    }
    return pow(v, 1.0 / 2.4);
}

// MARK: - Separable Resampling

/// One axis of a separable resample. `positions[i]` holds output sample i's first tap and
/// the source sample before its centre; `weights` holds `taps` normalized weights per sample.
kernel void resampleAxis(
    texture2d<float, access::read> source [[texture(0)]],
    texture2d<float, access::write> destination [[texture(1)]],
    constant VideoScaleParameters &p [[buffer(0)]],
    constant int2 *positions [[buffer(1)]],
    constant float *weights [[buffer(2)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= destination.get_width() || gid.y >= destination.get_height()) {
        return;
    }
    bool vertical = p.vertical != 0;
    uint index = vertical ? gid.y : gid.x;
    int2 position = positions[index];
    int limit = int(vertical ? source.get_height() : source.get_width()) - 1;
    constant float *w = weights + index * p.taps;

    float3 sum = 0.0;
    for (uint tap = 0; tap < p.taps; tap++) {
        int s = clamp(position.x + int(tap), 0, limit);
        float3 value = source.read(vertical ? uint2(gid.x, s) : uint2(s, gid.y)).rgb;
        if (kScaleLinearIn) {
            value = signalToLinear(value);
        }
        sum += w[tap] * value;
    }
    if (p.antiRinging != 0) {
        int a = clamp(position.y, 0, limit);
        int b = clamp(position.y + 1, 0, limit);
        float3 first = source.read(vertical ? uint2(gid.x, a) : uint2(a, gid.y)).rgb;
        float3 second = source.read(vertical ? uint2(gid.x, b) : uint2(b, gid.y)).rgb;
        if (kScaleLinearIn) {
            first = signalToLinear(first);
            second = signalToLinear(second);
        }
        sum = clamp(sum, min(first, second), max(first, second));
    }
    if (kScaleLinearOut) {
        sum = linearToSignal(sum);
    }
    destination.write(float4(sum, 1.0), gid);
}

// MARK: - Dynamic Peak Detection

/// Histogram of max(R, G, B) of a PQ signal over every `stride`-th pixel each way into
/// `histogram` (VIDEO_PEAK_HISTOGRAM_BINS counters); requires exactly that many threads/group.
kernel void measurePeak(
    texture2d<float, access::read> source [[texture(0)]],
    device atomic_uint *histogram [[buffer(0)]],
    constant uint &stride [[buffer(1)]],
    uint2 gid [[thread_position_in_grid]],
    uint lid [[thread_index_in_threadgroup]]
) {
    threadgroup atomic_uint local[VIDEO_PEAK_HISTOGRAM_BINS];
    atomic_store_explicit(&local[lid], 0, memory_order_relaxed);
    threadgroup_barrier(mem_flags::mem_threadgroup);

    uint2 pixel = gid * stride;
    if (pixel.x < source.get_width() && pixel.y < source.get_height()) {
        float3 value = source.read(pixel).rgb;
        float peak = saturate(max(value.r, max(value.g, value.b)));
        uint bin = min(uint(peak * VIDEO_PEAK_HISTOGRAM_BINS), uint(VIDEO_PEAK_HISTOGRAM_BINS - 1));
        atomic_fetch_add_explicit(&local[bin], 1, memory_order_relaxed);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    uint count = atomic_load_explicit(&local[lid], memory_order_relaxed);
    if (count > 0) {
        atomic_fetch_add_explicit(&histogram[lid], count, memory_order_relaxed);
    }
}

// MARK: - 2D EWA Jinc Upscaling

/// Fast, accurate Bessel function J1(x) / x for 2D EWA Jinc (radius <= 3.2383).
static inline float jinc1(float x) {
    if (x < 1e-4) { return 0.5; }
    if (x < 8.0) {
        float y = x * x;
        float num = x * (72362614232.0 + y * (-7895059235.0 + y * (242396853.1
            + y * (-2972611.439 + y * (15704.48260 + y * (-30.16036606))))));
        float den = 144725228442.0 + y * (2300535178.0 + y * (18583304.74
            + y * (99447.43394 + y * (376.9991397 + y))));
        return (num / den) / x;
    }
    float z = 8.0 / x;
    float y = z * z;
    float xx = x - 2.356194491;
    float p = 1.0 + y * (0.00183105 + y * (-0.00003516396496 + y * (0.000002457520174 - y * 0.000000240337019)));
    float q = 0.04687499995 + y * (-0.0002002690873 + y * (0.000008449199096 + y * (-0.00000088228987 + y * 0.000000105787412)));
    return sqrt(0.636619772 / x) * (cos(xx) * p - z * sin(xx) * q) / x;
}

/// 2D EWA Lanczos (Jinc, radius 3.2383) upscaling with optional 2D anti-ringing.
kernel void scaleJinc(
    texture2d<float> source [[texture(0)]],
    texture2d<float, access::write> output [[texture(1)]],
    constant VideoScaleParameters &p [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint outW = output.get_width();
    uint outH = output.get_height();
    if (gid.x >= outW || gid.y >= outH) { return; }

    int srcW = int(source.get_width());
    int srcH = int(source.get_height());
    float2 srcPos = (float2(gid) + 0.5) * float2(srcW, srcH) / float2(outW, outH) - 0.5;
    int2 base = int2(floor(srcPos));
    float2 frac = srcPos - float2(base);

    constexpr float kRadius = 3.23831548;
    constexpr float kPi = 3.14159265;
    float3 sum = 0.0;
    float weightSum = 0.0;
    float3 lo = float3(1e9);
    float3 hi = float3(-1e9);

    for (int dy = -2; dy <= 3; dy++) {
        int sy = clamp(base.y + dy, 0, srcH - 1);
        float ry = float(dy) - frac.y;
        for (int dx = -2; dx <= 3; dx++) {
            float rx = float(dx) - frac.x;
            float r2 = rx * rx + ry * ry;
            if (r2 >= kRadius * kRadius) { continue; }
            int sx = clamp(base.x + dx, 0, srcW - 1);
            float3 s = source.read(uint2(sx, sy)).rgb;
            if (p.antiRinging != 0u && dx >= 0 && dx <= 1 && dy >= 0 && dy <= 1) {
                lo = min(lo, s);
                hi = max(hi, s);
            }
            float r = sqrt(r2);
            float w = jinc1(kPi * r) * jinc1(kPi * r / kRadius);
            sum += s * w;
            weightSum += w;
        }
    }
    float3 result = weightSum > 1e-6
        ? sum / weightSum
        : source.read(uint2(clamp(base, int2(0), int2(srcW - 1, srcH - 1)))).rgb;
    if (p.antiRinging != 0u) {
        result = clamp(result, lo, hi);
    }
    output.write(float4(result, 1.0), gid);
}

// MARK: - Sharpening

/// AMD FidelityFX contrast-adaptive sharpening on R'G'B': weight falls with local contrast,
/// so edges sharpen without halos and flat areas don't gain noise.
kernel void sharpenCAS(
    texture2d<float> source [[texture(0)]],
    texture2d<float, access::write> output [[texture(1)]],
    constant VideoSharpenParameters &p [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= output.get_width() || gid.y >= output.get_height()) {
        return;
    }
    int2 limit = int2(source.get_width(), source.get_height()) - 1;
    int2 c = int2(gid);
    float3 centre = source.read(gid).rgb;
    float3 north = source.read(uint2(clamp(c - int2(0, 1), int2(0), limit))).rgb;
    float3 south = source.read(uint2(clamp(c + int2(0, 1), int2(0), limit))).rgb;
    float3 west = source.read(uint2(clamp(c - int2(1, 0), int2(0), limit))).rgb;
    float3 east = source.read(uint2(clamp(c + int2(1, 0), int2(0), limit))).rgb;
    float3 lowest = min(centre, min(min(north, south), min(west, east)));
    float3 highest = max(centre, max(max(north, south), max(west, east)));
    float3 amplitude = sqrt(saturate(min(lowest, 1.0 - highest) / max(highest, 1e-4)));
    float3 weight = amplitude * (-1.0 / mix(8.0, 5.0, saturate(p.amount)));
    float3 sharpened = (centre + (north + south + west + east) * weight) / (1.0 + 4.0 * weight);
    output.write(float4(sharpened, 1.0), gid);
}

static inline float3 fetchClamped(texture2d<float> source, int2 coord, int2 limit) {
    return source.read(uint2(clamp(coord, int2(0), limit))).rgb;
}

/// Edge-aware sharpening (AdaptiveSharpen-style): local gradient and neighbourhood bounds
/// sharpen medium-contrast detail while flat areas and hard edges avoid noise and ringing.
kernel void sharpenAdaptive(
    texture2d<float> source [[texture(0)]],
    texture2d<float, access::write> output [[texture(1)]],
    constant VideoSharpenParameters &p [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= output.get_width() || gid.y >= output.get_height()) {
        return;
    }
    int2 limit = int2(source.get_width(), source.get_height()) - 1;
    int2 c = int2(gid);
    const float3 lumaW = float3(0.2627, 0.6780, 0.0593);
    float3 c00 = fetchClamped(source, c + int2(-1, -1), limit);
    float3 c10 = fetchClamped(source, c + int2( 0, -1), limit);
    float3 c20 = fetchClamped(source, c + int2( 1, -1), limit);
    float3 c01 = fetchClamped(source, c + int2(-1,  0), limit);
    float3 c11 = fetchClamped(source, c + int2( 0,  0), limit);
    float3 c21 = fetchClamped(source, c + int2( 1,  0), limit);
    float3 c02 = fetchClamped(source, c + int2(-1,  1), limit);
    float3 c12 = fetchClamped(source, c + int2( 0,  1), limit);
    float3 c22 = fetchClamped(source, c + int2( 1,  1), limit);

    float l00 = dot(c00, lumaW), l10 = dot(c10, lumaW), l20 = dot(c20, lumaW);
    float l01 = dot(c01, lumaW), l11 = dot(c11, lumaW), l21 = dot(c21, lumaW);
    float l02 = dot(c02, lumaW), l12 = dot(c12, lumaW), l22 = dot(c22, lumaW);

    // Sobel edge strength and local unsharp mask on luma.
    float gx = (l20 + 2.0 * l21 + l22) - (l00 + 2.0 * l01 + l02);
    float gy = (l02 + 2.0 * l12 + l22) - (l00 + 2.0 * l10 + l20);
    float edge = sqrt(gx * gx + gy * gy);

    float blur = (l10 + l01 + l21 + l12) * 0.15 + (l00 + l20 + l02 + l22) * 0.05 + l11 * 0.2;
    float diff = l11 - blur;

    // Suppress flat-area noise (small edge) and hard-edge halos (very large edge).
    float edgeWeight = smoothstep(0.015, 0.12, edge) * (1.0 - smoothstep(0.35, 0.85, edge));
    float strength = saturate(p.amount) * 1.6 * edgeWeight;

    float lMin = min(l11, min(min(l10, l12), min(l01, l21)));
    float lMax = max(l11, max(max(l10, l12), max(l01, l21)));
    // Soft overshoot/undershoot clamp to prevent ringing.
    float maxDelta = max(lMax - l11, 0.0) * 0.5 + 0.005;
    float minDelta = max(l11 - lMin, 0.0) * 0.5 + 0.005;
    float delta = clamp(diff * strength, -minDelta, maxDelta);

    output.write(float4(saturate(c11 + delta), 1.0), gid);
}

/// Samples a 16×16 luma grid and writes its mean to `meanOut[0]` for fade detection.
kernel void measureLumaMean(
    texture2d<float> luma [[texture(0)]],
    device float *meanOut [[buffer(0)]],
    uint tid [[thread_position_in_grid]]
) {
    if (tid != 0u) { return; }
    uint w = luma.get_width();
    uint h = luma.get_height();
    if (w == 0u || h == 0u) { meanOut[0] = 0.0; return; }
    float sum = 0.0;
    for (uint gy = 0u; gy < 16u; gy++) {
        uint y = min((gy * h + h / 2u) / 16u, h - 1u);
        for (uint gx = 0u; gx < 16u; gx++) {
            uint x = min((gx * w + w / 2u) / 16u, w - 1u);
            sum += luma.read(uint2(x, y)).r;
        }
    }
    meanOut[0] = sum / 256.0;
}

// MARK: - Black Bars

/// Lit fraction along each row (first `height` threads) and column (rest), sampling every
/// `stride`-th pixel, for black-bar detection.
kernel void measureBars(
    texture2d<float> luma [[texture(0)]],
    device float *maxima [[buffer(0)]],
    constant VideoBarParameters &p [[buffer(1)]],
    uint index [[thread_position_in_grid]]
) {
    uint width = luma.get_width();
    uint height = luma.get_height();
    if (index >= width + height) {
        return;
    }
    uint lit = 0;
    uint samples = 0;
    if (index < height) {
        for (uint x = 0; x < width; x += p.stride) {
            lit += luma.read(uint2(x, index)).r > p.threshold ? 1u : 0u;
            samples += 1u;
        }
    } else {
        uint x = index - height;
        for (uint y = 0; y < height; y += p.stride) {
            lit += luma.read(uint2(x, y)).r > p.threshold ? 1u : 0u;
            samples += 1u;
        }
    }
    maxima[index] = samples > 0 ? float(lit) / float(samples) : 0.0;
}

// MARK: - Plane Hooks

/// Interleaves separate Cb and Cr planes, so chroma hooks see one two-channel texture.
/// `scale` brings low-aligned high-depth samples to the MSB-aligned range hooks expect.
kernel void mergeChroma(
    texture2d<float> cb [[texture(0)]],
    texture2d<float> cr [[texture(1)]],
    texture2d<float, access::write> output [[texture(2)]],
    constant float &scale [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= output.get_width() || gid.y >= output.get_height()) {
        return;
    }
    output.write(float4(cb.read(gid).r * scale, cr.read(gid).r * scale, 0.0, 1.0), gid);
}

/// Scales a low-aligned high-depth luma plane to the MSB-aligned range hooks expect.
kernel void scalePlane(
    texture2d<float> input [[texture(0)]],
    texture2d<float, access::write> output [[texture(1)]],
    constant float &scale [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= output.get_width() || gid.y >= output.get_height()) {
        return;
    }
    output.write(float4(input.read(gid).r * scale, 0.0, 0.0, 1.0), gid);
}

// MARK: - Translucent Watermark Removal

/// Pass 1: Inverts a static alpha-blended watermark into an ROI-sized scratch texture.
/// `matte` holds (alpha, edgeRibbon, shapeM, 0) at ROI resolution.
kernel void removeWatermark(
    texture2d<float, access::read> picture [[texture(0)]],
    texture2d<float, access::sample> matte [[texture(1)]],
    texture2d<float, access::write> scratch [[texture(2)]],
    constant VideoDelogoParameters &p [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= p.size.x || gid.y >= p.size.y) {
        return;
    }
    uint2 pos = p.origin + gid;
    if (pos.x >= picture.get_width() || pos.y >= picture.get_height()) {
        return;
    }
    constexpr sampler matteSampler(coord::normalized, filter::linear, address::clamp_to_edge);
    float2 uv = (float2(gid) + 0.5) / float2(p.size);
    float4 pixel = picture.read(pos);
    float alpha = matte.sample(matteSampler, uv).r;

    float3 rgb = max(pixel.rgb, 0.0);
    if (alpha > 1e-4) {
        float gamma = p.colorAndGamma.w;
        float3 color = p.colorAndGamma.xyz;
        if (abs(gamma - 1.0) > 1e-3) {
            rgb = pow(rgb, gamma);
        }
        rgb = (rgb - alpha * color) / max(1.0 - alpha, 0.15);
        rgb = max(rgb, 0.0);
        if (abs(gamma - 1.0) > 1e-3) {
            rgb = pow(rgb, 1.0 / gamma);
        }
    }
    scratch.write(float4(rgb, pixel.a), gid);
}

/// Pass 2: Applies a 5x5 outline-only bilateral cleanup on the 1–2 px stroke ribbon,
/// writing the refined ROI back into `picture`.
kernel void refineWatermark(
    texture2d<float, access::read> scratch [[texture(0)]],
    texture2d<float, access::sample> matte [[texture(1)]],
    texture2d<float, access::write> picture [[texture(2)]],
    constant VideoDelogoParameters &p [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= p.size.x || gid.y >= p.size.y) {
        return;
    }
    uint2 pos = p.origin + gid;
    if (pos.x >= picture.get_width() || pos.y >= picture.get_height()) {
        return;
    }
    constexpr sampler matteSampler(coord::normalized, filter::linear, address::clamp_to_edge);
    float2 invSize = 1.0 / float2(p.size);
    float4 m = matte.sample(matteSampler, (float2(gid) + 0.5) * invSize);
    float alpha = m.r;
    float edgeRibbon = m.g;
    if (alpha <= 1e-4 && edgeRibbon <= 0.02) {
        return;
    }

    float4 centerPx = scratch.read(gid);
    float3 center = centerPx.rgb;

    if (edgeRibbon > 0.02) {
        float3 sum = float3(0.0);
        float wSum = 0.0;
        const float invTwoSigmaCol2 = 1.0 / (2.0 * 0.10 * 0.10);
        const float invTwoSigmaSpa2 = 1.0 / (2.0 * 1.5 * 1.5);
        int maxX = int(p.size.x) - 1;
        int maxY = int(p.size.y) - 1;
        for (int dy = -2; dy <= 2; dy++) {
            int sy = clamp(int(gid.y) + dy, 0, maxY);
            for (int dx = -2; dx <= 2; dx++) {
                int sx = clamp(int(gid.x) + dx, 0, maxX);
                float4 nm = matte.sample(matteSampler, (float2(sx, sy) + 0.5) * invSize);
                float3 nrgb = scratch.read(uint2(sx, sy)).rgb;
                float3 diff = nrgb - center;
                float wCol = exp(-dot(diff, diff) * invTwoSigmaCol2);
                float wSpa = exp(-float(dx * dx + dy * dy) * invTwoSigmaSpa2);
                float wNonEdge = max(1.0 - nm.g, 0.02);
                float w = wCol * wSpa * wNonEdge;
                sum += nrgb * w;
                wSum += w;
            }
        }
        float3 cleaned = sum / max(wSum, 1e-6);
        center = mix(center, cleaned, edgeRibbon);
    }

    picture.write(float4(center, centerPx.a), pos);
}
