// AVMediaType collides between AVFoundation and FFmpeg.
#define AVMediaType FFmpegAVMediaType
#import "FFmpegBridge.h"
#undef AVMediaType

#import "PixelFormatConverter.h"

@interface PixelFormatConverter ()
@property(nonatomic, assign) SwsContext *swsContext;
@property(nonatomic, assign) int swsWidth;
@property(nonatomic, assign) int swsHeight;
@property(nonatomic, assign) enum AVPixelFormat swsFormat;
@property(nonatomic, assign) CVPixelBufferPoolRef i420BufferPool;
@property(nonatomic, assign) CVPixelBufferPoolRef p010BufferPool;
@property(nonatomic, assign) int i420PoolWidth;
@property(nonatomic, assign) int i420PoolHeight;
@property(nonatomic, assign) int p010PoolWidth;
@property(nonatomic, assign) int p010PoolHeight;
@property(nonatomic, assign) BOOL hasCreatedP010Pool;
@end

@implementation PixelFormatConverter

- (instancetype)init {
  self = [super init];
  if (self) {
    _swsContext = NULL;
    _swsWidth = 0;
    _swsHeight = 0;
    _swsFormat = AV_PIX_FMT_NONE;
    _i420BufferPool = NULL;
    _p010BufferPool = NULL;
    _i420PoolWidth = 0;
    _i420PoolHeight = 0;
    _p010PoolWidth = 0;
    _p010PoolHeight = 0;
    _hasCreatedP010Pool = NO;
  }
  return self;
}

- (void)dealloc {
  [self cleanup];
}

- (nullable CVPixelBufferRef)convertFrame:(AVFrame *)frame {
  // Copy YUV420P directly to avoid CPU sws_scale overhead.

  CVPixelBufferRef pixelBuffer = NULL;

  if (frame->format == AV_PIX_FMT_YUV420P) {
    pixelBuffer = [self convertYUV420PFrame:frame];
    return pixelBuffer;
  }

  // 10-bit YUV420P10LE: output P010 to preserve HDR data.
  if (frame->format == AV_PIX_FMT_YUV420P10LE) {
    pixelBuffer = [self convertYUV420P10LEFrame:frame];
    return pixelBuffer;
  }

  return [self convertOtherFormatFrame:frame];
}

#pragma mark - Private Conversion Methods

static BOOL ChromaPlaneFits(CVPixelBufferRef buffer, size_t plane,
                           size_t width, size_t height, size_t bytesPerPixel) {
  return CVPixelBufferGetWidthOfPlane(buffer, plane) >= width &&
         CVPixelBufferGetHeightOfPlane(buffer, plane) >= height &&
         CVPixelBufferGetBytesPerRowOfPlane(buffer, plane) >= width * bytesPerPixel;
}

/// Copies planes into an IOSurface-backed pool buffer that Metal can sample.
- (nullable CVPixelBufferRef)convertYUV420PFrame:(AVFrame *)frame {

  if (!_i420BufferPool || _i420PoolWidth != frame->width ||
      _i420PoolHeight != frame->height) {
    if (_i420BufferPool) {
      CVPixelBufferPoolRelease(_i420BufferPool);
      _i420BufferPool = NULL;
    }

    NSDictionary *poolAttributes =
        @{(__bridge NSString *)kCVPixelBufferPoolMinimumBufferCountKey : @2};

    NSDictionary *pixelBufferAttributes = @{
      (__bridge NSString *)kCVPixelBufferWidthKey : @(frame->width),
      (__bridge NSString *)kCVPixelBufferHeightKey : @(frame->height),
      (__bridge NSString *)
      kCVPixelBufferPixelFormatTypeKey : @(kCVPixelFormatType_420YpCbCr8Planar),
      (__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey : @{},
      (__bridge NSString *)kCVPixelBufferMetalCompatibilityKey : @YES
    };

    CVReturn status = CVPixelBufferPoolCreate(
        kCFAllocatorDefault, (__bridge CFDictionaryRef)poolAttributes,
        (__bridge CFDictionaryRef)pixelBufferAttributes, &_i420BufferPool);

    if (status != kCVReturnSuccess) {
      return NULL;
    }

    _i420PoolWidth = frame->width;
    _i420PoolHeight = frame->height;
  }

  CVPixelBufferRef pixelBuffer = NULL;
  CVReturn status =
      CVPixelBufferPoolCreatePixelBuffer(NULL, _i420BufferPool, &pixelBuffer);
  if (status != kCVReturnSuccess) {
    return NULL;
  }

  const int uvHeight = AV_CEIL_RSHIFT(frame->height, 1);
  const int uvWidth = AV_CEIL_RSHIFT(frame->width, 1);
  if (!ChromaPlaneFits(pixelBuffer, 1, uvWidth, uvHeight, 1) ||
      !ChromaPlaneFits(pixelBuffer, 2, uvWidth, uvHeight, 1) ||
      CVPixelBufferLockBaseAddress(pixelBuffer, 0) != kCVReturnSuccess) {
    CVPixelBufferRelease(pixelBuffer);
    return NULL;
  }

  uint8_t *yDest =
      (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0);
  size_t yDestStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0);
  const uint8_t *ySrc = frame->data[0];
  int ySrcStride = frame->linesize[0];

  for (int row = 0; row < frame->height; row++) {
    memcpy(yDest + row * yDestStride, ySrc + row * ySrcStride, frame->width);
  }


  uint8_t *uDest =
      (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1);
  size_t uDestStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1);
  const uint8_t *uSrc = frame->data[1];
  int uSrcStride = frame->linesize[1];

  for (int row = 0; row < uvHeight; row++) {
    memcpy(uDest + row * uDestStride, uSrc + row * uSrcStride, uvWidth);
  }

  uint8_t *vDest =
      (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 2);
  size_t vDestStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 2);
  const uint8_t *vSrc = frame->data[2];
  int vSrcStride = frame->linesize[2];

  for (int row = 0; row < uvHeight; row++) {
    memcpy(vDest + row * vDestStride, vSrc + row * vSrcStride, uvWidth);
  }

  CVPixelBufferUnlockBaseAddress(pixelBuffer, 0);
  return pixelBuffer;
}

