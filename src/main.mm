#import <Cocoa/Cocoa.h>
#import <QuartzCore/QuartzCore.h>
#include <algorithm>
#import "KeyLayout.h"
#import "KeyInjector.h"
#import "TouchHidEngine.h"
#import "FocusMonitor.h"
#import "CandidateMonitor.h"
#import "KeyboardView.h"

// Non-activating floating panel so touching the keyboard never steals focus from the active app.
@interface UKNonActivatingPanel : NSPanel
@end

@implementation UKNonActivatingPanel
- (BOOL)canBecomeKeyWindow { return NO; }
- (BOOL)canBecomeMainWindow { return NO; }
@end

// Subtle translucent bottom-right trigger pill shown when the keyboard is dismissed.
@interface UKFloatingPillView : NSView
@property (nonatomic, copy) void (^onTap)(void);
@end

@implementation UKFloatingPillView {
    NSPoint _dragStartScreen;
    NSPoint _winStartOrigin;
    BOOL _dragging;
}

- (BOOL)acceptsFirstMouse:(NSEvent *)event { (void)event; return YES; }

- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    NSAppearanceName best = [self.effectiveAppearance bestMatchFromAppearancesWithNames:@[
        NSAppearanceNameDarkAqua, NSAppearanceNameAqua
    ]];
    BOOL dark = [best isEqualToString:NSAppearanceNameDarkAqua];

    NSBezierPath *bp = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(self.bounds, 1, 1) xRadius:16 yRadius:16];
    [(dark ? [NSColor colorWithWhite:0.16 alpha:0.82] : [NSColor colorWithWhite:0.97 alpha:0.88]) setFill];
    [bp fill];
    [(dark ? [NSColor colorWithWhite:1.0 alpha:0.22] : [NSColor colorWithWhite:0.0 alpha:0.15]) setStroke];
    [bp setLineWidth:1.0];
    [bp stroke];

    NSDictionary *attrs = @{
        NSFontAttributeName: [NSFont systemFontOfSize:18 weight:NSFontWeightMedium],
        NSForegroundColorAttributeName: dark ? [NSColor whiteColor] : [NSColor colorWithWhite:0.15 alpha:1.0],
    };
    NSString *icon = @"⌨";
    NSSize sz = [icon sizeWithAttributes:attrs];
    [icon drawAtPoint:NSMakePoint((self.bounds.size.width - sz.width) * 0.5,
                                  (self.bounds.size.height - sz.height) * 0.5 + 1.0)
       withAttributes:attrs];
}

- (void)mouseDown:(NSEvent *)event {
    _dragStartScreen = [NSEvent mouseLocation];
    _winStartOrigin = self.window.frame.origin;
    _dragging = NO;
}

- (void)mouseDragged:(NSEvent *)event {
    NSPoint cur = [NSEvent mouseLocation];
    CGFloat dx = cur.x - _dragStartScreen.x;
    CGFloat dy = cur.y - _dragStartScreen.y;
    if (hypot(dx, dy) > 8.0) _dragging = YES;
    if (_dragging) {
        [self.window setFrameOrigin:NSMakePoint(_winStartOrigin.x + dx, _winStartOrigin.y + dy)];
    }
}

- (void)mouseUp:(NSEvent *)event {
    (void)event;
    if (!_dragging && self.onTap) {
        self.onTap();
    }
}

@end

@interface UKAppDelegate : NSObject <NSApplicationDelegate>
@property (nonatomic, copy) NSString *forcedAppearance;
@property (nonatomic, copy) NSString *snapshotPath;
@property (nonatomic, copy) NSString *snapshotInputLabel;
@property (nonatomic, copy) NSString *snapshotCandidates;
@end

