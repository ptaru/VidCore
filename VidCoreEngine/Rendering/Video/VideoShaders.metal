// GPU YCbCr to RGB conversion, native PQ/HLG output, BT.2390 tone mapping and Dolby Vision
// Profile 5 reshaping; one fragment function specialised per layout, signal and output.

#include <metal_stdlib>
using namespace metal;

#include "VideoShaderTypes.h"

// MARK: - Specialization

constant uint kPlaneLayout [[function_constant(VIDEO_FC_PLANE_LAYOUT)]];
constant uint kSignal [[function_constant(VIDEO_FC_SIGNAL)]];
constant uint kOutputMode [[function_constant(VIDEO_FC_OUTPUT_MODE)]];
constant bool kIsDoVi = kSignal == VIDEO_SIGNAL_DOVI;
constant uint kChromaFilter [[function_constant(VIDEO_FC_CHROMA_FILTER)]];
constant bool kDeband [[function_constant(VIDEO_FC_DEBAND)]];
constant uint kDither [[function_constant(VIDEO_FC_DITHER)]];
constant bool kBlueNoise = (kDither == VIDEO_DITHER_BLUE_NOISE);
constant bool kDeblock [[function_constant(VIDEO_FC_DEBLOCK)]];
constant bool kLUT [[function_constant(VIDEO_FC_LUT)]];
constant bool kConstantLuminance [[function_constant(VIDEO_FC_CONSTANT_LUMINANCE)]];

// MARK: - Vertex Stage

struct VertexOut {
    float4 position [[position]];
    float2 texCoord;
};

// Full-viewport quad (triangle strip). The viewport carries the aspect-fit rect.
constant float2 quadPositions[4] = {float2(-1, -1), float2(1, -1), float2(-1, 1), float2(1, 1)};
constant float2 quadTexCoords[4] = {float2(0, 1), float2(1, 1), float2(0, 0), float2(1, 0)};

vertex VertexOut videoVertex(uint vertexID [[vertex_id]],
                            constant VideoVertexUniforms &uniforms [[buffer(0)]]) {
    VertexOut out;
    float2 position = quadPositions[vertexID];
    float2 transformed = float2(dot(uniforms.transform.xy, position),
                               dot(uniforms.transform.zw, position));
    out.position = float4(transformed + uniforms.offset, 0, 1);
    out.texCoord = uniforms.sourceRect.xy + quadTexCoords[vertexID] * uniforms.sourceRect.zw;
    return out;
}

// MARK: - Transfer Functions

constant float pq_m1 = 0.1593017578125;
constant float pq_m2 = 78.84375;
constant float pq_c1 = 0.8359375;
constant float pq_c2 = 18.8515625;
constant float pq_c3 = 18.6875;

/// PQ EOTF: signal [0, 1] to absolute luminance in nits.
static float3 pqToLinear(float3 pq) {
    float3 p = pow(max(pq, 0.0), 1.0 / pq_m2);
    float3 num = max(p - pq_c1, 0.0);
    float3 den = pq_c2 - pq_c3 * p;
    return pow(num / max(den, 1e-6), 1.0 / pq_m1) * 10000.0;
}

/// PQ inverse EOTF: absolute luminance in nits to signal [0, 1].
static float3 linearToPQ(float3 nits) {
    float3 y = pow(max(nits, 0.0) / 10000.0, pq_m1);
    return pow((pq_c1 + pq_c2 * y) / (1.0 + pq_c3 * y), pq_m2);
}

constant float hlg_a = 0.17883277;
constant float hlg_b = 0.28466892;
constant float hlg_c = 0.55991073;

/// HLG inverse OETF: signal [0, 1] to scene-linear [0, 1].
static float3 hlgInverseOETF(float3 hlg) {
    return mix(hlg * hlg / 3.0, (exp((hlg - hlg_c) / hlg_a) + hlg_b) / 12.0, step(0.5, hlg));
}

/// BT.2100 HLG OOTF for a display with the given peak (Table 5 system gamma).
static float3 hlgOOTF(float3 sceneLinear, float displayPeakNits) {
    float gamma = 1.2 + 0.42 * log10(displayPeakNits / 1000.0);
    float ys = dot(float3(0.2627, 0.6780, 0.0593), sceneLinear);
    return displayPeakNits * pow(max(ys, 1e-6), gamma - 1.0) * sceneLinear;
}

/// Inverse BT.709 OETF, matching how SDR layers are color managed.
static float3 bt709InverseOETF(float3 v) {
    return select(pow((v + 0.099) / 1.099, 1.0 / 0.45), v / 4.5, v < 0.081);
}

// Continuous BT.709-family curve used by H.273 transfer codes 1, 6, 14 and 15.
constant float bt2020Beta = 0.018053968510807;
constant float bt2020Alpha = 1.0 + 5.5 * bt2020Beta;

static float3 bt2020InverseOETF(float3 v) {
    return select(pow(max((v + (bt2020Alpha - 1.0)) / bt2020Alpha, 0.0), 1.0 / 0.45),
                  v / 4.5, v < 4.5 * bt2020Beta);
}

static float3 constantLuminanceEncode(float3 linear) {
    if (kSignal == VIDEO_SIGNAL_PQ) {
        return linearToPQ(clamp(linear, 0.0, 1.0) * 10000.0);
    }
    if (kSignal == VIDEO_SIGNAL_HLG) {
        return select(sqrt(3.0 * max(linear, 0.0)),
                      hlg_a * log(max(12.0 * linear - hlg_b, 1e-6)) + hlg_c, linear > 1.0 / 12.0);
    }
    return select(bt2020Alpha * pow(max(linear, 0.0), 0.45) - (bt2020Alpha - 1.0),
                  4.5 * linear, linear < bt2020Beta);
}

// H.273 equations 66–75: recover R' and B' using sign-dependent chroma gains, solve for
// green in linear light, then re-encode it.
static float3 decodeConstantLuminance(float3 ycc) {
    constexpr float kr = 0.2627;
    constexpr float kb = 0.0593;
    constexpr float kg = 1.0 - kr - kb;
    const float3 limits = constantLuminanceEncode(float3(1.0 - kb, kb, 1.0 - kr));
    const float pr = 1.0 - constantLuminanceEncode(float3(kr)).x;
    float b = ycc.x + 2.0 * ycc.y * (ycc.y <= 0.0 ? limits.x : 1.0 - limits.y);
    float r = ycc.x + 2.0 * ycc.z * (ycc.z <= 0.0 ? limits.z : pr);
    float3 encoded = float3(r, ycc.x, b);
    float3 linear;
    if (kSignal == VIDEO_SIGNAL_PQ) {
        linear = pqToLinear(saturate(encoded)) / 10000.0;
    } else if (kSignal == VIDEO_SIGNAL_HLG) {
        linear = hlgInverseOETF(max(encoded, 0.0));
    } else {
        linear = bt2020InverseOETF(encoded);
    }
    float g = (linear.y - kr * linear.x - kb * linear.z) / kg;
    return float3(r, constantLuminanceEncode(float3(g)).x, b);
}

