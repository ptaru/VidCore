// Export final passes: R'G'B' to encoder Y'CbCr planes, and GIF colour quantisation.

#include <metal_stdlib>
#include "../Rendering/Video/VideoShaderTypes.h"
using namespace metal;

/// PCG hash to a uniform float in [0, 1).
static float exportRandom(uint2 p, uint frame, uint salt) {
    uint state = (p.x * 1973u + p.y * 9277u + frame * 26699u + salt * 104729u) * 747796405u + 2891336453u;
    uint word = ((state >> ((state >> 28u) + 4u)) ^ state) * 277803737u;
    return float((word >> 22u) ^ word) * (1.0 / 4294967296.0);
}

static float quantize(float code, float maxCode, bool dither, uint2 p, uint frame, uint salt) {
    if (dither) {
        // Triangular noise of one code hides banding without biasing the mean.
        code += exportRandom(p, frame, salt) + exportRandom(p, frame, salt + 7u) - 1.0;
    }
    return clamp(round(code), 0.0, maxCode);
}

static float3 exportSample(texture2d<float, access::read> source, int2 p, float exponent) {
    int2 limit = int2(source.get_width(), source.get_height()) - 1;
    float3 rgb = max(source.read(uint2(clamp(p, int2(0), limit))).rgb, 0.0);
    return exponent == 1.0 ? rgb : pow(rgb, exponent);
}

/// One thread per chroma sample. Chroma is co-sited with the even luma columns ([1 2 1]
/// across them); for 4:2:0, sited left (mean of both rows, HEVC/H.264 default) or top left
/// (`chromaTopLeft`, BT.2020 masters, [1 2 1] down the rows centred on the even one).
kernel void exportYCbCr(
    texture2d<float, access::read> source [[texture(0)]],
    texture2d<float, access::write> outY [[texture(1)]],
    texture2d<float, access::write> outCbCr [[texture(2)]],
    constant ExportConvertParameters &params [[buffer(0)]],
    uint2 pos [[thread_position_in_grid]]
) {
    if (pos.x >= outCbCr.get_width() || pos.y >= outCbCr.get_height()) return;
    const uint rows = params.chroma422 != 0 ? 1u : 2u;
    const bool dither = params.dither != 0;
    const bool topLeft = rows == 2 && params.chromaTopLeft != 0;
    const int x = int(pos.x * 2);
    float3 chromaSum = 0;
    if (topLeft) {
        // The row above the pair; the pair's two rows add theirs below.
        int above = int(pos.y * 2) - 1;
        chromaSum += 0.25 * (0.25 * exportSample(source, int2(x - 1, above), params.transferExponent)
                             + 0.5 * exportSample(source, int2(x, above), params.transferExponent)
                             + 0.25 * exportSample(source, int2(x + 1, above), params.transferExponent));
    }
    for (uint row = 0; row < rows; ++row) {
        int y = int(pos.y * rows + row);
        float3 left = exportSample(source, int2(x - 1, y), params.transferExponent);
        float3 even = exportSample(source, int2(x, y), params.transferExponent);
        float3 odd = exportSample(source, int2(x + 1, y), params.transferExponent);
        float3 filtered = 0.25 * left + 0.5 * even + 0.25 * odd;
        chromaSum += topLeft ? (row == 0 ? 0.5 : 0.25) * filtered : filtered / float(rows);
        for (uint column = 0; column < 2; ++column) {
            uint2 pixel = uint2(x + column, y);
            if (pixel.x >= outY.get_width() || pixel.y >= outY.get_height()) continue;
            float luma = (params.rgbToYCbCr * (column == 0 ? even : odd)).x;
            float code = quantize((16.0 + 219.0 * luma) * params.codeScale, params.maxCode, dither,
                                  pixel, params.frameIndex, 1u);
            outY.write(float4(code * params.storageScale), pixel);
        }
    }
    float2 chroma = (params.rgbToYCbCr * chromaSum).yz;
    float2 codes = (128.0 + 224.0 * chroma) * params.codeScale;
    codes.x = quantize(codes.x, params.maxCode, dither, pos, params.frameIndex, 2u);
    codes.y = quantize(codes.y, params.maxCode, dither, pos, params.frameIndex, 3u);
    outCbCr.write(float4(codes * params.storageScale, 0, 1), pos);
}

kernel void exportColorHistogram(
    texture2d<float, access::read> source [[texture(0)]],
    device atomic_uint *bins [[buffer(0)]],
    uint2 pos [[thread_position_in_grid]]
) {
    if (pos.x >= source.get_width() || pos.y >= source.get_height()) return;
    constexpr uint levels = 1u << EXPORT_HISTOGRAM_BITS;
    uint3 q = uint3(saturate(source.read(pos).rgb) * float(levels - 1) + 0.5);
    uint bin = (q.r << (2 * EXPORT_HISTOGRAM_BITS)) | (q.g << EXPORT_HISTOGRAM_BITS) | q.b;
    atomic_fetch_add_explicit(&bins[bin], 1u, memory_order_relaxed);
}

kernel void exportPaletteIndices(
    texture2d<float, access::read> source [[texture(0)]],
    texture2d<float, access::read> blueNoise [[texture(1)]],
    constant float4 *palette [[buffer(0)]],
    constant ExportPaletteParameters &params [[buffer(1)]],
    device uchar *indices [[buffer(2)]],
    uint2 pos [[thread_position_in_grid]]
) {
    const uint width = source.get_width();
    if (pos.x >= width || pos.y >= source.get_height()) return;
    float3 color = saturate(source.read(pos).rgb);
    if (params.ditherAmplitude > 0) {
        uint size = blueNoise.get_width();
        uint2 shift = uint2(params.frameIndex * 17u, params.frameIndex * 29u);
        float noise = blueNoise.read((pos + shift) % size).r;
        color += (noise - 0.5) * params.ditherAmplitude;
    }
    uint best = 0;
    float bestDistance = INFINITY;
    for (uint i = 0; i < params.paletteSize; ++i) {
        float3 delta = color - palette[i].rgb;
        // Weighted towards green, as the eye is most sensitive to it.
        float distance = dot(delta * delta, float3(0.30, 0.59, 0.11));
        if (distance < bestDistance) {
            bestDistance = distance;
            best = i;
        }
    }
    indices[pos.y * width + pos.x] = uchar(best);
}
