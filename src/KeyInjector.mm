#import "KeyInjector.h"
#import <IOKit/hidsystem/IOLLEvent.h>
#include <dlfcn.h>

typedef void (*SLSKeyEventUpdateCharTransFn)(CGEventRef);

@interface UKKeyInjector ()
@property (nonatomic, strong) id tisObserver;
@property (nonatomic, readwrite, copy) NSString *currentInputSourceShortName;
@end

@implementation UKKeyInjector {
    CGEventSourceRef _eventSource;
    dispatch_queue_t _postQueue;
    SLSKeyEventUpdateCharTransFn _slsUpdateCharTrans;
    uint32_t _kbdType;
}

+ (instancetype)shared {
    static UKKeyInjector *inst = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        inst = [[UKKeyInjector alloc] init];
    });
    return inst;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        // Match macOS Assistive Control's event source and serial output queue so
        // system IMEs (SCIM/TCIM/Kotoeri) and SymbolicHotKeys handle injected keys faithfully.
        _eventSource = CGEventSourceCreate(kCGEventSourceStateCombinedSessionState);
        _postQueue = dispatch_queue_create("org.unixnu.unikeys.keypost", DISPATCH_QUEUE_SERIAL);
        _kbdType = LMGetKbdType();
        if (_kbdType == 0) _kbdType = 40; // ANSI fallback

        void *sl = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY);
        if (sl) {
            _slsUpdateCharTrans = (SLSKeyEventUpdateCharTransFn)dlsym(sl, "SLSKeyEventUpdateCharacterTranslation");
        }

        _currentInputSourceShortName = @"ABC";
        [self refreshInputSourceLabel];
        __weak __typeof__(self) weakSelf = self;
        _tisObserver = [[NSDistributedNotificationCenter defaultCenter]
            addObserverForName:(NSString *)kTISNotifySelectedKeyboardInputSourceChanged
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(__unused NSNotification *note) {
                        [weakSelf refreshInputSourceLabel];
                    }];
    }
    return self;
}

- (void)dealloc {
    if (_tisObserver) {
        [[NSDistributedNotificationCenter defaultCenter] removeObserver:_tisObserver];
    }
    if (_eventSource) CFRelease(_eventSource);
}

static bool IsArrowOrNavKey(uint16_t vk) {
    return vk == kVK_LeftArrow || vk == kVK_RightArrow ||
           vk == kVK_DownArrow || vk == kVK_UpArrow ||
           vk == kVK_Home || vk == kVK_End ||
           vk == kVK_PageUp || vk == kVK_PageDown ||
           vk == kVK_ForwardDelete;
}

static CGEventFlags EnrichModifierFlags(CGEventFlags flags, uint16_t keyCode) {
    CGEventFlags out = flags;
    // Device-dependent left-side modifier bits matching physical Apple HID keyboards.
    if (flags & kCGEventFlagMaskControl)   out |= (CGEventFlags)NX_DEVICELCTLKEYMASK;   // 0x01
    if (flags & kCGEventFlagMaskShift)     out |= (CGEventFlags)NX_DEVICELSHIFTKEYMASK; // 0x02
    if (flags & kCGEventFlagMaskCommand)   out |= (CGEventFlags)NX_DEVICELCMDKEYMASK;   // 0x08
    if (flags & kCGEventFlagMaskAlternate) out |= (CGEventFlags)NX_DEVICELALTKEYMASK;   // 0x20
    // macOS SymbolicHotKeys (Spaces / Mission Control) require SecondaryFn + NumericPad on arrows.
    if (IsArrowOrNavKey(keyCode)) {
        out |= (kCGEventFlagMaskNumericPad | kCGEventFlagMaskSecondaryFn);
    }
    return out;
}

static CGEventTapLocation TapLocationForFlags(CGEventFlags flags) {
    // WindowServer intercepts system shortcuts (Ctrl+Arrows, Cmd+Tab, Spotlight) at kCGHIDEventTap.
    const CGEventFlags sysModMask = kCGEventFlagMaskControl | kCGEventFlagMaskCommand | kCGEventFlagMaskAlternate;
    return (flags & sysModMask) ? kCGHIDEventTap : kCGSessionEventTap;
}

