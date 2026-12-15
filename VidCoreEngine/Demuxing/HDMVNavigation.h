#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

NS_ASSUME_NONNULL_BEGIN

/// Disc-menu actions shared by the Blu-ray (HDMV) and DVD navigators.
typedef NS_ENUM(NSInteger, HDMVMenuAction) {
  HDMVMenuActionTopMenu,  // Blu-ray top menu; DVD title menu (else root menu).
  HDMVMenuActionPopup,    // Blu-ray pop-up menu toggle; DVD root menu.
  HDMVMenuActionUp,
  HDMVMenuActionDown,
  HDMVMenuActionLeft,
  HDMVMenuActionRight,
  HDMVMenuActionActivate,
  HDMVMenuActionRootMenu,     // DVD root menu.
  HDMVMenuActionReturn,       // DVD Go Up; Blu-ray hides an open pop-up menu.
  HDMVMenuActionResume,       // DVD RSM from a menu back to the interrupted title.
  HDMVMenuActionAudioMenu,    // DVD audio menu.
  HDMVMenuActionSubtitleMenu, // DVD sub-picture menu.
  HDMVMenuActionAngleMenu,    // DVD angle menu.
  HDMVMenuActionChapterMenu,  // DVD chapter (PTT) menu.
};

/// Playback operations the disc may prohibit (DVD user ops; Blu-ray UO masks where libbluray reports them).
typedef NS_ENUM(NSInteger, HDMVUserOperation) {
  HDMVUserOperationTimeSearch,
  HDMVUserOperationChapterSearch,
  HDMVUserOperationNextChapter,
  HDMVUserOperationPreviousChapter,
  HDMVUserOperationAudioChange,
  HDMVUserOperationSubtitleChange,
  HDMVUserOperationAngleChange,
};

/// Surface exposed by both disc navigators. BOOL methods return NO when the action is
/// unavailable or prohibited at this point, changing nothing.
@protocol DiscNavigating <NSObject>
@property(nonatomic, readonly, nullable) NSString *playlistID;
@property(nonatomic, readonly) NSInteger playlistRevision;
@property(nonatomic, readonly) NSInteger seekRevision;
@property(nonatomic, readonly) double seekTime;
@property(nonatomic, readonly) int audioPID;
@property(nonatomic, readonly) int subtitlePID;
@property(nonatomic, readonly) NSInteger overlayRevision;
@property(nonatomic, readonly, nullable) CGImageRef overlay;
@property(nonatomic, readonly) BOOL popupMenuAvailable;
/// Whether a disc menu (not a title) is what the viewer sees.
@property(nonatomic, readonly) BOOL inMenu;
/// Current title and chapter numbers, 0 when unknown or in a menu.
@property(nonatomic, readonly) NSInteger titleNumber;
@property(nonatomic, readonly) NSInteger chapterNumber;
@property(nonatomic, readonly, nullable) NSString *failure;
- (void)advanceToTime:(double)seconds;
- (void)notifyPlaybackFinished;
- (BOOL)sendAction:(HDMVMenuAction)action;
- (BOOL)canPerformAction:(HDMVMenuAction)action;
- (BOOL)isOperationAllowed:(HDMVUserOperation)operation;
/// Numeric button entry (1-based); selects and activates the button.
- (BOOL)selectButtonNumber:(NSInteger)number;
/// Plays a chapter (1-based) of the current title through the disc logic.
- (BOOL)playChapter:(NSInteger)chapter operation:(HDMVUserOperation)operation;
/// Records the viewer's stream choice in the disc's registers; -1 = none.
- (BOOL)selectAudioPID:(int)pid;
- (BOOL)selectSubtitlePID:(int)pid;
- (BOOL)selectAngle:(NSInteger)angle;
- (void)hoverAtX:(double)x y:(double)y NS_SWIFT_NAME(hover(x:y:));
- (void)clickAtX:(double)x y:(double)y NS_SWIFT_NAME(click(x:y:));
@end

@interface HDMVNavigation : NSObject <DiscNavigating>
- (nullable instancetype)initWithFolder:(NSURL *)folder error:(NSError **)error;
@property(nonatomic, readonly, nullable) NSString *playlistID;
@property(nonatomic, readonly) NSInteger playlistRevision;
@property(nonatomic, readonly) NSInteger seekRevision;
@property(nonatomic, readonly) double seekTime;
@property(nonatomic, readonly) int audioPID;
@property(nonatomic, readonly) int subtitlePID;
@property(nonatomic, readonly) NSInteger overlayRevision;
@property(nonatomic, readonly, nullable) CGImageRef overlay;
@property(nonatomic, readonly) BOOL popupMenuAvailable;
@property(nonatomic, readonly, nullable) NSString *failure;
- (void)advanceToTime:(double)seconds;
- (void)notifyPlaybackFinished;
- (BOOL)sendAction:(HDMVMenuAction)action;
- (void)hoverAtX:(double)x y:(double)y NS_SWIFT_NAME(hover(x:y:));
- (void)clickAtX:(double)x y:(double)y NS_SWIFT_NAME(click(x:y:));
@end

NS_ASSUME_NONNULL_END
