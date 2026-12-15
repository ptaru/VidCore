#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <VidCoreEngine/HDMVNavigation.h>

NS_ASSUME_NONNULL_BEGIN

@interface DVDNavigation : NSObject <DiscNavigating>
- (nullable instancetype)initWithURL:(NSURL *)url error:(NSError **)error;
@property(nonatomic, readonly, nullable) NSString *playlistID;
@property(nonatomic, readonly) NSInteger playlistRevision;
@property(nonatomic, readonly) NSInteger seekRevision;
@property(nonatomic, readonly) double seekTime;
@property(nonatomic, readonly) int audioPID;
@property(nonatomic, readonly) int subtitlePID;
@property(nonatomic, readonly) NSInteger overlayRevision;
@property(nonatomic, readonly, nullable) CGImageRef overlay;
@property(nonatomic, readonly, nullable) NSString *failure;
- (void)advanceToTime:(double)seconds;
- (void)notifyPlaybackFinished;
- (BOOL)sendAction:(HDMVMenuAction)action;
- (void)hoverAtX:(double)x y:(double)y NS_SWIFT_NAME(hover(x:y:));
- (void)clickAtX:(double)x y:(double)y NS_SWIFT_NAME(click(x:y:));
@end

NS_ASSUME_NONNULL_END