- (void)postFlagsChangedKey:(uint16_t)modVk flags:(CGEventFlags)flags tap:(CGEventTapLocation)tap {
    CGEventRef ev = CGEventCreateKeyboardEvent(_eventSource, (CGKeyCode)modVk, (flags != 0));
    if (!ev) return;
    CGEventSetType(ev, kCGEventFlagsChanged);
    CGEventSetFlags(ev, flags);
    CGEventSetIntegerValueField(ev, kCGKeyboardEventKeyboardType, (int64_t)_kbdType);
    CGEventPost(tap, ev);
    CFRelease(ev);
}

- (void)postEventInternal:(uint16_t)keyCode down:(BOOL)isDown flags:(CGEventFlags)rawFlags {
    CGEventFlags flags = EnrichModifierFlags(rawFlags, keyCode);
    CGEventTapLocation tap = TapLocationForFlags(rawFlags);

    CGEventRef ev = CGEventCreateKeyboardEvent(_eventSource, (CGKeyCode)keyCode, isDown ? true : false);
    if (!ev) return;

    CGEventSetFlags(ev, flags);
    CGEventSetIntegerValueField(ev, kCGKeyboardEventKeyboardType, (int64_t)_kbdType);
    if (_slsUpdateCharTrans) {
        _slsUpdateCharTrans(ev);
    }

    CGEventPost(tap, ev);
    CFRelease(ev);
}

- (void)sendKeyCode:(uint16_t)keyCode down:(BOOL)isDown flags:(CGEventFlags)flags {
    dispatch_async(_postQueue, ^{
        [self postEventInternal:keyCode down:isDown flags:flags];
    });
}

- (void)sendFunctionKeyDown:(BOOL)isDown {
    dispatch_async(_postQueue, ^{
        CGEventFlags flags = isDown ? kCGEventFlagMaskSecondaryFn : 0;
        // Post to kCGHIDEventTap so WindowServer, system Globe actions, and third-party
        // Fn/Globe listeners (CGEventTap / NSEvent global flagsChanged monitors) all see it.
        [self postFlagsChangedKey:kVK_Function flags:flags tap:kCGHIDEventTap];
    });
}

- (void)sendKeyCode:(uint16_t)keyCode flags:(CGEventFlags)rawFlags {
    dispatch_async(_postQueue, ^{
        CGEventTapLocation tap = TapLocationForFlags(rawFlags);
        CGEventFlags curMod = 0;

        // 1. Emit FlagsChanged press events before the key (matching physical keyboards).
        if (rawFlags != 0) {
            if (rawFlags & kCGEventFlagMaskControl) {
                curMod |= (kCGEventFlagMaskControl | (CGEventFlags)NX_DEVICELCTLKEYMASK);
                [self postFlagsChangedKey:kVK_Control flags:curMod tap:tap];
            }
            if (rawFlags & kCGEventFlagMaskAlternate) {
                curMod |= (kCGEventFlagMaskAlternate | (CGEventFlags)NX_DEVICELALTKEYMASK);
                [self postFlagsChangedKey:kVK_Option flags:curMod tap:tap];
            }
            if (rawFlags & kCGEventFlagMaskCommand) {
                curMod |= (kCGEventFlagMaskCommand | (CGEventFlags)NX_DEVICELCMDKEYMASK);
                [self postFlagsChangedKey:kVK_Command flags:curMod tap:tap];
            }
            if (rawFlags & kCGEventFlagMaskShift) {
                curMod |= (kCGEventFlagMaskShift | (CGEventFlags)NX_DEVICELSHIFTKEYMASK);
                [self postFlagsChangedKey:kVK_Shift flags:curMod tap:tap];
            }
            usleep(6000);
        }

        // 2. Emit KeyDown -> 12 ms hold -> KeyUp.
        [self postEventInternal:keyCode down:YES flags:rawFlags];
        usleep(12000);
        [self postEventInternal:keyCode down:NO flags:rawFlags];

        // 3. Emit matching FlagsChanged release events in reverse order.
        if (rawFlags != 0) {
            usleep(6000);
            if (rawFlags & kCGEventFlagMaskShift) {
                curMod &= ~(kCGEventFlagMaskShift | (CGEventFlags)NX_DEVICELSHIFTKEYMASK);
                [self postFlagsChangedKey:kVK_Shift flags:curMod tap:tap];
            }
            if (rawFlags & kCGEventFlagMaskCommand) {
                curMod &= ~(kCGEventFlagMaskCommand | (CGEventFlags)NX_DEVICELCMDKEYMASK);
                [self postFlagsChangedKey:kVK_Command flags:curMod tap:tap];
            }
            if (rawFlags & kCGEventFlagMaskAlternate) {
                curMod &= ~(kCGEventFlagMaskAlternate | (CGEventFlags)NX_DEVICELALTKEYMASK);
                [self postFlagsChangedKey:kVK_Option flags:curMod tap:tap];
            }
            if (rawFlags & kCGEventFlagMaskControl) {
                curMod &= ~(kCGEventFlagMaskControl | (CGEventFlags)NX_DEVICELCTLKEYMASK);
                [self postFlagsChangedKey:kVK_Control flags:curMod tap:tap];
            }
        }
    });
}

