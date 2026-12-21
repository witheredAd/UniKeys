#import "KeyboardView.h"
#import "KeyInjector.h"
#include <algorithm>
#include <unordered_map>
#include <vector>
#include <cmath>

namespace {

static const uint32_t kMouseSyntheticContactId = 0xFFFF0001u;

enum class TouchTargetType : uint8_t {
    None = 0,
    Key,
    ToolbarButton,
    ToolbarGrab,
    CandidateItem,
    CandidatePagePrev,
    CandidatePageNext,
};

struct UKCandidateButton {
    NSUInteger index = 0;
    NSString *text = nil;
    NSRect frame = NSZeroRect;
};

struct ActiveTouch {
    uint32_t id = 0;
    TouchTargetType targetType = TouchTargetType::None;
    int targetIndex = -1;       // index into _keys or _toolbarItems
    UKKeyKind kind = UKKeyKind::Regular;
    NSPoint startPt = NSZeroPoint;
    NSPoint curPt = NSZeroPoint;
    CFAbsoluteTime startTime = 0;
    bool flicked = false;
    bool chordUsed = false;     // for held modifier: did another key fire while held?
    bool trackpadActive = false;
    CGFloat trackpadAccumX = 0;
    CGFloat trackpadAccumY = 0;
    bool dismissedBySwipe = false;
};

} // namespace

@implementation UKKeyboardView {
    std::vector<std::vector<UKKeyDef>> _rowDefs;
    std::vector<UKLayoutKey> _keys;
    std::vector<UKToolbarItem> _toolbarItems;
    std::vector<UKCandidateButton> _candidateButtons;
    NSRect _candPrevFrame;
    NSRect _candNextFrame;
    NSRect _toolbarRect;
    NSRect _keysRect;

    std::unordered_map<uint32_t, ActiveTouch> _touches;

    // Sticky & Caps modifier states
    bool _stickyShift;
    bool _stickyCtrl;
    bool _stickyOpt;
    bool _stickyCmd;
    bool _capsLock;
    CFAbsoluteTime _lastShiftTapTime;

    // Backspace repeat & Spacebar trackpad timers
    NSTimer *_tickTimer;
    uint32_t _backspaceTouchId;
    bool _backspaceHeld;
    CFAbsoluteTime _backspaceStartTime;
    CFAbsoluteTime _backspaceLastRepeatTime;

    uint32_t _spaceTouchId;
    bool _spaceHeld;
    bool _trackpadMode;

    uint32_t _fnTouchId;
    bool _fnHeld;

    // Deduplicate touchscreen HID vs AppKit synthesized mouse events
    CFAbsoluteTime _lastHidTouchTime;
    int _debugLogCount;
}

- (instancetype)initWithFrame:(NSRect)frameRect {
    self = [super initWithFrame:frameRect];
    if (self) {
        _rowDefs = UKBuildIPadPro5RowLayout();
        _inputSourceLabel = [[UKKeyInjector shared] currentInputSourceShortName] ?: @"ABC";
        _globeActsAsFnKey = YES;
        _candidates = @[];
        _selectedCandidateIndex = -1;
        self.wantsLayer = YES;
        [self rebuildLayout];
        [self startTickTimer];
    }
    return self;
}

- (void)dealloc {
    [_tickTimer invalidate];
}

- (BOOL)isFlipped {
    return YES;
}

- (BOOL)acceptsFirstMouse:(NSEvent *)event {
    (void)event;
    return YES;
}

- (void)setInputSourceLabel:(NSString *)inputSourceLabel {
    _inputSourceLabel = [inputSourceLabel copy];
    [self rebuildLayout];
    [self setNeedsDisplay:YES];
}

- (void)setCandidates:(NSArray<NSString *> *)candidates {
    _candidates = candidates ? [candidates copy] : @[];
    [self rebuildCandidateLayout];
    [self setNeedsDisplay:YES];
}

- (void)setSelectedCandidateIndex:(NSInteger)selectedCandidateIndex {
    if (_selectedCandidateIndex == selectedCandidateIndex) return;
    _selectedCandidateIndex = selectedCandidateIndex;
    [self setNeedsDisplay:YES];
}

- (void)setFrameSize:(NSSize)newSize {
    [super setFrameSize:newSize];
    [self rebuildLayout];
    [self setNeedsDisplay:YES];
}

- (void)rebuildLayout {
    NSRect b = self.bounds;
    const CGFloat toolbarH = 44.0;
    _toolbarRect = NSMakeRect(0, 0, b.size.width, toolbarH);
    _keysRect = NSMakeRect(0, toolbarH, b.size.width, std::max<CGFloat>(100.0, b.size.height - toolbarH));
    _toolbarItems = UKComputeToolbarItems(_toolbarRect, _inputSourceLabel);
    _keys = UKComputeKeyFrames(_rowDefs, _keysRect);
    [self rebuildCandidateLayout];
}

- (void)rebuildCandidateLayout {
    _candidateButtons.clear();
    _candPrevFrame = NSZeroRect;
    _candNextFrame = NSZeroRect;
    if (_candidates.count == 0) return;

    CGFloat rightMinX = _toolbarRect.origin.x + _toolbarRect.size.width - 14.0;
    for (const auto &it : _toolbarItems) {
        if (it.isRightAligned) {
            rightMinX = std::min<CGFloat>(rightMinX, it.frame.origin.x);
        }
    }

    const CGFloat btnH = 30.0;
    const CGFloat y = _toolbarRect.origin.y + std::floor((_toolbarRect.size.height - btnH) * 0.5);
    const CGFloat gap = 6.0;
    const CGFloat pageW = 30.0;

    _candNextFrame = NSMakeRect(rightMinX - gap - pageW, y, pageW, btnH);
    _candPrevFrame = NSMakeRect(_candNextFrame.origin.x - gap - pageW, y, pageW, btnH);
    const CGFloat maxCandX = _candPrevFrame.origin.x - 10.0;

    NSDictionary *textAttrs = @{
        NSFontAttributeName: [NSFont systemFontOfSize:14.5 weight:NSFontWeightMedium],
    };
    CGFloat lx = _toolbarRect.origin.x + 14.0;
    for (NSUInteger i = 0; i < _candidates.count; ++i) {
        NSString *word = _candidates[i];
        NSSize sz = [word sizeWithAttributes:textAttrs];
        CGFloat w = std::ceil(sz.width) + 34.0; // index label + touch padding
        w = std::max<CGFloat>(54.0, std::min<CGFloat>(w, 176.0));
        if (lx + w > maxCandX) {
            CGFloat rem = maxCandX - lx;
            if (i == 0 && rem >= 48.0) {
                w = rem;
            } else {
                break;
            }
        }
        UKCandidateButton cb;
        cb.index = i;
        cb.text = word;
        cb.frame = NSMakeRect(lx, y, w, btnH);
        _candidateButtons.push_back(cb);
        lx += w + gap;
    }
}

