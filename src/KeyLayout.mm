#import "KeyLayout.h"
#include <algorithm>
#include <cmath>

static UKKeyDef MakeLetter(uint16_t vk, NSString *lower, NSString *flickLbl, uint16_t flickVk, bool flickShift) {
    UKKeyDef k;
    k.kind = UKKeyKind::Regular;
    k.keyCode = vk;
    k.label = lower;
    k.shiftLabel = [lower uppercaseString];
    k.flickLabel = flickLbl;
    k.flickKeyCode = flickVk;
    k.flickNeedsShift = flickShift;
    k.weight = 1.0;
    k.isLetter = true;
    return k;
}

static UKKeyDef MakeDual(uint16_t vk, NSString *primary, NSString *shifted, CGFloat weight = 1.0) {
    UKKeyDef k;
    k.kind = UKKeyKind::Regular;
    k.keyCode = vk;
    k.label = primary;
    k.shiftLabel = shifted;
    k.flickLabel = shifted;
    k.flickKeyCode = vk;
    k.flickNeedsShift = true;
    k.weight = weight;
    return k;
}

static UKKeyDef MakeSpecial(UKKeyKind kind, uint16_t vk, NSString *label, CGFloat weight,
                            bool dark = true, bool accent = false) {
    UKKeyDef k;
    k.kind = kind;
    k.keyCode = vk;
    k.label = label;
    k.weight = weight;
    k.isDarkKey = dark;
    k.isAccentKey = accent;
    return k;
}

