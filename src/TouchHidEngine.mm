#import "TouchHidEngine.h"
#import <CoreGraphics/CoreGraphics.h>
#include <unordered_map>
#include <unordered_set>
#include <vector>

namespace {
struct TrackedFinger {
    uint32_t id = 0;
    NSPoint pt = NSZeroPoint;
    bool ownedByKeyboard = false;
};

struct GenericContactSlot {
    uint32_t cid = 0;
    bool hasCid = false;
    bool tip = false;
    double normX = 0.0;
    double normY = 0.0;
    bool hasX = false;
    bool hasY = false;
};

struct DeviceState {
    bool usesFastReport3 = false;
    std::vector<uint8_t> reportBuf = std::vector<uint8_t>(256, 0);
    // Generic HID Digitizer state keyed by parent collection cookie (Finger collection).
    std::unordered_map<uint32_t, GenericContactSlot> genericSlots;
    bool genericDirty = false;
};
} // namespace

@interface UKTouchHidEngine ()
@property (nonatomic, readwrite) BOOL hidActive;
@property (nonatomic, readwrite) BOOL eventTapActive;
@end

@implementation UKTouchHidEngine {
    IOHIDManagerRef _hidMgr;
    CFMachPortRef _eventTap;
    CFRunLoopSourceRef _tapSource;

    std::unordered_map<uint32_t, TrackedFinger> _activeFingers;
    std::unordered_map<uintptr_t, DeviceState> _devices;
    CFAbsoluteTime _lastOwnedFingerTime;
    int _ownedFingerCount;
    BOOL _swallowedMouseDown;
    BOOL _genericFlushScheduled;
}

static void HandleHIDReport(void *context, IOReturn result, void *sender,
                            IOHIDReportType type, uint32_t reportID,
                            uint8_t *report, CFIndex reportLength) {
    (void)result; (void)type;
    if (reportID != 3 || reportLength < 62) return;
    UKTouchHidEngine *engine = (__bridge UKTouchHidEngine *)context;
    [engine processFastReport3:report length:reportLength sender:(uintptr_t)sender];
}

static void HandleHIDValue(void *context, IOReturn result, void *sender, IOHIDValueRef value) {
    (void)result;
    if (!value) return;
    UKTouchHidEngine *engine = (__bridge UKTouchHidEngine *)context;
    [engine processGenericHIDValue:value sender:(uintptr_t)sender];
}

static void HandleDeviceMatched(void *context, IOReturn result, void *sender, IOHIDDeviceRef device) {
    (void)result; (void)sender;
    UKTouchHidEngine *engine = (__bridge UKTouchHidEngine *)context;
    [engine registerDevice:device];
}

static void HandleDeviceRemoved(void *context, IOReturn result, void *sender, IOHIDDeviceRef device) {
    (void)result; (void)sender;
    UKTouchHidEngine *engine = (__bridge UKTouchHidEngine *)context;
    [engine unregisterDevice:device];
}

static CGEventRef EventTapCallback(CGEventTapProxy proxy, CGEventType type,
                                   CGEventRef event, void *refcon) {
    (void)proxy;
    UKTouchHidEngine *engine = (__bridge UKTouchHidEngine *)refcon;
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        [engine reenableEventTap];
        return event;
    }
    return [engine filterCGEvent:event type:type];
}

- (void)registerDevice:(IOHIDDeviceRef)device {
    if (!device) return;
    uintptr_t key = (uintptr_t)device;
    if (_devices.find(key) != _devices.end()) return;
    DeviceState &st = _devices[key];
    // Fast path for compact UniXNU 10-finger Report ID 3 touchscreens.
    IOHIDDeviceRegisterInputReportCallback(device, st.reportBuf.data(), (CFIndex)st.reportBuf.size(),
                                           HandleHIDReport, (__bridge void *)self);
    // Generic fallback for any standard USB-C / I2C HID Digitizer touchscreen.
    IOHIDDeviceRegisterInputValueCallback(device, HandleHIDValue, (__bridge void *)self);
}

- (void)unregisterDevice:(IOHIDDeviceRef)device {
    if (!device) return;
    _devices.erase((uintptr_t)device);
}

