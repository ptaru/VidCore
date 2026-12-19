#import "LibASSRenderer.h"
#import "FFmpegDemuxer.h"

extern "C" {
#include <ass/ass.h>
}

@implementation LibASSRenderer {
  ASS_Library *_assLibrary;
  ASS_Renderer *_assRenderer;
  ASS_Track *_assTrack;

  CGSize _storageSize;
  double _aspect;

  CGSize _lastSize;
  CGFloat _lastScale;
  dispatch_queue_t _renderQueue;

  double _fontScale;
  double _position;
  NSString *_font;

  CGImageRef _cachedImage;
  uint8_t *_pixelBuffer;
  size_t _pixelBufferSize;
}

- (instancetype)initWithFontAttachments:(NSArray<FFmpegFontAttachment *> *)fonts {
  self = [super init];
  if (self) {
    _renderQueue =
        dispatch_queue_create("com.vidpreview.libass", DISPATCH_QUEUE_SERIAL);

    _assLibrary = ass_library_init();
    if (!_assLibrary) {
      return nil;
    }

    for (FFmpegFontAttachment *font in fonts) {
      ass_add_font(_assLibrary, font.filename.UTF8String,
                   (const char *)font.data.bytes, (int)font.data.length);
    }

    _assRenderer = ass_renderer_init(_assLibrary);
    if (!_assRenderer) {
      return nil;
    }

    ass_set_fonts(_assRenderer, NULL, "sans-serif", ASS_FONTPROVIDER_AUTODETECT,
                  NULL, 1);

    _fontScale = 1;
    _assTrack = ass_new_track(_assLibrary);
    if (!_assTrack) {
      return nil;
    }
  }
  return self;
}

- (void)dealloc {
  if (_assTrack)
    ass_free_track(_assTrack);
  if (_assRenderer)
    ass_renderer_done(_assRenderer);
  if (_assLibrary)
    ass_library_done(_assLibrary);
  if (_cachedImage)
    CGImageRelease(_cachedImage);
  if (_pixelBuffer)
    free(_pixelBuffer);
}

- (void)configureWithHeader:(NSString *)header {
  if (!header || header.length == 0)
    return;

  dispatch_sync(_renderQueue, ^{
    const char *data = [header cStringUsingEncoding:NSUTF8StringEncoding];
    if (data) {
      ass_process_codec_private(_assTrack, (char *)data, (int)strlen(data));
    }
  });
}

- (void)applyStorageSize:(CGSize)storageSize aspect:(double)aspect {
  if (CGSizeEqualToSize(storageSize, _storageSize) && aspect == _aspect)
    return;
  _storageSize = storageSize;
  _aspect = aspect;

  if (storageSize.width > 0 && storageSize.height > 0) {
    ass_set_storage_size(_assRenderer, (int)storageSize.width,
                         (int)storageSize.height);
  }
  if (aspect > 0)
    ass_set_pixel_aspect(_assRenderer, aspect);
}

- (void)applyAppearanceWithScale:(double)scale position:(double)position
                           font:(NSString *)font {
  if (scale == _fontScale && position == _position &&
      (font == _font || [font isEqualToString:_font]))
    return;

  _fontScale = scale;
  _position = position;
  _font = [font copy];
  ass_set_font_scale(_assRenderer, scale);
  ass_set_line_position(_assRenderer, position);

  if (font.length) {
    ASS_Style style = {};
    char name[] = "Default";
    style.Name = name;
    style.FontName = const_cast<char *>(font.UTF8String);
    ass_set_selective_style_override(_assRenderer, &style);
  }
  ass_set_selective_style_override_enabled(
      _assRenderer, font.length ? ASS_OVERRIDE_BIT_FONT_NAME : ASS_OVERRIDE_DEFAULT);
}

- (void)processPacket:(NSData *)data pts:(double)pts duration:(double)duration {
  if (!data.length || !isfinite(pts) || !isfinite(duration) || duration <= 0)
    return;

  dispatch_async(_renderQueue, ^{
    ass_process_chunk(self->_assTrack, (const char *)data.bytes, (int)data.length,
                      llround(pts * 1000), llround(duration * 1000));
  });
}

- (void)flush {
  dispatch_async(_renderQueue, ^{
    ass_flush_events(self->_assTrack);
    if (self->_cachedImage) {
      CGImageRelease(self->_cachedImage);
      self->_cachedImage = NULL;
    }
  });
}

