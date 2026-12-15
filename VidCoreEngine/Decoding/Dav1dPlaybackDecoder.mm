#import "Dav1dPlaybackDecoder.h"
#import "SoftwareFramePool.h"
#import "AV1Grain.h"
#import <QuartzCore/QuartzCore.h>

extern "C" {
#include <dav1d/dav1d.h>
#include <libavcodec/avcodec.h>
#include <libavutil/hdr_dynamic_metadata.h>
}

namespace {
AVPixelFormat pixelFormat(Dav1dPictureParameters p) {
  static const AVPixelFormat formats[][3] = {
      {AV_PIX_FMT_GRAY8, AV_PIX_FMT_GRAY10LE, AV_PIX_FMT_GRAY12LE},
      {AV_PIX_FMT_YUV420P, AV_PIX_FMT_YUV420P10LE, AV_PIX_FMT_YUV420P12LE},
      {AV_PIX_FMT_YUV422P, AV_PIX_FMT_YUV422P10LE, AV_PIX_FMT_YUV422P12LE},
      {AV_PIX_FMT_YUV444P, AV_PIX_FMT_YUV444P10LE, AV_PIX_FMT_YUV444P12LE}};
  if ((unsigned)p.layout >= 4 || (p.bpc != 8 && p.bpc != 10 && p.bpc != 12))
    return AV_PIX_FMT_NONE;
  return formats[p.layout][(p.bpc - 8) / 2];
}

// dav1d allocates on the calling thread; each reference picture owns one AVFrame whose
// AVBuffer presentation may also retain independently.
int allocatePicture(Dav1dPicture *picture, void *cookie) {
  @autoreleasepool {
    const auto p = picture->p;
    AVPixelFormat format = pixelFormat(p);
    if (format == AV_PIX_FMT_NONE || p.w <= 0 || p.h <= 0 || p.w > 32768 || p.h > 32768)
      return DAV1D_ERR(EINVAL);
    AVFrame *storage = av_frame_alloc();
    if (!storage) return DAV1D_ERR(ENOMEM);
    storage->format = format;
    storage->width = p.w;
    storage->height = p.h;
    // The pool picks the registered full/video-range format from this; take it from the
    // sequence header so it matches metadata attached at output.
    if (picture->seq_hdr)
      storage->color_range = picture->seq_hdr->color_range ? AVCOL_RANGE_JPEG : AVCOL_RANGE_MPEG;
    SoftwareFramePool *pool = (__bridge SoftwareFramePool *)cookie;
    if (![pool allocateDav1dPicture:storage]) {
      // Keep monochrome, unaligned sizes and pool failures decodable; reserve an extra padded
      // row per plane for vector overreads.
      storage->width = FFALIGN(p.w, 128);
      storage->height = FFALIGN(p.h, 128) + 4;
      int result = av_frame_get_buffer(storage, DAV1D_PICTURE_ALIGNMENT);
      if (result < 0) {
        av_frame_free(&storage);
        return result;
      }
      storage->width = p.w;
      storage->height = p.h;
    }
    for (int i = 0; i < 3; ++i) picture->data[i] = storage->data[i];
    picture->stride[0] = storage->linesize[0];
    picture->stride[1] = storage->linesize[1];
    picture->allocator_data = storage;
    return 0;
  }
}

// May run on a worker. Neither release callback touches the decoder.
void releasePicture(Dav1dPicture *picture, void *) {
  auto *storage = static_cast<AVFrame *>(picture->allocator_data);
  av_frame_free(&storage);
}

void releasePacket(const uint8_t *, void *cookie) {
  auto *packet = static_cast<AVPacket *>(cookie);
  av_packet_free(&packet);
}

void attachMetadata(AVFrame *frame, const Dav1dPicture &picture) {
  const auto &seq = *picture.seq_hdr;
  frame->color_primaries = (AVColorPrimaries)seq.pri;
  frame->color_trc = (AVColorTransferCharacteristic)seq.trc;
  frame->colorspace = (AVColorSpace)seq.mtrx;
  frame->color_range = seq.color_range ? AVCOL_RANGE_JPEG : AVCOL_RANGE_MPEG;
  if (seq.chr == DAV1D_CHR_VERTICAL) frame->chroma_location = AVCHROMA_LOC_LEFT;
  if (seq.chr == DAV1D_CHR_COLOCATED) frame->chroma_location = AVCHROMA_LOC_TOPLEFT;
  frame->pts = picture.m.timestamp;
  frame->duration = picture.m.duration;
  // SMPTE ST 2094-40, registered provider 0x003c, application 4.
  const uint8_t prefix[] = {0, 0x3c, 0, 1, 4};
  for (size_t i = 0; i < picture.n_itut_t35; ++i) {
    const auto &t = picture.itut_t35[i];
    if (t.country_code != 0xb5 || t.payload_size <= sizeof(prefix) ||
        memcmp(t.payload, prefix, sizeof(prefix))) continue;
    AVDynamicHDRPlus *hdr = av_dynamic_hdr_plus_create_side_data(frame);
    if (hdr && av_dynamic_hdr_plus_from_t35(hdr, t.payload + sizeof(prefix),
                                            t.payload_size - sizeof(prefix)) < 0)
      av_frame_remove_side_data(frame, AV_FRAME_DATA_DYNAMIC_HDR_PLUS);
    break;
  }
}
} // namespace