- (void)reenableEventTap {
    if (_eventTap) {
        CGEventTapEnable(_eventTap, true);
    }
}

- (CGEventRef)filterCGEvent:(CGEventRef)event type:(CGEventType)type {
    if (!self.hidActive || !self.hitTestScreenPoint) return event;
    if (type != kCGEventLeftMouseDown &&
        type != kCGEventLeftMouseDragged &&
        type != kCGEventLeftMouseUp) {
        return event;
    }

    // Keep mouseDown / mouseDragged / mouseUp strictly paired so WindowServer never
    // sees an orphaned LeftMouseDown (which breaks active IME composition).
    if (type == kCGEventLeftMouseDown) {
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        BOOL recentFinger = (_ownedFingerCount > 0) || ((now - _lastOwnedFingerTime) < 0.22);
        CGPoint cgPt = CGEventGetLocation(event);
        NSScreen *mainScreen = [NSScreen screens].firstObject;
        CGFloat screenH = mainScreen ? mainScreen.frame.size.height : 1080.0;
        NSPoint appkitPt = NSMakePoint(cgPt.x, screenH - cgPt.y);
        if (recentFinger && (self.hitTestScreenPoint(appkitPt) || _ownedFingerCount > 0)) {
            _swallowedMouseDown = YES;
            return NULL;
        }
        _swallowedMouseDown = NO;
        return event;
    }

    if (type == kCGEventLeftMouseDragged) {
        return _swallowedMouseDown ? NULL : event;
    }

    if (_swallowedMouseDown) {
        _swallowedMouseDown = NO;
        return NULL;
    }
    return event;
}

- (void)commitTips:(const std::unordered_map<uint32_t, NSPoint> &)currentTips {
    std::vector<UKTouchEvent> toEmit;
    std::vector<NSPoint> outsideTaps;
    std::vector<uint32_t> endedIds;

    // 1. Ended contacts
    for (const auto &kv : _activeFingers) {
        if (currentTips.find(kv.first) == currentTips.end()) {
            endedIds.push_back(kv.first);
            if (kv.second.ownedByKeyboard) {
                toEmit.push_back(UKTouchEvent{ kv.first, UKTouchPhase::Ended, kv.second.pt });
            }
        }
    }
    for (uint32_t id : endedIds) {
        _activeFingers.erase(id);
    }

    // 2. Began / moved contacts
    for (const auto &kv : currentTips) {
        uint32_t cid = kv.first;
        NSPoint pt = kv.second;
        auto it = _activeFingers.find(cid);
        if (it == _activeFingers.end()) {
            bool hit = self.hitTestScreenPoint ? (self.hitTestScreenPoint(pt) == YES) : false;
            _activeFingers[cid] = TrackedFinger{ cid, pt, hit };
            if (hit) {
                toEmit.push_back(UKTouchEvent{ cid, UKTouchPhase::Began, pt });
            } else {
                outsideTaps.push_back(pt);
            }
        } else {
            it->second.pt = pt;
            if (it->second.ownedByKeyboard) {
                toEmit.push_back(UKTouchEvent{ cid, UKTouchPhase::Moved, pt });
            }
        }
    }

    int owned = 0;
    for (const auto &kv : _activeFingers) {
        if (kv.second.ownedByKeyboard) owned++;
    }
    _ownedFingerCount = owned;
    if (owned > 0 || !toEmit.empty()) {
        _lastOwnedFingerTime = CFAbsoluteTimeGetCurrent();
    }

    if (self.onTouchEvent) {
        for (const auto &ev : toEmit) {
            self.onTouchEvent(ev);
        }
    }
    if (self.onTouchOutside) {
        for (const auto &pt : outsideTaps) {
            self.onTouchOutside(pt);
        }
    }
}