- (NSString *)shortNameForInputSource:(TISInputSourceRef)src {
    if (!src) return @"ABC";
    CFStringRef sid = (CFStringRef)TISGetInputSourceProperty(src, kTISPropertyInputSourceID);
    CFStringRef name = (CFStringRef)TISGetInputSourceProperty(src, kTISPropertyLocalizedName);
    NSString *sidStr = sid ? (__bridge NSString *)sid : @"";
    NSString *nameStr = name ? (__bridge NSString *)name : @"";

    if ([sidStr containsString:@"SCIM"] || [sidStr containsString:@"Pinyin"] || [nameStr containsString:@"拼音"]) {
        return @"拼音";
    }
    if ([sidStr containsString:@"TCIM"] || [nameStr containsString:@"繁"]) {
        return @"繁體";
    }
    if ([sidStr containsString:@"Japanese"] || [sidStr containsString:@"Kotoeri"]) {
        return @"日本語";
    }
    if ([sidStr containsString:@"Korean"]) {
        return @"한국어";
    }
    if ([sidStr containsString:@"ABC"] || [sidStr containsString:@"US"]) {
        return @"ABC";
    }
    if (nameStr.length > 0) {
        return nameStr.length > 5 ? [nameStr substringToIndex:5] : nameStr;
    }
    return @"ABC";
}

- (void)refreshInputSourceLabel {
    TISInputSourceRef cur = TISCopyCurrentKeyboardInputSource();
    NSString *label = [self shortNameForInputSource:cur];
    if (cur) CFRelease(cur);
    if (![label isEqualToString:self.currentInputSourceShortName]) {
        self.currentInputSourceShortName = label;
        if (self.onInputSourceChanged) {
            self.onInputSourceChanged(label);
        }
    }
}

- (void)switchToNextInputSource {
    NSDictionary *filter = @{
        (__bridge NSString *)kTISPropertyInputSourceCategory: (__bridge NSString *)kTISCategoryKeyboardInputSource,
        (__bridge NSString *)kTISPropertyInputSourceIsSelectCapable: @YES,
        (__bridge NSString *)kTISPropertyInputSourceIsEnabled: @YES,
    };
    CFArrayRef list = TISCreateInputSourceList((__bridge CFDictionaryRef)filter, false);
    if (!list) return;

    CFIndex count = CFArrayGetCount(list);
    if (count > 1) {
        TISInputSourceRef cur = TISCopyCurrentKeyboardInputSource();
        CFStringRef curID = cur ? (CFStringRef)TISGetInputSourceProperty(cur, kTISPropertyInputSourceID) : NULL;
        CFIndex curIdx = -1;
        for (CFIndex i = 0; i < count; ++i) {
            TISInputSourceRef s = (TISInputSourceRef)CFArrayGetValueAtIndex(list, i);
            CFStringRef sid = (CFStringRef)TISGetInputSourceProperty(s, kTISPropertyInputSourceID);
            if (curID && sid && CFEqual(curID, sid)) {
                curIdx = i;
                break;
            }
        }
        CFIndex nextIdx = (curIdx >= 0) ? ((curIdx + 1) % count) : 0;
        TISInputSourceRef nextSrc = (TISInputSourceRef)CFArrayGetValueAtIndex(list, nextIdx);
        TISSelectInputSource(nextSrc);
        if (cur) CFRelease(cur);
    }
    CFRelease(list);
    [self refreshInputSourceLabel];
}

@end