@implementation UKAppDelegate {
    UKNonActivatingPanel *_kbPanel;
    UKKeyboardView *_kbView;
    NSVisualEffectView *_glassView;

    UKNonActivatingPanel *_pillPanel;
    UKFloatingPillView *_pillView;

    UKTouchHidEngine *_touchEngine;
    UKFocusMonitor *_focusMonitor;
    UKCandidateMonitor *_candidateMonitor;

    NSStatusItem *_statusItem;
    NSMenuItem *_toggleItem;
    NSMenuItem *_autoPopupItem;
    NSMenuItem *_hideWithHardwareKbdItem;
    NSMenuItem *_globeAsFnItem;
    NSMenuItem *_candidateBarItem;
    NSMenuItem *_showPillItem;
    NSMenuItem *_statusInfoItem;

    BOOL _keyboardVisible;
    BOOL _showFloatingPill;
}

- (NSRect)targetKeyboardFrame {
    NSScreen *screen = [NSScreen mainScreen] ?: [NSScreen screens].firstObject;
    NSRect sf = screen ? screen.frame : NSMakeRect(0, 0, 1524, 1016);
    CGFloat width = std::min<CGFloat>(sf.size.width - 20.0, 1220.0);
    CGFloat height = std::min<CGFloat>(std::max<CGFloat>(sf.size.height * 0.34, 332.0), 380.0);
    CGFloat x = sf.origin.x + std::floor((sf.size.width - width) * 0.5);
    CGFloat y = sf.origin.y + 8.0;
    return NSMakeRect(x, y, width, height);
}

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    (void)notification;
    _showFloatingPill = YES;

    if ([self.forcedAppearance isEqualToString:@"dark"]) {
        NSApp.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    } else if ([self.forcedAppearance isEqualToString:@"light"]) {
        NSApp.appearance = [NSAppearance appearanceNamed:NSAppearanceNameAqua];
    }

    if (self.snapshotPath.length > 0) {
        [self renderShowcaseSnapshotToPath:self.snapshotPath];
        [NSApp terminate:nil];
        return;
    }

    [self setupKeyboardPanel];
    [self setupFloatingPill];
    [self setupMenuBar];
    [self setupEngines];

    [self showKeyboardAnimated:YES];

    [[NSNotificationCenter defaultCenter]
        addObserver:self
           selector:@selector(screenParamsChanged:)
               name:NSApplicationDidChangeScreenParametersNotification
             object:nil];
}