- (nullable CVPixelBufferRef)convertYUV420P10LEFrame:(AVFrame *)frame {
  // Pool P010 buffers lazily on the first 10-bit frame to avoid 4K HDR allocation churn.
  if (!_hasCreatedP010Pool || !_p010BufferPool || _p010PoolWidth != frame->width ||
      _p010PoolHeight != frame->height) {
    if (_p010BufferPool) {
      CVPixelBufferPoolRelease(_p010BufferPool);
      _p010BufferPool = NULL;
    }

    NSDictionary *poolAttributes =
        @{(__bridge NSString *)kCVPixelBufferPoolMinimumBufferCountKey : @2};

    NSDictionary *pixelBufferAttributes = @{
      (__bridge NSString *)kCVPixelBufferWidthKey : @(frame->width),
      (__bridge NSString *)kCVPixelBufferHeightKey : @(frame->height),
      (__bridge NSString *)kCVPixelBufferPixelFormatTypeKey :
          @(kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange),
      (__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey : @{},
      (__bridge NSString *)kCVPixelBufferMetalCompatibilityKey : @YES
    };

    CVReturn status = CVPixelBufferPoolCreate(
        kCFAllocatorDefault, (__bridge CFDictionaryRef)poolAttributes,
        (__bridge CFDictionaryRef)pixelBufferAttributes, &_p010BufferPool);

    if (status != kCVReturnSuccess) {
      return NULL;
    }

    _p010PoolWidth = frame->width;
    _p010PoolHeight = frame->height;
    _hasCreatedP010Pool = YES;
  }

  CVPixelBufferRef pixelBuffer = NULL;
  CVReturn status =
      CVPixelBufferPoolCreatePixelBuffer(NULL, _p010BufferPool, &pixelBuffer);
  if (status != kCVReturnSuccess) {
    return NULL;
  }

  const int uvHeight = AV_CEIL_RSHIFT(frame->height, 1);
  const int uvWidth = AV_CEIL_RSHIFT(frame->width, 1);
  if (!ChromaPlaneFits(pixelBuffer, 1, uvWidth, uvHeight, 4) ||
      CVPixelBufferLockBaseAddress(pixelBuffer, 0) != kCVReturnSuccess) {
    CVPixelBufferRelease(pixelBuffer);
    return NULL;
  }

  // Y plane: 16-bit MSB-aligned P010, 10-bit LE shifted left 6.
  uint16_t *yDest =
      (uint16_t *)CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0);
  size_t yDestBytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0);
  const uint16_t *ySrc = (const uint16_t *)frame->data[0];
  int ySrcStride = frame->linesize[0] / 2;

  for (int row = 0; row < frame->height; row++) {
    const uint16_t *srcRow = ySrc + row * ySrcStride;
    uint16_t *dstRow = (uint16_t *)((uint8_t *)yDest + row * yDestBytesPerRow);

    int col = 0;
    for (; col + 4 <= frame->width; col += 4) {
      dstRow[col] = srcRow[col] << 6;
      dstRow[col + 1] = srcRow[col + 1] << 6;
      dstRow[col + 2] = srcRow[col + 2] << 6;
      dstRow[col + 3] = srcRow[col + 3] << 6;
    }
    for (; col < frame->width; col++) {
      dstRow[col] = srcRow[col] << 6;
    }
  }

  uint16_t *uvDest =
      (uint16_t *)CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1);
  size_t uvDestBytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1);
  const uint16_t *uSrc = (const uint16_t *)frame->data[1];
  const uint16_t *vSrc = (const uint16_t *)frame->data[2];
  int uSrcStride = frame->linesize[1] / 2;
  int vSrcStride = frame->linesize[2] / 2;

  for (int row = 0; row < uvHeight; row++) {
    const uint16_t *uRow = uSrc + row * uSrcStride;
    const uint16_t *vRow = vSrc + row * vSrcStride;
    uint16_t *dstRow =
        (uint16_t *)((uint8_t *)uvDest + row * uvDestBytesPerRow);

    for (int col = 0; col < uvWidth; col++) {
      dstRow[col * 2] = uRow[col] << 6;
      dstRow[col * 2 + 1] = vRow[col] << 6;
    }
  }

  CVPixelBufferUnlockBaseAddress(pixelBuffer, 0);
  return pixelBuffer;
}

