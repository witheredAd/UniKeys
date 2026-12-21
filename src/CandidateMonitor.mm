#import "CandidateMonitor.h"
#import "KeyInjector.h"
#import <ApplicationServices/ApplicationServices.h>
#import <Carbon/Carbon.h>
#include <libproc.h>
#include <algorithm>
#include <atomic>
#include <cstdlib>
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

@interface UKCandidateMonitor ()
- (void)handleObservedImeElement:(AXUIElementRef)element notification:(CFStringRef)notification;
@end

namespace {

static const int kMaxAXDepth = 10;
static const int kMaxAXNodes = 240;
static const NSUInteger kMaxCandidates = 10;

static BOOL IsDebugImeEnabled() {
    static BOOL enabled = NO;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        const char *env = getenv("UNIKEYS_DEBUG_IME");
        enabled = (env && env[0] != '\0' && env[0] != '0');
    });
    return enabled;
}

static NSString *CopyAXStringAttr(AXUIElementRef el, CFStringRef attr) {
    CFTypeRef val = NULL;
    if (AXUIElementCopyAttributeValue(el, attr, &val) != kAXErrorSuccess || !val) {
        return nil;
    }
    NSString *result = nil;
    if (CFGetTypeID(val) == CFStringGetTypeID()) {
        result = [(__bridge NSString *)val copy];
    } else if (CFGetTypeID(val) == CFAttributedStringGetTypeID()) {
        NSAttributedString *as = (__bridge NSAttributedString *)val;
        result = [as.string copy];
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

static NSArray *CopyAXArrayAttr(AXUIElementRef el, CFStringRef attr, AXError *outErr = nullptr) {
    CFTypeRef val = NULL;
    AXError err = AXUIElementCopyAttributeValue(el, attr, &val);
    if (outErr) *outErr = err;
    if (err != kAXErrorSuccess || !val) {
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

static AXUIElementRef CopyAXElementAttr(AXUIElementRef el, CFStringRef attr, AXError *outErr = nullptr) {
    CFTypeRef val = NULL;
    AXError err = AXUIElementCopyAttributeValue(el, attr, &val);
    if (outErr) *outErr = err;
    if (err != kAXErrorSuccess || !val) {
        return NULL;
    }
    if (CFGetTypeID(val) == AXUIElementGetTypeID()) {
        return (AXUIElementRef)val; // caller releases
    }
    CFRelease(val);
    return NULL;
}

static BOOL CopyAXSizeAttr(AXUIElementRef el, CGSize *outSize) {
    CFTypeRef val = NULL;
    if (AXUIElementCopyAttributeValue(el, kAXSizeAttribute, &val) != kAXErrorSuccess || !val) {
        return NO;
    }
    BOOL ok = NO;
    if (CFGetTypeID(val) == AXValueGetTypeID()) {
        ok = AXValueGetValue((AXValueRef)val, (AXValueType)kAXValueCGSizeType, outSize) ? YES : NO;
    }
    CFRelease(val);
    return ok;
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
            @"简体中文输入方式", @"繁体中文输入方式", @"拼音 - 简体", @"候选字",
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
    BOOL debugDump = NO;
    NSMutableArray<UKCandidateRecord *> *records = nil;
    NSMutableArray<NSString *> *debugLines = nil;
    NSMutableArray *seenNodes = nil;
};

static void WalkAXNode(AXUIElementRef node,
                       int depth,
                       NSArray *parentSelected,
                       AXWalkState &st) {
    if (!node || depth > kMaxAXDepth || st.visited >= kMaxAXNodes || st.records.count >= kMaxCandidates) {
        return;
    }
    if (ArrayContainsAXElement(st.seenNodes, node)) {
        return;
    }
    [st.seenNodes addObject:(__bridge id)node];
    st.visited++;

    NSString *role = CopyAXStringAttr(node, kAXRoleAttribute);
    if (IsIgnoredRole(role)) {
        return;
    }

    NSArray *visChildren = CopyAXArrayAttr(node, kAXVisibleChildrenAttribute);
    NSArray *allChildren = CopyAXArrayAttr(node, kAXChildrenAttribute);
    NSArray *contents = CopyAXArrayAttr(node, kAXContentsAttribute);
    NSArray *ownSelected = CopyAXArrayAttr(node, kAXSelectedChildrenAttribute);
    NSArray *effectiveSelected = (ownSelected.count > 0) ? ownSelected : parentSelected;

    BOOL isSelected = ArrayContainsAXElement(parentSelected, node) ||
                      CopyAXBoolAttr(node, kAXSelectedAttribute) ||
                      CopyAXBoolAttr(node, kAXFocusedAttribute);

    BOOL pressable = ElementSupportsPress(node);

    NSString *title = CopyAXStringAttr(node, kAXTitleAttribute);
    NSString *desc = CopyAXStringAttr(node, kAXDescriptionAttribute);
    NSString *val = CopyAXStringAttr(node, kAXValueAttribute);

    if (st.debugDump && st.debugLines.count < 30) {
        CGSize sz = CGSizeZero;
        CopyAXSizeAttr(node, &sz);
        [st.debugLines addObject:[NSString stringWithFormat:
            @"  d=%d role=%@ sz=%.0fx%.0f vis=%lu ch=%lu cnt=%lu press=%d sel=%d t='%@' desc='%@' val='%@'",
            depth, role ?: @"", sz.width, sz.height,
            (unsigned long)visChildren.count, (unsigned long)allChildren.count, (unsigned long)contents.count,
            pressable ? 1 : 0, isSelected ? 1 : 0,
            title ?: @"", desc ?: @"", val ?: @""]];
    }

    BOOL isContainerRole =
        [role isEqualToString:(NSString *)kAXWindowRole] ||
        [role isEqualToString:(NSString *)kAXApplicationRole] ||
        [role isEqualToString:(NSString *)kAXScrollAreaRole] ||
        [role isEqualToString:(NSString *)kAXListRole] ||
        [role isEqualToString:(NSString *)kAXTableRole] ||
        [role isEqualToString:(NSString *)kAXLayoutAreaRole];

    NSUInteger childCount = visChildren.count + allChildren.count + contents.count;
    BOOL isLeafLike = (childCount == 0) || pressable;

    if (isLeafLike && !isContainerRole) {
        NSString *raw = title;
        if (raw.length == 0) raw = desc;
        if (raw.length == 0) raw = val;

        NSString *clean = CleanCandidateText(raw);
        if (clean.length > 0) {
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
            if (pressable) return;
        }
    }

    // Prefer visible children first so IMKUICandidateListView yields only the active page,
    // but fall back to contents / children if visibleChildren yielded no candidates.
    NSUInteger beforeCount = st.records.count;
    if (visChildren.count > 0) {
        for (id childObj in visChildren) {
            if (st.visited >= kMaxAXNodes || st.records.count >= kMaxCandidates) break;
            WalkAXNode((__bridge AXUIElementRef)childObj, depth + 1, effectiveSelected, st);
        }
    }
    if (st.records.count == beforeCount && contents.count > 0) {
        for (id childObj in contents) {
            if (st.visited >= kMaxAXNodes || st.records.count >= kMaxCandidates) break;
            WalkAXNode((__bridge AXUIElementRef)childObj, depth + 1, effectiveSelected, st);
        }
    }
    if (st.records.count == beforeCount && allChildren.count > 0) {
        for (id childObj in allChildren) {
            if (st.visited >= kMaxAXNodes || st.records.count >= kMaxCandidates) break;
            WalkAXNode((__bridge AXUIElementRef)childObj, depth + 1, effectiveSelected, st);
        }
    }
}

static void ImeAXObserverCallback(AXObserverRef observer,
                                  AXUIElementRef element,
                                  CFStringRef notification,
                                  void *refcon) {
    (void)observer;
    UKCandidateMonitor *mon = (__bridge UKCandidateMonitor *)refcon;
    if (!mon || !element) return;
    [mon handleObservedImeElement:element notification:notification];
}

static uint16_t KeyCodeForCandidateIndex(NSUInteger idx) {
    static const uint16_t kDigitCodes[9] = {
        kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3,
        kVK_ANSI_4, kVK_ANSI_5, kVK_ANSI_6,
        kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9,
    };
    return (idx < 9) ? kDigitCodes[idx] : 0;
}

struct ObservedIme {
    AXObserverRef observer = NULL;
    AXUIElementRef appEl = NULL;
};

} // namespace

@implementation UKCandidateMonitor {
    dispatch_queue_t _pollQueue;
    dispatch_source_t _pollTimer;
    std::atomic<bool> _pollInFlight;
    std::atomic<bool> _running;
    std::atomic<bool> _active;
    std::atomic<bool> _enabledAtomic;

    // Accessed on main thread (RunLoop observers)
    std::unordered_map<pid_t, ObservedIme> _imeObservers;
    NSTimer *_observerScanTimer;

    // Accessed only on _pollQueue
    std::unordered_map<pid_t, bool> _imePidCache;
    CFAbsoluteTime _imeCacheResetTime;
    AXUIElementRef _observedContainer;
    uint64_t _contentGeneration;
    NSArray<NSString *> *_lastCandidateTexts;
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
        _lastCandidateTexts = @[];
        _observedContainer = NULL;
        _contentGeneration = 0;
        _imeCacheResetTime = CFAbsoluteTimeGetCurrent();
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(
            DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
        _pollQueue = dispatch_queue_create("org.unixnu.unikeys.candidates", attr);
    }
    return self;
}

- (void)dealloc {
    [self stop];
    if (_observedContainer) {
        CFRelease(_observedContainer);
        _observedContainer = NULL;
    }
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

    // Periodic attach of AXObservers to any running Input Method processes (SCIM_Extension, TCIM, etc.)
    dispatch_async(dispatch_get_main_queue(), ^{
        UKCandidateMonitor *strongSelf = weakSelf;
        if (!strongSelf) return;
        [strongSelf attachObserversToRunningImes];
        strongSelf->_observerScanTimer = [NSTimer scheduledTimerWithTimeInterval:3.0
                                                                         repeats:YES
                                                                           block:^(__unused NSTimer *t) {
                                                                               [weakSelf attachObserversToRunningImes];
                                                                           }];
    });

    _pollTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _pollQueue);
    dispatch_source_set_timer(_pollTimer,
                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.12 * NSEC_PER_SEC)),
                              (uint64_t)(0.12 * NSEC_PER_SEC),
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
    dispatch_async(dispatch_get_main_queue(), ^{
        [self->_observerScanTimer invalidate];
        self->_observerScanTimer = nil;
        [self detachAllImeObservers];
    });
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

- (void)notifyPossibleCommitKey {
    if (!_running.load() || !_enabledAtomic.load() || !_active.load()) return;
    __weak __typeof__(self) weakSelf = self;
    dispatch_async(_pollQueue, ^{
        UKCandidateMonitor *strongSelf = weakSelf;
        if (!strongSelf) return;
        // Wait 140 ms: if the IME posts a *different* candidate list (partial commit,
        // shorter pinyin after Backspace, or associated phrase), _contentGeneration
        // advances and cancels this clear. Otherwise composition ended cleanly.
        [strongSelf scheduleDebouncedClearAfterDelay:0.140 forContentGeneration:strongSelf->_contentGeneration];
    });
}

- (void)clearCandidates {
    [self clearCandidatesOnMain];
}

- (void)scheduleDebouncedClearAfterDelay:(double)delaySec forContentGeneration:(uint64_t)gen {
    __weak __typeof__(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delaySec * NSEC_PER_SEC)),
                   _pollQueue, ^{
                       UKCandidateMonitor *strongSelf = weakSelf;
                       if (!strongSelf) return;
                       if (strongSelf->_contentGeneration != gen) return;
                       if (strongSelf->_observedContainer) {
                           CFRelease(strongSelf->_observedContainer);
                           strongSelf->_observedContainer = NULL;
                       }
                       strongSelf->_lastCandidateTexts = @[];
                       [strongSelf publishRecords:@[]];
                   });
}