std::vector<std::vector<UKKeyDef>> UKBuildIPadPro5RowLayout() {
    std::vector<std::vector<UKKeyDef>> rows;

    // Row 0: Number row (14 keys, total weight = 14.8)
    rows.push_back({
        MakeDual(kVK_ANSI_Grave, @"`", @"~", 1.0),
        MakeDual(kVK_ANSI_1, @"1", @"!", 1.0),
        MakeDual(kVK_ANSI_2, @"2", @"@", 1.0),
        MakeDual(kVK_ANSI_3, @"3", @"#", 1.0),
        MakeDual(kVK_ANSI_4, @"4", @"$", 1.0),
        MakeDual(kVK_ANSI_5, @"5", @"%", 1.0),
        MakeDual(kVK_ANSI_6, @"6", @"^", 1.0),
        MakeDual(kVK_ANSI_7, @"7", @"&", 1.0),
        MakeDual(kVK_ANSI_8, @"8", @"*", 1.0),
        MakeDual(kVK_ANSI_9, @"9", @"(", 1.0),
        MakeDual(kVK_ANSI_0, @"0", @")", 1.0),
        MakeDual(kVK_ANSI_Minus, @"-", @"_", 1.0),
        MakeDual(kVK_ANSI_Equal, @"=", @"+", 1.0),
        MakeSpecial(UKKeyKind::Backspace, kVK_Delete, @"⌫", 1.8, true, false),
    });

    // Row 1: QWERTY row (14 keys, total weight = 14.8)
    rows.push_back({
        MakeSpecial(UKKeyKind::Tab, kVK_Tab, @"⇥", 1.45, true, false),
        MakeLetter(kVK_ANSI_Q, @"q", @"1", kVK_ANSI_1, false),
        MakeLetter(kVK_ANSI_W, @"w", @"2", kVK_ANSI_2, false),
        MakeLetter(kVK_ANSI_E, @"e", @"3", kVK_ANSI_3, false),
        MakeLetter(kVK_ANSI_R, @"r", @"4", kVK_ANSI_4, false),
        MakeLetter(kVK_ANSI_T, @"t", @"5", kVK_ANSI_5, false),
        MakeLetter(kVK_ANSI_Y, @"y", @"6", kVK_ANSI_6, false),
        MakeLetter(kVK_ANSI_U, @"u", @"7", kVK_ANSI_7, false),
        MakeLetter(kVK_ANSI_I, @"i", @"8", kVK_ANSI_8, false),
        MakeLetter(kVK_ANSI_O, @"o", @"9", kVK_ANSI_9, false),
        MakeLetter(kVK_ANSI_P, @"p", @"0", kVK_ANSI_0, false),
        MakeDual(kVK_ANSI_LeftBracket, @"[", @"{", 1.0),
        MakeDual(kVK_ANSI_RightBracket, @"]", @"}", 1.0),
        MakeDual(kVK_ANSI_Backslash, @"\\", @"|", 1.35),
    });

    // Row 2: ASDF row (13 keys, total weight = 14.8)
    rows.push_back({
        MakeSpecial(UKKeyKind::ModifierCaps, kVK_CapsLock, @"⇪", 1.75, true, false),
        MakeLetter(kVK_ANSI_A, @"a", @"@", kVK_ANSI_2, true),
        MakeLetter(kVK_ANSI_S, @"s", @"#", kVK_ANSI_3, true),
        MakeLetter(kVK_ANSI_D, @"d", @"$", kVK_ANSI_4, true),
        MakeLetter(kVK_ANSI_F, @"f", @"&", kVK_ANSI_7, true),
        MakeLetter(kVK_ANSI_G, @"g", @"*", kVK_ANSI_8, true),
        MakeLetter(kVK_ANSI_H, @"h", @"(", kVK_ANSI_9, true),
        MakeLetter(kVK_ANSI_J, @"j", @")", kVK_ANSI_0, true),
        MakeLetter(kVK_ANSI_K, @"k", @"'", kVK_ANSI_Quote, false),
        MakeLetter(kVK_ANSI_L, @"l", @"\"", kVK_ANSI_Quote, true),
        MakeDual(kVK_ANSI_Semicolon, @";", @":", 1.0),
        MakeDual(kVK_ANSI_Quote, @"'", @"\"", 1.0),
        MakeSpecial(UKKeyKind::Return, kVK_Return, @"⏎", 2.05, true, true),
    });

    // Row 3: ZXCV row + Up arrow (13 keys, total weight = 14.8)
    rows.push_back({
        MakeSpecial(UKKeyKind::ModifierShift, kVK_Shift, @"⇧", 2.25, true, false),
        MakeLetter(kVK_ANSI_Z, @"z", @"%", kVK_ANSI_5, true),
        MakeLetter(kVK_ANSI_X, @"x", @"-", kVK_ANSI_Minus, false),
        MakeLetter(kVK_ANSI_C, @"c", @"+", kVK_ANSI_Equal, true),
        MakeLetter(kVK_ANSI_V, @"v", @"=", kVK_ANSI_Equal, false),
        MakeLetter(kVK_ANSI_B, @"b", @"/", kVK_ANSI_Slash, false),
        MakeLetter(kVK_ANSI_N, @"n", @";", kVK_ANSI_Semicolon, false),
        MakeLetter(kVK_ANSI_M, @"m", @":", kVK_ANSI_Semicolon, true),
        MakeDual(kVK_ANSI_Comma, @",", @"<", 1.0),
        MakeDual(kVK_ANSI_Period, @".", @">", 1.0),
        MakeDual(kVK_ANSI_Slash, @"/", @"?", 1.0),
        MakeSpecial(UKKeyKind::ArrowUp, kVK_UpArrow, @"↑", 1.0, true, false),
        MakeSpecial(UKKeyKind::ModifierShift, kVK_RightShift, @"⇧", 1.55, true, false),
    });

    // Row 4: Bottom row (Modifiers + Globe + Space + Cmd + Arrows, total weight = 14.8)
    rows.push_back({
        MakeSpecial(UKKeyKind::ModifierCtrl, kVK_Control, @"⌃", 1.15, true, false),
        MakeSpecial(UKKeyKind::ModifierOpt, kVK_Option, @"⌥", 1.15, true, false),
        MakeSpecial(UKKeyKind::ModifierCmd, kVK_Command, @"⌘", 1.35, true, false),
        MakeSpecial(UKKeyKind::Globe, 0, @"🌐", 1.10, true, false),
        MakeSpecial(UKKeyKind::Space, kVK_Space, @"空格", 5.85, false, false),
        MakeSpecial(UKKeyKind::ModifierCmd, kVK_RightCommand, @"⌘", 1.20, true, false),
        MakeSpecial(UKKeyKind::ArrowLeft, kVK_LeftArrow, @"←", 1.0, true, false),
        MakeSpecial(UKKeyKind::ArrowDown, kVK_DownArrow, @"↓", 1.0, true, false),
        MakeSpecial(UKKeyKind::ArrowRight, kVK_RightArrow, @"→", 1.0, true, false),
    });

    return rows;
}