- (void)startTickTimer {
    if (_tickTimer) return;
    __weak __typeof__(self) weakSelf = self;
    _tickTimer = [NSTimer scheduledTimerWithTimeInterval:0.025
                                                 repeats:YES
                                                   block:^(__unused NSTimer *t) {
                                                       [weakSelf onTick];
                                                   }];
}

- (void)resetTransientState {
    if (_fnHeld) {
        _fnHeld = false;
        [[UKKeyInjector shared] sendFunctionKeyDown:NO];
    }
    _touches.clear();
    _backspaceHeld = false;
    _spaceHeld = false;
    _trackpadMode = false;
    _stickyShift = false;
    _stickyCtrl = false;
    _stickyOpt = false;
    _stickyCmd = false;
    [self setNeedsDisplay:YES];
}

#pragma mark - Modifier helpers

- (bool)isModifierHeld:(UKKeyKind)kind {
    for (const auto &kv : _touches) {
        if (kv.second.targetType == TouchTargetType::Key && kv.second.kind == kind) {
            return true;
        }
    }
    return false;
}

- (bool)effectiveShift {
    return _stickyShift || [self isModifierHeld:UKKeyKind::ModifierShift];
}

- (bool)effectiveCtrl {
    return _stickyCtrl || [self isModifierHeld:UKKeyKind::ModifierCtrl];
}

- (bool)effectiveOpt {
    return _stickyOpt || [self isModifierHeld:UKKeyKind::ModifierOpt];
}

- (bool)effectiveCmd {
    return _stickyCmd || [self isModifierHeld:UKKeyKind::ModifierCmd];
}

- (bool)displayUppercase {
    return [self effectiveShift] ^ _capsLock;
}

- (CGEventFlags)currentModifierFlags:(bool)forceShift {
    CGEventFlags f = 0;
    if (forceShift || [self effectiveShift]) f |= kCGEventFlagMaskShift;
    if (_capsLock && !forceShift) f |= kCGEventFlagMaskAlphaShift;
    if ([self effectiveCtrl]) f |= kCGEventFlagMaskControl;
    if ([self effectiveOpt]) f |= kCGEventFlagMaskAlternate;
    if ([self effectiveCmd]) f |= kCGEventFlagMaskCommand;
    if (_fnHeld) f |= kCGEventFlagMaskSecondaryFn;
    return f;
}

- (void)markHeldModifiersUsedAndClearSticky {
    for (auto &kv : _touches) {
        UKKeyKind k = kv.second.kind;
        if (k == UKKeyKind::ModifierShift || k == UKKeyKind::ModifierCtrl ||
            k == UKKeyKind::ModifierOpt || k == UKKeyKind::ModifierCmd) {
            kv.second.chordUsed = true;
        }
    }
    _stickyShift = false;
    _stickyCtrl = false;
    _stickyOpt = false;
    _stickyCmd = false;
}

#pragma mark - Key firing

- (void)emitShortcut:(UKKeyKind)kind {
    UKKeyInjector *inj = [UKKeyInjector shared];
    switch (kind) {
        case UKKeyKind::ShortcutUndo:
            [inj sendKeyCode:kVK_ANSI_Z flags:kCGEventFlagMaskCommand];
            break;
        case UKKeyKind::ShortcutRedo:
            [inj sendKeyCode:kVK_ANSI_Z flags:(kCGEventFlagMaskCommand | kCGEventFlagMaskShift)];
            break;
        case UKKeyKind::ShortcutCut:
            [inj sendKeyCode:kVK_ANSI_X flags:kCGEventFlagMaskCommand];
            break;
        case UKKeyKind::ShortcutCopy:
            [inj sendKeyCode:kVK_ANSI_C flags:kCGEventFlagMaskCommand];
            break;
        case UKKeyKind::ShortcutPaste:
            [inj sendKeyCode:kVK_ANSI_V flags:kCGEventFlagMaskCommand];
            break;
        case UKKeyKind::ShortcutSelectAll:
            [inj sendKeyCode:kVK_ANSI_A flags:kCGEventFlagMaskCommand];
            break;
        case UKKeyKind::Escape:
            [inj sendKeyCode:kVK_Escape flags:[self currentModifierFlags:false]];
            [self markHeldModifiersUsedAndClearSticky];
            if (self.onKeyEmitted) self.onKeyEmitted(YES);
            break;
        case UKKeyKind::Globe:
            [inj switchToNextInputSource];
            break;
        case UKKeyKind::Dismiss:
            if (self.onDismissRequested) self.onDismissRequested();
            break;
        default:
            break;
    }
}