- (void)renderShowcaseSnapshotToPath:(NSString *)path {
    BOOL dark = [self.forcedAppearance isEqualToString:@"dark"];
    NSAppearance *app = [NSAppearance appearanceNamed:(dark ? NSAppearanceNameDarkAqua : NSAppearanceNameAqua)];
    const CGFloat kbW = 1140.0, kbH = 356.0, pad = 36.0;
    const CGFloat W = kbW + pad * 2.0, H = kbH + pad * 2.0;
    const CGFloat scale = 2.0;

    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc]
        initWithBitmapDataPlanes:NULL
                      pixelsWide:(NSInteger)(W * scale)
                      pixelsHigh:(NSInteger)(H * scale)
                   bitsPerSample:8
                 samplesPerPixel:4
                        hasAlpha:YES
                        isPlanar:NO
                  colorSpaceName:NSCalibratedRGBColorSpace
                     bytesPerRow:0
                    bitsPerPixel:0];
    rep.size = NSMakeSize(W, H);

    NSGraphicsContext *ctx = [NSGraphicsContext graphicsContextWithBitmapImageRep:rep];
    [NSGraphicsContext saveGraphicsState];
    [NSGraphicsContext setCurrentContext:ctx];

    // Background gradient canvas
    NSGradient *bg = dark
        ? [[NSGradient alloc] initWithStartingColor:[NSColor colorWithRed:0.08 green:0.10 blue:0.16 alpha:1.0]
                                        endingColor:[NSColor colorWithRed:0.15 green:0.12 blue:0.24 alpha:1.0]]
        : [[NSGradient alloc] initWithStartingColor:[NSColor colorWithRed:0.86 green:0.91 blue:0.98 alpha:1.0]
                                        endingColor:[NSColor colorWithRed:0.94 green:0.90 blue:0.96 alpha:1.0]];
    [bg drawInRect:NSMakeRect(0, 0, W, H) angle:135.0];

    // Frosted glass keyboard container with soft drop shadow
    NSRect cardRect = NSMakeRect(pad, pad, kbW, kbH);
    NSBezierPath *card = [NSBezierPath bezierPathWithRoundedRect:cardRect xRadius:18.0 yRadius:18.0];
    NSShadow *sh = [[NSShadow alloc] init];
    sh.shadowBlurRadius = 22.0;
    sh.shadowOffset = NSMakeSize(0, -8.0);
    sh.shadowColor = [NSColor colorWithWhite:0.0 alpha:(dark ? 0.55 : 0.22)];
    [NSGraphicsContext saveGraphicsState];
    [sh set];
    [(dark ? [NSColor colorWithWhite:0.14 alpha:0.88] : [NSColor colorWithWhite:0.95 alpha:0.90]) setFill];
    [card fill];
    [NSGraphicsContext restoreGraphicsState];
    [(dark ? [NSColor colorWithWhite:1.0 alpha:0.16] : [NSColor colorWithWhite:0.0 alpha:0.10]) setStroke];
    card.lineWidth = 1.0;
    [card stroke];

    // Render real UKKeyboardView directly into the 2x Retina context over the frosted glass card
    UKKeyboardView *view = [[UKKeyboardView alloc] initWithFrame:NSMakeRect(0, 0, kbW, kbH)];
    view.appearance = app;
    if (self.snapshotInputLabel.length > 0) {
        view.inputSourceLabel = self.snapshotInputLabel;
    }
    if (self.snapshotCandidates.length > 0) {
        view.candidates = [self.snapshotCandidates componentsSeparatedByString:@","];
        view.selectedCandidateIndex = 0;
    }

    [NSGraphicsContext saveGraphicsState];
    [card addClip];
    CGContextRef cg = ctx.CGContext;
    CGContextSaveGState(cg);
    CGContextTranslateCTM(cg, pad, pad + kbH);
    CGContextScaleCTM(cg, 1.0, -1.0);
    NSGraphicsContext *flippedCtx = [NSGraphicsContext graphicsContextWithCGContext:cg flipped:YES];
    [NSGraphicsContext setCurrentContext:flippedCtx];
    [app performAsCurrentDrawingAppearance:^{
        [view drawRect:view.bounds];
    }];
    [NSGraphicsContext setCurrentContext:ctx];
    CGContextRestoreGState(cg);
    [NSGraphicsContext restoreGraphicsState];

    [NSGraphicsContext restoreGraphicsState];

    NSData *png = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
    [png writeToFile:path atomically:YES];
}

- (void)applicationWillTerminate:(NSNotification *)notification {
    (void)notification;
    [_touchEngine stop];
    [_focusMonitor stop];
    [_candidateMonitor stop];
}

- (void)screenParamsChanged:(NSNotification *)note {
    (void)note;
    if (_keyboardVisible) {
        [_kbPanel setFrame:[self targetKeyboardFrame] display:YES];
    }
    [self positionPillDefault];
}

