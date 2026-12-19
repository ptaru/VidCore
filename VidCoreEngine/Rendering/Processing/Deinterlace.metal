// bwdif deinterlacing of one plane, after FFmpeg's vf_bwdif (Thomas Mundt): yadif's motion
// detection and spatial check with w3fdif-style multi-tap filters.
// Derived from libavfilter/bwdifdsp.c and vf_bwdif.c, Copyright (C) 2016 Thomas Mundt.
// Licensed under the GNU LGPL v2.1 or later.

#include <metal_stdlib>
using namespace metal;

/// Matches `BwdifParameters` in RenderingEngine.swift.
struct BwdifParameters {
    /// Row parity of the field copied from the current frame: 0 for the top field.
    int keptField;
    /// The kept field is the frame's first: missing rows come from the previous and
    /// current frames, otherwise from the current and next frames.
    int keepsFirstField;
    /// No neighbouring frames: interpolate within the kept field only.
    int spatialOnly;
    /// Normalized sample to integer code value.
    float codeScale;
    int maxCode;
    /// Take the missing rows unchanged from `previous`: a field match that rebuilds
    /// a telecined film frame.
    int weave;
    /// Behave like yadif: interpolate from the kept field alone rather than with
    /// bwdif's filter that blends in the neighbouring fields, and let the spatial
    /// check judge pixels with no motion instead of taking the temporal average.
    int spatialInMotion;
};

constant int coefLF[2] = { 4309, 213 };
constant int coefHF[3] = { 5570, 3801, 1016 };
constant int coefSP[2] = { 5077, 981 };

/// Row `y + offset`, reflected back into the plane across `y` when it falls outside.
/// Odd offsets keep the row in the other field, even ones in the same field.
static int tapRow(int y, int offset, int height) {
    int row = y + offset;
    if (row < 0 || row >= height) row = y - offset;
    return clamp(row, 0, height - 1);
}

static int4 codes(texture2d<float, access::read> plane, int x, int y, int offset, int height, float scale) {
    return int4(rint(plane.read(uint2(x, tapRow(y, offset, height))) * scale));
}

static int4 codesAt(texture2d<float, access::read> plane, int x, int row, float scale) {
    const int clampedRow = clamp(row, 0, int(plane.get_height()) - 1);
    return int4(rint(plane.read(uint2(x, clampedRow)) * scale));
}

