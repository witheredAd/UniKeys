#pragma once
#import <Cocoa/Cocoa.h>
#import <IOKit/hid/IOHIDManager.h>

enum class UKTouchPhase : uint8_t {
    Began = 0,
    Moved,
    Ended,
};

struct UKTouchEvent {
    uint32_t contactId;
    UKTouchPhase phase;
    NSPoint screenPoint; // AppKit screen coordinates (bottom-left origin)
};

@interface UKTouchHidEngine : NSObject

@property (nonatomic, readonly) BOOL hidActive;
@property (nonatomic, readonly) BOOL eventTapActive;

// Returns YES if the given AppKit screen point lies inside the active keyboard or trigger UI.
@property (nonatomic, copy) BOOL (^hitTestScreenPoint)(NSPoint screenPt);
// Delivered on main queue for contacts owned by the keyboard UI.
@property (nonatomic, copy) void (^onTouchEvent)(UKTouchEvent ev);
// Delivered on main queue when a finger taps outside the keyboard UI (for auto-dismiss checks).
@property (nonatomic, copy) void (^onTouchOutside)(NSPoint screenPt);

- (void)start;
- (void)stop;

@end