- (void)processFastReport3:(const uint8_t *)report length:(CFIndex)len sender:(uintptr_t)senderKey {
    if (len < 62 || report[0] != 3) return;
    auto devIt = _devices.find(senderKey);
    if (devIt != _devices.end()) {
        devIt->second.usesFastReport3 = true;
    }
    NSScreen *mainScreen = [NSScreen screens].firstObject;
    if (!mainScreen) return;
    NSRect screenFrame = mainScreen.frame;

    uint8_t count = report[61];
    if (count > 10) count = 10;

    std::unordered_map<uint32_t, NSPoint> currentTips;
    for (int i = 0; i < 10; ++i) {
        const uint8_t *f = report + 1 + i * 6;
        uint8_t flags = f[0];
        bool tip = (flags & 0x01) != 0;
        uint8_t cid = f[1];
        uint16_t rx = (uint16_t)f[2] | ((uint16_t)f[3] << 8);
        uint16_t ry = (uint16_t)f[4] | ((uint16_t)f[5] << 8);
        if (tip && (rx > 0 || ry > 0 || i < count)) {
            CGFloat sx = screenFrame.origin.x + ((CGFloat)rx / 32767.0) * screenFrame.size.width;
            CGFloat sy = screenFrame.origin.y + (1.0 - ((CGFloat)ry / 32767.0)) * screenFrame.size.height;
            currentTips[(uint32_t)cid] = NSMakePoint(sx, sy);
        }
    }
    [self commitTips:currentTips];
}

- (void)processGenericHIDValue:(IOHIDValueRef)value sender:(uintptr_t)senderKey {
    auto devIt = _devices.find(senderKey);
    if (devIt == _devices.end() || devIt->second.usesFastReport3) return;

    IOHIDElementRef el = IOHIDValueGetElement(value);
    if (!el) return;
    uint32_t page = IOHIDElementGetUsagePage(el);
    uint32_t usage = IOHIDElementGetUsage(el);

    // Group elements by their enclosing Finger logical collection cookie.
    IOHIDElementRef parent = IOHIDElementGetParent(el);
    uint32_t slotKey = parent ? (uint32_t)IOHIDElementGetCookie(parent) : 0;

    DeviceState &dev = devIt->second;
    CFIndex rawVal = IOHIDValueGetIntegerValue(value);

    if (page == kHIDPage_Digitizer && usage == kHIDUsage_Dig_TipSwitch) {
        dev.genericSlots[slotKey].tip = (rawVal != 0);
        dev.genericDirty = true;
    } else if (page == kHIDPage_Digitizer && usage == kHIDUsage_Dig_ContactIdentifier) {
        dev.genericSlots[slotKey].cid = (uint32_t)rawVal;
        dev.genericSlots[slotKey].hasCid = true;
        dev.genericDirty = true;
    } else if (page == kHIDPage_GenericDesktop && (usage == kHIDUsage_GD_X || usage == kHIDUsage_GD_Y)) {
        CFIndex lo = IOHIDElementGetLogicalMin(el);
        CFIndex hi = IOHIDElementGetLogicalMax(el);
        double norm = (hi > lo) ? ((double)(rawVal - lo) / (double)(hi - lo)) : 0.0;
        if (norm < 0.0) norm = 0.0;
        if (norm > 1.0) norm = 1.0;
        if (usage == kHIDUsage_GD_X) {
            dev.genericSlots[slotKey].normX = norm;
            dev.genericSlots[slotKey].hasX = true;
        } else {
            dev.genericSlots[slotKey].normY = norm;
            dev.genericSlots[slotKey].hasY = true;
        }
        dev.genericDirty = true;
    } else {
        return;
    }

    if (!_genericFlushScheduled) {
        _genericFlushScheduled = YES;
        __weak __typeof__(self) weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf flushGenericTouchFrame];
        });
    }
}

- (void)flushGenericTouchFrame {
    _genericFlushScheduled = NO;
    NSScreen *mainScreen = [NSScreen screens].firstObject;
    if (!mainScreen) return;
    NSRect screenFrame = mainScreen.frame;

    bool anyDirty = false;
    std::unordered_map<uint32_t, NSPoint> currentTips;
    for (auto &kv : _devices) {
        DeviceState &dev = kv.second;
        if (dev.usesFastReport3 || !dev.genericDirty) continue;
        anyDirty = true;
        dev.genericDirty = false;
        for (const auto &skv : dev.genericSlots) {
            const GenericContactSlot &s = skv.second;
            if (s.tip && s.hasX && s.hasY) {
                uint32_t cid = s.hasCid ? s.cid : skv.first;
                CGFloat sx = screenFrame.origin.x + s.normX * screenFrame.size.width;
                CGFloat sy = screenFrame.origin.y + (1.0 - s.normY) * screenFrame.size.height;
                currentTips[cid] = NSMakePoint(sx, sy);
            }
        }
    }
    if (anyDirty) {
        [self commitTips:currentTips];
    }
}

