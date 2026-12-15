#include <metal_stdlib>
using namespace metal;
#include "AV1GrainTypes.h"

// Horizontal overlap precedes vertical overlap, with signed rounding and
// clipping after each blend; only subsampled axes use one-sample overlap.
inline int blendNoise(int previous, int current, int position, int subsampled, int bound) {
    int oldWeight = subsampled ? 23 : (position ? 17 : 27);
    int newWeight = subsampled ? 22 : 44 - oldWeight;
    return clamp((previous * oldWeight + current * newWeight + 16) >> 5, -bound, bound - 1);
}

inline int templateNoise(device const AV1GrainTables &t, int plane, int code, int2 pos) {
    int2 spacing = plane ? int2(2 - t.subX, 2 - t.subY) : int2(2);
    int2 start = 3 + spacing * (3 + int2(code >> 4, code & 15));
    int2 point = start + pos;
    return t.noise[plane][point.y][point.x];
}

inline int grainNoise(device const AV1GrainTables &t, device const uchar *blocks,
                      int plane, int2 point) {
    int2 sub = plane ? int2(t.subX, t.subY) : int2(0);
    int2 size = int2(32) >> sub;
    int2 block = point >> (5 - sub);
    int2 pos = point & (size - 1);
    int bound = 1 << (t.depth - 1);
    int2 overlap = t.overlap ? (2 - sub) : int2(0);
    int index = block.y * t.columns + block.x;
    int value = templateNoise(t, plane, blocks[index], pos);
    bool left = block.x > 0 && pos.x < overlap.x;
    if (left) {
        int old = templateNoise(t, plane, blocks[index - 1], pos + int2(size.x, 0));
        value = blendNoise(old, value, pos.x, sub.x, bound);
    }
    if (block.y > 0 && pos.y < overlap.y) {
        index -= t.columns;
        int top = templateNoise(t, plane, blocks[index], pos + int2(0, size.y));
        if (left) {
            int corner = templateNoise(t, plane, blocks[index - 1], pos + size);
            top = blendNoise(corner, top, pos.x, sub.x, bound);
        }
        value = blendNoise(top, value, pos.y, sub.y, bound);
    }
    return value;
}

inline float synthesise(device const AV1GrainTables &t, device const uchar *blocks,
                        int plane, int2 pos, int sample, int luma, float storageMax) {
    if (!t.enabled[plane]) return float(sample) / storageMax;
    int maximum = (1 << t.depth) - 1;
    int step = 1 << (t.depth - 8);
    int index = sample;
    if (plane) {
        int c = plane - 1;
        int combined = (luma * t.lumaMult[c] + sample * t.mult[c]) >> 6;
        index = t.fromLuma ? luma : clamp(combined + step * t.offset[c], 0, maximum);
    }
    int noise = grainNoise(t, blocks, plane, pos);
    int change = (noise * t.scale[plane][index] + (1 << (t.shift - 1))) >> t.shift;
    int low = t.restricted ? 16 * step : 0;
    int high = t.restricted ? ((plane && !t.identity) ? 240 : 235) * step : maximum;
    return float(clamp(sample + change, low, high)) / storageMax;
}

// One thread owns a chroma sample and its luma samples; chroma scaling uses the
// top row's original luma codes before noise.
kernel void av1FilmGrain(
    texture2d<float, access::read> y [[texture(0)]],
    texture2d<float, access::read> u [[texture(1)]],
    texture2d<float, access::read> v [[texture(2)]],
    texture2d<float, access::write> outY [[texture(3)]],
    texture2d<float, access::write> outU [[texture(4)]],
    texture2d<float, access::write> outV [[texture(5)]],
    device const AV1GrainTables &t [[buffer(0)]],
    device const uchar *blocks [[buffer(1)]],
    uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= u.get_width() || gid.y >= u.get_height()) return;
    float storageMax = t.depth == 8 ? 255.0f : 65535.0f;
    int sum = 0;
    uint2 origin = gid << uint2(t.subX, t.subY);
    for (int dy = 0; dy <= t.subY; ++dy) {
        for (int dx = 0; dx <= t.subX; ++dx) {
            uint2 p = origin + uint2(dx, dy);
            int code = int(y.read(p).r * storageMax + 0.5f);
            if (dy == 0) sum += code;
            outY.write(float4(synthesise(t, blocks, 0, int2(p), code, 0, storageMax)), p);
        }
    }
    int avg = (sum + t.subX) >> t.subX;
    int cb = int(u.read(gid).r * storageMax + 0.5f);
    int cr = int(v.read(gid).r * storageMax + 0.5f);
    outU.write(float4(synthesise(t, blocks, 1, int2(gid), cb, avg, storageMax)), gid);
    outV.write(float4(synthesise(t, blocks, 2, int2(gid), cr, avg, storageMax)), gid);
}