- (void)emitKeyAction:(const UKKeyDef &)def flicked:(bool)flicked {
    UKKeyInjector *inj = [UKKeyInjector shared];

    if (flicked && def.flickLabel != nil) {
        CGEventFlags fl = 0;
        if (def.flickNeedsShift) fl |= kCGEventFlagMaskShift;
        if ([self effectiveCtrl]) fl |= kCGEventFlagMaskControl;
        if ([self effectiveOpt]) fl |= kCGEventFlagMaskAlternate;
        if ([self effectiveCmd]) fl |= kCGEventFlagMaskCommand;
        [inj sendKeyCode:def.flickKeyCode flags:fl];
        [self markHeldModifiersUsedAndClearSticky];
        if (self.onKeyEmitted) self.onKeyEmitted(YES);
        return;
    }

    switch (def.kind) {
        case UKKeyKind::Regular:
        case UKKeyKind::Tab:
        case UKKeyKind::Return:
        case UKKeyKind::Space:
        case UKKeyKind::ArrowLeft:
        case UKKeyKind::ArrowRight:
        case UKKeyKind::ArrowUp:
        case UKKeyKind::ArrowDown: {
            bool useShift = [self effectiveShift];
            if (def.isLetter && _capsLock && ![self effectiveCmd] && ![self effectiveCtrl] && ![self effectiveOpt]) {
                useShift = !useShift;
            }
            CGEventFlags fl = 0;
            if (useShift) fl |= kCGEventFlagMaskShift;
            if ([self effectiveCtrl]) fl |= kCGEventFlagMaskControl;
            if ([self effectiveOpt]) fl |= kCGEventFlagMaskAlternate;
            if ([self effectiveCmd]) fl |= kCGEventFlagMaskCommand;
            [inj sendKeyCode:def.keyCode flags:fl];
            [self markHeldModifiersUsedAndClearSticky];
            BOOL isPagingKey = (def.kind == UKKeyKind::Regular &&
                                (def.keyCode == kVK_ANSI_Equal || def.keyCode == kVK_ANSI_Minus) &&
                                !useShift);
            BOOL hasShortcutMod = ((fl & (kCGEventFlagMaskCommand | kCGEventFlagMaskControl)) != 0);
            BOOL mayCommit = hasShortcutMod ||
                             def.kind == UKKeyKind::Space ||
                             def.kind == UKKeyKind::Return ||
                             def.kind == UKKeyKind::Tab ||
                             (def.kind == UKKeyKind::Regular && !def.isLetter && !isPagingKey);
            if (self.onKeyEmitted) self.onKeyEmitted(mayCommit);
            break;
        }
        case UKKeyKind::Globe:
            if (!self.globeActsAsFnKey) {
                [inj switchToNextInputSource];
            }
            break;
        case UKKeyKind::Dismiss:
            if (self.onDismissRequested) self.onDismissRequested();
            break;
        case UKKeyKind::Escape:
            [inj sendKeyCode:kVK_Escape flags:[self currentModifierFlags:false]];
            [self markHeldModifiersUsedAndClearSticky];
            if (self.onKeyEmitted) self.onKeyEmitted(YES);
            break;
        default:
            break;
    }
}

#pragma mark - Timer tick (Backspace repeat + Spacebar trackpad activation)

- (void)onTick {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    bool needsRedraw = false;

    if (_backspaceHeld) {
        auto it = _touches.find(_backspaceTouchId);
        if (it == _touches.end()) {
            _backspaceHeld = false;
        } else {
            double held = now - _backspaceStartTime;
            if (held >= 0.36) {
                double interval = (held >= 1.35) ? 0.035 : 0.065;
                if (now - _backspaceLastRepeatTime >= interval) {
                    _backspaceLastRepeatTime = now;
                    [[UKKeyInjector shared] sendKeyCode:kVK_Delete flags:[self currentModifierFlags:false]];
                    if (self.onKeyEmitted) self.onKeyEmitted(YES);
                }
            }
        }
    }

    if (_spaceHeld && !_trackpadMode) {
        auto it = _touches.find(_spaceTouchId);
        if (it == _touches.end()) {
            _spaceHeld = false;
        } else if (now - it->second.startTime >= 0.25) {
            it->second.trackpadActive = true;
            _trackpadMode = true;
            needsRedraw = true;
        }
    }

    if (needsRedraw) [self setNeedsDisplay:YES];
}

#pragma mark - Hit testing & unified touch handling

- (int)hitTestKey:(NSPoint)pt {
    // Direct hit first
    for (int i = 0; i < (int)_keys.size(); ++i) {
        if (NSPointInRect(pt, _keys[(size_t)i].frame)) return i;
    }
    // Nearest key within small gap padding (5 pt) so finger taps in gaps never drop!
    int best = -1;
    CGFloat bestDist = 7.0;
    for (int i = 0; i < (int)_keys.size(); ++i) {
        NSRect r = _keys[(size_t)i].frame;
        CGFloat dx = std::max<CGFloat>({ r.origin.x - pt.x, 0.0, pt.x - (r.origin.x + r.size.width) });
        CGFloat dy = std::max<CGFloat>({ r.origin.y - pt.y, 0.0, pt.y - (r.origin.y + r.size.height) });
        CGFloat d = std::hypot(dx, dy);
        if (d < bestDist) {
            bestDist = d;
            best = i;
        }
    }
    return best;
}

- (BOOL)showingCandidateBar {
    return (!_trackpadMode && _candidateButtons.size() > 0);
}

- (int)hitTestCandidate:(NSPoint)pt {
    for (int i = 0; i < (int)_candidateButtons.size(); ++i) {
        NSRect r = NSInsetRect(_candidateButtons[(size_t)i].frame, -2.5, -4.0);
        if (NSPointInRect(pt, r)) return i;
    }
    return -1;
}

- (int)hitTestToolbar:(NSPoint)pt onlyRightAligned:(BOOL)onlyRight {
    for (int i = 0; i < (int)_toolbarItems.size(); ++i) {
        if (onlyRight && !_toolbarItems[(size_t)i].isRightAligned) continue;
        NSRect r = NSInsetRect(_toolbarItems[(size_t)i].frame, -3.0, -4.0);
        if (NSPointInRect(pt, r)) return i;
    }
    return -1;
}