static float3 decodeVideoSample(float3 sample, float3x3 conversion, float3 offset) {
    float3 expanded = conversion * sample + offset;
    return kConstantLuminance ? decodeConstantLuminance(expanded) : expanded;
}

// MARK: - Tone Mapping

/// ITU-R BT.2390 EETF on the largest PQ component (hue preserving).
/// Returns absolute luminance in nits.
static float3 toneMapBT2390(float3 pq, float inputPeakNits, float outputPeakNits) {
    if (outputPeakNits >= inputPeakNits) {
        return pqToLinear(pq);
    }
    float maxSignal = max(pq.r, max(pq.g, pq.b));
    if (maxSignal < 1e-6) {
        return float3(0.0);
    }
    float sourcePeak = linearToPQ(float3(inputPeakNits)).r;
    float targetPeak = linearToPQ(float3(outputPeakNits)).r;

    // Normalize to the source range. Signal above the stated peak maps to the target peak.
    float x = min(maxSignal / sourcePeak, 1.0);
    float maxLum = targetPeak / sourcePeak;
    float kneeStart = 1.5 * maxLum - 0.5;
    if (kneeStart < 1.0 && x > kneeStart) {
        // Hermite spline from the knee to the target peak.
        float t = (x - kneeStart) / (1.0 - kneeStart);
        float t2 = t * t;
        float t3 = t2 * t;
        x = (2.0 * t3 - 3.0 * t2 + 1.0) * kneeStart
            + (t3 - 2.0 * t2 + t) * (1.0 - kneeStart)
            + (-2.0 * t3 + 3.0 * t2) * maxLum;
    }
    float ratio = x * sourcePeak / maxSignal;
    return pqToLinear(clamp(pq * ratio, 0.0, 1.0));
}

/// Brings out-of-gamut linear Display P3 colours (negative component) to the gamut edge by
/// desaturating toward luminance, preserving hue and brightness where clipping would shift both.
static float3 compressGamut(float3 linearP3) {
    float luminance = dot(linearP3, float3(0.2289746, 0.6917385, 0.0792869));
    float lowest = min(linearP3.r, min(linearP3.g, linearP3.b));
    if (lowest >= 0.0 || luminance <= 0.0) {
        return max(linearP3, 0.0);
    }
    float scale = luminance / (luminance - lowest);
    return max(luminance + (linearP3 - luminance) * scale, 0.0);
}

static float3 processPQ(float3 rgbPQ, constant VideoUniforms &uniforms) {
    float3 nits = toneMapBT2390(max(rgbPQ, 0.0), uniforms.inputPeakNits, uniforms.outputPeakNits);
    if (uniforms.inputPeakNits > uniforms.outputPeakNits && uniforms.outputPeakNits > 0.0) {
        float lum = dot(nits, float3(0.2627, 0.6780, 0.0593));
        float normLum = saturate(lum / uniforms.outputPeakNits);
        if (uniforms.hdrContrastRecovery > 0.0 && lum > 1e-4) {
            // Gentle midtone/highlight contrast recovery curve when compressing high-nit HDR.
            float sCurve = normLum * normLum * (3.0 - 2.0 * normLum);
            float recovered = mix(normLum, sCurve, saturate(uniforms.hdrContrastRecovery) * 0.45);
            nits *= (recovered * uniforms.outputPeakNits) / lum;
            lum = recovered * uniforms.outputPeakNits;
            normLum = recovered;
        }
        if (uniforms.hdrHighlightDesaturation > 0.0) {
            float rolloff = smoothstep(0.65, 1.0, normLum) * saturate(uniforms.hdrHighlightDesaturation) * 0.65;
            nits = mix(nits, float3(lum), rolloff);
        }
    }
    float3 displayP3 = uniforms.toDisplayP3 * nits;
    if (uniforms.gamutCompression != 0) {
        displayP3 = compressGamut(displayP3);
    }
    if (kOutputMode == VIDEO_OUTPUT_EXTENDED_LINEAR) {
        // Extended linear Display P3, where 1.0 is SDR reference white (100 nits).
        return displayP3 / 100.0;
    }
    return pow(saturate(displayP3 / 100.0), 1.0 / 2.2);
}

/// Renders HLG to its reference peak (stable system gamma), then tone maps it as PQ.
static float3 processHLG(float3 rgbHLG, constant VideoUniforms &uniforms) {
    float3 reference = hlgOOTF(hlgInverseOETF(max(rgbHLG, 0.0)), uniforms.inputPeakNits);
    return processPQ(linearToPQ(reference), uniforms);
}

// MARK: - Dolby Vision Profile 5

/// Polynomial piece: c2 * s^2 + c1 * s + c0.
static float doviReshapePoly(float s, float4 coeffs) {
    return (coeffs.z * s + coeffs.y) * s + coeffs.x;
}

/// Multivariate multiple regression piece (order 1 to 3) over all three channels.
static float doviReshapeMMR(float3 sig, float4 coeffs, constant float4 *mmr) {
    int index = int(coeffs.y);
    int order = int(coeffs.w);

    float4 cross;
    cross.xyz = sig.xxy * sig.yzz;  // I*P, I*T, P*T
    cross.w = cross.x * sig.z;      // I*P*T

    float s = coeffs.x;
    s += dot(mmr[index + 0].xyz, sig);
    s += dot(mmr[index + 1], cross);
    if (order >= 2) {
        float3 sig2 = sig * sig;
        float4 cross2 = cross * cross;
        s += dot(mmr[index + 2].xyz, sig2);
        s += dot(mmr[index + 3], cross2);
        if (order >= 3) {
            s += dot(mmr[index + 4].xyz, sig2 * sig);
            s += dot(mmr[index + 5], cross2 * cross);
        }
    }
    return s;
}

static float4 doviSelectCoeffs(float s, constant DoViReshapeComponent &comp) {
    float4 result = comp.coeffs[max(int(comp.numPivots) - 2, 0)];
    for (int i = int(comp.numPivots) - 3; i >= 0; i--) {
        result = mix(result, comp.coeffs[i], float4(s < comp.pivots[i + 1]));
    }
    return result;
}

static float doviClampInput(float s, constant DoViReshapeComponent &comp) {
    if (comp.numPivots < 2) {
        return s;
    }
    return clamp(s, comp.pivots[0], comp.pivots[comp.numPivots - 1]);
}

static float doviReshape(float3 sig, int channel, constant DoViReshapeComponent &comp) {
    if (comp.numPivots < 2) {
        return sig[channel];
    }
    float s = sig[channel];
    float4 coeffs = doviSelectCoeffs(s, comp);
    s = coeffs.w == 0.0 ? doviReshapePoly(s, coeffs) : doviReshapeMMR(sig, coeffs, comp.mmr);
    return saturate(s);
}

