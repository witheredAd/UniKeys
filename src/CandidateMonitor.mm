#import "CandidateMonitor.h"
#import "KeyInjector.h"
#import <ApplicationServices/ApplicationServices.h>
#import <Carbon/Carbon.h>
#include <libproc.h>
#include <atomic>
#include <unordered_map>
#include <vector>

@interface UKCandidateRecord : NSObject
@property (nonatomic, copy) NSString *text;
@property (nonatomic, assign) BOOL selected;
@property (nonatomic, assign) BOOL pressable;
@property (nonatomic, assign) AXUIElementRef axElement;
@end

@implementation UKCandidateRecord

- (void)setAxElement:(AXUIElementRef)axElement {
    if (_axElement == axElement) return;
    if (_axElement) CFRelease(_axElement);
    _axElement = axElement ? (AXUIElementRef)CFRetain(axElement) : NULL;
}

- (void)dealloc {
    if (_axElement) {
        CFRelease(_axElement);
        _axElement = NULL;
    }
}

@end

namespace {

static const int kMaxAXDepth = 7;
static const int kMaxAXNodes = 180;
static const NSUInteger kMaxCandidates = 10;

static NSString *CopyAXStringAttr(AXUIElementRef el, CFStringRef attr) {
    CFTypeRef val = NULL;
    if (AXUIElementCopyAttributeValue(el, attr, &val) != kAXErrorSuccess || !val) {
        return nil;
    }
    NSString *result = nil;
    if (CFGetTypeID(val) == CFStringGetTypeID()) {
        result = [(__bridge NSString *)val copy];
    }
    CFRelease(val);
    return result;
}

static BOOL CopyAXBoolAttr(AXUIElementRef el, CFStringRef attr) {
    CFTypeRef val = NULL;
    if (AXUIElementCopyAttributeValue(el, attr, &val) != kAXErrorSuccess || !val) {
        return NO;
    }
    BOOL result = NO;
    if (CFGetTypeID(val) == CFBooleanGetTypeID()) {
        result = CFBooleanGetValue((CFBooleanRef)val) ? YES : NO;
    } else if (CFGetTypeID(val) == CFNumberGetTypeID()) {
        int n = 0;
        if (CFNumberGetValue((CFNumberRef)val, kCFNumberIntType, &n)) {
            result = (n != 0);
        }
    }
    CFRelease(val);
    return result;
}

static NSArray *CopyAXArrayAttr(AXUIElementRef el, CFStringRef attr) {
    CFTypeRef val = NULL;
    if (AXUIElementCopyAttributeValue(el, attr, &val) != kAXErrorSuccess || !val) {
        return nil;
    }
    NSArray *result = nil;
    if (CFGetTypeID(val) == CFArrayGetTypeID()) {
        result = (__bridge_transfer NSArray *)val;
        val = NULL;
    }
    if (val) CFRelease(val);
    return result;
}

static BOOL ElementSupportsPress(AXUIElementRef el) {
    CFArrayRef actions = NULL;
    if (AXUIElementCopyActionNames(el, &actions) != kAXErrorSuccess || !actions) {
        return NO;
    }
    BOOL ok = NO;
    CFIndex count = CFArrayGetCount(actions);
    for (CFIndex i = 0; i < count; ++i) {
        CFStringRef act = (CFStringRef)CFArrayGetValueAtIndex(actions, i);
        if (act && CFEqual(act, kAXPressAction)) {
            ok = YES;
            break;
        }
    }
    CFRelease(actions);
    return ok;
}

static BOOL ArrayContainsAXElement(NSArray *arr, AXUIElementRef target) {
    if (!arr || !target) return NO;
    for (id obj in arr) {
        CFTypeRef ref = (__bridge CFTypeRef)obj;
        if (ref && CFEqual(ref, target)) {
            return YES;
        }
    }
    return NO;
}

static BOOL IsChromeNoiseLabel(NSString *s) {
    if (s.length == 0 || s.length > 24) return YES;
    static NSSet<NSString *> *noise = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        noise = [NSSet setWithArray:@[
            @"‹", @"›", @"<", @">", @"«", @"»",
            @"▲", @"▼", @"⌃", @"⌄", @"↑", @"↓", @"←", @"→",
            @"...", @"⋯", @"…", @"•", @"·", @"|",
            @"排序", @"更多", @"展开", @"收起", @"按频率", @"按部首", @"按笔画",
            @"上一页", @"下一页", @"表情", @"符号", @"Emoji",
            @"Previous", @"Next", @"More", @"Expand", @"Collapse", @"Sort",
            @"Frequency", @"Radical", @"Stroke",
        ]];
    });
    return [noise containsObject:s];
}