- (void)handleTouchId:(uint32_t)contactId phase:(UKTouchPhase)phase viewPoint:(NSPoint)pt {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    const bool isRealHid = (contactId != kMouseSyntheticContactId);
    if (isRealHid) {
        _lastHidTouchTime = now;
        // If WindowServer delivered a synthesized mouseDown 1-10 ms before the HID report
        // arrived, cancel the synthetic mouse contact immediately so the tap never fires twice!
        auto mit = _touches.find(kMouseSyntheticContactId);
        if (mit != _touches.end()) {
            if (_backspaceHeld && _backspaceTouchId == kMouseSyntheticContactId) _backspaceHeld = false;
            if (_spaceHeld && _spaceTouchId == kMouseSyntheticContactId) {
                _spaceHeld = false;
                _trackpadMode = false;
            }
            if (_fnHeld && _fnTouchId == kMouseSyntheticContactId) {
                _fnTouchId = contactId;
            }
            _touches.erase(mit);
        }
    }

    if (phase == UKTouchPhase::Began) {
        ActiveTouch t;
        t.id = contactId;
        t.startPt = pt;
        t.curPt = pt;
        t.startTime = now;

        if (NSPointInRect(pt, _toolbarRect)) {
            if ([self showingCandidateBar]) {
                int ci = [self hitTestCandidate:pt];
                if (ci >= 0) {
                    t.targetType = TouchTargetType::CandidateItem;
                    t.targetIndex = ci;
                } else if (NSPointInRect(pt, NSInsetRect(_candPrevFrame, -3.0, -4.0))) {
                    t.targetType = TouchTargetType::CandidatePagePrev;
                } else if (NSPointInRect(pt, NSInsetRect(_candNextFrame, -3.0, -4.0))) {
                    t.targetType = TouchTargetType::CandidatePageNext;
                } else {
                    int tb = [self hitTestToolbar:pt onlyRightAligned:YES];
                    if (tb >= 0) {
                        t.targetType = TouchTargetType::ToolbarButton;
                        t.targetIndex = tb;
                        t.kind = _toolbarItems[(size_t)tb].kind;
                    } else {
                        t.targetType = TouchTargetType::ToolbarGrab;
                    }
                }
            } else {
                int tb = [self hitTestToolbar:pt onlyRightAligned:NO];
                if (tb >= 0) {
                    t.targetType = TouchTargetType::ToolbarButton;
                    t.targetIndex = tb;
                    t.kind = _toolbarItems[(size_t)tb].kind;
                } else {
                    t.targetType = TouchTargetType::ToolbarGrab;
                }
            }
        } else {
            int ki = [self hitTestKey:pt];
            if (ki >= 0) {
                const UKKeyDef &def = _keys[(size_t)ki].def;
                t.targetType = TouchTargetType::Key;
                t.targetIndex = ki;
                t.kind = def.kind;

                if (def.kind == UKKeyKind::Backspace) {
                    // Instant delete on press + arm auto-repeat
                    [[UKKeyInjector shared] sendKeyCode:kVK_Delete flags:[self currentModifierFlags:false]];
                    [self markHeldModifiersUsedAndClearSticky];
                    if (self.onKeyEmitted) self.onKeyEmitted(YES);
                    _backspaceHeld = true;
                    _backspaceTouchId = contactId;
                    _backspaceStartTime = now;
                    _backspaceLastRepeatTime = now;
                } else if (def.kind == UKKeyKind::Space) {
                    _spaceHeld = true;
                    _spaceTouchId = contactId;
                } else if (def.kind == UKKeyKind::ModifierCaps) {
                    _capsLock = !_capsLock;
                } else if (def.kind == UKKeyKind::Globe && self.globeActsAsFnKey) {
                    if (!_fnHeld) {
                        _fnHeld = true;
                        _fnTouchId = contactId;
                        [[UKKeyInjector shared] sendFunctionKeyDown:YES];
                    } else if (_fnTouchId == contactId) {
                        // Already transferred from synthetic mouse contact; do not emit twice.
                    }
                }
            }
        }

        _touches[contactId] = t;
        [self setNeedsDisplay:YES];
        return;
    }

    auto it = _touches.find(contactId);
    if (it == _touches.end()) return;
    ActiveTouch &t = it->second;

    if (phase == UKTouchPhase::Moved) {
        CGFloat dxStep = pt.x - t.curPt.x;
        CGFloat dyStep = pt.y - t.curPt.y;
        t.curPt = pt;

        // 1. Toolbar swipe-down to dismiss
        if (t.targetType == TouchTargetType::ToolbarGrab) {
            if (!t.dismissedBySwipe && (pt.y - t.startPt.y) >= 28.0) {
                t.dismissedBySwipe = true;
                if (self.onDismissRequested) self.onDismissRequested();
            }
            return;
        }

        // 2. Spacebar Trackpad Mode (drag anywhere on keyboard to move cursor!)
        if (t.kind == UKKeyKind::Space) {
            if (!t.trackpadActive && (now - t.startTime >= 0.25)) {
                t.trackpadActive = true;
                _trackpadMode = true;
            }
            if (t.trackpadActive) {
                t.trackpadAccumX += dxStep;
                t.trackpadAccumY += dyStep;
                const CGFloat stepX = 13.0;
                const CGFloat stepY = 22.0;
                CGEventFlags fl = [self effectiveShift] ? kCGEventFlagMaskShift : 0;
                if (fl != 0) [self markHeldModifiersUsedAndClearSticky];
                while (t.trackpadAccumX >= stepX) {
                    [[UKKeyInjector shared] sendKeyCode:kVK_RightArrow flags:fl];
                    t.trackpadAccumX -= stepX;
                }
                while (t.trackpadAccumX <= -stepX) {
                    [[UKKeyInjector shared] sendKeyCode:kVK_LeftArrow flags:fl];
                    t.trackpadAccumX += stepX;
                }
                while (t.trackpadAccumY >= stepY) {
                    [[UKKeyInjector shared] sendKeyCode:kVK_DownArrow flags:fl];
                    t.trackpadAccumY -= stepY;
                }
                while (t.trackpadAccumY <= -stepY) {
                    [[UKKeyInjector shared] sendKeyCode:kVK_UpArrow flags:fl];
                    t.trackpadAccumY += stepY;
                }
                [self setNeedsDisplay:YES];
                return;
            }
        }

        // 3. Key Flick detection (downward drag >= 18 pt on keys with flickLabel)
        if (t.targetType == TouchTargetType::Key && t.targetIndex >= 0 && t.targetIndex < (int)_keys.size()) {
            const UKKeyDef &def = _keys[(size_t)t.targetIndex].def;
            if (def.flickLabel != nil) {
                CGFloat dy = pt.y - t.startPt.y;
                CGFloat dx = std::fabs(pt.x - t.startPt.x);
                bool nowFlicked = (dy >= 18.0 && dx < 42.0);
                if (nowFlicked != t.flicked) {
                    t.flicked = nowFlicked;
                    [self setNeedsDisplay:YES];
                }
            }
        }
        return;
    }

    if (phase == UKTouchPhase::Ended) {
        ActiveTouch finished = t;
        _touches.erase(it);

        if (_backspaceHeld && _backspaceTouchId == contactId) {
            _backspaceHeld = false;
        }
        if (_spaceHeld && _spaceTouchId == contactId) {
            _spaceHeld = false;
            _trackpadMode = false;
        }
        if (_fnHeld && _fnTouchId == contactId) {
            _fnHeld = false;
            [[UKKeyInjector shared] sendFunctionKeyDown:NO];
        }

        if (finished.targetType == TouchTargetType::CandidateItem &&
            finished.targetIndex >= 0 && finished.targetIndex < (int)_candidateButtons.size()) {
            const UKCandidateButton &cb = _candidateButtons[(size_t)finished.targetIndex];
            NSRect r = NSInsetRect(cb.frame, -10.0, -10.0);
            if (NSPointInRect(pt, r) && self.onCandidateSelected) {
                self.onCandidateSelected(cb.index);
            }
        } else if (finished.targetType == TouchTargetType::CandidatePagePrev) {
            if (NSPointInRect(pt, NSInsetRect(_candPrevFrame, -10.0, -10.0)) && self.onCandidatePageRequested) {
                self.onCandidatePageRequested(NO);
            }
        } else if (finished.targetType == TouchTargetType::CandidatePageNext) {
            if (NSPointInRect(pt, NSInsetRect(_candNextFrame, -10.0, -10.0)) && self.onCandidatePageRequested) {
                self.onCandidatePageRequested(YES);
            }
        } else if (finished.targetType == TouchTargetType::ToolbarButton &&
            finished.targetIndex >= 0 && finished.targetIndex < (int)_toolbarItems.size()) {
            NSRect r = NSInsetRect(_toolbarItems[(size_t)finished.targetIndex].frame, -10.0, -10.0);
            if (NSPointInRect(pt, r)) {
                [self emitShortcut:finished.kind];
            }
        } else if (finished.targetType == TouchTargetType::Key &&
                   finished.targetIndex >= 0 && finished.targetIndex < (int)_keys.size()) {
            const UKKeyDef &def = _keys[(size_t)finished.targetIndex].def;
            if (def.kind == UKKeyKind::Backspace || def.kind == UKKeyKind::ModifierCaps ||
                (def.kind == UKKeyKind::Globe && self.globeActsAsFnKey)) {
                // Already handled on Began / Ended
            } else if (def.kind == UKKeyKind::Space) {
                if (!finished.trackpadActive) {
                    [self emitKeyAction:def flicked:false];
                }
            } else if (def.kind == UKKeyKind::ModifierShift) {
                if (!finished.chordUsed) {
                    if ((now - _lastShiftTapTime) < 0.32 && _stickyShift) {
                        _capsLock = !_capsLock;
                        _stickyShift = false;
                        _lastShiftTapTime = 0;
                    } else {
                        if (_capsLock) {
                            _capsLock = false;
                            _stickyShift = false;
                        } else {
                            _stickyShift = !_stickyShift;
                        }
                        _lastShiftTapTime = now;
                    }
                }
            } else if (def.kind == UKKeyKind::ModifierCtrl) {
                if (!finished.chordUsed) _stickyCtrl = !_stickyCtrl;
            } else if (def.kind == UKKeyKind::ModifierOpt) {
                if (!finished.chordUsed) _stickyOpt = !_stickyOpt;
            } else if (def.kind == UKKeyKind::ModifierCmd) {
                if (!finished.chordUsed) _stickyCmd = !_stickyCmd;
            } else {
                // Regular / Arrow / Tab / Return / Globe / Escape
                if (_debugLogCount < 20) {
                    _debugLogCount++;
                }
                [self emitKeyAction:def flicked:finished.flicked];
            }
        }

        [self setNeedsDisplay:YES];
    }
}