- (void)clearCandidatesOnMain {
    dispatch_async(_pollQueue, ^{
        self->_contentGeneration++;
        self->_liveRecords = @[];
        self->_lastCandidateTexts = @[];
        if (self->_observedContainer) {
            CFRelease(self->_observedContainer);
            self->_observedContainer = NULL;
        }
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

#pragma mark - IME PID discovery & AXObserver management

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

- (void)detachAllImeObservers {
    for (auto &kv : _imeObservers) {
        if (kv.second.observer) {
            CFRunLoopRemoveSource(CFRunLoopGetMain(),
                                  AXObserverGetRunLoopSource(kv.second.observer),
                                  kCFRunLoopDefaultMode);
            CFRelease(kv.second.observer);
        }
        if (kv.second.appEl) {
            CFRelease(kv.second.appEl);
        }
    }
    _imeObservers.clear();
}

// On macOS 26/27, InputMethodKit (SCIM_Extension, TCIM_Extension, etc.) renders IMKUIPanel via
// NSRemoteView (NSWindowOut), so AXApplication.AXWindows is empty. However, IMKUICandidateWindowController
// unconditionally calls NSAccessibilityPostNotification(listView, NSAccessibilitySelectedChildrenChangedNotification)
// whenever candidates appear or selection moves, delivering the live IMKUICandidateListView directly
// to an AXObserver attached to the IME PID!
- (void)attachObserversToRunningImes {
    if (!_running.load() || !AXIsProcessTrusted()) return;

    // proc_listallpids returns a PID count (not byte count).
    int estCount = proc_listallpids(NULL, 0);
    if (estCount <= 0) return;
    std::vector<pid_t> allPids((size_t)estCount + 128, 0);
    int nPids = proc_listallpids(allPids.data(), (int)(allPids.size() * sizeof(pid_t)));
    if (nPids <= 0) return;

    std::vector<pid_t> aliveImePids;
    int count = std::min<int>(nPids, (int)allPids.size());
    for (int i = 0; i < count; ++i) {
        pid_t p = allPids[(size_t)i];
        if (p > 0 && [self isInputMethodPid:p]) {
            aliveImePids.push_back(p);
        }
    }

    // Prune exited IME PIDs
    for (auto it = _imeObservers.begin(); it != _imeObservers.end(); ) {
        if (std::find(aliveImePids.begin(), aliveImePids.end(), it->first) == aliveImePids.end()) {
            if (it->second.observer) {
                CFRunLoopRemoveSource(CFRunLoopGetMain(),
                                      AXObserverGetRunLoopSource(it->second.observer),
                                      kCFRunLoopDefaultMode);
                CFRelease(it->second.observer);
            }
            if (it->second.appEl) CFRelease(it->second.appEl);
            it = _imeObservers.erase(it);
        } else {
            ++it;
        }
    }

    static const CFStringRef kNotifs[] = {
        kAXSelectedChildrenChangedNotification,
        kAXLayoutChangedNotification,
        kAXWindowCreatedNotification,
        kAXCreatedNotification,
        kAXUIElementDestroyedNotification,
        kAXFocusedUIElementChangedNotification,
        kAXValueChangedNotification,
    };

    for (pid_t pid : aliveImePids) {
        if (_imeObservers.find(pid) != _imeObservers.end()) continue;

        AXObserverRef obs = NULL;
        AXError err = AXObserverCreate(pid, ImeAXObserverCallback, &obs);
        if (err != kAXErrorSuccess || !obs) {
            if (IsDebugImeEnabled()) {
                fprintf(stderr, "[UniKeys IME] AXObserverCreate(pid=%d) failed err=%d\n", pid, (int)err);
                fflush(stderr);
            }
            continue;
        }
        AXUIElementRef appEl = AXUIElementCreateApplication(pid);
        int okCount = 0;
        for (CFStringRef notif : kNotifs) {
            if (AXObserverAddNotification(obs, appEl, notif, (__bridge void *)self) == kAXErrorSuccess) {
                okCount++;
            }
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), kCFRunLoopDefaultMode);
        _imeObservers[pid] = { obs, appEl };
        if (IsDebugImeEnabled()) {
            fprintf(stderr, "[UniKeys IME] AXObserver attached to pid=%d (%d notifications)\n", pid, okCount);
            fflush(stderr);
        }
    }
}

- (void)handleObservedImeElement:(AXUIElementRef)element notification:(CFStringRef)notification {
    if (!_running.load() || !_enabledAtomic.load() || !_active.load()) return;

    AXUIElementRef retainedEl = (AXUIElementRef)CFRetain(element);
    NSString *notifName = notification ? [(__bridge NSString *)notification copy] : @"";
    __weak __typeof__(self) weakSelf = self;

    dispatch_async(_pollQueue, ^{
        UKCandidateMonitor *strongSelf = weakSelf;
        if (!strongSelf) {
            CFRelease(retainedEl);
            return;
        }

        if ([notifName isEqualToString:(NSString *)kAXUIElementDestroyedNotification]) {
            // SCIM_Extension destroys old replaced AXButton children *after* posting
            // AXLayoutChanged / AXSelectedChildrenChanged for the new candidates.
            // Ignore destroyed child buttons; only clear if the active candidate list
            // container itself is destroyed.
            BOOL containerDestroyed = (strongSelf->_observedContainer != NULL &&
                                       CFEqual(retainedEl, strongSelf->_observedContainer));
            CFRelease(retainedEl);
            if (containerDestroyed) {
                uint64_t gen = strongSelf->_contentGeneration;
                [strongSelf scheduleDebouncedClearAfterDelay:0.060 forContentGeneration:gen];
            }
            return;
        }

        // Extract candidates directly from the notified element (usually IMKUICandidateListView /
        // IMKUICandidateBarView) or its parent if a child candidate element posted the notification.
        AXUIElementRef target = retainedEl;
        AXUIElementRef parentEl = NULL;
        NSArray<UKCandidateRecord *> *recs = [strongSelf extractCandidatesFromElement:target debugTag:notifName];
        if (recs.count == 0) {
            parentEl = CopyAXElementAttr(target, kAXParentAttribute);
            if (parentEl) {
                NSString *pRole = CopyAXStringAttr(parentEl, kAXRoleAttribute);
                if (![pRole isEqualToString:(NSString *)kAXApplicationRole]) {
                    recs = [strongSelf extractCandidatesFromElement:parentEl debugTag:[notifName stringByAppendingString:@":parent"]];
                    if (recs.count > 0) {
                        target = parentEl;
                    }
                }
            }
        }

        if (recs.count > 0) {
            NSMutableArray<NSString *> *newTexts = [NSMutableArray arrayWithCapacity:recs.count];
            for (UKCandidateRecord *rec in recs) {
                [newTexts addObject:rec.text];
            }
            if (![newTexts isEqualToArray:strongSelf->_lastCandidateTexts]) {
                strongSelf->_contentGeneration++;
                strongSelf->_lastCandidateTexts = [newTexts copy];
            }
            if (strongSelf->_observedContainer) CFRelease(strongSelf->_observedContainer);
            strongSelf->_observedContainer = (AXUIElementRef)CFRetain(target);
            [strongSelf publishRecords:recs];
        } else if (strongSelf->_observedContainer != NULL &&
                   CFEqual(retainedEl, strongSelf->_observedContainer)) {
            [strongSelf scheduleDebouncedClearAfterDelay:0.060 forContentGeneration:strongSelf->_contentGeneration];
        }

        if (parentEl) CFRelease(parentEl);
        CFRelease(retainedEl);
    });
}

#pragma mark - Extraction & polling (background queue)

- (NSArray<UKCandidateRecord *> *)extractCandidatesFromElement:(AXUIElementRef)root
                                                      debugTag:(NSString *)debugTag {
    if (!root) return @[];
    AXUIElementSetMessagingTimeout(root, 0.10f);

    AXWalkState st;
    st.records = [NSMutableArray array];
    st.seenNodes = [NSMutableArray array];
    st.debugDump = (debugTag != nil && IsDebugImeEnabled());
    st.debugLines = st.debugDump ? [NSMutableArray array] : nil;

    WalkAXNode(root, 0, nil, st);

    if (st.debugDump) {
        pid_t elPid = 0;
        AXUIElementGetPid(root, &elPid);
        fprintf(stderr, "[UniKeys IME] %s pid=%d found=%lu\n",
                debugTag.UTF8String, elPid, (unsigned long)st.records.count);
        for (NSString *line in st.debugLines) {
            fprintf(stderr, "%s\n", line.UTF8String);
        }
        fflush(stderr);
    }

    return st.records;
}

// Fallback for 3rd-party IMEs (Squirrel/Rime, WeType, etc.) that expose normal on-screen AXWindows.
- (NSArray<UKCandidateRecord *> *)pollOnScreenThirdPartyImeWindows {
    CFArrayRef winList = CGWindowListCopyWindowInfo(
        kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements,
        kCGNullWindowID);
    if (!winList) return @[];

    std::vector<pid_t> pids;
    CFIndex count = CFArrayGetCount(winList);
    for (CFIndex i = 0; i < count; ++i) {
        NSDictionary *info = (__bridge NSDictionary *)CFArrayGetValueAtIndex(winList, i);
        if (![info isKindOfClass:[NSDictionary class]]) continue;
        NSNumber *pidNum = info[(id)kCGWindowOwnerPID];
        NSNumber *layerNum = info[(id)kCGWindowLayer];
        NSNumber *alphaNum = info[(id)kCGWindowAlpha];
        if (!pidNum || !layerNum || layerNum.intValue < 1) continue;
        if (alphaNum && alphaNum.doubleValue <= 0.01) continue;

        NSDictionary *boundsDict = info[(id)kCGWindowBounds];
        CGRect bounds = CGRectZero;
        if (!boundsDict || !CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)boundsDict, &bounds)) continue;
        if (bounds.size.width < 30.0 || bounds.size.height < 16.0) continue;

        pid_t pid = (pid_t)pidNum.intValue;
        if ([self isInputMethodPid:pid] && std::find(pids.begin(), pids.end(), pid) == pids.end()) {
            pids.push_back(pid);
        }
    }
    CFRelease(winList);

    for (pid_t pid : pids) {
        AXUIElementRef appEl = AXUIElementCreateApplication(pid);
        if (!appEl) continue;
        AXUIElementSetMessagingTimeout(appEl, 0.08f);
        NSArray *windows = CopyAXArrayAttr(appEl, kAXWindowsAttribute);
        for (id winObj in windows) {
            NSArray<UKCandidateRecord *> *recs = [self extractCandidatesFromElement:(__bridge AXUIElementRef)winObj debugTag:nil];
            if (recs.count > 0) {
                CFRelease(appEl);
                return recs;
            }
        }
        CFRelease(appEl);
    }
    return @[];
}