- (void)start {
    if (!_hidMgr) {
        _hidMgr = IOHIDManagerCreate(kCFAllocatorDefault, kIOHIDOptionsTypeNone);
        if (_hidMgr) {
            NSDictionary *match = @{
                @(kIOHIDDeviceUsagePageKey): @(kHIDPage_Digitizer),
                @(kIOHIDDeviceUsageKey): @(kHIDUsage_Dig_TouchScreen),
            };
            IOHIDManagerSetDeviceMatching(_hidMgr, (__bridge CFDictionaryRef)match);
            IOHIDManagerRegisterDeviceMatchingCallback(_hidMgr, HandleDeviceMatched, (__bridge void *)self);
            IOHIDManagerRegisterDeviceRemovalCallback(_hidMgr, HandleDeviceRemoved, (__bridge void *)self);
            IOHIDManagerScheduleWithRunLoop(_hidMgr, CFRunLoopGetMain(), kCFRunLoopCommonModes);
            IOReturn ret = IOHIDManagerOpen(_hidMgr, kIOHIDOptionsTypeNone);
            if (ret == kIOReturnSuccess) {
                self.hidActive = YES;
                CFSetRef devs = IOHIDManagerCopyDevices(_hidMgr);
                if (devs) {
                    CFIndex n = CFSetGetCount(devs);
                    std::vector<const void *> vals((size_t)n);
                    CFSetGetValues(devs, vals.data());
                    for (CFIndex i = 0; i < n; ++i) {
                        [self registerDevice:(IOHIDDeviceRef)vals[(size_t)i]];
                    }
                    CFRelease(devs);
                }
                NSLog(@"[UniKeys] 10-finger HID TouchScreen engine ACTIVE");
            } else {
                self.hidActive = NO;
                NSLog(@"[UniKeys] IOHIDManagerOpen returned 0x%x (falling back to single-point mode until Input Monitoring is granted)", ret);
            }
        }
    }

    if (!_eventTap) {
        CGEventMask mask = CGEventMaskBit(kCGEventLeftMouseDown) |
                           CGEventMaskBit(kCGEventLeftMouseDragged) |
                           CGEventMaskBit(kCGEventLeftMouseUp);
        _eventTap = CGEventTapCreate(kCGSessionEventTap,
                                     kCGHeadInsertEventTap,
                                     kCGEventTapOptionDefault,
                                     mask,
                                     EventTapCallback,
                                     (__bridge void *)self);
        if (_eventTap) {
            _tapSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, _eventTap, 0);
            CFRunLoopAddSource(CFRunLoopGetMain(), _tapSource, kCFRunLoopCommonModes);
            CGEventTapEnable(_eventTap, true);
            self.eventTapActive = YES;
            NSLog(@"[UniKeys] CGEventTap ACTIVE");
        } else {
            self.eventTapActive = NO;
            NSLog(@"[UniKeys] CGEventTap unavailable (grant Accessibility permission)");
        }
    }
}

- (void)stop {
    if (_tapSource) {
        CFRunLoopRemoveSource(CFRunLoopGetMain(), _tapSource, kCFRunLoopCommonModes);
        CFRelease(_tapSource);
        _tapSource = NULL;
    }
    if (_eventTap) {
        CGEventTapEnable(_eventTap, false);
        CFRelease(_eventTap);
        _eventTap = NULL;
    }
    self.eventTapActive = NO;

    if (_hidMgr) {
        IOHIDManagerUnscheduleFromRunLoop(_hidMgr, CFRunLoopGetMain(), kCFRunLoopCommonModes);
        IOHIDManagerClose(_hidMgr, kIOHIDOptionsTypeNone);
        CFRelease(_hidMgr);
        _hidMgr = NULL;
    }
    self.hidActive = NO;
    _activeFingers.clear();
    _devices.clear();
    _ownedFingerCount = 0;
}

- (void)dealloc {
    [self stop];
}

@end