#pragma mark - Mouse / Trackpad / Focus Pen fallback (contactId = 0xFFFF0001)

- (BOOL)shouldIgnoreSynthesizedMouseEvent:(NSEvent *)event {
    // Ignore AppKit mouse events synthesized from the HID touchscreen (within 0.40s of any HID finger)
    if ((CFAbsoluteTimeGetCurrent() - _lastHidTouchTime) < 0.40) {
        return YES;
    }
    if (event.subtype == NSEventSubtypeTouch) {
        return YES;
    }
    return NO;
}

- (void)mouseDown:(NSEvent *)event {
    if ([self shouldIgnoreSynthesizedMouseEvent:event]) return;
    NSPoint pt = [self convertPoint:event.locationInWindow fromView:nil];
    [self handleTouchId:kMouseSyntheticContactId phase:UKTouchPhase::Began viewPoint:pt];
}

- (void)mouseDragged:(NSEvent *)event {
    if ([self shouldIgnoreSynthesizedMouseEvent:event]) return;
    if (_touches.find(kMouseSyntheticContactId) == _touches.end()) return;
    NSPoint pt = [self convertPoint:event.locationInWindow fromView:nil];
    [self handleTouchId:kMouseSyntheticContactId phase:UKTouchPhase::Moved viewPoint:pt];
}

- (void)mouseUp:(NSEvent *)event {
    if (_touches.find(kMouseSyntheticContactId) == _touches.end()) return;
    if ([self shouldIgnoreSynthesizedMouseEvent:event]) {
        _touches.erase(kMouseSyntheticContactId);
        [self setNeedsDisplay:YES];
        return;
    }
    NSPoint pt = [self convertPoint:event.locationInWindow fromView:nil];
    [self handleTouchId:kMouseSyntheticContactId phase:UKTouchPhase::Ended viewPoint:pt];
}

#pragma mark - Drawing (iPadOS Glassmorphism + Key Popups + Trackpad Dimming)

- (BOOL)isDarkAppearance {
    NSAppearanceName best = [self.effectiveAppearance bestMatchFromAppearancesWithNames:@[
        NSAppearanceNameDarkAqua, NSAppearanceNameAqua
    ]];
    return [best isEqualToString:NSAppearanceNameDarkAqua];
}

- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    BOOL dark = [self isDarkAppearance];
    NSColor *accentBlue = [NSColor colorWithSRGBRed:0.04 green:0.52 blue:1.0 alpha:1.0];

    // Subtle top hairline divider & toolbar separator
    [(dark ? [NSColor colorWithWhite:1.0 alpha:0.14] : [NSColor colorWithWhite:0.0 alpha:0.10]) setFill];
    NSRectFill(NSMakeRect(0, 0, self.bounds.size.width, 1.0));
    [(dark ? [NSColor colorWithWhite:1.0 alpha:0.08] : [NSColor colorWithWhite:0.0 alpha:0.07]) setFill];
    NSRectFill(NSMakeRect(12, _toolbarRect.size.height - 1.0, self.bounds.size.width - 24, 1.0));

    // 1. Draw top toolbar
    [self drawToolbarDark:dark accent:accentBlue];

    // 2. Build pressed key lookup
    std::unordered_map<int, const ActiveTouch *> pressedKeyMap;
    for (const auto &kv : _touches) {
        if (kv.second.targetType == TouchTargetType::Key && kv.second.targetIndex >= 0) {
            pressedKeyMap[kv.second.targetIndex] = &kv.second;
        }
    }

    // 3. Draw all keycaps
    bool upper = [self displayUppercase];
    for (int i = 0; i < (int)_keys.size(); ++i) {
        const UKLayoutKey &lk = _keys[(size_t)i];
        auto pit = pressedKeyMap.find(i);
        const ActiveTouch *pressed = (pit != pressedKeyMap.end()) ? pit->second : nullptr;

        CGFloat keyAlpha = 1.0;
        if (_trackpadMode && lk.def.kind != UKKeyKind::Space && lk.def.kind != UKKeyKind::ModifierShift) {
            keyAlpha = 0.22;
        }

        [self drawKey:lk
              pressed:pressed
                upper:upper
                 dark:dark
               accent:accentBlue
                alpha:keyAlpha];
    }

    // 4. Draw elevated iPadOS Key Popup bubbles on top of everything!
    if (!_trackpadMode) {
        for (const auto &kv : _touches) {
            const ActiveTouch &t = kv.second;
            if (t.targetType != TouchTargetType::Key || t.targetIndex < 0 || t.targetIndex >= (int)_keys.size())
                continue;
            const UKLayoutKey &lk = _keys[(size_t)t.targetIndex];
            if (lk.def.kind != UKKeyKind::Regular) continue;
            [self drawKeyPopupForKey:lk touch:t upper:upper dark:dark accent:accentBlue];
        }
    }
}

