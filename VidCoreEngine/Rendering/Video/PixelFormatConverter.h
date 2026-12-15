#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>

// Forward declarations keep FFmpeg types out of the header.
struct AVFrame;
struct SwsContext;

NS_ASSUME_NONNULL_BEGIN

/// Converts FFmpeg decoded frames to CVPixelBuffer for GPU rendering (YUV420P, P010 and fallback formats).
@interface PixelFormatConverter : NSObject

- (instancetype)init;

/// @return A retained CVPixelBuffer ready for rendering, or NULL on failure
- (nullable CVPixelBufferRef)convertFrame:(struct AVFrame *)frame;

- (void)cleanup;

@end

NS_ASSUME_NONNULL_END
