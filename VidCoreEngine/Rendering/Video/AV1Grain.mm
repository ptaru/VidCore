#import "AV1Grain.h"
#include <atomic>
#import "AV1GrainTypes.h"
#import <Metal/Metal.h>
#import <os/log.h>
#include <algorithm>
#include <dav1d/dav1d.h>

// Normative AV1 Gaussian sequence, already present in the pinned static dav1d archive; no decoder-private
// structures cross the ABI.
extern "C" const int16_t dav1d_gaussian_sequence[2048];

namespace {
struct Random {
  unsigned state;

  unsigned next(int bits) {
    unsigned feedback = (state ^ (state >> 1) ^ (state >> 3) ^ (state >> 12)) & 1;
    state = (state >> 1) | (feedback << 15);
    return state >> (16 - bits);
  }
};

// Interpolate at 8-bit coordinates first, then fill intermediate codes at native bit depth.
void curve(uint8_t *scale, int depth, const uint8_t points[][2], int count) {
  int step = 1 << (depth - 8);
  std::fill_n(scale, points[0][0] * step, points[0][1]);
  for (int i = 1; i < count; ++i) {
    int start = points[i - 1][0], length = points[i][0] - start;
    int base = points[i - 1][1];
    int slope = (points[i][1] - base) * ((65536 + length / 2) / length);
    for (int x = 0; x < length; ++x)
      scale[(start + x) * step] = base + ((x * slope + 32768) >> 16);
  }
  int last = points[count - 1][0] * step;
  std::fill(scale + last, scale + (1 << depth), points[count - 1][1]);
  if (step > 1) {
    for (int x = 0; x < last; x += step)
      for (int i = 1; i < step; ++i)
        scale[x + i] = ((step - i) * scale[x] + i * scale[x + step] + step / 2) >> (depth - 8);
  }
}

// Autoregressive filter depends on earlier entries in raster order; independent of picture size.
void makeNoise(AV1GrainTables &t, const Dav1dFilmGrainData &g, int plane) {
  auto &tile = t.noise[plane];
  int width = plane && t.subX ? 44 : 82, height = plane && t.subY ? 38 : 73;
  Random rng{g.seed ^ (plane == 0 ? 0u : plane == 1 ? 0xb524u : 0x49d8u)};
  int shift = 12 - t.depth + g.grain_scale_shift;
  for (int y = 0; y < height; ++y)
    for (int x = 0; x < width; ++x)
      tile[y][x] = (dav1d_gaussian_sequence[rng.next(11)] + ((1 << shift) >> 1)) >> shift;

  const int lag = g.ar_coeff_lag;
  const int bound = 1 << (t.depth - 1);
  const int rounding = 1 << (g.ar_coeff_shift - 1);
  for (int y = 3; y < height; ++y) {
    for (int x = 3; x < width - 3; ++x) {
      const int8_t *coefficient = plane ? g.ar_coeffs_uv[plane - 1] : g.ar_coeffs_y;
      int sum = rounding;
      for (int row = y - lag; row <= y; ++row) {
        int end = row == y ? x : x + lag + 1;
        for (int col = x - lag; col < end; ++col)
          sum += tile[row][col] * *coefficient++;
      }
      if (plane && g.num_y_points) {
        int u = ((x - 3) << t.subX) + 3, v = ((y - 3) << t.subY) + 3;
        int bits = t.subX + t.subY;
        int total = (1 << bits) >> 1;
        for (int dy = 0; dy <= t.subY; ++dy)
          for (int dx = 0; dx <= t.subX; ++dx)
            total += t.noise[0][v + dy][u + dx];
        sum += (total >> bits) * *coefficient;
      }
      tile[y][x] = std::clamp(tile[y][x] + (sum >> g.ar_coeff_shift), -bound, bound - 1);
    }
  }
}

void prepare(AV1GrainTables &t, uint8_t *blocks, const Dav1dPicture &picture) {
  const auto &g = picture.frame_hdr->film_grain.data;
  t.depth = picture.p.bpc;
  t.subX = picture.p.layout != DAV1D_PIXEL_LAYOUT_I444;
  t.subY = picture.p.layout == DAV1D_PIXEL_LAYOUT_I420;
  t.shift = g.scaling_shift;
  t.overlap = g.overlap_flag;
  t.fromLuma = g.chroma_scaling_from_luma;
  t.restricted = g.clip_to_restricted_range;
  t.identity = picture.seq_hdr->mtrx == DAV1D_MC_IDENTITY;
  t.columns = (picture.p.w + 31) / 32;
  t.enabled[0] = g.num_y_points > 0;
  if (t.enabled[0]) {
    makeNoise(t, g, 0);
    curve(t.scale[0], t.depth, g.y_points, g.num_y_points);
  }
  for (int c = 0; c < 2; ++c) {
    t.mult[c] = g.uv_mult[c];
    t.lumaMult[c] = g.uv_luma_mult[c];
    t.offset[c] = g.uv_offset[c];
    t.enabled[c + 1] = t.fromLuma || g.num_uv_points[c];
    if (!t.enabled[c + 1]) continue;
    makeNoise(t, g, c + 1);
    if (t.fromLuma && t.enabled[0]) memcpy(t.scale[c + 1], t.scale[0], 1 << t.depth);
    // Luma without points scales to nothing, and its table holds an earlier frame's.
    else if (t.fromLuma) memset(t.scale[c + 1], 0, 1 << t.depth);
    else curve(t.scale[c + 1], t.depth, g.uv_points[c], g.num_uv_points[c]);
  }
  for (unsigned row = 0; row < (picture.p.h + 31u) / 32; ++row) {
    unsigned salt = ((37 * row + 178) % 256) * 256 + (173 * row + 105) % 256;
    Random rng{g.seed ^ salt};
    for (int x = 0; x < t.columns; ++x) *blocks++ = rng.next(8);
  }
}

struct PlaneViews {
  CVMetalTextureRef textures[6] = {};
  ~PlaneViews() {
    for (auto texture : textures) if (texture) CFRelease(texture);
  }
};
} // namespace

