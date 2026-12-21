#pragma once
#import <Cocoa/Cocoa.h>
#import "KeyLayout.h"
#import "TouchHidEngine.h"

@interface UKKeyboardView : NSView

@property (nonatomic, copy) NSString *inputSourceLabel;
@property (nonatomic, assign) BOOL globeActsAsFnKey;
@property (nonatomic, copy) void (^onDismissRequested)(void);

// Direct 10-finger touch entry point (coordinates in this view's flipped coordinate space)
- (void)handleTouchId:(uint32_t)contactId phase:(UKTouchPhase)phase viewPoint:(NSPoint)pt;
// Clear all pressed touches / sticky timers (called on hide)
- (void)resetTransientState;

@end