- (void)drawToolbarDark:(BOOL)dark accent:(NSColor *)accentBlue {
    const BOOL showCandidates = [self showingCandidateBar];

    // Center grab handle + status badge (hidden when IME candidates occupy the toolbar)
    CGFloat midX = self.bounds.size.width * 0.5;
    if (_trackpadMode) {
        NSRect pill = NSMakeRect(midX - 110, 8, 220, 28);
        NSBezierPath *bp = [NSBezierPath bezierPathWithRoundedRect:pill xRadius:14 yRadius:14];
        [accentBlue setFill];
        [bp fill];
        NSDictionary *attrs = @{
            NSFontAttributeName: [NSFont systemFontOfSize:12.5 weight:NSFontWeightSemibold],
            NSForegroundColorAttributeName: [NSColor whiteColor],
        };
        NSString *msg = [self effectiveShift] ? @"触控板选区模式 — 滑动选字" : @"触控板模式 — 滑动移动光标";
        NSSize sz = [msg sizeWithAttributes:attrs];
        [msg drawAtPoint:NSMakePoint(midX - sz.width * 0.5, pill.origin.y + (pill.size.height - sz.height) * 0.5)
          withAttributes:attrs];
    } else if (!showCandidates) {
        // iPadOS-style subtle pill grabber
        NSRect grab = NSMakeRect(midX - 24, 5, 48, 4.5);
        NSBezierPath *gp = [NSBezierPath bezierPathWithRoundedRect:grab xRadius:2.25 yRadius:2.25];
        [(dark ? [NSColor colorWithWhite:1.0 alpha:0.28] : [NSColor colorWithWhite:0.0 alpha:0.22]) setFill];
        [gp fill];

        // Show active sticky modifiers if any
        NSMutableString *modStr = [NSMutableString string];
        if ([self effectiveCtrl]) [modStr appendString:@"⌃ "];
        if ([self effectiveOpt]) [modStr appendString:@"⌥ "];
        if ([self effectiveCmd]) [modStr appendString:@"⌘ "];
        if ([self effectiveShift]) [modStr appendString:@"⇧ "];
        if (_capsLock) [modStr appendString:@"⇪ "];
        if (modStr.length > 0) {
            NSDictionary *attrs = @{
                NSFontAttributeName: [NSFont systemFontOfSize:13 weight:NSFontWeightBold],
                NSForegroundColorAttributeName: accentBlue,
            };
            NSSize sz = [modStr sizeWithAttributes:attrs];
            [modStr drawAtPoint:NSMakePoint(midX - sz.width * 0.5, 16) withAttributes:attrs];
        }
    }

    if (showCandidates) {
        // Draw touch-friendly IME candidate pills
        NSMutableParagraphStyle *truncStyle = [[NSMutableParagraphStyle alloc] init];
        truncStyle.lineBreakMode = NSLineBreakByTruncatingTail;

        for (int i = 0; i < (int)_candidateButtons.size(); ++i) {
            const UKCandidateButton &cb = _candidateButtons[(size_t)i];
            bool pressed = false;
            for (const auto &kv : _touches) {
                if (kv.second.targetType == TouchTargetType::CandidateItem && kv.second.targetIndex == i) {
                    pressed = true;
                    break;
                }
            }
            bool selected = ((NSInteger)cb.index == _selectedCandidateIndex);

            NSBezierPath *bp = [NSBezierPath bezierPathWithRoundedRect:cb.frame xRadius:8.5 yRadius:8.5];
            NSColor *bg = nil;
            if (pressed) {
                bg = accentBlue;
            } else if (selected) {
                bg = dark ? [NSColor colorWithSRGBRed:0.15 green:0.42 blue:0.80 alpha:0.62]
                          : [NSColor colorWithSRGBRed:0.84 green:0.92 blue:1.00 alpha:0.98];
            } else {
                bg = dark ? [NSColor colorWithWhite:1.0 alpha:0.12]
                          : [NSColor colorWithWhite:0.0 alpha:0.06];
            }
            [bg setFill];
            [bp fill];

            if (selected && !pressed) {
                [(dark ? [accentBlue colorWithAlphaComponent:0.55]
                       : [accentBlue colorWithAlphaComponent:0.35]) setStroke];
                bp.lineWidth = 1.0;
                [bp stroke];
            }

            NSColor *idxColor = pressed ? [NSColor colorWithWhite:1.0 alpha:0.85]
                              : (selected && !dark ? [accentBlue colorWithAlphaComponent:0.85]
                                 : (dark ? [NSColor colorWithWhite:0.75 alpha:0.80]
                                         : [NSColor colorWithWhite:0.42 alpha:0.85]));
            NSDictionary *idxAttrs = @{
                NSFontAttributeName: [NSFont monospacedDigitSystemFontOfSize:10.5 weight:NSFontWeightMedium],
                NSForegroundColorAttributeName: idxColor,
            };
            NSString *idxStr = [NSString stringWithFormat:@"%lu", (unsigned long)(cb.index + 1)];
            NSSize idxSz = [idxStr sizeWithAttributes:idxAttrs];
            CGFloat idxX = cb.frame.origin.x + 8.0;
            CGFloat idxY = cb.frame.origin.y + (cb.frame.size.height - idxSz.height) * 0.5 + 0.5;
            [idxStr drawAtPoint:NSMakePoint(idxX, idxY) withAttributes:idxAttrs];

            NSColor *fg = pressed ? [NSColor whiteColor]
                        : (selected && !dark ? accentBlue
                           : (dark ? [NSColor colorWithWhite:0.97 alpha:0.98]
                                   : [NSColor colorWithWhite:0.10 alpha:0.98]));
            NSDictionary *wordAttrs = @{
                NSFontAttributeName: [NSFont systemFontOfSize:14.5 weight:(selected ? NSFontWeightSemibold : NSFontWeightMedium)],
                NSForegroundColorAttributeName: fg,
                NSParagraphStyleAttributeName: truncStyle,
            };
            CGFloat wordX = idxX + idxSz.width + 5.0;
            CGFloat availW = std::max<CGFloat>(16.0, NSMaxX(cb.frame) - wordX - 8.0);
            NSSize wordSz = [cb.text sizeWithAttributes:wordAttrs];
            CGFloat wordY = cb.frame.origin.y + (cb.frame.size.height - wordSz.height) * 0.5;
            [cb.text drawInRect:NSMakeRect(wordX, wordY, availW, wordSz.height + 2.0)
                 withAttributes:wordAttrs];
        }

        // Draw ‹ / › page buttons
        auto drawPageBtn = ^(NSRect frame, NSString *glyph, TouchTargetType tt) {
            bool pressed = false;
            for (const auto &kv : _touches) {
                if (kv.second.targetType == tt) {
                    pressed = true;
                    break;
                }
            }
            NSBezierPath *bp = [NSBezierPath bezierPathWithRoundedRect:frame xRadius:8 yRadius:8];
            NSColor *bg = pressed ? accentBlue
                        : (dark ? [NSColor colorWithWhite:1.0 alpha:0.11]
                                : [NSColor colorWithWhite:0.0 alpha:0.06]);
            [bg setFill];
            [bp fill];
            NSColor *fg = pressed ? [NSColor whiteColor]
                        : (dark ? [NSColor colorWithWhite:0.95 alpha:0.95]
                                : [NSColor colorWithWhite:0.15 alpha:0.95]);
            NSDictionary *attrs = @{
                NSFontAttributeName: [NSFont systemFontOfSize:16.0 weight:NSFontWeightSemibold],
                NSForegroundColorAttributeName: fg,
            };
            NSSize sz = [glyph sizeWithAttributes:attrs];
            [glyph drawAtPoint:NSMakePoint(frame.origin.x + (frame.size.width - sz.width) * 0.5,
                                           frame.origin.y + (frame.size.height - sz.height) * 0.5 - 1.0)
                withAttributes:attrs];
        };
        drawPageBtn(_candPrevFrame, @"‹", TouchTargetType::CandidatePagePrev);
        drawPageBtn(_candNextFrame, @"›", TouchTargetType::CandidatePageNext);
    }

    // Toolbar buttons (when candidates are visible, only draw right-aligned language & dismiss pills)
    for (int i = 0; i < (int)_toolbarItems.size(); ++i) {
        const UKToolbarItem &it = _toolbarItems[(size_t)i];
        if (showCandidates && !it.isRightAligned) continue;
        bool pressed = false;
        for (const auto &kv : _touches) {
            if (kv.second.targetType == TouchTargetType::ToolbarButton && kv.second.targetIndex == i) {
                pressed = true;
                break;
            }
        }
        NSBezierPath *bp = [NSBezierPath bezierPathWithRoundedRect:it.frame xRadius:8 yRadius:8];
        NSColor *bg = nil;
        if (pressed) {
            bg = accentBlue;
        } else if (it.isAccent) {
            bg = dark ? [NSColor colorWithSRGBRed:0.15 green:0.35 blue:0.65 alpha:0.75]
                      : [NSColor colorWithSRGBRed:0.86 green:0.93 blue:1.0 alpha:0.95];
        } else {
            bg = dark ? [NSColor colorWithWhite:1.0 alpha:0.11]
                      : [NSColor colorWithWhite:0.0 alpha:0.06];
        }
        [bg setFill];
        [bp fill];

        NSColor *fg = pressed ? [NSColor whiteColor]
                    : (it.isAccent && !dark ? accentBlue
                       : (dark ? [NSColor colorWithWhite:0.95 alpha:0.95] : [NSColor colorWithWhite:0.12 alpha:0.95]));
        NSDictionary *attrs = @{
            NSFontAttributeName: [NSFont systemFontOfSize:12.5 weight:NSFontWeightMedium],
            NSForegroundColorAttributeName: fg,
        };
        NSSize sz = [it.label sizeWithAttributes:attrs];
        [it.label drawAtPoint:NSMakePoint(it.frame.origin.x + (it.frame.size.width - sz.width) * 0.5,
                                          it.frame.origin.y + (it.frame.size.height - sz.height) * 0.5)
               withAttributes:attrs];
    }
}

