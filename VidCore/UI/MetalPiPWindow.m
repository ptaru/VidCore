#import "MetalPiPWindow.h"

// Private entry points verified by the standalone Metal PiP prototype.
@protocol MetalPiPController <NSObject>
- (void)setDelegate:(nullable id)delegate;
- (void)setTitle:(NSString *)title;
- (void)setAspectRatio:(NSSize)aspectRatio;
- (void)setPlaying:(BOOL)playing;
- (void)setReplacementWindow:(nullable NSWindow *)window;
- (void)setReplacementRect:(NSRect)rect;
- (void)presentViewControllerAsPictureInPicture:(NSViewController *)content;
- (void)dismissPictureInPictureWithCompletionHandler:(void (^)(void))completion;
@end

static Class LoadPiPControllerClass(void) {
    static Class controllerClass;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSBundle *bundle = [NSBundle bundleWithPath:@"/System/Library/PrivateFrameworks/PIP.framework"];
        if (!bundle.loaded && ![bundle load]) return;

        Class candidate = NSClassFromString(@"PIPViewController");
        if (![candidate isSubclassOfClass:NSViewController.class]) return;

        const SEL selectors[] = {
            @selector(setDelegate:), @selector(setTitle:), @selector(setAspectRatio:),
            @selector(setPlaying:), @selector(setReplacementWindow:), @selector(setReplacementRect:),
            @selector(presentViewControllerAsPictureInPicture:),
            @selector(dismissPictureInPictureWithCompletionHandler:)
        };
        for (NSUInteger index = 0; index < sizeof(selectors) / sizeof(selectors[0]); index++) {
            if (![candidate instancesRespondToSelector:selectors[index]]) return;
        }
        controllerClass = candidate;
    });
    return controllerClass;
}

@implementation MetalPiPWindow {
    NSViewController<MetalPiPController> *_controller;
    NSViewController *_content;
    __weak NSWindow *_entryWindow;
    BOOL _closing;
}

+ (BOOL)isAvailable {
    return LoadPiPControllerClass() != Nil;
}

- (instancetype)initWithContentView:(NSView *)contentView {
    if (!(self = [super init])) return nil;
    _controller = [LoadPiPControllerClass() new];
    if (!_controller) return nil;
    _content = [NSViewController new];
    _content.view = contentView;
    [_controller setDelegate:self];
    return self;
}

- (void)presentWithTitle:(NSString *)title {
    _entryWindow = _content.view.window;
    [_controller setTitle:title];
    [_controller presentViewControllerAsPictureInPicture:_content];

    // Presentation is asynchronous and this API provides no failure callback.
    __weak MetalPiPWindow *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        [weakSelf recoverIfPresentationFailed];
    });
}

- (void)setPlaying:(BOOL)playing {
    [_controller setPlaying:playing];
}

- (void)setAspectRatio:(NSSize)aspectRatio {
    [_controller setAspectRatio:aspectRatio];
}

- (void)setReturnWindow:(NSWindow *)window rect:(NSRect)rect {
    [_controller setReplacementWindow:window];
    [_controller setReplacementRect:rect];
}

- (void)dismiss {
    if (_closing || !_controller) return;
    _closing = YES;
    [_controller dismissPictureInPictureWithCompletionHandler:^{
        [self onMain:^{ [self finish]; }];
    }];
}

- (void)recoverIfPresentationFailed {
    NSWindow *currentWindow = _content.view.window;
    if (!_controller || _closing || (currentWindow && currentWindow != _entryWindow)) return;
    [self dismiss];
    [self finish];
}

- (void)finish {
    if (!_controller) return;
    [_controller setDelegate:nil];
    _controller = nil;
    [_content.view removeFromSuperview];
    _content = nil;
    [self.delegate metalPiPWindowDidClose:self];
}

- (void)onMain:(dispatch_block_t)work {
    if (NSThread.isMainThread) {
        work();
    } else {
        dispatch_async(dispatch_get_main_queue(), work);
    }
}

- (BOOL)pipShouldClose:(id)sender {
    return YES;
}

- (void)pipWillClose:(id)sender {
    [self onMain:^{
        self->_closing = YES;
        [self.delegate metalPiPWindowWillClose:self];
    }];
}

- (void)pipDidClose:(id)sender {
    [self onMain:^{ [self finish]; }];
}

- (void)pipActionPlay:(id)sender {
    [self onMain:^{ [self.delegate metalPiPWindow:self setPlaying:YES]; }];
}

- (void)pipActionPause:(id)sender {
    [self onMain:^{ [self.delegate metalPiPWindow:self setPlaying:NO]; }];
}

- (void)pipActionStop:(id)sender {
    [self pipActionPause:sender];
}

- (void)pipAction:(id)sender skipInterval:(NSTimeInterval)interval {
    [self onMain:^{ [self.delegate metalPiPWindow:self skipBy:interval]; }];
}
@end