/// Reshapes full-range base-layer IPT and centres it for the nonlinear matrix.
static float3 doviReshapeIPT(
    float3 ipt, constant DoViColorParams &params, constant DoViReshapeComponent *components
) {
    // Clamp raw inputs to the pivot range and reshape before any matrix.
    float3 clamped = float3(
        doviClampInput(ipt.x, components[0]),
        doviClampInput(ipt.y, components[1]),
        doviClampInput(ipt.z, components[2]));
    float3 reshaped = float3(
        doviReshape(clamped, 0, components[0]),
        doviReshape(clamped, 1, components[1]),
        doviReshape(clamped, 2, components[2]));
    return reshaped - params.nonlinearOffset.xyz;
}

/// Centred IPT to PQ-encoded BT.2020 RGB.
static float3 doviToPQ(float3 iptCentered, constant DoViColorParams &params) {
    float3 lmsPQ = params.nonlinearMatrix * iptCentered;
    float3 rgbLinear = params.lms2rgbMatrix * pqToLinear(lmsPQ);
    return linearToPQ(rgbLinear);
}

// MARK: - Fragment Stage

static float3 fetchPlanes(
    float2 uv, sampler s, texture2d<float> plane0, texture2d<float> plane1, texture2d<float> plane2,
    float2 chromaOffset
) {
    float4 first = plane0.sample(s, uv);
    if (kPlaneLayout == VIDEO_LAYOUT_TRIPLANAR) {
        return float3(first.r, plane1.sample(s, uv + chromaOffset).r, plane2.sample(s, uv + chromaOffset).r);
    }
    if (kPlaneLayout == VIDEO_LAYOUT_BIPLANAR) {
        return float3(first.r, plane1.sample(s, uv + chromaOffset).rg);
    }
    // Packed RGB, or the processing chain's R'G'B' signal.
    return first.rgb;
}

// MARK: - Dithering

constant float bayer8[64] = {
     0, 32,  8, 40,  2, 34, 10, 42, 48, 16, 56, 24, 50, 18, 58, 26,
    12, 44,  4, 36, 14, 46,  6, 38, 60, 28, 52, 20, 62, 30, 54, 22,
     3, 35, 11, 43,  1, 33,  9, 41, 51, 19, 59, 27, 49, 17, 57, 25,
    15, 47,  7, 39, 13, 45,  5, 37, 63, 31, 55, 23, 61, 29, 53, 21
};

/// Adds a threshold in (-0.5, 0.5) code values so quantizing to `levels` dithers.
static float3 ditherOutput(
    float3 color, float2 pixel, float levels, uint frame, texture2d<float> blueNoise
) {
    if (kDither == VIDEO_DITHER_OFF || levels <= 0.0) {
        return color;
    }
    float threshold;
    if (kDither == VIDEO_DITHER_ORDERED) {
        uint2 p = uint2(pixel) & 7;
        threshold = (bayer8[p.y * 8 + p.x] + 0.5) / 64.0;
    } else if (kDither == VIDEO_DITHER_BLUE_NOISE) {
        uint2 shift = uint2(frame * 17u, frame * 37u);
        threshold = blueNoise.read((uint2(pixel) + shift) & 63u).r;
    } else {
        // Interleaved gradient noise (Jimenez), moved by a golden-ratio step each frame.
        float2 shifted = pixel + 5.588238 * float(frame & 63);
        threshold = fract(52.9829189 * fract(dot(shifted, float2(0.06711056, 0.00583715))));
    }
    return color + (threshold - 0.5) / levels;
}

// Common signal-domain processing for final rendering and native pixel preparation.
static float3 applyPictureControls(float3 color, float4 picture, float3 weights, bool linearOutput = false) {
    if (all(picture == float4(0.0, 1.0, 1.0, 1.0))) {
        return color;
    }
    float pivot = linearOutput ? 0.18 : 0.5;
    color = (color - pivot) * picture.y + pivot + picture.x;
    float gray = dot(color, weights);
    color = mix(float3(gray), color, picture.z);
    float3 adjusted = pow(saturate(color), 1.0 / picture.w);
    // The packed Core Image path can already be in linear EDR output.
    return linearOutput ? adjusted + max(color - 1.0, 0.0) : adjusted;
}

static float3 adjustPicture(float3 color, float4 picture, bool linearOutput = false) {
    float3 weights = kSignal == VIDEO_SIGNAL_SDR
        ? float3(0.2126, 0.7152, 0.0722) : float3(0.2627, 0.6780, 0.0593);
    return applyPictureControls(color, picture, weights, linearOutput);
}

/// Looks up a signal in a 3D LUT whose texel centres span [0, 1].
static float3 lookupLUT(float3 color, texture3d<float> lut, float size) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float3 coordinate = saturate(color) * ((size - 1.0) / size) + 0.5 / size;
    return lut.sample(s, coordinate).rgb;
}

/// Dithers an encoded output color; extended-linear float output is not quantized.
static float4 finishOutput(
    float3 color, float2 pixel, constant VideoUniforms &uniforms, texture2d<float> blueNoise
) {
    if (kOutputMode == VIDEO_OUTPUT_EXTENDED_LINEAR) {
        return float4(color, 1.0);
    }
    return float4(ditherOutput(color, pixel, uniforms.ditherLevels, uniforms.frameIndex, blueNoise), 1.0);
}

