#import "SoftwareFramePool.h"
#import "FFmpegDecoder.h"
#import "SoftwarePlanarFormat.h"
extern "C" {
#include <libavcodec/avcodec.h>
#include <dav1d/picture.h>
}
#include <algorithm>
#include <utility>
#include <atomic>

@implementation SoftwareDecodeStatistics {
  std::atomic<NSInteger> _fallback[SoftwareFallbackReasonCount];
  std::atomic<int64_t> _converted, _packed, _cpuGrain;
  std::atomic<NSInteger> _allocations, _surfaces, _pools, _live, _peak;
}
- (void)recordFallback:(SoftwareFallbackReason)reason {
  if (reason >= 0 && reason < SoftwareFallbackReasonCount)
    _fallback[reason].fetch_add(1, std::memory_order_relaxed);
}
- (void)addConvertedBytes:(int64_t)bytes { _converted.fetch_add(bytes, std::memory_order_relaxed); }
- (void)addPackedBytes:(int64_t)bytes { _packed.fetch_add(bytes, std::memory_order_relaxed); }
- (void)addCPUGrainBytes:(int64_t)bytes { _cpuGrain.fetch_add(bytes, std::memory_order_relaxed); }
- (void)recordAllocationCreatingSurface:(BOOL)created {
  _allocations.fetch_add(1, std::memory_order_relaxed);
  if (created) _surfaces.fetch_add(1, std::memory_order_relaxed);
}
- (void)recordPoolCreated { _pools.fetch_add(1, std::memory_order_relaxed); }
- (void)setLive:(NSInteger)live {
  _live.store(live, std::memory_order_relaxed);
  NSInteger peak = _peak.load(std::memory_order_relaxed);
  while (live > peak && !_peak.compare_exchange_weak(peak, live, std::memory_order_relaxed)) {}
}
- (SoftwareDecodeCounters)snapshot {
  SoftwareDecodeCounters c = {};
  for (int i = 0; i < SoftwareFallbackReasonCount; ++i)
    c.fallbackFrames[i] = _fallback[i].load(std::memory_order_relaxed);
  c.convertedBytes = _converted.load(std::memory_order_relaxed);
  c.packedBytes = _packed.load(std::memory_order_relaxed);
  c.cpuGrainBytes = _cpuGrain.load(std::memory_order_relaxed);
  c.poolAllocations = _allocations.load(std::memory_order_relaxed);
  c.poolSurfacesCreated = _surfaces.load(std::memory_order_relaxed);
  c.poolsCreated = _pools.load(std::memory_order_relaxed);
  c.poolLive = _live.load(std::memory_order_relaxed);
  c.poolPeakLive = _peak.load(std::memory_order_relaxed);
  return c;
}
@end

static int64_t pictureBytes(CVPixelBufferRef pixels) {
  IOSurfaceRef io = CVPixelBufferGetIOSurface(pixels);
  if (io) return (int64_t)IOSurfaceGetAllocSize(io);
  return (int64_t)CVPixelBufferGetDataSize(pixels);
}

// Each AVBuffer owns a locked pool buffer until final release; a decoder can
// discard a picture without ever handing it to the presenter, or keep it as a
// reference picture across multiple outputs.
@interface SoftwareSurface : NSObject
@property(nonatomic) CVPixelBufferRef pixels;
@property(nonatomic) BOOL locked;
- (void)recordPlane:(int)index data:(uint8_t *)data linesize:(int)linesize;
- (BOOL)matchesPlane:(int)index data:(const uint8_t *)data linesize:(int)linesize;
- (void)unlock;
@end

@implementation SoftwareSurface {
  uint8_t *_planeData[3];
  int _planeLinesize[3];
}
- (void)recordPlane:(int)index data:(uint8_t *)data linesize:(int)linesize {
  _planeData[index] = data;
  _planeLinesize[index] = linesize;
}
- (BOOL)matchesPlane:(int)index data:(const uint8_t *)data linesize:(int)linesize {
  return _planeData[index] == data && _planeLinesize[index] == linesize;
}
- (void)unlock {
  if (_locked) {
    CVPixelBufferUnlockBaseAddress(_pixels, 0);
    _locked = NO;
  }
}
- (void)dealloc {
  [self unlock];
  CVPixelBufferRelease(_pixels);
}
@end

