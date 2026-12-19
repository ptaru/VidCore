#import <Foundation/Foundation.h>

@class DiscTitleDescriptor;
@class FFmpegChapterInfo;

struct AVFormatContext;
struct AVPacket;
struct AVStream;

NS_ASSUME_NONNULL_BEGIN

@interface DVDVideoSession : NSObject

@property(nonatomic, readonly) NSArray<DiscTitleDescriptor *> *titles;
@property(nonatomic, readonly) DiscTitleDescriptor *selectedTitle;
@property(nonatomic, readonly) NSArray<FFmpegChapterInfo *> *chapters;
@property(nonatomic, readonly) BOOL supportsDiscMenu;
@property(nonatomic, assign) BOOL allowAVIOSeek;

+ (BOOL)isDVDImageURL:(NSURL *)url;
+ (nullable instancetype)openURL:(NSURL *)url
                      titleID:(nullable NSString *)titleID
                           error:(NSError **)error;

- (int)readBytes:(uint8_t *)buffer maxLength:(int)length;
- (BOOL)seekToTime:(double)seconds nextVirtualPos:(int64_t)virtualPos;
- (void)rebasePacket:(struct AVPacket *)packet stream:(const struct AVStream *)stream;
- (void)applyMetadataToFormatContext:(struct AVFormatContext *)ctx;
- (void)sampleAspectRatioForWidth:(int)width
                            height:(int)height
                            outNum:(int32_t *)outNum
                            outDen:(int32_t *)outDen;
- (void)close;

@end

NS_ASSUME_NONNULL_END