- (void)setupKeyboardPanel {
    NSRect frame = [self targetKeyboardFrame];
    _kbPanel = [[UKNonActivatingPanel alloc]
        initWithContentRect:frame
                  styleMask:(NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel)
                    backing:NSBackingStoreBuffered
                      defer:NO];
    _kbPanel.level = NSStatusWindowLevel;
    _kbPanel.backgroundColor = [NSColor clearColor];
    _kbPanel.opaque = NO;
    _kbPanel.hasShadow = YES;
    _kbPanel.hidesOnDeactivate = NO;
    _kbPanel.ignoresMouseEvents = NO;
    _kbPanel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
                                  NSWindowCollectionBehaviorFullScreenAuxiliary |
                                  NSWindowCollectionBehaviorStationary |
                                  NSWindowCollectionBehaviorIgnoresCycle;

    _glassView = [[NSVisualEffectView alloc] initWithFrame:NSMakeRect(0, 0, frame.size.width, frame.size.height)];
    _glassView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    _glassView.material = NSVisualEffectMaterialHUDWindow;
    _glassView.blendingMode = NSVisualEffectBlendingModeBehindWindow;
    _glassView.state = NSVisualEffectStateActive;
    _glassView.wantsLayer = YES;
    _glassView.layer.cornerRadius = 18.0;
    _glassView.layer.masksToBounds = YES;

    _kbView = [[UKKeyboardView alloc] initWithFrame:_glassView.bounds];
    _kbView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    __weak __typeof__(self) weakSelf = self;
    _kbView.onDismissRequested = ^{
        [weakSelf userDismissedKeyboard];
    };
    _kbView.onCandidateSelected = ^(NSUInteger idx) {
        UKAppDelegate *strongSelf = weakSelf;
        if (strongSelf) [strongSelf->_candidateMonitor selectCandidateAtIndex:idx];
    };
    _kbView.onCandidatePageRequested = ^(BOOL forward) {
        UKAppDelegate *strongSelf = weakSelf;
        if (strongSelf) [strongSelf->_candidateMonitor pageCandidatesForward:forward];
    };
    _kbView.onKeyEmitted = ^(BOOL mayCommitCandidate) {
        UKAppDelegate *strongSelf = weakSelf;
        if (!strongSelf) return;
        if (mayCommitCandidate) {
            [strongSelf->_candidateMonitor notifyPossibleCommitKey];
        } else {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.035 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                               UKAppDelegate *s = weakSelf;
                               if (s) [s->_candidateMonitor requestImmediatePoll];
                           });
        }
    };
    [_glassView addSubview:_kbView];
    _kbPanel.contentView = _glassView;

    [UKKeyInjector shared].onInputSourceChanged = ^(NSString *shortName) {
        UKAppDelegate *strongSelf = weakSelf;
        if (strongSelf) {
            strongSelf->_kbView.inputSourceLabel = shortName;
            [strongSelf->_candidateMonitor clearCandidates];
        }
    };
    _kbView.inputSourceLabel = [UKKeyInjector shared].currentInputSourceShortName;
}

- (void)positionPillDefault {
    NSScreen *screen = [NSScreen mainScreen] ?: [NSScreen screens].firstObject;
    NSRect sf = screen ? screen.frame : NSMakeRect(0, 0, 1524, 1016);
    [_pillPanel setFrameOrigin:NSMakePoint(sf.origin.x + sf.size.width - 66.0, sf.origin.y + 18.0)];
}

- (void)setupFloatingPill {
    NSRect pr = NSMakeRect(0, 0, 48, 36);
    _pillPanel = [[UKNonActivatingPanel alloc]
        initWithContentRect:pr
                  styleMask:(NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel)
                    backing:NSBackingStoreBuffered
                      defer:NO];
    _pillPanel.level = NSStatusWindowLevel;
    _pillPanel.backgroundColor = [NSColor clearColor];
    _pillPanel.opaque = NO;
    _pillPanel.hasShadow = YES;
    _pillPanel.hidesOnDeactivate = NO;
    _pillPanel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
                                    NSWindowCollectionBehaviorFullScreenAuxiliary |
                                    NSWindowCollectionBehaviorStationary |
                                    NSWindowCollectionBehaviorIgnoresCycle;

    _pillView = [[UKFloatingPillView alloc] initWithFrame:pr];
    __weak __typeof__(self) weakSelf = self;
    _pillView.onTap = ^{
        [weakSelf showKeyboardAnimated:YES];
    };
    _pillPanel.contentView = _pillView;
    [self positionPillDefault];
}