std::vector<UKLayoutKey> UKComputeKeyFrames(const std::vector<std::vector<UKKeyDef>> &rows,
                                            NSRect keyboardRect) {
    std::vector<UKLayoutKey> out;
    if (rows.empty()) return out;

    const CGFloat padX = 12.0;
    const CGFloat padTop = 6.0;
    const CGFloat padBottom = 10.0;
    const CGFloat gapX = 6.5;
    const CGFloat gapY = 7.0;

    const int nRows = (int)rows.size();
    const CGFloat availH = keyboardRect.size.height - padTop - padBottom - gapY * (nRows - 1);
    const CGFloat rowH = std::max<CGFloat>(36.0, std::floor(availH / nRows));
    const CGFloat availW = keyboardRect.size.width - padX * 2.0;

    for (int r = 0; r < nRows; ++r) {
        const auto &row = rows[r];
        const int nCols = (int)row.size();
        CGFloat totalWeight = 0.0;
        for (const auto &k : row) totalWeight += k.weight;
        const CGFloat usableW = availW - gapX * (nCols - 1);
        CGFloat x = keyboardRect.origin.x + padX;
        const CGFloat y = keyboardRect.origin.y + padTop + r * (rowH + gapY);

        for (int c = 0; c < nCols; ++c) {
            CGFloat w = (c == nCols - 1)
                ? (keyboardRect.origin.x + keyboardRect.size.width - padX - x)
                : std::round(usableW * (row[c].weight / totalWeight));
            UKLayoutKey lk;
            lk.def = row[c];
            lk.frame = NSMakeRect(x, y, std::max<CGFloat>(24.0, w), rowH);
            lk.row = r;
            lk.col = c;
            out.push_back(lk);
            x += w + gapX;
        }
    }
    return out;
}

std::vector<UKToolbarItem> UKComputeToolbarItems(NSRect toolbarRect, NSString *inputSourceLabel) {
    std::vector<UKToolbarItem> items;
    const CGFloat padX = 14.0;
    const CGFloat btnH = 28.0;
    const CGFloat y = toolbarRect.origin.y + std::floor((toolbarRect.size.height - btnH) * 0.5);
    const CGFloat gap = 6.0;

    struct Spec { UKKeyKind kind; NSString *label; CGFloat w; bool accent; };
    const Spec leftSpecs[] = {
        { UKKeyKind::Escape, @"Esc", 46.0, false },
        { UKKeyKind::ShortcutUndo, @"↶ 撤销", 64.0, false },
        { UKKeyKind::ShortcutRedo, @"↷ 重做", 64.0, false },
        { UKKeyKind::ShortcutCut, @"剪切", 48.0, false },
        { UKKeyKind::ShortcutCopy, @"复制", 48.0, false },
        { UKKeyKind::ShortcutPaste, @"粘贴", 48.0, false },
        { UKKeyKind::ShortcutSelectAll, @"全选", 48.0, false },
    };

    CGFloat lx = toolbarRect.origin.x + padX;
    for (const auto &s : leftSpecs) {
        UKToolbarItem it;
        it.kind = s.kind;
        it.label = s.label;
        it.frame = NSMakeRect(lx, y, s.w, btnH);
        items.push_back(it);
        lx += s.w + gap;
    }

    NSString *langText = inputSourceLabel.length > 0
        ? [NSString stringWithFormat:@"🌐 %@", inputSourceLabel]
        : @"🌐 中/英";
    const Spec rightSpecs[] = {
        { UKKeyKind::Dismiss, @"⌨↓", 50.0, false },
        { UKKeyKind::Globe, langText, 92.0, true },
    };

    CGFloat rx = toolbarRect.origin.x + toolbarRect.size.width - padX;
    for (const auto &s : rightSpecs) {
        rx -= s.w;
        UKToolbarItem it;
        it.kind = s.kind;
        it.label = s.label;
        it.frame = NSMakeRect(rx, y, s.w, btnH);
        it.isRightAligned = true;
        it.isAccent = s.accent;
        items.push_back(it);
        rx -= gap;
    }

    return items;
}