fragment float4 videoFragment(
    VertexOut in [[stage_in]],
    texture2d<float> plane0 [[texture(0)]],
    texture2d<float> plane1 [[texture(1)]],
    texture2d<float> plane2 [[texture(2)]],
    constant VideoUniforms &uniforms [[buffer(0)]],
    constant DoViColorParams &doviParams [[buffer(1), function_constant(kIsDoVi)]],
    constant DoViReshapeComponent *doviComponents [[buffer(2), function_constant(kIsDoVi)]],
    texture3d<float> lut [[texture(3), function_constant(kLUT)]],
    texture2d<float> blueNoise [[texture(4), function_constant(kBlueNoise)]]
) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float2 uv = in.texCoord;
    float2 du = dfdx(uv);
    float2 dv = dfdy(uv);
    if (uv.x < uniforms.activeArea.x || uv.x >= uniforms.activeArea.z
        || uv.y < uniforms.activeArea.y || uv.y >= uniforms.activeArea.w) {
        return float4(0.0, 0.0, 0.0, 1.0);
    }
    float2 footprint = max(abs(du), abs(dv)) * float2(plane0.get_width(), plane0.get_height());

    float3 sample;
    // Normalized texture-coordinate derivatives can round above one at 1:1.
    if (max(footprint.x, footprint.y) > 1.001) {
        // Downscaling: average four bilinear taps across the pixel footprint.
        float2 ox = du * 0.25;
        float2 oy = dv * 0.25;
        sample = 0.25 * (fetchPlanes(uv - ox - oy, s, plane0, plane1, plane2, uniforms.chromaOffset)
                         + fetchPlanes(uv + ox - oy, s, plane0, plane1, plane2, uniforms.chromaOffset)
                         + fetchPlanes(uv - ox + oy, s, plane0, plane1, plane2, uniforms.chromaOffset)
                         + fetchPlanes(uv + ox + oy, s, plane0, plane1, plane2, uniforms.chromaOffset));
    } else {
        sample = fetchPlanes(uv, s, plane0, plane1, plane2, uniforms.chromaOffset);
    }

    if (kPlaneLayout == VIDEO_LAYOUT_PACKED) {
        return finishOutput(adjustPicture(
            sample, uniforms.picture, kOutputMode == VIDEO_OUTPUT_EXTENDED_LINEAR), in.position.xy, uniforms, blueNoise);
    }

    // The processing chain's texture is already R'G'B' (PQ for Dolby Vision).
    float3 signal = kPlaneLayout == VIDEO_LAYOUT_RGB
        ? sample : decodeVideoSample(sample, uniforms.yuvToRgb, uniforms.yuvOffset);

    if (kIsDoVi) {
        float3 pq = adjustPicture(
            doviToPQ(doviReshapeIPT(signal, doviParams, doviComponents), doviParams), uniforms.picture
        );
        if (kLUT) {
            pq = lookupLUT(pq, lut, uniforms.lutSize);
        }
        if (kOutputMode == VIDEO_OUTPUT_PQ) {
            return finishOutput(saturate(pq), in.position.xy, uniforms, blueNoise);
        }
        return finishOutput(processPQ(pq, uniforms), in.position.xy, uniforms, blueNoise);
    }
    signal = adjustPicture(signal, uniforms.picture);
    if (kLUT && kSignal != VIDEO_SIGNAL_HLG) {
        signal = lookupLUT(signal, lut, uniforms.lutSize);
    }
    if (kSignal == VIDEO_SIGNAL_PQ) {
        if (kOutputMode == VIDEO_OUTPUT_PQ) {
            return finishOutput(saturate(signal), in.position.xy, uniforms, blueNoise);
        }
        return finishOutput(processPQ(signal, uniforms), in.position.xy, uniforms, blueNoise);
    }
    if (kSignal == VIDEO_SIGNAL_HLG) {
        if (kOutputMode == VIDEO_OUTPUT_HLG) {
            return finishOutput(saturate(signal), in.position.xy, uniforms, blueNoise);
        }
        if (kOutputMode == VIDEO_OUTPUT_PQ) {
            float3 reference = hlgOOTF(hlgInverseOETF(max(signal, 0.0)), uniforms.inputPeakNits);
            return finishOutput(saturate(linearToPQ(reference)), in.position.xy, uniforms, blueNoise);
        }
        return finishOutput(processHLG(signal, uniforms), in.position.xy, uniforms, blueNoise);
    }

    // Clamp out-of-gamut and sub-black/super-white Y'CbCr excursions to [0, 1]: they are
    // NaN hazards for export's pow(rgb, transferExponent) and would put Y outside video
    // range. Cost is negligible (at most 4 code values at ProRes 422 HQ, 0.01 VMAF at
    // delivery bitrates); Dolby Vision at source size skips this draw so its highlights stay intact.
    float3 rgb = saturate(signal);
    if (kOutputMode == VIDEO_OUTPUT_EXTENDED_LINEAR) {
        float3 linear = kConstantLuminance ? bt2020InverseOETF(rgb) : bt709InverseOETF(rgb);
        return finishOutput(uniforms.toDisplayP3 * linear, in.position.xy, uniforms, blueNoise);
    }
    if (kOutputMode == VIDEO_OUTPUT_PQ) {
        float3 linear = kConstantLuminance ? bt2020InverseOETF(rgb) : bt709InverseOETF(rgb);
        return finishOutput(linearToPQ(linear * 100.0), in.position.xy, uniforms, blueNoise);
    }
    // SDR layers are tagged with the content's colour space and colour managed by the system.
    return finishOutput(rgb, in.position.xy, uniforms, blueNoise);
}

/// Serpentine Sierra Lite error diffusion in 16-row horizontal strips.
/// Each thread owns its strip exclusively so in-place read/write is race-free.
kernel void errorDiffuseSierraLite(
    texture2d<float, access::read_write> tex [[texture(0)]],
    constant float &levels [[buffer(0)]],
    constant uint &frameIndex [[buffer(1)]],
    uint strip [[thread_position_in_grid]]
) {
    uint w = tex.get_width();
    uint h = tex.get_height();
    uint yStart = strip * 16u;
    if (yStart >= h || w == 0u || levels <= 0.0) { return; }
    uint yEnd = min(yStart + 16u, h);
    float invLevels = 1.0 / levels;

    for (uint y = yStart; y < yEnd; y++) {
        bool reverse = ((y + frameIndex) & 1u) != 0u;
        int dir = reverse ? -1 : 1;
        int xStart = reverse ? int(w) - 1 : 0;
        int xEnd = reverse ? -1 : int(w);
        float3 carry = 0.0;

        for (int x = xStart; x != xEnd; x += dir) {
            uint2 pos = uint2(uint(x), y);
            float4 px = tex.read(pos);
            float3 val = px.rgb + carry;
            float3 quantized = round(saturate(val) * levels) * invLevels;
            float3 err = val - quantized;
            tex.write(float4(quantized, px.a), pos);

            // Sierra Lite: 1/2 to next pixel in scan direction, 1/4 down-back, 1/4 down.
            carry = err * 0.5;
            if (y + 1u < yEnd) {
                uint2 down = uint2(uint(x), y + 1u);
                float4 dPx = tex.read(down);
                tex.write(float4(dPx.rgb + err * 0.25, dPx.a), down);
                int bx = x - dir;
                if (bx >= 0 && bx < int(w)) {
                    uint2 downBack = uint2(uint(bx), y + 1u);
                    float4 dbPx = tex.read(downBack);
                    tex.write(float4(dbPx.rgb + err * 0.25, dbPx.a), downBack);
                }
            }
        }
    }
}

vertex VertexOut copyVertex(uint vertexID [[vertex_id]]) {
    constexpr float2 positions[4] = {
        {-1.0, -1.0}, {1.0, -1.0}, {-1.0, 1.0}, {1.0, 1.0}
    };
    constexpr float2 coords[4] = {
        {0.0, 1.0}, {1.0, 1.0}, {0.0, 0.0}, {1.0, 0.0}
    };
    VertexOut out;
    out.position = float4(positions[vertexID], 0.0, 1.0);
    out.texCoord = coords[vertexID];
    return out;
}

fragment float4 copyFragment(
    VertexOut in [[stage_in]],
    texture2d<float> src [[texture(0)]]
) {
    uint2 p = uint2(in.position.xy);
    return src.read(min(p, uint2(src.get_width() - 1u, src.get_height() - 1u)));
}


static bool inActiveArea(uint2 pixel, uint4 activeArea) {
    return pixel.x >= activeArea.x && pixel.x < activeArea.z
        && pixel.y >= activeArea.y && pixel.y < activeArea.w;
}

static bool chromaInActiveArea(uint2 pos, uint4 activeArea) {
    uint2 origin = pos * 2;
    return origin.x + 1 >= activeArea.x && origin.x < activeArea.z
        && origin.y + 1 >= activeArea.y && origin.y < activeArea.w;
}

