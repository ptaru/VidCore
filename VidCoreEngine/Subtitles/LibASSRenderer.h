#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@class FFmpegFontAttachment;

@interface LibASSRenderer : NSObject
- (instancetype)init NS_UNAVAILABLE;
- (nullable instancetype)initWithFontAttachments:(NSArray<FFmpegFontAttachment *> *)fonts;

/// Configure the renderer with the ASS track header (usually from codec extradata).
- (void)configureWithHeader:(NSString *)header;

/// Feed a raw ASS event-line packet; `pts` and `duration` are in seconds.
- (void)processPacket:(NSData *)data pts:(double)pts duration:(double)duration;

/// Render subtitles at `timestamp` (seconds); `size` is in points, scaled by `scale`.
/// Returns a retained transparent-background image, or NULL.
- (nullable CGImageRef)renderAtTimestamp:(double)timestamp
                                    size:(CGSize)size
                                   scale:(CGFloat)scale
                             storageSize:(CGSize)storageSize
                                  aspect:(double)aspect
                               fontScale:(double)fontScale
                                position:(double)position
                                    font:(nullable NSString *)font CF_RETURNS_RETAINED;

- (void)flush;

@end

NS_ASSUME_NONNULL_END
