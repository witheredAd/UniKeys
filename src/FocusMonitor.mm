#import "FocusMonitor.h"
#import <ApplicationServices/ApplicationServices.h>
#import <IOKit/hid/IOHIDManager.h>
#include <sys/sysctl.h>
#include <cstring>
#include <vector>

@interface UKFocusMonitor ()
@property (nonatomic, readwrite) BOOL axTrusted;
@property (nonatomic, readwrite) BOOL hardwareKeyboardAttached;
@end

@implementation UKFocusMonitor {
    AXObserverRef _observer;
    IOHIDManagerRef _kbdMgr;
    pid_t _observedPid;
    NSTimer *_pollTimer;
    id _appActivateObs;
    BOOL _lastEditable;
    BOOL _suppressedForCurrentElement;
    AXUIElementRef _lastFocusedElement;
}

static void FocusChangedCallback(AXObserverRef observer, AXUIElementRef element,
                                 CFStringRef notification, void *refcon) {
    (void)observer; (void)element; (void)notification;
    UKFocusMonitor *mon = (__bridge UKFocusMonitor *)refcon;
    dispatch_async(dispatch_get_main_queue(), ^{
        [mon evaluateNow];
    });
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _autoPopupEnabled = YES;
        _hideWhenHardwareKeyboardAttached = NO;
    }
    return self;
}

- (void)dealloc {
    [self stop];
}

- (void)start {
    NSDictionary *opts = @{ (__bridge NSString *)kAXTrustedCheckOptionPrompt: @YES };
    self.axTrusted = AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)opts);
    NSLog(@"[UniKeys] AXIsProcessTrusted=%d", (int)self.axTrusted);

    if (!_kbdMgr) {
        _kbdMgr = IOHIDManagerCreate(kCFAllocatorDefault, kIOHIDOptionsTypeNone);
        if (_kbdMgr) {
            NSDictionary *match = @{
                @(kIOHIDDeviceUsagePageKey): @(kHIDPage_GenericDesktop),
                @(kIOHIDDeviceUsageKey): @(kHIDUsage_GD_Keyboard),
            };
            IOHIDManagerSetDeviceMatching(_kbdMgr, (__bridge CFDictionaryRef)match);
            IOHIDManagerOpen(_kbdMgr, kIOHIDOptionsTypeNone);
        }
    }

    __weak __typeof__(self) weakSelf = self;
    _appActivateObs = [[[NSWorkspace sharedWorkspace] notificationCenter]
        addObserverForName:NSWorkspaceDidActivateApplicationNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification *note) {
                    NSRunningApplication *app = note.userInfo[NSWorkspaceApplicationKey];
                    if (app) {
                        [weakSelf attachObserverToPid:app.processIdentifier];
                        [weakSelf evaluateNow];
                    }
                }];

    NSRunningApplication *front = [[NSWorkspace sharedWorkspace] frontmostApplication];
    if (front) {
        [self attachObserverToPid:front.processIdentifier];
    }

    _pollTimer = [NSTimer scheduledTimerWithTimeInterval:0.30
                                                 repeats:YES
                                                   block:^(__unused NSTimer *t) {
                                                       [weakSelf pollTick];
                                                   }];
    [self pollTick];
}

- (void)stop {
    [_pollTimer invalidate];
    _pollTimer = nil;
    if (_appActivateObs) {
        [[[NSWorkspace sharedWorkspace] notificationCenter] removeObserver:_appActivateObs];
        _appActivateObs = nil;
    }
    [self detachObserver];
    if (_kbdMgr) {
        IOHIDManagerClose(_kbdMgr, kIOHIDOptionsTypeNone);
        CFRelease(_kbdMgr);
        _kbdMgr = NULL;
    }
    if (_lastFocusedElement) {
        CFRelease(_lastFocusedElement);
        _lastFocusedElement = NULL;
    }
}

- (void)detachObserver {
    if (_observer) {
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(_observer), kCFRunLoopCommonModes);
        CFRelease(_observer);
        _observer = NULL;
    }
    _observedPid = 0;
}