static NSString *CleanCandidateText(NSString *raw) {
    if (raw.length == 0) return nil;
    NSString *trimmed = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (trimmed.length == 0) return nil;

    // Strip leading ordinal prefix such as "1. 你好", "1 你好", "1、你好" while keeping standalone numbers.
    if (trimmed.length >= 3) {
        unichar c0 = [trimmed characterAtIndex:0];
        unichar c1 = [trimmed characterAtIndex:1];
        if (c0 >= '1' && c0 <= '9' &&
            (c1 == '.' || c1 == ' ' || c1 == 0x3001 /* 、 */ || c1 == ':' || c1 == 0xFF0E /* ． */)) {
            NSString *rest = [[trimmed substringFromIndex:2]
                stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (rest.length > 0) {
                trimmed = rest;
            }
        }
    }

    if (IsChromeNoiseLabel(trimmed)) return nil;
    return trimmed;
}

static BOOL IsIgnoredRole(NSString *role) {
    if (role.length == 0) return NO;
    return [role isEqualToString:(NSString *)kAXScrollBarRole] ||
           [role isEqualToString:(NSString *)kAXCheckBoxRole] ||
           [role isEqualToString:(NSString *)kAXMenuButtonRole] ||
           [role isEqualToString:(NSString *)kAXPopUpButtonRole] ||
           [role isEqualToString:(NSString *)kAXDisclosureTriangleRole] ||
           [role isEqualToString:(NSString *)kAXIncrementorRole] ||
           [role isEqualToString:(NSString *)kAXImageRole] ||
           [role isEqualToString:(NSString *)kAXSplitterRole] ||
           [role isEqualToString:@"AXValueIndicator"];
}

struct AXWalkState {
    int visited = 0;
    NSMutableArray<UKCandidateRecord *> *records = nil;
};

static void WalkAXNode(AXUIElementRef node,
                       int depth,
                       NSArray *parentSelected,
                       AXWalkState &st) {
    if (!node || depth > kMaxAXDepth || st.visited >= kMaxAXNodes || st.records.count >= kMaxCandidates) {
        return;
    }
    st.visited++;

    NSString *role = CopyAXStringAttr(node, kAXRoleAttribute);
    if (IsIgnoredRole(role)) {
        return;
    }

    // Prefer visible children so IMKUICandidateListView only yields the current page.
    NSArray *children = CopyAXArrayAttr(node, kAXVisibleChildrenAttribute);
    if (children.count == 0) {
        children = CopyAXArrayAttr(node, kAXChildrenAttribute);
    }

    NSArray *ownSelected = CopyAXArrayAttr(node, kAXSelectedChildrenAttribute);
    NSArray *effectiveSelected = (ownSelected.count > 0) ? ownSelected : parentSelected;

    BOOL isSelected = ArrayContainsAXElement(parentSelected, node) ||
                      CopyAXBoolAttr(node, kAXSelectedAttribute) ||
                      CopyAXBoolAttr(node, kAXFocusedAttribute);

    // Try extracting a candidate label from leaf or pressable candidate elements.
    BOOL pressable = ElementSupportsPress(node);
    BOOL isLeafLike = (children.count == 0) || pressable;

    if (isLeafLike &&
        ![role isEqualToString:(NSString *)kAXWindowRole] &&
        ![role isEqualToString:(NSString *)kAXApplicationRole] &&
        ![role isEqualToString:(NSString *)kAXScrollAreaRole]) {
        NSString *raw = CopyAXStringAttr(node, kAXTitleAttribute);
        if (raw.length == 0) raw = CopyAXStringAttr(node, kAXDescriptionAttribute);
        if (raw.length == 0) raw = CopyAXStringAttr(node, kAXValueAttribute);

        NSString *clean = CleanCandidateText(raw);
        if (clean.length > 0) {
            // Avoid duplicating a candidate if both a pressable wrapper and its child text match.
            UKCandidateRecord *prev = st.records.lastObject;
            if (prev && [prev.text isEqualToString:clean]) {
                if (pressable && !prev.pressable) {
                    prev.axElement = node;
                    prev.pressable = YES;
                }
                if (isSelected) prev.selected = YES;
                return;
            }
            UKCandidateRecord *rec = [[UKCandidateRecord alloc] init];
            rec.text = clean;
            rec.selected = isSelected;
            rec.pressable = pressable;
            rec.axElement = node;
            [st.records addObject:rec];
            // If this pressable element already provided the candidate text, skip its inner chrome.
            if (pressable) return;
        }
    }

    for (id childObj in children) {
        if (st.visited >= kMaxAXNodes || st.records.count >= kMaxCandidates) break;
        AXUIElementRef child = (__bridge AXUIElementRef)childObj;
        WalkAXNode(child, depth + 1, effectiveSelected, st);
    }
}

static uint16_t KeyCodeForCandidateIndex(NSUInteger idx) {
    static const uint16_t kDigitCodes[9] = {
        kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3,
        kVK_ANSI_4, kVK_ANSI_5, kVK_ANSI_6,
        kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9,
    };
    return (idx < 9) ? kDigitCodes[idx] : 0;
}

} // namespace