@implementation Dav1dPlaybackDecoder {
  SoftwareFramePool *_pool;
  Dav1dContext *_decoder;
  Dav1dData _pending;
  BOOL _draining;
  AV1Grain *_grain;
  BOOL _metalUnavailable;
  double _grainBudget;
  int _overBudget, _cooldown;
  CVPixelBufferRef _metalPicture;
  NSData *_configOBUs;
  BOOL _needsConfig;
  BOOL _openedLowLatency;
}

- (BOOL)openLowLatency:(BOOL)lowLatency {
  Dav1dSettings settings;
  dav1d_default_settings(&settings);
  settings.all_layers = 0;
  // Never add noise to reference pictures. Apply exactly once at output.
  settings.apply_grain = 0;
  settings.allocator = {(__bridge void *)_pool, allocatePicture, releasePicture};
  // One picture in flight: tile and post-filter threads still share the work.
  if (lowLatency) settings.max_frame_delay = 1;
  if (dav1d_open(&_decoder, &settings) < 0) return NO;
  _openedLowLatency = lowLatency;
  return YES;
}

- (instancetype)initWithPool:(SoftwareFramePool *)pool
                   frameRate:(double)frameRate
                   extradata:(const uint8_t *)extradata
                        size:(int)size {
  if ((self = [super init])) {
    _pool = pool;
    // av1C (ISOBMFF/Matroska) has a 4-byte header before configOBUs; without the marker bit
    // treat extradata as raw OBUs.
    if (extradata && size > 0) {
      size_t skip = (extradata[0] & 0x80) ? 4 : 0;
      if ((size_t)size > skip)
        _configOBUs = [NSData dataWithBytes:extradata + skip length:(size_t)size - skip];
    }
    _needsConfig = _configOBUs.length > 0;
    // Leave at least half the nominal interval for decode and presentation.
    _grainBudget = 0.5 / (frameRate > 0 ? frameRate : 30);
    if (![self openLowLatency:NO]) return nil;
    [AV1Grain prepare];
  }
  return self;
}

- (void)dealloc {
  if (_metalPicture) CVPixelBufferRelease(_metalPicture);
  dav1d_data_unref(&_pending);
  if (_decoder) dav1d_close(&_decoder);
}

- (CVPixelBufferRef)takeMetalPicture {
  CVPixelBufferRef result = _metalPicture;
  _metalPicture = NULL;
  return result;
}

- (void)flush {
  if (_metalPicture) CVPixelBufferRelease([self takeMetalPicture]);
  dav1d_data_unref(&_pending);
  if (_lowLatency != _openedLowLatency) {
    Dav1dContext *previous = _decoder;
    _decoder = NULL;
    if ([self openLowLatency:_lowLatency]) {
      dav1d_close(&previous);
    } else {
      _decoder = previous;  // Keep decoding with the old settings.
      dav1d_flush(_decoder);
    }
  } else {
    dav1d_flush(_decoder);
  }
  // dav1d_flush drops the sequence header; restore the container copy for streams whose
  // packets do not repeat it.
  _needsConfig = _configOBUs.length > 0;
  _draining = NO;
  _overBudget = _cooldown = 0;
}