/// Works on all channels at once, so one kernel serves luma and interleaved chroma.
kernel void bwdifPlane(
    texture2d<float, access::read> previous [[texture(0)]],
    texture2d<float, access::read> current [[texture(1)]],
    texture2d<float, access::read> next [[texture(2)]],
    texture2d<float, access::write> output [[texture(3)]],
    constant BwdifParameters &p [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    const int width = output.get_width();
    const int height = output.get_height();
    if (int(gid.x) >= width || int(gid.y) >= height) return;
    const int x = gid.x;
    const int y = gid.y;

    if (((y ^ p.keptField) & 1) == 0) {
        output.write(current.read(gid), gid);
        return;
    }
    if (p.weave != 0) {
        output.write(previous.read(gid), gid);
        return;
    }

    const float s = p.codeScale;
    const int4 c = codes(current, x, y, -1, height, s);
    const int4 e = codes(current, x, y, 1, height, s);
    int4 result;

    if (p.spatialOnly != 0) {
        // FFmpeg's filter_intra, with its substitutes for rows outside the plane.
        const int4 outer = codesAt(current, x, y > 2 ? y - 3 : y + 1, s)
            + codesAt(current, x, y + 3 < height ? y + 3 : y - 1, s);
        result = (coefSP[0] * (c + e) - coefSP[1] * outer) >> 13;
    } else {
        texture2d<float, access::read> prev2 = p.keepsFirstField != 0 ? previous : current;
        texture2d<float, access::read> next2 = p.keepsFirstField != 0 ? current : next;
        // Same-field rows of the two frames that hold the missing field.
        const int4 pn0 = codes(prev2, x, y, 0, height, s) + codes(next2, x, y, 0, height, s);
        const int4 d = pn0 >> 1;

        const int4 temporal0 = abs(codes(prev2, x, y, 0, height, s) - codes(next2, x, y, 0, height, s));
        const int4 temporal1 = (abs(codes(previous, x, y, -1, height, s) - c)
                                + abs(codes(previous, x, y, 1, height, s) - e)) >> 1;
        const int4 temporal2 = (abs(codes(next, x, y, -1, height, s) - c)
                                + abs(codes(next, x, y, 1, height, s) - e)) >> 1;
        int4 diff = max(temporal0 >> 1, max(temporal1, temporal2));
        // Pixels with no motion take the temporal average, before the spatial check.
        // Clean Motion leaves them to the spatial check, as yadif does: the
        // neighbouring fields can agree on content the kept field does not show.
        const bool4 still = diff == 0 && p.spatialInMotion == 0;

        const bool edge = y < 4 || y + 5 > height;
        const bool spatialCheck = !(y < 2 || y + 3 > height);
        const int4 pnUp2 = codes(prev2, x, y, -2, height, s) + codes(next2, x, y, -2, height, s);
        const int4 pnDown2 = codes(prev2, x, y, 2, height, s) + codes(next2, x, y, 2, height, s);
        if (spatialCheck) {
            const int4 b = (pnUp2 >> 1) - c;
            const int4 f = (pnDown2 >> 1) - e;
            const int4 dc = d - c;
            const int4 de = d - e;
            const int4 upper = max(max(de, dc), min(b, f));
            const int4 lower = min(min(de, dc), max(b, f));
            diff = max(max(diff, lower), -upper);
        }

        int4 interpolated;
        if (edge) {
            interpolated = (c + e) >> 1;
        } else {
            const int4 outer = codes(current, x, y, -3, height, s) + codes(current, x, y, 3, height, s);
            const int4 pn4 = codes(prev2, x, y, -4, height, s) + codes(next2, x, y, -4, height, s)
                + codes(prev2, x, y, 4, height, s) + codes(next2, x, y, 4, height, s);
            const int4 highFrequency = (((coefHF[0] * pn0 - coefHF[1] * (pnUp2 + pnDown2) + coefHF[2] * pn4) >> 2)
                                        + coefLF[0] * (c + e) - coefLF[1] * outer) >> 13;
            const int4 spatial = (coefSP[0] * (c + e) - coefSP[1] * outer) >> 13;
            interpolated = p.spatialInMotion != 0
                ? spatial : select(spatial, highFrequency, abs(c - e) > temporal0);
        }
        interpolated = clamp(interpolated, d - diff, d + diff);
        result = select(interpolated, d, still);
    }

    result = clamp(result, 0, p.maxCode);
    output.write(float4(result) / s, gid);
}

// MARK: - Comb Detection

/// Matches `CombParameters` in CombDetector.swift.
struct CombParameters {
    /// Normalized luma difference that counts as a field mismatch.
    float threshold;
    /// Combed pixels a 16×16 block needs to count as combed.
    uint minimumPixels;
    /// Whether `reference` holds the previous frame. Without it there is no motion test.
    uint hasReference;
};

static float wovenLuma(texture2d<float, access::read> top, texture2d<float, access::read> bottom,
                       int x, int row) {
    return ((row & 1) != 0 ? bottom : top).read(uint2(x, row)).r;
}

/// Counts combed 16×16 blocks in the weave of `top`'s even rows and `bottom`'s odd rows.
/// A pixel is combed when it stands out from both rows of the other field, those agree,
/// and so does the next row of its own field, and it changed since `reference`: combing
/// comes from inter-field motion, not static horizontal edges or one-row lines.
kernel void combBlocks(
    texture2d<float, access::read> top [[texture(0)]],
    texture2d<float, access::read> bottom [[texture(1)]],
    texture2d<float, access::read> reference [[texture(2)]],
    device atomic_uint *combedBlocks [[buffer(0)]],
    constant CombParameters &p [[buffer(1)]],
    uint2 gid [[thread_position_in_grid]],
    uint lid [[thread_index_in_threadgroup]]
) {
    threadgroup atomic_uint combed;
    if (lid == 0) atomic_store_explicit(&combed, 0, memory_order_relaxed);
    threadgroup_barrier(mem_flags::mem_threadgroup);

    const int width = top.get_width();
    const int height = top.get_height();
    const int x = gid.x;
    const int y = gid.y;
    if (x < width && y >= 1 && y + 2 < height) {
        const float a = wovenLuma(top, bottom, x, y - 1);
        const float b = wovenLuma(top, bottom, x, y);
        const float c = wovenLuma(top, bottom, x, y + 1);
        const float d = wovenLuma(top, bottom, x, y + 2);
        const float t = p.threshold;
        if ((a - b) * (c - b) > t * t && abs(a - c) < t && abs(b - d) < t) {
            bool moved = p.hasReference == 0;
            for (int row = y - 1; row <= y + 1 && !moved; row++) {
                moved = abs(wovenLuma(top, bottom, x, row) - reference.read(uint2(x, row)).r) > t;
            }
            if (moved) atomic_fetch_add_explicit(&combed, 1, memory_order_relaxed);
        }
    }

    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (lid == 0 && atomic_load_explicit(&combed, memory_order_relaxed) >= p.minimumPixels) {
        atomic_fetch_add_explicit(combedBlocks, 1, memory_order_relaxed);
    }
}