// Rebuilds a 4:2:0 Profile 5 picture as the limited-range BT.2020 PQ signal a converted P8.1
// RPU describes, without display trims, in one pass: each thread reshapes the four pixels
// around one chroma sample and writes their luma plus the centred chroma sample.
kernel void reconstructProfile5(
    texture2d<float, access::read> baseY [[texture(0)]],
    texture2d<float, access::read> baseUV [[texture(1)]],
    texture2d<float, access::write> outY [[texture(2)]],
    texture2d<float, access::write> outUV [[texture(3)]],
    constant DoViColorParams &params [[buffer(0)]],
    constant DoViReshapeComponent *components [[buffer(1)]],
    constant uint4 &activeArea [[buffer(2)]],
    // Normalized texture sample to an IPT code normalized to the base layer depth.
    constant float &codeScale [[buffer(3)]],
    constant float2 &chromaShift [[buffer(4)]],
    uint2 pos [[thread_position_in_grid]]
) {
    if (pos.x >= outUV.get_width() || pos.y >= outUV.get_height()) return;
    const float3 weights = float3(0.2627, 0.6780, 0.0593);
    const float p010Scale = 64.0 / 65535.0;

    // Share the clamped chroma neighbourhood across four luma pixels, interpolating at
    // their source positions after accounting for input chroma siting.
    int2 last = int2(baseUV.get_width(), baseUV.get_height()) - 1;
    float2 pt[3][3];
    for (int y = 0; y < 3; ++y) {
        for (int x = 0; x < 3; ++x) {
            int2 p = clamp(int2(pos) + int2(x - 1, y - 1), int2(0), last);
            pt[y][x] = baseUV.read(uint2(p)).rg;
        }
    }

    float2 accumulated = 0;
    for (uint y = 0; y < 2; ++y) {
        for (uint x = 0; x < 2; ++x) {
            uint2 pixel = 2 * pos + uint2(x, y);
            if (!inActiveArea(pixel, activeArea)) {
                outY.write(float4(64.0 * p010Scale), pixel);
                continue;
            }
            float2 offset = float2(x, y) * 0.5 - 0.25 + chromaShift;
            uint nx = offset.x < 0.0 ? 0 : 2;
            uint ny = offset.y < 0.0 ? 0 : 2;
            float2 weight = abs(offset);
            float2 thisRow = mix(pt[1][1], pt[1][nx], weight.x);
            float2 adjacentRow = mix(pt[ny][1], pt[ny][nx], weight.x);
            float2 chroma = mix(thisRow, adjacentRow, weight.y);
            float3 ipt = float3(baseY.read(pixel).r, chroma) * codeScale;
            float3 pq = saturate(doviToPQ(doviReshapeIPT(ipt, params, components), params));
            float yp = dot(pq, weights);
            outY.write(float4(round(64.0 + 876.0 * yp) * p010Scale), pixel);
            accumulated += float2((pq.b - yp) / 1.8814, (pq.r - yp) / 1.4746);
        }
    }
    float2 uv = chromaInActiveArea(pos, activeArea)
        ? round(512.0 + (896.0 / 4.0) * accumulated) * p010Scale
        : float2(512.0 * p010Scale);
    outUV.write(float4(uv, 0, 1), pos);
}

// ETSI GS CCM 001, clauses 5.4.2–5.4.3 and Annex B.3.
static int2 felRead(texture2d<float, access::read> plane, int2 p) {
    p = clamp(p, int2(0), int2(plane.get_width(), plane.get_height()) - 1);
    return int2(round(plane.read(uint2(p)).rg * (65535.0 / 64.0)));
}

static int felReadLuma(texture2d<float, access::read> plane, uint x, uint y) {
    return int(round(plane.read(uint2(x, y)).r * (65535.0 / 64.0)));
}

// The two luma phases share the three middle samples.
static int2 felLumaVertical(texture2d<float, access::read> plane, int x, int lastColumn, uint4 rows,
                            uint lastRow) {
    uint column = uint(clamp(x, 0, lastColumn));
    int a = felReadLuma(plane, column, rows.x);
    int b = felReadLuma(plane, column, rows.y);
    int c = felReadLuma(plane, column, rows.z);
    int d = felReadLuma(plane, column, rows.w);
    int e = felReadLuma(plane, column, lastRow);
    int2 sum = int2(-3 * a + 29 * b + 111 * c - 9 * d,
                   -9 * b + 111 * c + 29 * d - 3 * e);
    return clamp((sum + 64) >> 7, 0, 65535);
}

static void felLumaUpsample(texture2d<float, access::read> plane, int2 pos, bool needsOdd,
                            thread int2 &even, thread int2 &odd) {
    int maxY = int(plane.get_height()) - 1;
    int maxX = int(plane.get_width()) - 1;
    uint4 rows = uint4(clamp(pos.y + int4(-2, -1, 0, 1), 0, maxY));
    uint lastRow = uint(clamp(pos.y + 2, 0, maxY));
    even = felLumaVertical(plane, pos.x, maxX, rows, lastRow);
    if (!needsOdd) return;

    int2 sum = 2048 + 2456 * (even + felLumaVertical(plane, pos.x + 1, maxX, rows, lastRow));
    constexpr int outerWeights[] = {-524, 94, 22};
    for (int i = 1; i <= 3; ++i) {
        int2 left = felLumaVertical(plane, pos.x - i, maxX, rows, lastRow);
        int2 right = felLumaVertical(plane, pos.x + 1 + i, maxX, rows, lastRow);
        sum += outerWeights[i - 1] * (left + right);
    }
    odd = clamp(sum >> 12, 0, 65535);
}

static int2 felChromaVertical(texture2d<float, access::read> plane, int x, int2 rows) {
    int2 center = felRead(plane, int2(x, rows.x));
    int2 adjacent = felRead(plane, int2(x, rows.y));
    return (3 * center + adjacent + 2) >> 2;
}

static int2 felChromaUpsample(texture2d<float, access::read> plane, int2 p) {
    int2 center = p / 2;
    int2 rows = int2(center.y, center.y + ((p.y & 1) != 0 ? 1 : -1));
    if ((p.x & 1) == 0) return felChromaVertical(plane, center.x, rows);

    constexpr int weights[] = {22, 94, -524, 2456, 2456, -524, 94, 22};
    int2 sum = 2048;
    for (int i = 0; i < 8; ++i) sum += weights[i] * felChromaVertical(plane, center.x - 3 + i, rows);
    return clamp(sum >> 12, 0, 65535);
}

/// The composed 12-bit VDR code: prediction plus the inverse-quantized residual.
static float felCode(float prediction, int el, float4 nlq) {
    float delta = float(el) - nlq.x;
    float direction = sign(delta);
    float residual = ((2.0 * delta - direction) * nlq.y + 2.0 * direction * nlq.z);
    residual = clamp(residual, -2.0 * nlq.w, 2.0 * nlq.w);
    float value16 = floor(prediction * 65536.0) + floor(residual * 32768.0);
    return clamp(floor((value16 + 8.0) / 16.0), 0.0, 4095.0);
}

