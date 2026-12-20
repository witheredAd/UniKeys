#pragma once
#import <Cocoa/Cocoa.h>

@interface UKFocusMonitor : NSObject

@property (nonatomic, assign) BOOL autoPopupEnabled;
@property (nonatomic, assign) BOOL hideWhenHardwareKeyboardAttached;
@property (nonatomic, readonly) BOOL axTrusted;
@property (nonatomic, readonly) BOOL hardwareKeyboardAttached;

// Called on main thread whenever focus enters or leaves an editable text control.
@property (nonatomic, copy) void (^onEditableFocusChanged)(BOOL isEditable);

- (void)start;
- (void)stop;
// Call when user manually dismisses the keyboard so it does not re-pop for the same control.
- (void)suppressUntilFocusChanges;
// Force an immediate re-evaluation (e.g., after tapping outside the keyboard).
- (void)evaluateNow;

@end