- (int)sendPacket:(const AVPacket *)packet {
  if (!packet) {
    _draining = YES;
    return 0;
  }
  if (_pending.sz) return AVERROR(EAGAIN);
  if (packet->size <= 0) return 0;
  AVPacket *owned = NULL;
  if (_needsConfig) {
    // Prepend configOBUs once; an in-band sequence header later in the packet takes precedence.
    owned = av_packet_alloc();
    if (!owned) return AVERROR(ENOMEM);
    int configSize = (int)_configOBUs.length;
    if (av_new_packet(owned, configSize + packet->size) < 0 ||
        av_packet_copy_props(owned, packet) < 0) {
      av_packet_free(&owned);
      return AVERROR(ENOMEM);
    }
    memcpy(owned->data, _configOBUs.bytes, (size_t)configSize);
    memcpy(owned->data + configSize, packet->data, (size_t)packet->size);
    _needsConfig = NO;
  } else {
    owned = av_packet_clone(packet);
  }
  if (!owned) return AVERROR(ENOMEM);
  int result = dav1d_data_wrap(&_pending, owned->data, owned->size, releasePacket, owned);
  if (result < 0) {
    av_packet_free(&owned);
    return result;
  }
  _pending.m.timestamp = packet->pts == AV_NOPTS_VALUE ? packet->dts : packet->pts;
  _pending.m.duration = packet->duration;
  _pending.m.offset = packet->flags & AV_PKT_FLAG_DISCARD ? -1 : 0;
  return 0;
}

- (BOOL)applyMetalGrain:(const Dav1dPicture *)picture {
  if (_metalUnavailable || picture->p.layout == DAV1D_PIXEL_LAYOUT_I400) return NO;
  if (!_grain) {
    // Until the shared pipeline is ready, synthesise on the CPU without waiting.
    if (!AV1Grain.isPrepared) return NO;
    _grain = AV1Grain.preparedGrain;
    if (!_grain) {
      _metalUnavailable = YES;
      return NO;
    }
  }
  if (_cooldown > 0) {
    --_cooldown;
    return NO;
  }
  AVFrame *source = static_cast<AVFrame *>(picture->allocator_data);
  CVPixelBufferRef input = [_pool copyPicture:source];
  if (!input) return NO;
  AVFrame *target = av_frame_alloc();
  if (target) {
    target->format = source->format;
    target->color_range = picture->seq_hdr->color_range ? AVCOL_RANGE_JPEG : AVCOL_RANGE_MPEG;
    target->width = source->width;
    target->height = source->height;
    if ([_pool allocateDav1dPicture:target]) _metalPicture = [_pool copyPicture:target];
    av_frame_free(&target);
  }
  if (_metalPicture) {
    double start = CACurrentMediaTime();
    if ([_grain apply:picture from:input to:_metalPicture]) {
      _overBudget = CACurrentMediaTime() - start > _grainBudget ? _overBudget + 1 : 0;
      if (_overBudget >= 3) {
        _cooldown = 30;
        _overBudget = 0;
      }
      CVBufferSetAttachment(_metalPicture, CFSTR("VidCoreMetalAV1Grain"), kCFBooleanTrue,
                            kCVAttachmentMode_ShouldNotPropagate);
    } else {
      CVPixelBufferRelease([self takeMetalPicture]);
      _metalUnavailable = YES;
    }
  }
  CVPixelBufferRelease(input);
  return _metalPicture != NULL;
}

- (int)receiveFrame:(AVFrame *)frame {
  if (_metalPicture) CVPixelBufferRelease([self takeMetalPicture]);
  av_frame_unref(frame);
  // Calling get_picture repeatedly without input drains frame workers; do that only at EOS.
  // Keep unconsumed input across backpressure.
  while (_pending.sz || _draining) {
    if (_pending.sz) {
      int sent = dav1d_send_data(_decoder, &_pending);
      if (sent < 0 && sent != DAV1D_ERR(EAGAIN)) {
        dav1d_data_unref(&_pending);
        return sent;
      }
    }
    Dav1dPicture picture = {};
    int result = dav1d_get_picture(_decoder, &picture);
    if (result < 0) {
      if (result == DAV1D_ERR(EAGAIN) && _pending.sz) continue;
      return result;
    }
    if (picture.m.offset < 0) {
      dav1d_picture_unref(&picture);
      continue;
    }
    const auto &grain = picture.frame_hdr->film_grain;
    bool needsGrain = grain.present && (grain.data.num_y_points ||
        grain.data.num_uv_points[0] || grain.data.num_uv_points[1]);
    if (needsGrain && ![self applyMetalGrain:&picture]) {
      Dav1dPicture grained = {};
      result = dav1d_apply_grain(_decoder, &grained, &picture);
      if (result >= 0) {
        dav1d_picture_unref(&picture);
        picture = grained;
        const AVFrame *storage = static_cast<AVFrame *>(picture.allocator_data);
        if (storage->buf[0]) [_pool.statistics addCPUGrainBytes:(int64_t)storage->buf[0]->size];
      }
      // On allocation failure keep the clean picture available for playback.
    }
    result = av_frame_ref(frame, static_cast<AVFrame *>(picture.allocator_data));
    if (result >= 0) attachMetadata(frame, picture);
    dav1d_picture_unref(&picture);
    return result;
  }
  return AVERROR(EAGAIN);
}
@end