constant uchar felBayer[64] = {
     0, 32,  8, 40,  2, 34, 10, 42,
    48, 16, 56, 24, 50, 18, 58, 26,
    12, 44,  4, 36, 14, 46,  6, 38,
    60, 28, 52, 20, 62, 30, 54, 22,
     3, 35, 11, 43,  1, 33,  9, 41,
    51, 19, 59, 27, 49, 17, 57, 25,
    15, 47,  7, 39, 13, 45,  5, 37,
    63, 31, 55, 23, 61, 29, 53, 21,
};

/// Ordered dither threshold in (0, 1), averaging 0.5 (no bias); mirrored on alternate frames.
static float felDither(uint2 p, uint frame) {
    float d = (float(felBayer[(p.y & 7) * 8 + (p.x & 7)]) + 0.5) / 64.0;
    return (frame & 1) != 0 ? 1.0 - d : d;
}

/// 12-bit VDR code to a P010 sample, dithered to 10 bits and limited to video range.
static float felQuantize(float code12, float dither, float lowest, float highest) {
    return clamp(floor(code12 / 4.0 + dither), lowest, highest) * (64.0 / 65535.0);
}

kernel void reconstructFEL(
    texture2d<float, access::read> baseY [[texture(0)]],
    texture2d<float, access::read> baseUV [[texture(1)]],
    texture2d<float, access::read> elY [[texture(2)]],
    texture2d<float, access::read> elUV [[texture(3)]],
    texture2d<float, access::write> outY [[texture(4)]],
    texture2d<float, access::write> outUV [[texture(5)]],
    constant DoViReshapeComponent *curves [[buffer(0)]],
    constant DoViFELParameters &params [[buffer(1)]],
    constant uint &halfResolution [[buffer(2)]],
    constant uint &frameIndex [[buffer(3)]],
    constant uint4 &activeArea [[buffer(4)]],
    uint2 pos [[thread_position_in_grid]]
) {
    const float p010Scale = 64.0 / 65535.0;
    int2 origin = int2(pos * 2);
    int2 uv = felRead(baseUV, int2(pos));
    bool2 evenActive = bool2(inActiveArea(uint2(origin), activeArea),
                             inActiveArea(uint2(origin + int2(0, 1)), activeArea));
    bool2 oddActive = bool2(inActiveArea(uint2(origin + int2(1, 0)), activeArea),
                            inActiveArea(uint2(origin + int2(1, 1)), activeArea));
    int2 evenResidual = 0;
    int2 oddResidual = 0;
    if (halfResolution != 0 && (any(evenActive) || any(oddActive))) {
        felLumaUpsample(elY, int2(pos), any(oddActive), evenResidual, oddResidual);
    }
    int pairedLuma = 0;
    for (int y = 0; y < 2; ++y) {
        int2 p = origin + int2(0, y);
        int left = felRead(baseY, p + int2(-1, 0)).x;
        int center = felRead(baseY, p).x;
        int right = felRead(baseY, p + int2(1, 0)).x;
        pairedLuma += (left + 2 * center + right + 2) >> 2;
        for (int x = 0; x < 2; ++x) {
            int2 pixel = p + int2(x, 0);
            if (!(x == 0 ? evenActive[y] : oddActive[y])) {
                outY.write(float4(64.0 * p010Scale), uint2(pixel));
                continue;
            }
            float luma = doviClampInput(float(x == 0 ? center : right) / 1024.0, curves[0]);
            float predicted = doviReshape(float3(luma, float2(uv) / 1024.0), 0, curves[0]);
            int residual = halfResolution != 0
                ? (x == 0 ? evenResidual[y] : oddResidual[y])
                : felRead(elY, pixel).x;
            float code = felCode(predicted, residual, params.nlq[0]);
            float dither = felDither(uint2(pixel), frameIndex);
            outY.write(float4(felQuantize(code, dither, 64.0, 940.0)), uint2(pixel));
        }
    }
    if (!chromaInActiveArea(pos, activeArea)) {
        outUV.write(float4(512.0 * p010Scale, 512.0 * p010Scale, 0, 1), pos);
        return;
    }
    float3 input = float3(float((pairedLuma + 1) >> 1), float2(uv)) / 1024.0;
    for (int c = 0; c < 3; ++c) input[c] = doviClampInput(input[c], curves[c]);
    int2 residual = halfResolution != 0 ? felChromaUpsample(elUV, int2(pos)) : felRead(elUV, int2(pos));
    float cb = felCode(doviReshape(input, 1, curves[1]), residual.x, params.nlq[1]);
    float cr = felCode(doviReshape(input, 2, curves[2]), residual.y, params.nlq[2]);
    // Offset the chroma thresholds from luma and from each other.
    outUV.write(float4(
        felQuantize(cb, felDither(pos + uint2(4, 0), frameIndex), 64.0, 960.0),
        felQuantize(cr, felDither(pos + uint2(0, 4), frameIndex), 64.0, 960.0), 0, 1), pos);
}

kernel void maskPQ420(
    texture2d<float, access::read> srcY [[texture(0)]],
    texture2d<float, access::read> srcUV [[texture(1)]],
    texture2d<float, access::write> outY [[texture(2)]],
    texture2d<float, access::write> outUV [[texture(3)]],
    constant uint4 &activeArea [[buffer(0)]],
    constant uint &fullRange [[buffer(1)]],
    uint2 pos [[thread_position_in_grid]]
) {
    if (pos.x >= outUV.get_width() || pos.y >= outUV.get_height()) return;
    const float p010Scale = 64.0 / 65535.0;
    const float blackY = fullRange != 0 ? 0.0 : 64.0 * p010Scale;
    const float neutralUV = 512.0 * p010Scale;
    for (uint y = 0; y < 2; ++y) {
        for (uint x = 0; x < 2; ++x) {
            uint2 pixel = pos * 2 + uint2(x, y);
            outY.write(inActiveArea(pixel, activeArea) ? srcY.read(pixel) : float4(blackY), pixel);
        }
    }
    outUV.write(chromaInActiveArea(pos, activeArea) ? srcUV.read(pos) : float4(neutralUV, neutralUV, 0, 1), pos);
}

static uint2 orientedSourcePosition(uint2 pos, uint2 size, int4 inverse) {
    int2 p = int2(pos);
    int2 source = inverse.xz * p.x + inverse.yw * p.y;
    return uint2(source + select(int2(0), int2(size) - 1,
                                bool2(any(inverse.xy < 0), any(inverse.zw < 0))));
}