- (void)setupMenuBar {
    _statusItem = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
    _statusItem.button.title = @"⌨";
    _statusItem.button.toolTip = @"UniKeys — Native Touch Keyboard for macOS Tablets";

    NSMenu *menu = [[NSMenu alloc] init];
    _toggleItem = [[NSMenuItem alloc] initWithTitle:@"Hide Keyboard" action:@selector(toggleKeyboard:) keyEquivalent:@""];
    _toggleItem.target = self;
    [menu addItem:_toggleItem];

    [menu addItem:[NSMenuItem separatorItem]];

    _autoPopupItem = [[NSMenuItem alloc] initWithTitle:@"Auto-Show on Text Focus" action:@selector(toggleAutoPopup:) keyEquivalent:@""];
    _autoPopupItem.target = self;
    _autoPopupItem.state = NSControlStateValueOn;
    [menu addItem:_autoPopupItem];

    _showPillItem = [[NSMenuItem alloc] initWithTitle:@"Show Floating Trigger Pill" action:@selector(toggleShowPill:) keyEquivalent:@""];
    _showPillItem.target = self;
    _showPillItem.state = NSControlStateValueOn;
    [menu addItem:_showPillItem];

    _hideWithHardwareKbdItem = [[NSMenuItem alloc] initWithTitle:@"Auto-Hide When Hardware Keyboard Attached"
                                                          action:@selector(toggleHideWithHardwareKbd:)
                                                   keyEquivalent:@""];
    _hideWithHardwareKbdItem.target = self;
    _hideWithHardwareKbdItem.state = NSControlStateValueOff;
    [menu addItem:_hideWithHardwareKbdItem];

    _globeAsFnItem = [[NSMenuItem alloc] initWithTitle:@"Bottom-Left 🌐 Acts as Fn Key"
                                                action:@selector(toggleGlobeAsFn:)
                                         keyEquivalent:@""];
    _globeAsFnItem.target = self;
    _globeAsFnItem.state = NSControlStateValueOn;
    [menu addItem:_globeAsFnItem];

    _candidateBarItem = [[NSMenuItem alloc] initWithTitle:@"Show IME Candidate Bar"
                                                   action:@selector(toggleCandidateBar:)
                                            keyEquivalent:@""];
    _candidateBarItem.target = self;
    _candidateBarItem.state = NSControlStateValueOn;
    [menu addItem:_candidateBarItem];

    [menu addItem:[NSMenuItem separatorItem]];

    _statusInfoItem = [[NSMenuItem alloc] initWithTitle:@"Status: Initializing..." action:nil keyEquivalent:@""];
    _statusInfoItem.enabled = NO;
    [menu addItem:_statusInfoItem];

    NSMenuItem *permItem = [[NSMenuItem alloc] initWithTitle:@"Open Privacy Settings (Accessibility / Input Monitoring)"
                                                      action:@selector(openPrivacySettings:)
                                               keyEquivalent:@""];
    permItem.target = self;
    [menu addItem:permItem];

    [menu addItem:[NSMenuItem separatorItem]];

    NSMenuItem *quitItem = [[NSMenuItem alloc] initWithTitle:@"Quit UniKeys" action:@selector(terminate:) keyEquivalent:@"q"];
    quitItem.target = NSApp;
    [menu addItem:quitItem];

    _statusItem.menu = menu;
}

