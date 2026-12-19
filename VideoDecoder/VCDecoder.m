#import <Foundation/Foundation.h>
#import <MediaExtension/MediaExtension.h>
#import <VideoToolbox/VideoToolbox.h>
#import <libavcodec/avcodec.h>
#import <os/log.h>

static NSError *failure(MEError code) {
    return [NSError errorWithDomain:MediaExtensionErrorDomain code:code userInfo:nil];
}

// FFmpeg supplies planar low-aligned samples. Core Video expects interleaved
// chroma and, for P010, ten significant bits at the top of each word.
static BOOL copyPlanes(const AVFrame *frame, CVPixelBufferRef buffer, BOOL tenBit) {
    if (CVPixelBufferGetPlaneCount(buffer) != 2) return NO;
    for (int plane = 0; plane < 2; ++plane) {
        int width = plane ? (frame->width + 1) / 2 : frame->width;
        int height = plane ? (frame->height + 1) / 2 : frame->height;
        size_t stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane);
        uint8_t *out = CVPixelBufferGetBaseAddressOfPlane(buffer, plane);
        if (!out || CVPixelBufferGetWidthOfPlane(buffer, plane) != width ||
            CVPixelBufferGetHeightOfPlane(buffer, plane) != height ||
            stride < width * (plane + 1) * (tenBit ? 2 : 1)) return NO;
        for (int y = 0; y < height; ++y, out += stride) {
            const uint8_t *a = frame->data[plane] + (ptrdiff_t)y * frame->linesize[plane];
            const uint8_t *b = plane ? frame->data[2] + (ptrdiff_t)y * frame->linesize[2] : NULL;
            if (tenBit) {
                uint16_t *dst = (uint16_t *)out;
                for (int x = 0; x < width; ++x) {
                    *dst++ = ((const uint16_t *)a)[x] << 6;
                    if (b) *dst++ = ((const uint16_t *)b)[x] << 6;
                }
            } else if (b) {
                for (int x = 0; x < width; ++x) {
                    out[2*x] = a[x];
                    out[2*x+1] = b[x];
                }
            } else {
                memcpy(out, a, width);
            }
        }
    }
    return YES;
}

@interface VCDecoder : NSObject <MEVideoDecoder>
- (instancetype)initWithCodec:(const AVCodec *)codec format:(CMFormatDescriptionRef)format
                      manager:(MEVideoDecoderPixelBufferManager *)manager;
@end

@implementation VCDecoder {
    // MediaExtension serialises decode calls. Only those calls touch codec
    // state after construction. Property queries never access mutable state.
    AVCodecContext *_context;
    MEVideoDecoderPixelBufferManager *_manager;
    NSDictionary *_extensions;
    OSType _pixelFormat;
    CMVideoDimensions _size;
}

- (instancetype)initWithCodec:(const AVCodec *)codec format:(CMFormatDescriptionRef)format
                      manager:(MEVideoDecoderPixelBufferManager *)manager {
    if (!(self = [super init])) return nil;
    _manager = manager;
    _extensions = [(__bridge NSDictionary *)CMFormatDescriptionGetExtensions(format) copy];
    _size = CMVideoFormatDescriptionGetDimensions(format);
    if (_size.width <= 0 || _size.height <= 0 || _size.width > 8192 || _size.height > 8192) return nil;
    _context = avcodec_alloc_context3(codec);
    if (!_context) return nil;
    _context->width = _size.width;
    _context->height = _size.height;
    _context->max_pixels = 8192 * 8192;
    _context->thread_count = 4;
    _context->thread_type = FF_THREAD_SLICE;
    _context->flags |= AV_CODEC_FLAG_LOW_DELAY;
    if (codec->id == AV_CODEC_ID_AV1) {
        id atoms = _extensions[(__bridge NSString *)kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms];
        if (atoms && ![atoms isKindOfClass:NSDictionary.class]) return nil;
        NSData *config = atoms[@"av1C"];
        if (config) {
            if (![config isKindOfClass:NSData.class] || config.length < 4 ||
                config.length > 1024 * 1024 || *(const uint8_t *)config.bytes != 0x81) return nil;
            _context->extradata = av_mallocz(config.length + AV_INPUT_BUFFER_PADDING_SIZE);
            if (!_context->extradata) return nil;
            memcpy(_context->extradata, config.bytes, config.length);
            _context->extradata_size = (int)config.length;
        }
    }
    if (avcodec_open2(_context, codec, NULL) < 0) return nil;
    return self;
}

- (void)dealloc { avcodec_free_context(&_context); }
- (BOOL)isReadyForMoreMediaData { return YES; }
- (BOOL)contentHasInterframeDependencies { return YES; }
- (BOOL)canAcceptFormatDescription:(CMFormatDescriptionRef)format { return NO; }