kernel void orientVideo420(
    texture2d<float, access::read> srcY [[texture(0)]],
    texture2d<float, access::sample> srcUV [[texture(1)]],
    texture2d<float, access::write> outY [[texture(2)]],
    texture2d<float, access::write> outUV [[texture(3)]],
    constant int4 &inverse [[buffer(0)]],
    constant float2 &chromaShift [[buffer(1)]],
    constant float4 &picture [[buffer(2)]],
    constant float3x3 &ycbcrToRGB [[buffer(3)]],
    constant float3x3 &rgbToYCbCr [[buffer(4)]],
    constant float3 &offset [[buffer(5)]],
    constant uint4 &activeArea [[buffer(6)]],
    constant uint &needsMask [[buffer(7)]],
    uint2 pos [[thread_position_in_grid]]
) {
    constexpr sampler chromaSampler(coord::pixel, address::clamp_to_edge, filter::linear);
    constexpr float codeScale = 65535.0 / 64.0;
    bool adjustsColor = any(picture != float4(0, 1, 1, 1));
    uint2 lumaSize(srcY.get_width(), srcY.get_height());
    float2 adjustedChroma = 0;
    bool hasActiveLuma = false;
    float3 black = round((rgbToYCbCr * -offset) * codeScale) / codeScale;

    for (uint y = 0; y < 2; ++y) {
        for (uint x = 0; x < 2; ++x) {
            uint2 pixel = pos * 2 + uint2(x, y);
            uint2 source = orientedSourcePosition(pixel, lumaSize, inverse);
            bool active = inActiveArea(source, activeArea);
            hasActiveLuma |= active;
            float luma = needsMask != 0 && !active ? black.x : srcY.read(source).r;
            if (adjustsColor) {
                float2 location = float2(source) * 0.5 + 0.25 + chromaShift;
                float3 sample = float3(luma, srcUV.sample(chromaSampler, location).rg);
                if (active) {
                    float3 rgb = ycbcrToRGB * sample + offset;
                    rgb = applyPictureControls(rgb, picture, float3(0.2627, 0.6780, 0.0593));
                    sample = rgbToYCbCr * (rgb - offset);
                    luma = round(sample.x * codeScale) / codeScale;
                }
                adjustedChroma += sample.yz;
            }
            outY.write(float4(luma), pixel);
        }
    }

    // Unadjusted pictures only need one sample at the centre of the chroma block.
    uint2 chromaSize(srcUV.get_width(), srcUV.get_height());
    float2 chroma = float2(orientedSourcePosition(pos, chromaSize, inverse)) + 0.5 + chromaShift;
    float2 value = adjustsColor ? adjustedChroma * 0.25 : srcUV.sample(chromaSampler, chroma).rg;
    if (needsMask != 0 && !hasActiveLuma) value = black.yz;
    value = round(value * codeScale) / codeScale;
    outUV.write(float4(value, 0, 1), pos);
}

kernel void encodeRGBToVideo420(
    texture2d<float, access::read> srcRGB [[texture(0)]],
    texture2d<float, access::write> outY [[texture(1)]],
    texture2d<float, access::write> outUV [[texture(2)]],
    constant int4 &inverse [[buffer(0)]],
    constant float4 &picture [[buffer(1)]],
    constant float3x3 &rgbToYCbCr [[buffer(2)]],
    constant float3 &offset [[buffer(3)]],
    constant uint4 &activeArea [[buffer(4)]],
    constant uint &needsMask [[buffer(5)]],
    uint2 pos [[thread_position_in_grid]]
) {
    constexpr float codeScale = 65535.0 / 64.0;
    bool adjustsColor = any(picture != float4(0, 1, 1, 1));
    uint2 lumaSize(srcRGB.get_width(), srcRGB.get_height());
    float2 chromaSum = 0;
    bool hasActiveLuma = false;
    float3 black = round((rgbToYCbCr * -offset) * codeScale) / codeScale;

    for (uint y = 0; y < 2; ++y) {
        for (uint x = 0; x < 2; ++x) {
            uint2 pixel = pos * 2 + uint2(x, y);
            uint2 source = orientedSourcePosition(pixel, lumaSize, inverse);
            bool active = inActiveArea(source, activeArea);
            hasActiveLuma |= active;
            float3 sample;
            if (needsMask != 0 && !active) {
                sample = black;
            } else {
                float3 rgb = srcRGB.read(source).rgb;
                if (adjustsColor && active) {
                    rgb = applyPictureControls(rgb, picture, float3(0.2627, 0.6780, 0.0593));
                }
                sample = rgbToYCbCr * (rgb - offset);
            }
            float luma = round(sample.x * codeScale) / codeScale;
            outY.write(float4(luma), pixel);
            chromaSum += sample.yz;
        }
    }

    float2 value = needsMask != 0 && !hasActiveLuma ? black.yz : chromaSum * 0.25;
    value = round(value * codeScale) / codeScale;
    outUV.write(float4(value, 0, 1), pos);
}

// MARK: - Processing Chain: Conversion

/// PCG hash to a uniform float in [0, 1).
static float processingRandom(uint2 p, uint frame, uint salt) {
    uint state = (p.x * 1973u + p.y * 9277u + frame * 26699u + salt * 104729u) * 747796405u + 2891336453u;
    uint word = ((state >> ((state >> 28u) + 4u)) ^ state) * 277803737u;
    return float((word >> 22u) ^ word) * (1.0 / 4294967296.0);
}

static float2 readChroma(int2 c, texture2d<float> plane1, texture2d<float> plane2) {
    int2 limit = int2(plane1.get_width(), plane1.get_height()) - 1;
    uint2 q = uint2(clamp(c, int2(0), limit));
    if (kPlaneLayout == VIDEO_LAYOUT_TRIPLANAR) {
        return float2(plane1.read(q).r, plane2.read(q).r);
    }
    return plane1.read(q).rg;
}

static float4 catmullRomWeights(float t) {
    return float4(
        ((-0.5 * t + 1.0) * t - 0.5) * t,
        (1.5 * t - 2.5) * t * t + 1.0,
        ((-1.5 * t + 2.0) * t + 0.5) * t,
        (0.5 * t - 0.5) * t * t);
}

static float lanczos3(float x) {
    x = abs(x);
    if (x >= 3.0) { return 0.0; }
    if (x < 1e-5) { return 1.0; }
    float px = M_PI_F * x;
    return 3.0 * sin(px) * sin(px / 3.0) / (px * px);
}