- (void)attachObserverToPid:(pid_t)pid {
    if (pid <= 0 || pid == getpid()) return;
    if (pid == _observedPid && _observer != NULL) return;
    [self detachObserver];
    if (!AXIsProcessTrusted()) return;

    AXObserverRef obs = NULL;
    if (AXObserverCreate(pid, FocusChangedCallback, &obs) == kAXErrorSuccess && obs) {
        AXUIElementRef appEl = AXUIElementCreateApplication(pid);
        AXObserverAddNotification(obs, appEl, kAXFocusedUIElementChangedNotification, (__bridge void *)self);
        AXObserverAddNotification(obs, appEl, kAXFocusedWindowChangedNotification, (__bridge void *)self);
        CFRelease(appEl);
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), kCFRunLoopCommonModes);
        _observer = obs;
        _observedPid = pid;
    }
}

- (BOOL)queryUniXNUMagneticCoverAttached {
    char buf[256] = {};
    size_t sz = sizeof(buf) - 1;
    if (sysctlbyname("kern.sheng_kbd_diag", buf, &sz, NULL, 0) != 0) {
        return NO;
    }
    const char *p = strstr(buf, "att=0x");
    if (!p) return NO;
    unsigned long val = strtoul(p + 6, NULL, 16);
    return (val & 0x1ul) != 0;
}

- (BOOL)queryExternalHIDKeyboardAttached {
    if (!_kbdMgr) return NO;
    CFSetRef devs = IOHIDManagerCopyDevices(_kbdMgr);
    if (!devs) return NO;
    BOOL found = NO;
    CFIndex n = CFSetGetCount(devs);
    std::vector<const void *> vals((size_t)n);
    CFSetGetValues(devs, vals.data());
    for (CFIndex i = 0; i < n; ++i) {
        IOHIDDeviceRef dev = (IOHIDDeviceRef)vals[(size_t)i];
        CFTypeRef transportObj = IOHIDDeviceGetProperty(dev, CFSTR(kIOHIDTransportKey));
        if (transportObj && CFGetTypeID(transportObj) == CFStringGetTypeID()) {
            NSString *tr = (__bridge NSString *)transportObj;
            if ([tr isEqualToString:@"USB"] ||
                [tr isEqualToString:@"Bluetooth"] ||
                [tr isEqualToString:@"BluetoothLowEnergy"]) {
                found = YES;
                break;
            }
        }
    }
    CFRelease(devs);
    return found;
}

- (BOOL)queryHardwareKeyboardAttached {
    return [self queryUniXNUMagneticCoverAttached] || [self queryExternalHIDKeyboardAttached];
}

- (BOOL)isElementEditable:(AXUIElementRef)el {
    if (!el) return NO;

    CFTypeRef enabledVal = NULL;
    if (AXUIElementCopyAttributeValue(el, kAXEnabledAttribute, &enabledVal) == kAXErrorSuccess && enabledVal) {
        BOOL enabled = YES;
        if (CFGetTypeID(enabledVal) == CFBooleanGetTypeID()) {
            enabled = CFBooleanGetValue((CFBooleanRef)enabledVal);
        }
        CFRelease(enabledVal);
        if (!enabled) return NO;
    }

    NSString *role = nil;
    NSString *subrole = nil;
    CFTypeRef roleVal = NULL;
    if (AXUIElementCopyAttributeValue(el, kAXRoleAttribute, &roleVal) == kAXErrorSuccess && roleVal) {
        if (CFGetTypeID(roleVal) == CFStringGetTypeID()) role = (__bridge_transfer NSString *)roleVal;
        else CFRelease(roleVal);
    }
    CFTypeRef subVal = NULL;
    if (AXUIElementCopyAttributeValue(el, kAXSubroleAttribute, &subVal) == kAXErrorSuccess && subVal) {
        if (CFGetTypeID(subVal) == CFStringGetTypeID()) subrole = (__bridge_transfer NSString *)subVal;
        else CFRelease(subVal);
    }

    if ([role isEqualToString:(NSString *)kAXTextFieldRole] ||
        [role isEqualToString:(NSString *)kAXTextAreaRole] ||
        [role isEqualToString:(NSString *)kAXComboBoxRole] ||
        [role isEqualToString:@"AXSearchField"] ||
        [subrole isEqualToString:(NSString *)kAXSearchFieldSubrole] ||
        [subrole isEqualToString:(NSString *)kAXSecureTextFieldSubrole]) {
        if ([role isEqualToString:(NSString *)kAXTextAreaRole]) {
            Boolean settable = false;
            if (AXUIElementIsAttributeSettable(el, kAXValueAttribute, &settable) == kAXErrorSuccess && settable) {
                return YES;
            }
            CFTypeRef edVal = NULL;
            if (AXUIElementCopyAttributeValue(el, CFSTR("AXEditable"), &edVal) == kAXErrorSuccess && edVal) {
                BOOL ed = (CFGetTypeID(edVal) == CFBooleanGetTypeID()) && CFBooleanGetValue((CFBooleanRef)edVal);
                CFRelease(edVal);
                if (ed) return YES;
            }
            pid_t pid = 0;
            AXUIElementGetPid(el, &pid);
            NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
            NSString *bid = app.bundleIdentifier ?: @"";
            if ([bid containsString:@"Terminal"] || [bid containsString:@"iTerm"] ||
                [bid containsString:@"Notes"] || [bid containsString:@"TextEdit"] ||
                [bid containsString:@"Freeform"] || [bid containsString:@"Spotlight"]) {
                return YES;
            }
            return NO;
        }
        return YES;
    }

    CFTypeRef edVal = NULL;
    if (AXUIElementCopyAttributeValue(el, CFSTR("AXEditable"), &edVal) == kAXErrorSuccess && edVal) {
        BOOL ed = (CFGetTypeID(edVal) == CFBooleanGetTypeID()) && CFBooleanGetValue((CFBooleanRef)edVal);
        CFRelease(edVal);
        if (ed) return YES;
    }

    if ([role isEqualToString:(NSString *)kAXGroupRole] ||
        [role isEqualToString:@"AXWebArea"]) {
        Boolean settable = false;
        if (AXUIElementIsAttributeSettable(el, kAXValueAttribute, &settable) == kAXErrorSuccess && settable) {
            return YES;
        }
    }

    return NO;
}