- (CVPixelBufferRef)newPicture:(const AVFrame *)frame error:(NSError **)error CF_RETURNS_RETAINED {
    BOOL ten = frame->format == AV_PIX_FMT_YUV420P10LE;
    if ((!ten && frame->format != AV_PIX_FMT_YUV420P && frame->format != AV_PIX_FMT_YUVJ420P) ||
        frame->width != _size.width || frame->height != _size.height) {
        *error = failure(MEErrorUnsupportedFeature);
        return NULL;
    }
    BOOL full = frame->color_range == AVCOL_RANGE_JPEG ||
        (frame->color_range == AVCOL_RANGE_UNSPECIFIED &&
         [_extensions[(__bridge NSString *)kCMFormatDescriptionExtension_FullRangeVideo] boolValue]);
    OSType type = ten ? (full ? kCVPixelFormatType_420YpCbCr10BiPlanarFullRange :
                                kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
                      : (full ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange :
                                kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange);
    if (_pixelFormat != type) {
        _manager.pixelBufferAttributes = @{
            (__bridge NSString *)kCVPixelBufferPixelFormatTypeKey: @(type),
            (__bridge NSString *)kCVPixelBufferWidthKey: @(_size.width),
            (__bridge NSString *)kCVPixelBufferHeightKey: @(_size.height),
            (__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{}
        };
        _pixelFormat = type;
    }
    CVPixelBufferRef buffer = [_manager createPixelBufferAndReturnError:error];
    if (!buffer) {
        *error = failure(MEErrorAllocationFailure);
        return NULL;
    }
    BOOL ok = NO;
    if (CVPixelBufferGetPixelFormatType(buffer) == type &&
        CVPixelBufferLockBaseAddress(buffer, 0) == kCVReturnSuccess) {
        ok = copyPlanes(frame, buffer, ten);
        CVPixelBufferUnlockBaseAddress(buffer, 0);
    }
    if (!ok) {
        CVPixelBufferRelease(buffer);
        *error = failure(MEErrorInternalFailure);
        return NULL;
    }
    const CFStringRef keys[] = { kCVImageBufferColorPrimariesKey, kCVImageBufferTransferFunctionKey,
        kCVImageBufferYCbCrMatrixKey, kCVImageBufferChromaLocationTopFieldKey,
        kCVImageBufferChromaLocationBottomFieldKey, kCVImageBufferMasteringDisplayColorVolumeKey,
        kCVImageBufferContentLightLevelInfoKey, kCVImageBufferPixelAspectRatioKey };
    for (size_t i = 0; i < sizeof(keys)/sizeof(keys[0]); ++i) {
        id value = _extensions[(__bridge NSString *)keys[i]];
        if (value) CVBufferSetAttachment(buffer, keys[i], (__bridge CFTypeRef)value, kCVAttachmentMode_ShouldPropagate);
    }
    return buffer;
}

- (void)decodeFrameFromSampleBuffer:(CMSampleBufferRef)sample options:(MEDecodeFrameOptions *)options
                  completionHandler:(void (^)(CVImageBufferRef, MEDecodeFrameStatus, NSError *))complete {
    CMBlockBufferRef data = CMSampleBufferGetDataBuffer(sample);
    size_t size = data ? CMBlockBufferGetDataLength(data) : 0;
    if (!size || size > 128 * 1024 * 1024 || CMSampleBufferGetNumSamples(sample) != 1) {
        complete(NULL, 0, failure(MEErrorInvalidParameter));
        return;
    }
    AVPacket *packet = av_packet_alloc();
    AVFrame *frame = av_frame_alloc();
    NSError *error = nil;
    CVPixelBufferRef picture = NULL;
    if (!frame || !packet || av_new_packet(packet, (int)size) < 0) {
        error = failure(MEErrorAllocationFailure);
    } else if (CMBlockBufferCopyDataBytes(data, 0, size, packet->data) != noErr ||
               avcodec_send_packet(_context, packet) < 0) {
        error = failure(MEErrorParsingFailure);
    } else {
        // Low-delay mode has no pending frame threads. Consume hidden
        // references and reject multiple pictures for a single completion.
        int result = avcodec_receive_frame(_context, frame);
        if (result == 0) {
            if (!options.doNotOutputFrame) picture = [self newPicture:frame error:&error];
            result = avcodec_receive_frame(_context, frame);
        }
        if (result != AVERROR(EAGAIN)) error = failure(MEErrorParsingFailure);
    }
    av_frame_free(&frame);
    av_packet_free(&packet);
    if (error) avcodec_flush_buffers(_context);
    complete(error ? NULL : picture, !picture && !error ? MEDecodeFrameFrameDropped : 0, error);
    CVPixelBufferRelease(picture);
}
@end

@interface VCDecoderFactory : NSObject <MEVideoDecoderExtension>
@end

@implementation VCDecoderFactory
- (id<MEVideoDecoder>)videoDecoderWithCodecType:(CMVideoCodecType)type
                        videoFormatDescription:(CMVideoFormatDescriptionRef)format
                    videoDecoderSpecifications:(NSDictionary<NSString *,id> *)specs
            extensionDecoderPixelBufferManager:(MEVideoDecoderPixelBufferManager *)manager
                                         error:(NSError **)error {
    const char *name = NULL;
    switch (type) {
        case 'VC08': case 'vp08': name = "vp8"; break;
        case 'VC09': name = "vp9"; break;
        case 'VCA1': name = "libdav1d"; break;
    }
    const AVCodec *codec = name ? avcodec_find_decoder_by_name(name) : NULL;
    VCDecoder *decoder = nil;
    if (codec && CMFormatDescriptionGetMediaSubType(format) == type &&
        ![specs[(__bridge NSString *)kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder] boolValue]) {
        decoder = [[VCDecoder alloc] initWithCodec:codec format:format manager:manager];
    }
    if (!decoder && error) *error = failure(MEErrorUnsupportedFeature);
    if (decoder) os_log_info(OS_LOG_DEFAULT, "VidCore opened %{public}s", name);
    return decoder;
}
@end
