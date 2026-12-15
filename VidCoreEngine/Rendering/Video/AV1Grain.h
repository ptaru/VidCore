#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>

struct Dav1dPicture;

NS_ASSUME_NONNULL_BEGIN

// Owned and used serially by Dav1dPlaybackDecoder. Never writes reference pixels.
@interface AV1Grain : NSObject
// Setup is slow enough to drop decode-thread pictures, so `prepare` runs it once per
// process in the background; until `isPrepared`, decoders synthesise grain on the CPU. Thread-safe.
+ (void)prepare;
+ (BOOL)isPrepared;
+ (void)waitUntilPrepared;
// nil until prepared, or when Metal grain is unavailable.
+ (nullable instancetype)preparedGrain;
- (BOOL)apply:(const struct Dav1dPicture *)picture
         from:(CVPixelBufferRef)input to:(CVPixelBufferRef)output;
@end

NS_ASSUME_NONNULL_END