- (CGImageRef)renderAtTimestamp:(double)timestamp
                           size:(CGSize)size
                          scale:(CGFloat)scale
                    storageSize:(CGSize)storageSize
                         aspect:(double)aspect
                      fontScale:(double)fontScale
                       position:(double)position
                           font:(NSString *)font {
  if (size.width * scale < 1 || size.height * scale < 1 || !isfinite(timestamp)) {
    return NULL;
  }

  __block CGImageRef resultImage = NULL;

  dispatch_sync(_renderQueue, ^{
    [self applyStorageSize:storageSize aspect:aspect];
    [self applyAppearanceWithScale:fontScale position:position font:font];
    long long now_ms = (long long)(timestamp * 1000);

    BOOL sizeChanged =
        !CGSizeEqualToSize(size, self->_lastSize) || scale != self->_lastScale;
    if (sizeChanged) {
      ass_set_frame_size(self->_assRenderer, (int)(size.width * scale),
                         (int)(size.height * scale));
      self->_lastSize = size;
      self->_lastScale = scale;

      if (self->_cachedImage) {
        CGImageRelease(self->_cachedImage);
        self->_cachedImage = NULL;
      }
    }

    int changed = 0;
    ASS_Image *img =
        ass_render_frame(self->_assRenderer, self->_assTrack, now_ms, &changed);

    if (!changed && self->_cachedImage && !sizeChanged) {
      resultImage = CGImageRetain(self->_cachedImage);
      return;
    }

    if (!img) {
      if (self->_cachedImage) {
        CGImageRelease(self->_cachedImage);
        self->_cachedImage = NULL;
      }
      return;
    }

    int width = (int)(size.width * scale);
    int height = (int)(size.height * scale);
    size_t newSize = width * height * 4;

    if (!self->_pixelBuffer || self->_pixelBufferSize < newSize) {
      if (self->_pixelBuffer)
        free(self->_pixelBuffer);
      self->_pixelBuffer = (uint8_t *)calloc(1, newSize);
      self->_pixelBufferSize = newSize;
    } else {
      memset(self->_pixelBuffer, 0, newSize);
    }

    ASS_Image *curr = img;
    while (curr) {
      if (curr->w > 0 && curr->h > 0) {
        uint32_t color = curr->color;
        uint8_t r = (color >> 24) & 0xFF;
        uint8_t g = (color >> 16) & 0xFF;
        uint8_t b = (color >> 8) & 0xFF;
        uint8_t a = 255 - (color & 0xFF); // opacity

        if (a > 0) {
          int xStart = MAX(0, -curr->dst_x);
          int xEnd = MIN(curr->w, width - curr->dst_x);
          if (xStart < xEnd) {
            for (int y = 0; y < curr->h; ++y) {
              int dst_y = curr->dst_y + y;
              if (dst_y < 0 || dst_y >= height)
                continue;

              uint8_t *src_line = curr->bitmap + y * curr->stride;
              uint8_t *dst_line =
                  self->_pixelBuffer + (dst_y * width + curr->dst_x + xStart) * 4;

              for (int x = xStart; x < xEnd; ++x) {
                uint8_t src_alpha = src_line[x];
              if (src_alpha == 0) {
                dst_line += 4;
                continue;
              }

              uint32_t final_alpha = (src_alpha * a) / 255;

              uint8_t *dst_pixel = dst_line;
              uint32_t inv_alpha = 255 - final_alpha;

              uint32_t pr = (r * final_alpha) / 255;
              uint32_t pg = (g * final_alpha) / 255;
              uint32_t pb = (b * final_alpha) / 255;
              uint32_t pa = final_alpha;

              dst_pixel[0] = (uint8_t)(pr + (dst_pixel[0] * inv_alpha) / 255);
              dst_pixel[1] = (uint8_t)(pg + (dst_pixel[1] * inv_alpha) / 255);
              dst_pixel[2] = (uint8_t)(pb + (dst_pixel[2] * inv_alpha) / 255);
              dst_pixel[3] = (uint8_t)(pa + (dst_pixel[3] * inv_alpha) / 255);

              dst_line += 4;
            }
          }
          }
        }
      }
      curr = curr->next;
    }

    CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx =
        CGBitmapContextCreate(self->_pixelBuffer, width, height, 8, width * 4,
                              colorSpace, kCGImageAlphaPremultipliedLast);

    if (ctx) {
      if (self->_cachedImage)
        CGImageRelease(self->_cachedImage);
      self->_cachedImage = CGBitmapContextCreateImage(ctx);
      resultImage = CGImageRetain(self->_cachedImage);
      CGContextRelease(ctx);
    }

    CGColorSpaceRelease(colorSpace);
  });

  return resultImage;
}

@end
