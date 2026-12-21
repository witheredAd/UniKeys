#pragma once
#import <Cocoa/Cocoa.h>
#import <Carbon/Carbon.h>

@interface UKKeyInjector : NSObject

@property (nonatomic, readonly, copy) NSString *currentInputSourceShortName;
@property (nonatomic, copy) void (^onInputSourceChanged)(NSString *shortName);

+ (instancetype)shared;

// Emit a complete hardware-faithful FlagsChanged + KeyDown + KeyUp sequence.
- (void)sendKeyCode:(uint16_t)keyCode flags:(CGEventFlags)flags;
// Emit an individual KeyDown or KeyUp event (for held keys / custom sequences).
- (void)sendKeyCode:(uint16_t)keyCode down:(BOOL)isDown flags:(CGEventFlags)flags;
// Emit a real physical Fn / Globe key FlagsChanged press or release (kVK_Function = 63).
- (void)sendFunctionKeyDown:(BOOL)isDown;
// Cycle to the next enabled keyboard input source (ABC <-> Pinyin, etc.).
- (void)switchToNextInputSource;
// Refresh cached input source display label.
- (void)refreshInputSourceLabel;

@end