@implementation UKCandidateMonitor {
    dispatch_queue_t _pollQueue;
    dispatch_source_t _pollTimer;
    std::atomic<bool> _pollInFlight;
    std::atomic<bool> _running;
    std::atomic<bool> _active;
    std::atomic<bool> _enabledAtomic;

    // Accessed only on _pollQueue
    std::unordered_map<pid_t, bool> _imePidCache;
    CFAbsoluteTime _imeCacheResetTime;
    NSArray<UKCandidateRecord *> *_liveRecords;

    // Accessed on main thread
    NSArray<NSString *> *_candidates;
    NSInteger _selectedIndex;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _enabled = YES;
        _enabledAtomic.store(true);
        _active.store(true);
        _running.store(false);
        _pollInFlight.store(false);
        _candidates = @[];
        _selectedIndex = -1;
        _liveRecords = @[];
        _imeCacheResetTime = CFAbsoluteTimeGetCurrent();
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(
            DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
        _pollQueue = dispatch_queue_create("org.unixnu.unikeys.candidates", attr);
    }
    return self;
}

- (void)dealloc {
    [self stop];
}

- (void)setEnabled:(BOOL)enabled {
    _enabled = enabled;
    _enabledAtomic.store(enabled ? true : false);
    if (!enabled) {
        [self clearCandidatesOnMain];
    } else {
        [self requestImmediatePoll];
    }
}

- (void)setActive:(BOOL)active {
    bool prev = _active.exchange(active ? true : false);
    if (!active) {
        [self clearCandidatesOnMain];
    } else if (!prev) {
        [self requestImmediatePoll];
    }
}

- (void)start {
    if (_running.exchange(true)) return;
    __weak __typeof__(self) weakSelf = self;
    _pollTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _pollQueue);
    dispatch_source_set_timer(_pollTimer,
                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.10 * NSEC_PER_SEC)),
                              (uint64_t)(0.09 * NSEC_PER_SEC),
                              (uint64_t)(0.02 * NSEC_PER_SEC));
    dispatch_source_set_event_handler(_pollTimer, ^{
        UKCandidateMonitor *strongSelf = weakSelf;
        if (strongSelf) [strongSelf pollOnBackgroundQueue];
    });
    dispatch_resume(_pollTimer);
}

- (void)stop {
    if (!_running.exchange(false)) return;
    if (_pollTimer) {
        dispatch_source_cancel(_pollTimer);
        _pollTimer = nil;
    }
    [self clearCandidatesOnMain];
}