// Pin the FFmpeg reference too: retaining only the IOSurface would let the decoder see a
// writable reference picture while Metal samples it.
@interface SoftwarePictureLease : NSObject
@property(nonatomic) AVBufferRef *reference;
@property(nonatomic) CVPixelBufferRef standard;
@property(nonatomic, strong) SoftwareDecodeStatistics *statistics;
@end
@implementation SoftwarePictureLease
- (void)dealloc {
  av_buffer_unref(&_reference);
  if (_standard) CVPixelBufferRelease(_standard);
}
@end

namespace {
// One Core Video pool and the geometry it was created for.
struct PoolSlot {
  CVPixelBufferPoolRef pool = NULL;
  OSType format = 0;
  int width = 0, height = 0, right = 0, bottom = 0;
  NSMutableSet<NSNumber *> *surfaceIDs = [NSMutableSet set];
  bool matches(OSType f, int w, int h, int r, int b) const {
    return pool && f == format && w == width && h == height && r == right && b == bottom;
  }
  void reset() {
    if (pool) CVPixelBufferPoolRelease(pool);
    pool = NULL;
    [surfaceIDs removeAllObjects];
  }
};
} // namespace

@implementation SoftwareFramePool {
  // FFmpeg serialises get_buffer2 calls even across frame workers and dav1d allocates on
  // the calling thread, so slots need no lock. Keep previous geometry so resizing or
  // adaptive variant switches reuse surfaces.
  PoolSlot _current, _previous;
  // Output and final release can race allocation; only interpret our own buffers, never
  // a foreign decoder's AVBuffer opaque value as an object.
  NSMutableDictionary<NSValue *, SoftwareSurface *> *_live;
}

- (instancetype)init {
  if ((self = [super init])) {
    _live = [NSMutableDictionary dictionary];
  }
  return self;
}

- (void)dealloc {
  _current.reset();
  _previous.reset();
}

static int allocatePicture(AVCodecContext *context, AVFrame *frame, int flags) {
  @autoreleasepool {
    SoftwareFramePool *pool = (__bridge SoftwareFramePool *)context->opaque;
    if ([pool allocate:frame context:context]) return 0;
    return avcodec_default_get_buffer2(context, frame, flags);
  }
}

- (void)installOn:(AVCodecContext *)context {
  if (!(context->codec->capabilities & AV_CODEC_CAP_DR1)) return;
  context->opaque = (__bridge void *)self;
  context->get_buffer2 = allocatePicture;
  _installed = YES;
}

- (SoftwareFallbackReason)fallbackReasonForFrame:(const AVFrame *)frame {
  const auto *layout = SoftwarePlanarFormat::forFrame(frame->format);
  if (!layout) return SoftwareFallbackReasonUnsupportedFormat;
  if (!_allowsPrivateFormats && frame->format != AV_PIX_FMT_YUV420P &&
      frame->format != AV_PIX_FMT_YUVJ420P)
    return SoftwareFallbackReasonStandardFormatRequired;
  if ((frame->width % layout->horizontal) || (frame->height % layout->vertical))
    return SoftwareFallbackReasonOddDimensions;
  return SoftwareFallbackReasonAllocationFailed;
}

static void releasePicture(void *opaque, uint8_t *data) {
  @autoreleasepool {
    SoftwareFramePool *owner = (__bridge_transfer SoftwareFramePool *)opaque;
    @synchronized (owner->_live) {
      [owner->_live removeObjectForKey:[NSValue valueWithPointer:data]];
      [owner.statistics setLive:owner->_live.count];
    }
  }
}

- (BOOL)allocate:(AVFrame *)frame context:(AVCodecContext *)context {
  if (frame->format != context->pix_fmt || frame->buf[0]) return NO;
  // H.264 may request a full macroblock grid for a cropped picture; keep CV dimensions
  // visible and put extra rows outside that rect.
  int width = context->width, height = context->height;
  int w = frame->width, h = frame->height;
  if (width <= 0 || height <= 0 || width > w || height > h ||
      w > 32768 || h > 32768) return NO;
  int alignment[AV_NUM_DATA_POINTERS] = {};
  avcodec_align_dimensions2(context, &w, &h, alignment);
  return [self allocate:frame width:width height:height paddedWidth:w paddedHeight:h
              alignment:alignment dav1d:NO];
}

