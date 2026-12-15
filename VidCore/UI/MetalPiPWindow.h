#import <AppKit/AppKit.h>

NS_ASSUME_NONNULL_BEGIN

@class MetalPiPWindow;

NS_SWIFT_UI_ACTOR
@protocol MetalPiPWindowDelegate <NSObject>
- (void)metalPiPWindowWillClose:(MetalPiPWindow *)window;
- (void)metalPiPWindowDidClose:(MetalPiPWindow *)window;
- (void)metalPiPWindow:(MetalPiPWindow *)window setPlaying:(BOOL)playing;
- (void)metalPiPWindow:(MetalPiPWindow *)window skipBy:(NSTimeInterval)interval;
@end

/// AppKit wrapper for the private macOS PiP presenter.
NS_SWIFT_UI_ACTOR
@interface MetalPiPWindow : NSObject
@property(class, nonatomic, readonly, getter=isAvailable) BOOL available;
@property(nonatomic, weak, nullable) id<MetalPiPWindowDelegate> delegate;

- (instancetype)init NS_UNAVAILABLE;
- (nullable instancetype)initWithContentView:(NSView *)contentView;
- (void)presentWithTitle:(NSString *)title NS_SWIFT_NAME(present(title:));
- (void)setPlaying:(BOOL)playing;
- (void)setAspectRatio:(NSSize)aspectRatio;
- (void)setReturnWindow:(nullable NSWindow *)window rect:(NSRect)rect;
- (void)dismiss;
@end

NS_ASSUME_NONNULL_END
