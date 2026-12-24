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

@interface DiscTitleDescriptor : NSObject
@property(nonatomic, readonly) NSString *identifier;
@property(nonatomic, readonly) double duration;
@property(nonatomic, readonly) NSString *titleName;
@property(nonatomic, readonly) NSInteger angle;
@property(nonatomic, readonly) NSString *concatScript;
@property(nonatomic, readonly) NSDictionary<NSNumber *, NSString *> *languagesByPID;
@property(nonatomic, readonly) BOOL supportsHDMVMenu;
- (instancetype)initWithIdentifier:(NSString *)identifier
                      titleName:(NSString *)titleName
                          duration:(double)duration
                             angle:(NSInteger)angle;
- (nullable DiscSeekPoint *)seekPointAtTime:(double)seconds videoPID:(int)pid;
/// The errno that stops the title's last clip from being read, or 0.
- (int)finalClipError;
+ (NSArray<DiscTitleDescriptor *> *)titlesInFolder:(NSURL *)folder includingTitle:(nullable NSString *)identifier;
@end

NS_ASSUME_NONNULL_END