- (BOOL)allocateDav1dPicture:(AVFrame *)frame {
  int alignment[3] = {DAV1D_PICTURE_ALIGNMENT, DAV1D_PICTURE_ALIGNMENT, DAV1D_PICTURE_ALIGNMENT};
  return [self allocate:frame width:frame->width height:frame->height
            paddedWidth:FFALIGN(frame->width, 128) paddedHeight:FFALIGN(frame->height, 128)
              alignment:alignment dav1d:YES];
}

- (BOOL)allocate:(AVFrame *)frame width:(int)width height:(int)height
     paddedWidth:(int)w paddedHeight:(int)h alignment:(const int *)alignment dav1d:(BOOL)dav1d {
  const auto *layout = SoftwarePlanarFormat::forFrame(frame->format);
  if (!layout || (width % layout->horizontal) || (height % layout->vertical)) return NO;
  if (!_allowsPrivateFormats && frame->format != AV_PIX_FMT_YUV420P &&
      frame->format != AV_PIX_FMT_YUVJ420P) return NO;
  bool full = frame->format != layout->avFormat || frame->color_range == AVCOL_RANGE_JPEG ||
              (frame->color_range == AVCOL_RANGE_UNSPECIFIED && _streamFullRange);
  OSType format = layout->registeredType(full);
  if (!format) return NO;
  size_t sampleBytes = layout->depth == 8 ? 1 : 2;

  int right = w - width, bottom = h - height + 4;
  if (!_current.matches(format, width, height, right, bottom)) {
    std::swap(_current, _previous);
  }
  if (!_current.matches(format, width, height, right, bottom)) {
    NSDictionary *attributes = @{
      (id)kCVPixelBufferWidthKey: @(width), (id)kCVPixelBufferHeightKey: @(height),
      (id)kCVPixelBufferPixelFormatTypeKey: @(format),
      (id)kCVPixelBufferExtendedPixelsRightKey: @(right),
      (id)kCVPixelBufferExtendedPixelsBottomKey: @(bottom),
      (id)kCVPixelBufferBytesPerRowAlignmentKey: @64,
      (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
      (id)kCVPixelBufferMetalCompatibilityKey: @YES
    };
    _current.reset();
    if (CVPixelBufferPoolCreate(NULL, NULL, (__bridge CFDictionaryRef)attributes, &_current.pool))
      return NO;
    [_statistics recordPoolCreated];
    _current.format = format;
    _current.width = width;
    _current.height = height;
    _current.right = right;
    _current.bottom = bottom;
  }

  CVPixelBufferRef pixels = NULL;
  if (CVPixelBufferPoolCreatePixelBuffer(NULL, _current.pool, &pixels)) return NO;
  SoftwareSurface *surface = [SoftwareSurface new];
  surface.pixels = pixels;
  IOSurfaceRef io = CVPixelBufferGetIOSurface(pixels);
  if (!io || CVPixelBufferGetPixelFormatType(pixels) != format ||
      CVPixelBufferGetPlaneCount(pixels) != 3 ||
      CVPixelBufferLockBaseAddress(pixels, 0)) return NO;
  surface.locked = YES;
  uint8_t *data[3];
  int lines[3];
  uintptr_t end = (uintptr_t)IOSurfaceGetBaseAddress(io) + IOSurfaceGetAllocSize(io);
  for (int i = 2; i >= 0; --i) {
    data[i] = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pixels, i);
    size_t stride = CVPixelBufferGetBytesPerRowOfPlane(pixels, i);
    size_t align = std::max(1, alignment[i]);
    int sx = i ? layout->horizontal : 1, sy = i ? layout->vertical : 1;
    size_t rows = (h + sy - 1) / sy;
    size_t rowBytes = sampleBytes * ((w + sx - 1) / sx);
    if (CVPixelBufferGetWidthOfPlane(pixels, i) != width / sx ||
        CVPixelBufferGetHeightOfPlane(pixels, i) != height / sy) return NO;
    uintptr_t start = (uintptr_t)data[i];
    if (!start || start >= end || start % align || stride % align ||
        stride > INT_MAX || stride < rowBytes ||
        end - start < rows * stride + 64) return NO;
    // dav1d's CPU grain fallback requires identical input and output strides.
    if (dav1d && stride != rowBytes) return NO;
    lines[i] = (int)stride;
    [surface recordPlane:i data:data[i] linesize:lines[i]];
    end = start;
  }

  size_t size = (uintptr_t)IOSurfaceGetBaseAddress(io) + IOSurfaceGetAllocSize(io) - end;
  void *owner = (__bridge_retained void *)self;
  AVBufferRef *ref = av_buffer_create(data[0], size, releasePicture, owner, 0);
  if (!ref) {
    CFRelease(owner);
    return NO;
  }
  @synchronized (_live) {
    _live[[NSValue valueWithPointer:data[0]]] = surface;
    [_statistics setLive:_live.count];
  }
  NSNumber *surfaceID = @(IOSurfaceGetID(io));
  BOOL created = ![_current.surfaceIDs containsObject:surfaceID];
  if (created) [_current.surfaceIDs addObject:surfaceID];
  [_statistics recordAllocationCreatingSurface:created];
  frame->buf[0] = ref;
  for (int i = 0; i < 3; ++i) {
    frame->data[i] = data[i];
    frame->linesize[i] = lines[i];
  }
  return YES;
}

