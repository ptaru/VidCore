#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface DiscSeekPoint : NSObject
@property(nonatomic, readonly) NSURL *clipURL;
@property(nonatomic, readonly) int64_t byteOffset;
@property(nonatomic, readonly) int64_t titleStartUS;
@property(nonatomic, readonly) int64_t titleEndUS;
@property(nonatomic, readonly) int64_t sourceStartUS;
@property(nonatomic, readonly) int64_t sourceEndUS;
@end

@interface DiscPlaylist : NSObject
@property(nonatomic, readonly) NSString *identifier;
@property(nonatomic, readonly) double duration;
@property(nonatomic, readonly) NSString *playlistName;
@property(nonatomic, readonly) NSInteger angle;
@property(nonatomic, readonly) NSString *concatScript;
@property(nonatomic, readonly) NSDictionary<NSNumber *, NSString *> *languagesByPID;
@property(nonatomic, readonly) BOOL supportsHDMVMenu;
- (instancetype)initWithIdentifier:(NSString *)identifier
                      playlistName:(NSString *)playlistName
                          duration:(double)duration
                             angle:(NSInteger)angle;
- (nullable DiscSeekPoint *)seekPointAtTime:(double)seconds videoPID:(int)pid;
+ (NSArray<DiscPlaylist *> *)titlesInFolder:(NSURL *)folder includingPlaylist:(nullable NSString *)identifier;
@end

NS_ASSUME_NONNULL_END