- (void)setupEngines {
    __weak __typeof__(self) weakSelf = self;

    _touchEngine = [[UKTouchHidEngine alloc] init];
    _touchEngine.hitTestScreenPoint = ^BOOL(NSPoint screenPt) {
        UKAppDelegate *strongSelf = weakSelf;
        if (!strongSelf) return NO;
        if (strongSelf->_keyboardVisible && NSPointInRect(screenPt, strongSelf->_kbPanel.frame)) {
            return YES;
        }
        if (!strongSelf->_keyboardVisible && strongSelf->_showFloatingPill &&
            strongSelf->_pillPanel.isVisible && NSPointInRect(screenPt, strongSelf->_pillPanel.frame)) {
            return YES;
        }
        return NO;
    };
    _touchEngine.onTouchEvent = ^(UKTouchEvent ev) {
        UKAppDelegate *strongSelf = weakSelf;
        if (!strongSelf) return;
        if (strongSelf->_keyboardVisible) {
            NSPoint winPt = [strongSelf->_kbPanel convertPointFromScreen:ev.screenPoint];
            NSPoint viewPt = [strongSelf->_kbView convertPoint:winPt fromView:nil];
            [strongSelf->_kbView handleTouchId:ev.contactId phase:ev.phase viewPoint:viewPt];
        } else if (strongSelf->_showFloatingPill && strongSelf->_pillPanel.isVisible) {
            if (ev.phase == UKTouchPhase::Ended && NSPointInRect(ev.screenPoint, strongSelf->_pillPanel.frame)) {
                [strongSelf showKeyboardAnimated:YES];
            }
        }
    };
    _touchEngine.onTouchOutside = ^(__unused NSPoint screenPt) {
        UKAppDelegate *s0 = weakSelf;
        if (s0) [s0->_candidateMonitor notifyPossibleCommitKey];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.18 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
                           UKAppDelegate *strongSelf = weakSelf;
                           if (strongSelf) [strongSelf->_focusMonitor evaluateNow];
                       });
    };
    [_touchEngine start];

    _focusMonitor = [[UKFocusMonitor alloc] init];
    _focusMonitor.autoPopupEnabled = YES;
    _focusMonitor.hideWhenHardwareKeyboardAttached = NO;
    _focusMonitor.onEditableFocusChanged = ^(BOOL isEditable) {
        if (isEditable) {
            [weakSelf showKeyboardAnimated:YES];
        } else {
            [weakSelf hideKeyboardAnimated:YES];
        }
    };
    [_focusMonitor start];

    _candidateMonitor = [[UKCandidateMonitor alloc] init];
    _candidateMonitor.enabled = YES;
    _candidateMonitor.onCandidatesChanged = ^(NSArray<NSString *> *candidates, NSInteger selectedIndex) {
        UKAppDelegate *strongSelf = weakSelf;
        if (!strongSelf) return;
        strongSelf->_kbView.candidates = candidates;
        strongSelf->_kbView.selectedCandidateIndex = selectedIndex;
    };
    [_candidateMonitor start];

    [self updateStatusMenuText];
    [NSTimer scheduledTimerWithTimeInterval:3.0 repeats:YES block:^(__unused NSTimer *t) {
        [weakSelf updateStatusMenuText];
    }];
}

- (void)updateStatusMenuText {
    if (_focusMonitor.axTrusted && !_touchEngine.eventTapActive) {
        [_touchEngine start];
    }
    NSString *ax = _focusMonitor.axTrusted ? @"Accessibility ✓" : @"Accessibility Required";
    NSString *hid = _touchEngine.hidActive ? @"10-Finger HID ✓" : @"Single-Touch (Grant Input Monitoring)";
    _statusInfoItem.title = [NSString stringWithFormat:@"%@ · %@", ax, hid];
}

#pragma mark - Show / Hide with smooth iPadOS slide animation

- (void)showKeyboardAnimated:(BOOL)animated {
    if (_keyboardVisible) return;
    _keyboardVisible = YES;
    _toggleItem.title = @"Hide Keyboard";
    [_candidateMonitor setActive:YES];
    [_pillPanel orderOut:nil];

    NSRect target = [self targetKeyboardFrame];
    if (animated) {
        NSRect start = target;
        start.origin.y -= target.size.height + 20.0;
        [_kbPanel setFrame:start display:NO];
        _kbPanel.alphaValue = 0.0;
        [_kbPanel orderFrontRegardless];

        [NSAnimationContext runAnimationGroup:^(NSAnimationContext *ctx) {
            ctx.duration = 0.20;
            ctx.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
            [_kbPanel.animator setFrame:target display:YES];
            [_kbPanel.animator setAlphaValue:1.0];
        } completionHandler:nil];
    } else {
        [_kbPanel setFrame:target display:YES];
        _kbPanel.alphaValue = 1.0;
        [_kbPanel orderFrontRegardless];
    }
}

