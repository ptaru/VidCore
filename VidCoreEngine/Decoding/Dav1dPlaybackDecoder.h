#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>

@class SoftwareFramePool;
struct AVPacket;
struct AVFrame;

// The video decoder actor serialises send, receive, flush and close.
@interface Dav1dPlaybackDecoder : NSObject
// extradata is the stream's av1C record or raw configOBUs; it may be NULL.
- (instancetype)initWithPool:(SoftwareFramePool *)pool
                   frameRate:(double)frameRate
                   extradata:(const uint8_t *)extradata
                        size:(int)size;
- (int)sendPacket:(const struct AVPacket *)packet;
- (int)receiveFrame:(struct AVFrame *)frame;
- (CVPixelBufferRef)takeMetalPicture CF_RETURNS_RETAINED;
- (void)flush;
/// For scrubbing: disables frame threading, whose pipeline holds pictures back. Takes
/// effect at the next `flush`, which reopens without losing references.
@property(nonatomic) BOOL lowLatency;
@end