- (void)publishRecords:(NSArray<UKCandidateRecord *> *)found {
    _liveRecords = found ?: @[];

    NSMutableArray<NSString *> *texts = [NSMutableArray arrayWithCapacity:_liveRecords.count];
    NSInteger selIdx = -1;
    for (NSUInteger i = 0; i < _liveRecords.count; ++i) {
        UKCandidateRecord *rec = _liveRecords[i];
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

- (void)pollOnBackgroundQueue {
    if (!_running.load() || !_enabledAtomic.load() || !_active.load()) return;
    if (!AXIsProcessTrusted()) return;
    if (_pollInFlight.exchange(true)) return;

    @autoreleasepool {
        // When an AXObserver-driven IMK list view is active, updates and clears are driven
        // strictly by AXObserver notifications + commit debouncing (never re-polling a stale
        // IMKUICandidateListView that retains its last buttons after orderOut).
        if (!_observedContainer) {
            NSArray<UKCandidateRecord *> *found = [self pollOnScreenThirdPartyImeWindows];
            [self publishRecords:found];
        }
    }

    _pollInFlight.store(false);
}

#pragma mark - Selection & paging

- (void)selectCandidateAtIndex:(NSUInteger)index {
    __weak __typeof__(self) weakSelf = self;
    dispatch_async(_pollQueue, ^{
        UKCandidateMonitor *strongSelf = weakSelf;
        if (!strongSelf) return;

        uint64_t genBefore = strongSelf->_contentGeneration;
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

        // If committing finishes composition (no *new* candidate list within 140 ms), clear the bar.
        // Using _contentGeneration avoids cancelling the clear if SCIM briefly posts
        // AXSelectedChildrenChanged with the same candidates right before hiding.
        [strongSelf scheduleDebouncedClearAfterDelay:0.140 forContentGeneration:genBefore];
    });
}

- (void)pageCandidatesForward:(BOOL)forward {
    uint16_t vk = forward ? kVK_ANSI_Equal : kVK_ANSI_Minus;
    [[UKKeyInjector shared] sendKeyCode:vk flags:0];
    [self scheduleFollowupPolls];
}

@end