- (nullable CVPixelBufferRef)convertOtherFormatFrame:(AVFrame *)frame {
  // Fallback path: most software decoding outputs YUV420P.
  if (!_swsContext || _swsWidth != frame->width || _swsHeight != frame->height ||
      _swsFormat != (enum AVPixelFormat)frame->format) {
    if (_swsContext) {
      sws_freeContext(_swsContext);
      _swsContext = NULL;
    }
    _swsContext = sws_getContext(frame->width, frame->height,
                                 (enum AVPixelFormat)frame->format,
                                 frame->width, frame->height, AV_PIX_FMT_NV12,
                                 SWS_BILINEAR, NULL, NULL, NULL);
    if (!_swsContext) {
      _swsWidth = 0;
      _swsHeight = 0;
      _swsFormat = AV_PIX_FMT_NONE;
      return NULL;
    }
    _swsWidth = frame->width;
    _swsHeight = frame->height;
    _swsFormat = (enum AVPixelFormat)frame->format;
  }

  NSDictionary *nv12Attributes = @{
    (__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey : @{},
    (__bridge NSString *)kCVPixelBufferMetalCompatibilityKey : @YES
  };

  CVPixelBufferRef pixelBuffer = NULL;
  CVReturn status = CVPixelBufferCreate(
      kCFAllocatorDefault, frame->width, frame->height,
      kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
      (__bridge CFDictionaryRef)nv12Attributes, &pixelBuffer);

  if (status != kCVReturnSuccess) {
    return NULL;
  }

  if (CVPixelBufferLockBaseAddress(pixelBuffer, 0) != kCVReturnSuccess) {
    CVPixelBufferRelease(pixelBuffer);
    return NULL;
  }

  uint8_t *yPlane =
      (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0);
  uint8_t *uvPlane =
      (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1);
  int yStride = (int)CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0);
  int uvStride = (int)CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1);

  uint8_t *destData[2] = {yPlane, uvPlane};
  int destLinesize[2] = {yStride, uvStride};

  sws_scale(_swsContext, (const uint8_t *const *)frame->data, frame->linesize,
            0, frame->height, destData, destLinesize);

  CVPixelBufferUnlockBaseAddress(pixelBuffer, 0);

  return pixelBuffer;
}

- (void)cleanup {
  if (_swsContext) {
    sws_freeContext(_swsContext);
    _swsContext = NULL;
  }
  _swsWidth = 0;
  _swsHeight = 0;
  _swsFormat = AV_PIX_FMT_NONE;

  if (_i420BufferPool) {
    CVPixelBufferPoolFlush(_i420BufferPool,
                           kCVPixelBufferPoolFlushExcessBuffers);
    CVPixelBufferPoolRelease(_i420BufferPool);
    _i420BufferPool = NULL;
  }

  if (_p010BufferPool) {
    CVPixelBufferPoolFlush(_p010BufferPool,
                           kCVPixelBufferPoolFlushExcessBuffers);
    CVPixelBufferPoolRelease(_p010BufferPool);
    _p010BufferPool = NULL;
    _hasCreatedP010Pool = NO;
  }

  _i420PoolWidth = 0;
  _i420PoolHeight = 0;
  _p010PoolWidth = 0;
  _p010PoolHeight = 0;
}

@end