- (void)requestImmediatePoll {
    if (!_running.load() || !_enabledAtomic.load() || !_active.load()) return;
    __weak __typeof__(self) weakSelf = self;
    dispatch_async(_pollQueue, ^{
        UKCandidateMonitor *strongSelf = weakSelf;
        if (strongSelf) [strongSelf pollOnBackgroundQueue];
    });
}

- (void)scheduleFollowupPolls {
    __weak __typeof__(self) weakSelf = self;
    const double delays[] = { 0.04, 0.12 };
    for (double d : delays) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(d * NSEC_PER_SEC)),
                       _pollQueue, ^{
                           UKCandidateMonitor *strongSelf = weakSelf;
                           if (strongSelf) [strongSelf pollOnBackgroundQueue];
                       });
    }
}

- (void)clearCandidatesOnMain {
    dispatch_async(_pollQueue, ^{
        self->_liveRecords = @[];
    });
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self->_candidates.count == 0 && self->_selectedIndex == -1) return;
        self->_candidates = @[];
        self->_selectedIndex = -1;
        if (self.onCandidatesChanged) {
            self.onCandidatesChanged(self->_candidates, self->_selectedIndex);
        }
    });
}

#pragma mark - IME PID discovery (background queue)

- (BOOL)isInputMethodPid:(pid_t)pid {
    if (pid <= 0 || pid == getpid()) return NO;

    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - _imeCacheResetTime > 10.0) {
        _imePidCache.clear();
        _imeCacheResetTime = now;
    }
    auto it = _imePidCache.find(pid);
    if (it != _imePidCache.end()) {
        return it->second;
    }

    bool isIme = false;
    char pathBuf[PROC_PIDPATHINFO_MAXSIZE] = {0};
    int len = proc_pidpath(pid, pathBuf, sizeof(pathBuf));
    if (len > 0) {
        NSString *path = [NSString stringWithUTF8String:pathBuf];
        BOOL excluded =
            [path containsString:@"PressAndHold"] ||
            [path containsString:@"PAH_Extension"] ||
            [path containsString:@"CharacterPalette"] ||
            [path containsString:@"DictationIM"] ||
            [path containsString:@"EmojiFunctionRowIM"] ||
            [path containsString:@"TrackpadHandwriting"] ||
            [path containsString:@"KeyboardViewer"];
        if (!excluded && [path containsString:@"/Input Methods/"]) {
            isIme = true;
        }
    }

    if (!isIme) {
        NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
        NSString *bid = app.bundleIdentifier.lowercaseString;
        if (bid.length > 0 &&
            [bid containsString:@"inputmethod"] &&
            ![bid containsString:@"pressandhold"] &&
            ![bid containsString:@"characterpalette"] &&
            ![bid containsString:@"dictation"]) {
            isIme = true;
        }
    }

    _imePidCache[pid] = isIme;
    return isIme ? YES : NO;
}

- (std::vector<pid_t>)visibleInputMethodPids {
    std::vector<pid_t> pids;
    CFArrayRef winList = CGWindowListCopyWindowInfo(
        kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements,
        kCGNullWindowID);
    if (!winList) return pids;

    CFIndex count = CFArrayGetCount(winList);
    for (CFIndex i = 0; i < count; ++i) {
        NSDictionary *info = (__bridge NSDictionary *)CFArrayGetValueAtIndex(winList, i);
        if (![info isKindOfClass:[NSDictionary class]]) continue;

        NSNumber *pidNum = info[(id)kCGWindowOwnerPID];
        if (!pidNum) continue;
        pid_t pid = (pid_t)pidNum.intValue;

        NSNumber *layerNum = info[(id)kCGWindowLayer];
        int layer = layerNum ? layerNum.intValue : 0;
        if (layer < 1) continue;

        NSNumber *alphaNum = info[(id)kCGWindowAlpha];
        if (alphaNum && alphaNum.doubleValue <= 0.01) continue;

        NSDictionary *boundsDict = info[(id)kCGWindowBounds];
        CGRect bounds = CGRectZero;
        if (!boundsDict || !CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)boundsDict, &bounds)) {
            continue;
        }
        if (bounds.size.width < 30.0 || bounds.size.height < 16.0) continue;

        if (![self isInputMethodPid:pid]) continue;

        if (std::find(pids.begin(), pids.end(), pid) == pids.end()) {
            pids.push_back(pid);
        }
    }
    CFRelease(winList);
    return pids;
}