namespace {
dispatch_group_t preparationGroup() {
  static dispatch_group_t group = dispatch_group_create();
  return group;
}
// Written once inside preparationGroup, read only after it has completed.
id<MTLComputePipelineState> sharedPipeline;
std::atomic<bool> prepared{false};
} // namespace

@implementation AV1Grain {
  id<MTLCommandQueue> _queue;
  id<MTLComputePipelineState> _pipeline;
  id<MTLBuffer> _tables, _blocks;
  CVMetalTextureCacheRef _cache;
  NSUInteger _frames;
}

+ (void)prepare {
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    dispatch_group_async(preparationGroup(), dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
      id<MTLDevice> device = MTLCreateSystemDefaultDevice();
      NSError *error = nil;
      id<MTLLibrary> library = [device newDefaultLibraryWithBundle:[NSBundle bundleForClass:AV1Grain.class]
                                                           error:&error];
      id<MTLFunction> kernel = [library newFunctionWithName:@"av1FilmGrain"];
      if (kernel) sharedPipeline = [device newComputePipelineStateWithFunction:kernel error:&error];
      if (!sharedPipeline) os_log_error(OS_LOG_DEFAULT, "AV1 Metal grain unavailable: %{public}@", error);
      prepared.store(true, std::memory_order_release);
    });
  });
}

+ (BOOL)isPrepared {
  return prepared.load(std::memory_order_acquire);
}

+ (void)waitUntilPrepared {
  [self prepare];
  dispatch_group_wait(preparationGroup(), DISPATCH_TIME_FOREVER);
}

+ (instancetype)preparedGrain {
  [self prepare];
  if (!self.isPrepared || !sharedPipeline) return nil;
  return [self new];
}

- (instancetype)init {
  if ((self = [super init])) {
    if (!AV1Grain.isPrepared || !sharedPipeline) return nil;
    _pipeline = sharedPipeline;
    id<MTLDevice> device = _pipeline.device;
    NSError *error = nil;
    _queue = [device newCommandQueue];
    _tables = [device newBufferWithLength:sizeof(AV1GrainTables) options:MTLResourceStorageModeShared];
    if (!_pipeline || !_queue || !_tables ||
        CVMetalTextureCacheCreate(NULL, NULL, device, NULL, &_cache) != kCVReturnSuccess) {
      os_log_error(OS_LOG_DEFAULT, "AV1 Metal grain unavailable: %{public}@", error);
      return nil;
    }
  }
  return self;
}

- (void)dealloc {
  if (_cache) CFRelease(_cache);
}

- (BOOL)apply:(const Dav1dPicture *)picture
         from:(CVPixelBufferRef)input to:(CVPixelBufferRef)output {
  if (_frames > 0 && (_frames % 60) == 0) {
    CVMetalTextureCacheFlush(_cache, 0);
  }
  ++_frames;
  const auto p = picture->p;
  size_t count = ((p.w + 31) / 32) * ((p.h + 31) / 32);
  if (count > _blocks.length)
    _blocks = [_queue.device newBufferWithLength:count options:MTLResourceStorageModeShared];
  if (!_blocks) return NO;
  PlaneViews views;
  MTLPixelFormat format = p.bpc == 8 ? MTLPixelFormatR8Unorm : MTLPixelFormatR16Unorm;
  for (int i = 0; i < 6; ++i) {
    CVPixelBufferRef buffer = i < 3 ? input : output;
    int plane = i % 3;
    NSDictionary *usage = @{(id)kCVMetalTextureUsage: @(i < 3 ? MTLTextureUsageShaderRead
                                                             : MTLTextureUsageShaderWrite)};
    if (CVMetalTextureCacheCreateTextureFromImage(NULL, _cache, buffer, (__bridge CFDictionaryRef)usage,
          format, CVPixelBufferGetWidthOfPlane(buffer, plane), CVPixelBufferGetHeightOfPlane(buffer, plane),
          plane, &views.textures[i]) || !CVMetalTextureGetTexture(views.textures[i])) return NO;
  }
  prepare(*static_cast<AV1GrainTables *>(_tables.contents), (uint8_t *)_blocks.contents, *picture);
  id<MTLCommandBuffer> command = [_queue commandBuffer];
  id<MTLComputeCommandEncoder> encoder = [command computeCommandEncoder];
  if (!encoder) return NO;
  encoder.label = @"AV1 film grain";
  [encoder setComputePipelineState:_pipeline];
  for (int i = 0; i < 6; ++i)
    [encoder setTexture:CVMetalTextureGetTexture(views.textures[i]) atIndex:i];
  [encoder setBuffer:_tables offset:0 atIndex:0];
  [encoder setBuffer:_blocks offset:0 atIndex:1];
  size_t width = CVPixelBufferGetWidthOfPlane(input, 1);
  size_t height = CVPixelBufferGetHeightOfPlane(input, 1);
  [encoder dispatchThreadgroups:MTLSizeMake((width + 15) / 16, (height + 15) / 16, 1)
          threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
  [encoder endEncoding];
  // Finish before handing the picture to independent system/Metal consumers; the decoder can still use
  // dav1d's CPU path on failure.
  [command commit];
  [command waitUntilCompleted];
  return command.status == MTLCommandBufferStatusCompleted;
}
@end