- (CVPixelBufferRef)copyPicture:(AVFrame *)frame {
  if (!frame->buf[0] || av_buffer_get_opaque(frame->buf[0]) != (__bridge void *)self)
    return NULL;
  SoftwareSurface *surface;
  @synchronized (_live) {
    surface = _live[[NSValue valueWithPointer:frame->buf[0]->data]];
  }
  if (!surface) return NULL;
  CVPixelBufferRef pixels = surface.pixels;
  const auto *layout = SoftwarePlanarFormat::forFrame(frame->format);
  OSType type = CVPixelBufferGetPixelFormatType(pixels);
  if (!layout || (type != layout->video && type != layout->full) ||
      frame->width != CVPixelBufferGetWidth(pixels) ||
      frame->height != CVPixelBufferGetHeight(pixels)) return NULL;
  for (int i = 0; i < 3; ++i) {
    if (![surface matchesPlane:i data:frame->data[i] linesize:frame->linesize[i]]) return NULL;
  }
  // Keep `surface` locked while `frame->buf[0]` is alive so reference-frame readers and
  // repeated `copyPicture:` calls remain valid; `SoftwareSurface -dealloc` unlocks on release.
  // A separate view avoids a retain cycle through the pool buffer and keeps per-output
  // colour attachments independent for repeated reference frames.
  CVPixelBufferRef view = NULL;
  if (CVPixelBufferCreateWithIOSurface(NULL, CVPixelBufferGetIOSurface(pixels), NULL, &view))
    return NULL;
  SoftwarePictureLease *lease = [SoftwarePictureLease new];
  lease.reference = av_buffer_ref(frame->buf[0]);
  lease.statistics = _statistics;
  if (!lease.reference) {
    CVPixelBufferRelease(view);
    return NULL;
  }
  CVBufferSetAttachment(view, CFSTR("VidCoreSoftwareLease"), (__bridge CFTypeRef)lease,
                        kCVAttachmentMode_ShouldNotPropagate);
  return view;
}

// A frame can be redrawn many times while paused; cache the compatibility picture on its
// lease, serialising only requests for that frame.
+ (CVPixelBufferRef)copyStandard:(CVPixelBufferRef)pixels {
  OSType type = CVPixelBufferGetPixelFormatType(pixels);
  const auto *layout = SoftwarePlanarFormat::forPrivateType(type);
  if (!layout) return NULL;
  SoftwarePictureLease *lease = CFBridgingRelease(
      CVBufferCopyAttachment(pixels, CFSTR("VidCoreSoftwareLease"), NULL));
  if (![lease isKindOfClass:SoftwarePictureLease.class]) return NULL;
  @synchronized (lease) {
    if (!lease.standard) {
      if (CVPixelBufferLockBaseAddress(pixels, kCVPixelBufferLock_ReadOnly)) return NULL;
      lease.standard = layout->copyStandard(pixels, type == layout->full);
      CVPixelBufferUnlockBaseAddress(pixels, kCVPixelBufferLock_ReadOnly);
      if (!lease.standard) return NULL;
      [lease.statistics addPackedBytes:pictureBytes(lease.standard)];
      CVBufferPropagateAttachments(pixels, lease.standard);
    }
    return CVPixelBufferRetain(lease.standard);
  }
}
@end