- (NSArray<UKCandidateRecord *> *)fetchCandidatesForPid:(pid_t)pid {
    AXUIElementRef appEl = AXUIElementCreateApplication(pid);
    if (!appEl) return @[];
    AXUIElementSetMessagingTimeout(appEl, 0.08f);

    AXWalkState st;
    st.records = [NSMutableArray array];

    NSArray *windows = CopyAXArrayAttr(appEl, kAXWindowsAttribute);
    if (windows.count == 0) {
        windows = CopyAXArrayAttr(appEl, kAXChildrenAttribute);
    }

    for (id winObj in windows) {
        if (st.records.count >= kMaxCandidates) break;
        AXUIElementRef winEl = (__bridge AXUIElementRef)winObj;
        WalkAXNode(winEl, 0, nil, st);
        if (st.records.count > 0) break;
    }

    CFRelease(appEl);
    return st.records;
}

- (void)pollOnBackgroundQueue {
    if (!_running.load() || !_enabledAtomic.load() || !_active.load()) return;
    if (!AXIsProcessTrusted()) return;
    if (_pollInFlight.exchange(true)) return;

    @autoreleasepool {
        std::vector<pid_t> imePids = [self visibleInputMethodPids];
        NSArray<UKCandidateRecord *> *found = @[];
        for (pid_t pid : imePids) {
            NSArray<UKCandidateRecord *> *recs = [self fetchCandidatesForPid:pid];
            if (recs.count > 0) {
                found = recs;
                break;
            }
        }

        _liveRecords = found;

        NSMutableArray<NSString *> *texts = [NSMutableArray arrayWithCapacity:found.count];
        NSInteger selIdx = -1;
        for (NSUInteger i = 0; i < found.count; ++i) {
            UKCandidateRecord *rec = found[i];
            [texts addObject:rec.text];
            if (selIdx < 0 && rec.selected) {
                selIdx = (NSInteger)i;
            }
        }
        if (texts.count > 0 && selIdx < 0) {
            selIdx = 0;
        }

        NSArray<NSString *> *snapshot = [texts copy];
        dispatch_async(dispatch_get_main_queue(), ^{
            if ([self->_candidates isEqualToArray:snapshot] && self->_selectedIndex == selIdx) {
                return;
            }
            self->_candidates = snapshot;
            self->_selectedIndex = selIdx;
            if (self.onCandidatesChanged) {
                self.onCandidatesChanged(self->_candidates, self->_selectedIndex);
            }
        });
    }

    _pollInFlight.store(false);
}

#pragma mark - Selection & paging

- (void)selectCandidateAtIndex:(NSUInteger)index {
    __weak __typeof__(self) weakSelf = self;
    dispatch_async(_pollQueue, ^{
        UKCandidateMonitor *strongSelf = weakSelf;
        if (!strongSelf) return;

        BOOL committedByAX = NO;
        if (index < strongSelf->_liveRecords.count) {
            UKCandidateRecord *rec = strongSelf->_liveRecords[index];
            if (rec.axElement) {
                AXError err = AXUIElementPerformAction(rec.axElement, kAXPressAction);
                if (err == kAXErrorSuccess) {
                    committedByAX = YES;
                }
            }
        }

        if (!committedByAX) {
            uint16_t vk = KeyCodeForCandidateIndex(index);
            if (vk != 0) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    [[UKKeyInjector shared] sendKeyCode:vk flags:0];
                });
            }
        }

        [strongSelf scheduleFollowupPolls];
    });
}

- (void)pageCandidatesForward:(BOOL)forward {
    uint16_t vk = forward ? kVK_ANSI_Equal : kVK_ANSI_Minus;
    [[UKKeyInjector shared] sendKeyCode:vk flags:0];
    [self scheduleFollowupPolls];
}

@end