- (void)drawKey:(const UKLayoutKey &)lk
        pressed:(const ActiveTouch *)pressed
          upper:(bool)upper
           dark:(BOOL)dark
         accent:(NSColor *)accentBlue
          alpha:(CGFloat)alpha {
    const UKKeyDef &def = lk.def;
    NSRect r = lk.frame;

    bool isModActive =
        (def.kind == UKKeyKind::ModifierShift && [self effectiveShift]) ||
        (def.kind == UKKeyKind::ModifierCaps && _capsLock) ||
        (def.kind == UKKeyKind::ModifierCtrl && [self effectiveCtrl]) ||
        (def.kind == UKKeyKind::ModifierOpt && [self effectiveOpt]) ||
        (def.kind == UKKeyKind::ModifierCmd && [self effectiveCmd]) ||
        (def.kind == UKKeyKind::Globe && _fnHeld);

    bool isPressed = (pressed != nullptr);
    bool isFlicked = (pressed != nullptr && pressed->flicked);

    // Keycap drop shadow (subtle iPadOS 1 pt bottom lip)
    NSRect shadowR = NSMakeRect(r.origin.x, r.origin.y + 1.2, r.size.width, r.size.height);
    NSBezierPath *sp = [NSBezierPath bezierPathWithRoundedRect:shadowR xRadius:8.5 yRadius:8.5];
    [(dark ? [NSColor colorWithWhite:0.0 alpha:0.45 * alpha]
           : [NSColor colorWithWhite:0.0 alpha:0.22 * alpha]) setFill];
    [sp fill];

    // Keycap body color
    NSColor *bg = nil;
    if (isFlicked) {
        bg = [accentBlue colorWithAlphaComponent:0.95 * alpha];
    } else if (def.kind == UKKeyKind::Space && _trackpadMode) {
        bg = [accentBlue colorWithAlphaComponent:0.35];
    } else if (isPressed) {
        bg = dark ? [NSColor colorWithWhite:0.55 alpha:0.95 * alpha]
                  : [NSColor colorWithWhite:0.78 alpha:0.98 * alpha];
    } else if (isModActive) {
        bg = [accentBlue colorWithAlphaComponent:0.90 * alpha];
    } else if (def.isAccentKey) {
        bg = [accentBlue colorWithAlphaComponent:(dark ? 0.85 : 0.92) * alpha];
    } else if (def.isDarkKey) {
        bg = dark ? [NSColor colorWithWhite:0.26 alpha:0.92 * alpha]
                  : [NSColor colorWithWhite:0.78 alpha:0.92 * alpha];
    } else {
        bg = dark ? [NSColor colorWithWhite:0.38 alpha:0.92 * alpha]
                  : [NSColor colorWithWhite:1.0 alpha:0.96 * alpha];
    }

    NSBezierPath *kp = [NSBezierPath bezierPathWithRoundedRect:r xRadius:8.5 yRadius:8.5];
    [bg setFill];
    [kp fill];

    // Crisp subtle top inner highlight in dark mode
    if (dark && !isPressed && !isModActive) {
        [[NSColor colorWithWhite:1.0 alpha:0.08 * alpha] setStroke];
        [kp setLineWidth:0.8];
        [kp stroke];
    }

    // Primary text
    NSString *mainText = def.label;
    if (def.isLetter) {
        mainText = upper ? [def.label uppercaseString] : def.label;
    } else if (def.shiftLabel && [self effectiveShift]) {
        mainText = def.shiftLabel;
    }

    NSColor *fg = (isFlicked || isModActive || def.isAccentKey)
        ? [NSColor colorWithWhite:1.0 alpha:alpha]
        : (dark ? [NSColor colorWithWhite:0.97 alpha:alpha] : [NSColor colorWithWhite:0.10 alpha:alpha]);

    CGFloat fontSize = def.isLetter ? 20.0 : (def.kind == UKKeyKind::Space ? 13.5 : (def.isDarkKey ? 16.5 : 18.0));
    NSFont *font = [NSFont systemFontOfSize:fontSize weight:(def.isLetter ? NSFontWeightRegular : NSFontWeightMedium)];
    NSDictionary *attrs = @{ NSFontAttributeName: font, NSForegroundColorAttributeName: fg };
    NSSize sz = [mainText sizeWithAttributes:attrs];

    NSString *secLegend = def.flickLabel;
    if (!secLegend && def.kind == UKKeyKind::Globe && self.globeActsAsFnKey) {
        secLegend = @"fn";
    }

    CGFloat textY = r.origin.y + (r.size.height - sz.height) * 0.5 + (secLegend ? 4.5 : 0.0);
    [mainText drawAtPoint:NSMakePoint(r.origin.x + (r.size.width - sz.width) * 0.5, textY)
           withAttributes:attrs];

    // Secondary Key Flick / fn legend (top-right, subtle gray, turns bright white when flicked or active)
    if (secLegend && !(def.shiftLabel && [self effectiveShift])) {
        NSColor *secColor = (isFlicked || isModActive)
            ? [NSColor whiteColor]
            : (dark ? [NSColor colorWithWhite:0.72 alpha:0.75 * alpha]
                    : [NSColor colorWithWhite:0.42 alpha:0.80 * alpha]);
        NSDictionary *secAttrs = @{
            NSFontAttributeName: [NSFont systemFontOfSize:11.0 weight:NSFontWeightMedium],
            NSForegroundColorAttributeName: secColor,
        };
        NSSize ssz = [secLegend sizeWithAttributes:secAttrs];
        [secLegend drawAtPoint:NSMakePoint(r.origin.x + r.size.width - ssz.width - 7.0,
                                           r.origin.y + 3.0)
                withAttributes:secAttrs];
    }
}