- (void)suppressUntilFocusChanges {
    _suppressedForCurrentElement = YES;
}

- (void)pollTick {
    BOOL trusted = AXIsProcessTrusted();
    if (trusted != self.axTrusted) {
        self.axTrusted = trusted;
        if (trusted) {
            NSRunningApplication *front = [[NSWorkspace sharedWorkspace] frontmostApplication];
            if (front) [self attachObserverToPid:front.processIdentifier];
        }
    }
    self.hardwareKeyboardAttached = [self queryHardwareKeyboardAttached];
    [self evaluateNow];
}

- (void)evaluateNow {
    if (!self.autoPopupEnabled) return;
    if (self.hideWhenHardwareKeyboardAttached && self.hardwareKeyboardAttached) {
        if (_lastEditable) {
            _lastEditable = NO;
            if (self.onEditableFocusChanged) self.onEditableFocusChanged(NO);
        }
        return;
    }
    if (!AXIsProcessTrusted()) return;

    AXUIElementRef sysWide = AXUIElementCreateSystemWide();
    CFTypeRef focusedObj = NULL;
    AXError err = AXUIElementCopyAttributeValue(sysWide, kAXFocusedUIElementAttribute, &focusedObj);
    CFRelease(sysWide);

    AXUIElementRef focusedEl = (err == kAXErrorSuccess && focusedObj && CFGetTypeID(focusedObj) == AXUIElementGetTypeID())
        ? (AXUIElementRef)focusedObj : NULL;

    if (focusedEl) {
        pid_t fpid = 0;
        if (AXUIElementGetPid(focusedEl, &fpid) == kAXErrorSuccess && fpid == getpid()) {
            CFRelease(focusedObj);
            return;
        }
    }

    BOOL sameElement = (focusedEl != NULL && _lastFocusedElement != NULL && CFEqual(focusedEl, _lastFocusedElement));
    if (!sameElement) {
        _suppressedForCurrentElement = NO;
        if (_lastFocusedElement) {
            CFRelease(_lastFocusedElement);
            _lastFocusedElement = NULL;
        }
        if (focusedEl) {
            _lastFocusedElement = (AXUIElementRef)CFRetain(focusedEl);
        }
    }

    BOOL editable = [self isElementEditable:focusedEl];
    if (focusedObj) CFRelease(focusedObj);

    if (editable && _suppressedForCurrentElement) {
        return;
    }

    if (editable != _lastEditable) {
        _lastEditable = editable;
        if (self.onEditableFocusChanged) {
            self.onEditableFocusChanged(editable);
        }
    }
}

@end