- (void)hideKeyboardAnimated:(BOOL)animated {
    if (!_keyboardVisible) return;
    _keyboardVisible = NO;
    _toggleItem.title = @"Show Keyboard";
    [_candidateMonitor setActive:NO];
    [_kbView resetTransientState];

    NSRect cur = _kbPanel.frame;
    if (animated) {
        NSRect end = cur;
        end.origin.y -= cur.size.height + 20.0;
        [NSAnimationContext runAnimationGroup:^(NSAnimationContext *ctx) {
            ctx.duration = 0.16;
            ctx.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseIn];
            [_kbPanel.animator setFrame:end display:YES];
            [_kbPanel.animator setAlphaValue:0.0];
        } completionHandler:^{
            if (!self->_keyboardVisible) {
                [self->_kbPanel orderOut:nil];
                if (self->_showFloatingPill) [self->_pillPanel orderFrontRegardless];
            }
        }];
    } else {
        [_kbPanel orderOut:nil];
        if (_showFloatingPill) [_pillPanel orderFrontRegardless];
    }
}

- (void)userDismissedKeyboard {
    [_focusMonitor suppressUntilFocusChanges];
    [self hideKeyboardAnimated:YES];
}

#pragma mark - Menu actions

- (void)toggleKeyboard:(id)sender {
    (void)sender;
    if (_keyboardVisible) [self userDismissedKeyboard];
    else [self showKeyboardAnimated:YES];
}

- (void)toggleAutoPopup:(NSMenuItem *)sender {
    BOOL next = (sender.state != NSControlStateValueOn);
    sender.state = next ? NSControlStateValueOn : NSControlStateValueOff;
    _focusMonitor.autoPopupEnabled = next;
}

- (void)toggleShowPill:(NSMenuItem *)sender {
    BOOL next = (sender.state != NSControlStateValueOn);
    sender.state = next ? NSControlStateValueOn : NSControlStateValueOff;
    _showFloatingPill = next;
    if (!_keyboardVisible) {
        if (next) [_pillPanel orderFrontRegardless];
        else [_pillPanel orderOut:nil];
    }
}

- (void)toggleHideWithHardwareKbd:(NSMenuItem *)sender {
    BOOL next = (sender.state != NSControlStateValueOn);
    sender.state = next ? NSControlStateValueOn : NSControlStateValueOff;
    _focusMonitor.hideWhenHardwareKeyboardAttached = next;
    [_focusMonitor evaluateNow];
}

- (void)toggleGlobeAsFn:(NSMenuItem *)sender {
    BOOL next = (sender.state != NSControlStateValueOn);
    sender.state = next ? NSControlStateValueOn : NSControlStateValueOff;
    _kbView.globeActsAsFnKey = next;
    [_kbView setNeedsDisplay:YES];
}

- (void)toggleCandidateBar:(NSMenuItem *)sender {
    BOOL next = (sender.state != NSControlStateValueOn);
    sender.state = next ? NSControlStateValueOn : NSControlStateValueOff;
    _candidateMonitor.enabled = next;
}

- (void)openPrivacySettings:(id)sender {
    (void)sender;
    [[NSWorkspace sharedWorkspace] openURL:
        [NSURL URLWithString:@"x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"]];
}

@end

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        NSApplication *app = [NSApplication sharedApplication];
        app.activationPolicy = NSApplicationActivationPolicyAccessory;
        UKAppDelegate *delegate = [[UKAppDelegate alloc] init];
        for (int i = 1; i < argc; ++i) {
            NSString *arg = [NSString stringWithUTF8String:argv[i]];
            if ([arg isEqualToString:@"--appearance"] && i + 1 < argc) {
                delegate.forcedAppearance = [NSString stringWithUTF8String:argv[++i]];
            } else if ([arg isEqualToString:@"--snapshot"] && i + 1 < argc) {
                delegate.snapshotPath = [NSString stringWithUTF8String:argv[++i]];
            } else if ([arg isEqualToString:@"--input-label"] && i + 1 < argc) {
                delegate.snapshotInputLabel = [NSString stringWithUTF8String:argv[++i]];
            } else if ([arg isEqualToString:@"--candidates"] && i + 1 < argc) {
                delegate.snapshotCandidates = [NSString stringWithUTF8String:argv[++i]];
            }
        }
        app.delegate = delegate;
        [app run];
    }
    return 0;
}
