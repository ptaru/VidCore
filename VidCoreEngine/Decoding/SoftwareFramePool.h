#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import "FFmpegDecoder.h"

struct AVCodecContext;
struct AVFrame;

// Owned by FFmpegDecoder until all its codec contexts have closed.
@interface SoftwareFramePool : NSObject
@property(nonatomic) BOOL allowsPrivateFormats;
@property(nonatomic) BOOL streamFullRange;
// Set before installOn:. Shared with leased pictures so later packing is counted too.
@property(nonatomic, strong) SoftwareDecodeStatistics *statistics;
+ (CVPixelBufferRef)copyStandard:(CVPixelBufferRef)pixels CF_RETURNS_RETAINED;
- (BOOL)allocateDav1dPicture:(struct AVFrame *)frame;
- (void)installOn:(struct AVCodecContext *)context;
// Whether installOn: replaced get_buffer2 (the codec supports direct rendering).
@property(nonatomic, readonly) BOOL installed;
- (CVPixelBufferRef)copyPicture:(struct AVFrame *)frame CF_RETURNS_RETAINED;
// Explains copyPicture: returning NULL for a decoded software frame. Pure (frame + pool
// configuration), so frame threading cannot misattribute it.
- (SoftwareFallbackReason)fallbackReasonForFrame:(const struct AVFrame *)frame;
@end

@interface SoftwareDecodeStatistics ()
- (void)recordFallback:(SoftwareFallbackReason)reason;
- (void)addConvertedBytes:(int64_t)bytes;
- (void)addPackedBytes:(int64_t)bytes;
- (void)addCPUGrainBytes:(int64_t)bytes;
- (void)recordAllocationCreatingSurface:(BOOL)created;
- (void)recordPoolCreated;
- (void)setLive:(NSInteger)live;
@end