- (void)drawKeyPopupForKey:(const UKLayoutKey &)lk
                     touch:(const ActiveTouch &)t
                     upper:(bool)upper
                      dark:(BOOL)dark
                    accent:(NSColor *)accentBlue {
    const UKKeyDef &def = lk.def;
    NSRect kr = lk.frame;

    CGFloat popW = std::max<CGFloat>(kr.size.width + 14.0, 56.0);
    CGFloat popH = 50.0;
    CGFloat popX = kr.origin.x + (kr.size.width - popW) * 0.5;
    popX = std::max<CGFloat>(6.0, std::min<CGFloat>(popX, self.bounds.size.width - popW - 6.0));
    CGFloat popY = std::max<CGFloat>(2.0, kr.origin.y - popH - 6.0);
    NSRect pr = NSMakeRect(popX, popY, popW, popH);

    // Elevated shadow
    [NSGraphicsContext saveGraphicsState];
    NSShadow *sh = [[NSShadow alloc] init];
    sh.shadowOffset = NSMakeSize(0, -4);
    sh.shadowBlurRadius = 10;
    sh.shadowColor = [NSColor colorWithWhite:0.0 alpha:0.35];
    [sh set];

    NSBezierPath *bp = [NSBezierPath bezierPathWithRoundedRect:pr xRadius:11 yRadius:11];
    NSColor *bg = t.flicked ? accentBlue
                : (dark ? [NSColor colorWithWhite:0.48 alpha:0.98] : [NSColor colorWithWhite:1.0 alpha:0.99]);
    [bg setFill];
    [bp fill];
    [NSGraphicsContext restoreGraphicsState];

    NSString *glyph = nil;
    if (t.flicked && def.flickLabel) {
        glyph = def.flickLabel;
    } else if (def.isLetter) {
        glyph = upper ? [def.label uppercaseString] : def.label;
    } else if (def.shiftLabel && [self effectiveShift]) {
        glyph = def.shiftLabel;
    } else {
        glyph = def.label;
    }

    NSColor *fg = t.flicked ? [NSColor whiteColor] : (dark ? [NSColor whiteColor] : [NSColor blackColor]);
    NSDictionary *attrs = @{
        NSFontAttributeName: [NSFont systemFontOfSize:26.0 weight:NSFontWeightMedium],
        NSForegroundColorAttributeName: fg,
    };
    NSSize sz = [glyph sizeWithAttributes:attrs];
    [glyph drawAtPoint:NSMakePoint(pr.origin.x + (pr.size.width - sz.width) * 0.5,
                                   pr.origin.y + (pr.size.height - sz.height) * 0.5)
        withAttributes:attrs];
}

@end
