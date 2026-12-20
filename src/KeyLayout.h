#pragma once
#import <Cocoa/Cocoa.h>
#import <Carbon/Carbon.h>
#include <vector>

enum class UKKeyKind : uint8_t {
    Regular = 0,
    ModifierShift,
    ModifierCaps,
    ModifierCtrl,
    ModifierOpt,
    ModifierCmd,
    Space,
    Backspace,
    Return,
    Tab,
    Escape,
    Globe,
    Dismiss,
    ArrowLeft,
    ArrowRight,
    ArrowUp,
    ArrowDown,
    ShortcutUndo,
    ShortcutRedo,
    ShortcutCut,
    ShortcutCopy,
    ShortcutPaste,
    ShortcutSelectAll,
};

struct UKKeyDef {
    UKKeyKind kind = UKKeyKind::Regular;
    uint16_t keyCode = 0;        // macOS virtual keyCode (kVK_*)
    NSString *label = @"";       // Primary label
    NSString *shiftLabel = nil;  // Label when Shift is active (nil -> same or uppercase)
    NSString *flickLabel = nil;  // Secondary legend drawn top-right; emitted on downward flick
    uint16_t flickKeyCode = 0;   // Virtual keyCode for flick symbol
    bool flickNeedsShift = false;
    CGFloat weight = 1.0;        // Relative width within its row
    bool isDarkKey = false;      // Function/modifier darker keycap style
    bool isAccentKey = false;    // Accent highlight (e.g. Return)
    bool isLetter = false;       // Changes case with Shift/Caps
};

struct UKLayoutKey {
    UKKeyDef def;
    NSRect frame; // In KeyboardView coordinates (flipped: origin top-left)
    int row = 0;
    int col = 0;
};

struct UKToolbarItem {
    UKKeyKind kind;
    NSString *label;
    NSString *subtitle;
    NSRect frame;
    bool isRightAligned = false;
    bool isAccent = false;
};

// Build the iPad Pro 5-row keyboard model (5 rows of keys)
std::vector<std::vector<UKKeyDef>> UKBuildIPadPro5RowLayout();
// Compute pixel-aligned rects for all keys inside keyboardRect (top-left origin)
std::vector<UKLayoutKey> UKComputeKeyFrames(const std::vector<std::vector<UKKeyDef>> &rows,
                                            NSRect keyboardRect);
// Compute top shortcut toolbar items inside toolbarRect (top-left origin)
std::vector<UKToolbarItem> UKComputeToolbarItems(NSRect toolbarRect, NSString *inputSourceLabel);