/// Chroma at a luma pixel, upscaled with the selected filter; `luma` is the pixel's own luma,
/// against which the guided filter compares its neighbours.
static float2 upscaleChroma(
    float2 uv, texture2d<float> plane0, texture2d<float> plane1, texture2d<float> plane2, sampler s,
    float2 chromaOffset, float luma, float sampleScale
) {
    float2 chromaSize = float2(plane1.get_width(), plane1.get_height());
    float2 position = (uv + chromaOffset) * chromaSize - 0.5;
    float2 base = floor(position);
    float2 t = position - base;
    int2 b = int2(base);

    if (kChromaFilter == VIDEO_CHROMA_GUIDED) {
        // Joint bilateral: a smooth spatial falloff times how close each chroma
        // sample's luma (sampled at its own position) is to this pixel's luma.
        float2 sum = 0.0;
        float total = 0.0;
        float2 fallback = 0.0;
        float fallbackTotal = 0.0;
        for (int j = 0; j < 4; j++) {
            for (int i = 0; i < 4; i++) {
                int2 c = b + int2(i - 1, j - 1);
                float2 d = float2(i - 1, j - 1) - t;
                float spatial = exp(-0.9 * dot(d, d));
                float2 centre = (float2(c) + 0.5) / chromaSize - chromaOffset;
                float difference = (plane0.sample(s, centre).r - luma) * sampleScale;
                float range = exp(-difference * difference * 800.0);
                float2 chroma = readChroma(c, plane1, plane2);
                sum += spatial * range * chroma;
                total += spatial * range;
                fallback += spatial * chroma;
                fallbackTotal += spatial;
            }
        }
        return total > 1e-4 ? sum / total : fallback / fallbackTotal;
    }

    if (kChromaFilter == VIDEO_CHROMA_BICUBIC) {
        float4 wx = catmullRomWeights(t.x);
        float4 wy = catmullRomWeights(t.y);
        float2 sum = 0.0;
        for (int j = 0; j < 4; j++) {
            float2 row = 0.0;
            for (int i = 0; i < 4; i++) {
                row += wx[i] * readChroma(b + int2(i - 1, j - 1), plane1, plane2);
            }
            sum += wy[j] * row;
        }
        return sum;
    }
    // Lanczos3 with anti-ringing against the four nearest samples.
    float wx[6];
    float wy[6];
    float sx = 0.0;
    float sy = 0.0;
    for (int i = 0; i < 6; i++) {
        wx[i] = lanczos3(float(i - 2) - t.x);
        wy[i] = lanczos3(float(i - 2) - t.y);
        sx += wx[i];
        sy += wy[i];
    }
    float2 sum = 0.0;
    for (int j = 0; j < 6; j++) {
        float2 row = 0.0;
        for (int i = 0; i < 6; i++) {
            row += wx[i] * readChroma(b + int2(i - 2, j - 2), plane1, plane2);
        }
        sum += wy[j] * row;
    }
    sum /= sx * sy;
    float2 c00 = readChroma(b, plane1, plane2);
    float2 c10 = readChroma(b + int2(1, 0), plane1, plane2);
    float2 c01 = readChroma(b + int2(0, 1), plane1, plane2);
    float2 c11 = readChroma(b + int2(1, 1), plane1, plane2);
    return clamp(sum, min(min(c00, c10), min(c01, c11)), max(max(c00, c10), max(c01, c11)));
}

// MARK: - Processing Chain: Deblocking

static float readLuma(texture2d<float> plane, int2 q) {
    int2 limit = int2(plane.get_width(), plane.get_height()) - 1;
    return plane.read(uint2(clamp(q, int2(0), limit))).r;
}

/// How far an 8x8 block edge between p0 and q0 is smoothed: only small steps with flat
/// sides, i.e. blocking rather than picture edges (as H.264's normal-strength filter decides).
static float edgeDelta(float p1, float p0, float q0, float q1, float threshold, float limit) {
    if (abs(p0 - q0) >= threshold || abs(p1 - p0) >= 0.5 * threshold || abs(q1 - q0) >= 0.5 * threshold) {
        return 0.0;
    }
    return clamp(((q0 - p0) * 4.0 + (p1 - q1)) / 8.0, -limit, limit);
}

static float deblockLuma(texture2d<float> plane, int2 p, float threshold, float limit) {
    float y = readLuma(plane, p);
    int2 size = int2(plane.get_width(), plane.get_height());
    int mx = p.x & 7;
    if (mx == 0 && p.x > 0) {
        y -= edgeDelta(readLuma(plane, p - int2(2, 0)), readLuma(plane, p - int2(1, 0)),
                       y, readLuma(plane, p + int2(1, 0)), threshold, limit);
    } else if (mx == 7 && p.x < size.x - 1) {
        y += edgeDelta(readLuma(plane, p - int2(1, 0)), y, readLuma(plane, p + int2(1, 0)),
                       readLuma(plane, p + int2(2, 0)), threshold, limit);
    }
    int my = p.y & 7;
    if (my == 0 && p.y > 0) {
        y -= edgeDelta(readLuma(plane, p - int2(0, 2)), readLuma(plane, p - int2(0, 1)),
                       y, readLuma(plane, p + int2(0, 1)), threshold, limit);
    } else if (my == 7 && p.y < size.y - 1) {
        y += edgeDelta(readLuma(plane, p - int2(0, 1)), y, readLuma(plane, p + int2(0, 1)),
                       readLuma(plane, p + int2(0, 2)), threshold, limit);
    }
    return y;
}

/// Converts decoded planes to an R'G'B' signal texture at luma resolution (PQ for
/// Dolby Vision): debanding and chroma upscaling first, then the matrix.
kernel void convertPlanes(
    texture2d<float> plane0 [[texture(0)]],
    texture2d<float> plane1 [[texture(1)]],
    texture2d<float> plane2 [[texture(2)]],
    texture2d<float, access::write> output [[texture(3)]],
    constant VideoConvertParameters &p [[buffer(0)]],
    constant DoViColorParams &doviParams [[buffer(1), function_constant(kIsDoVi)]],
    constant DoViReshapeComponent *doviComponents [[buffer(2), function_constant(kIsDoVi)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= output.get_width() || gid.y >= output.get_height()) {
        return;
    }
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float2 lumaSize = float2(plane0.get_width(), plane0.get_height());
    float2 uv = (float2(gid) + 0.5) / lumaSize;

    float3 ycc;
    bool fullChroma = plane1.get_width() == plane0.get_width() && plane1.get_height() == plane0.get_height()
        && all(p.chromaOffset == 0.0);
    if (kChromaFilter == VIDEO_CHROMA_BILINEAR || fullChroma) {
        ycc = fetchPlanes(uv, s, plane0, plane1, plane2, p.chromaOffset);
    } else {
        float luma = plane0.read(gid).r;
        ycc = float3(luma, upscaleChroma(uv, plane0, plane1, plane2, s, p.chromaOffset, luma, p.sampleScale));
    }

    if (kDeblock) {
        ycc.x = deblockLuma(plane0, int2(gid), p.deblockThreshold, p.deblockLimit);
    }

    if (kDeband) {
        for (uint i = 1; i <= p.debandIterations; i++) {
            float radius = p.debandRadius * float(i) * processingRandom(gid, p.frameIndex, 2 * i);
            float angle = 2.0 * M_PI_F * processingRandom(gid, p.frameIndex, 2 * i + 1);
            float2 o = radius * float2(cos(angle), sin(angle)) / lumaSize;
            float3 average = 0.25 * (
                fetchPlanes(uv + o, s, plane0, plane1, plane2, p.chromaOffset)
                + fetchPlanes(uv - o, s, plane0, plane1, plane2, p.chromaOffset)
                + fetchPlanes(uv + float2(-o.y, o.x), s, plane0, plane1, plane2, p.chromaOffset)
                + fetchPlanes(uv + float2(o.y, -o.x), s, plane0, plane1, plane2, p.chromaOffset));
            float3 difference = abs(ycc - average);
            // Smooth only where the neighbourhood is flat, with a tighter bound each iteration.
            ycc = select(average, ycc, difference > p.debandThreshold / float(i));
        }
        ycc.x += (processingRandom(gid, p.frameIndex, 97) - 0.5) * p.debandGrain;
    }

    float3 signal = decodeVideoSample(ycc, p.yuvToRgb, p.yuvOffset);
    if (kIsDoVi) {
        signal = doviToPQ(doviReshapeIPT(signal, doviParams, doviComponents), doviParams);
    }
    output.write(float4(signal, 1.0), gid);
}
