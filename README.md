<p align="center">
  <img src="assets/icon.png" width="112" height="112" alt="UniKeys Icon" />
</p>

<h1 align="center">UniKeys</h1>

<p align="center">
  <strong>Native iPadOS-style Multi-Touch On-Screen Keyboard for UniXNU macOS Tablets</strong>
</p>

<p align="center">
  <a href="README_zh.md">简体中文</a> ·
  <a href="#features">Features</a> ·
  <a href="#build--install">Build & Install</a> ·
  <a href="#permissions">Permissions</a> ·
  <a href="#architecture">Architecture</a>
</p>

---

Apple has never shipped a touchscreen macOS tablet — **[UniXNU](https://github.com/UniXNU)** brings real macOS onto ARM tablets, and **UniKeys** fills the missing piece: a 100% user-space, native AppKit/CoreGraphics touch keyboard built to feel like iPadOS on macOS.

### Dark Mode (IME Candidate Bar)

![UniKeys IME Candidate Bar](assets/unikeys-candidates-dark.png)

### Dark Mode

![UniKeys Dark Mode](assets/unikeys-dark.png)

### Light Mode

![UniKeys Light Mode](assets/unikeys-light.png)

---

## Features

- **100% Pure User-Space macOS App** — Zero kernel extensions, zero private entitlements, no SIP changes required. Runs on macOS 14+ (Apple Silicon / UniXNU ARM64 tablets and any Mac with a USB-C touchscreen).
- **10-Finger Multi-Touch HID Engine** — Reads raw `IOHIDManager` TouchScreen input directly (supports both standard HID Digitizer touchscreens and UniXNU's compact 10-finger Report ID 3 fast path) with paired `CGEventTap` mouse suppression so simultaneous multi-finger typing and chorded modifiers (`Shift`/`Cmd`/`Ctrl`/`Opt` + key) work reliably without breaking active IME composition.
- **iPad Pro 5-Row Layout, Flick Symbols & Spacebar Trackpad** — Full number row, arrow cluster, top shortcut bar (`Esc`, `Undo`, `Redo`, `Cut`, `Copy`, `Paste`, `Select All`), iPadOS-style downward flick on keys for secondary symbols, and press-and-hold Spacebar trackpad mode (slide to move cursor, hold `Shift` to select text).
- **Event-Driven Live IME Candidate Bar** — Captures active macOS Input Method candidates (`SCIM`, `TCIM`, `Kotoeri`, plus third-party IMK IMEs like Squirrel/Rime) in pure user space via `AXObserver` (`AXLayoutChanged` / `AXSelectedChildrenChanged` directly on `IMKUICandidateListView`, working seamlessly even with macOS 26/27 `NSRemoteView` remote candidate panels where `AXWindows` is empty) with direct `kAXPressAction` commit, `‹` / `›` paging, flicker-free updates, and automatic dismissal after commit/cancel.
- **Full macOS IME, Real `Fn` Key & System Shortcut Parity** — Hardware-faithful `FlagsChanged → KeyDown → KeyUp → FlagsChanged` event injection, real physical `Fn` (`kVK_Function` + `kCGEventFlagMaskSecondaryFn`) key on the bottom-left `🌐 fn` key (compatible with Fn-bound dictation/launcher apps; input-source switching remains on the top-right `🌐` pill), plus `Control + Left/Right` Spaces switching.
- **Smart Auto-Show / Auto-Hide** — Watches macOS Accessibility (`AXObserver`) focus changes to pop up automatically when tapping editable text fields (including Safari/Chrome/Electron `contenteditable` and Terminal) and dismiss cleanly when tapping outside or attaching a physical/magnetic keyboard.
- **Non-Activating HUD Glass UI** — Floating `NSPanel` never steals window focus from the active app; adapts automatically to macOS Light and Dark Mode; collapses into a subtle draggable trigger pill.

---

## Build & Install

Requires macOS 14+ and Xcode Command Line Tools (`xcode-select --install`).

```bash
git clone https://github.com/witheredAd/UniKeys.git
cd UniKeys
make
```

This builds and ad-hoc signs `build/UniKeys.app`.

```bash
# Run directly
make run

# Or install to /Applications/UniKeys.app
make install
```

To build a universal (`arm64` + `x86_64`) binary:

```bash
make ARCHS="arm64 x86_64"
```

### CLI Options

```bash
# Force Dark or Light appearance
./build/UniKeys.app/Contents/MacOS/UniKeys --appearance dark
./build/UniKeys.app/Contents/MacOS/UniKeys --appearance light
```

---

## Permissions

On first launch, grant UniKeys permissions in **System Settings → Privacy & Security** (also accessible from the UniKeys menu bar icon `⌨`):

1. **Accessibility** *(Required)* — Needed for `CGEventPost` key injection, `CGEventTap` touch-mouse de-duplication, automatic show/hide on text field focus, and live IME candidate bar capture. *(Note: rebuilding from source changes the ad-hoc signature CDHash, so after replacing `UniKeys.app` with a fresh local build, remove the old entry with `-` and re-add `UniKeys.app` with `+` — or run `tccutil reset Accessibility org.unixnu.unikeys` — rather than only toggling the switch.)*
2. **Input Monitoring** *(Recommended for touchscreens)* — Enables the direct 10-finger `IOHIDManager` TouchScreen engine. Without it, UniKeys gracefully falls back to single-point mouse/tap input.

---

## Architecture

| File | Responsibility |
| :--- | :--- |
| `src/KeyLayout.h/.mm` | 5-row iPad Pro key geometry, flick legends, and top shortcut bar layout |
| `src/KeyboardView.h/.mm` | Custom flipped `NSView` renderer, multi-touch state machine, flick gesture detection, key popups, and sticky/held modifiers |
| `src/KeyInjector.h/.mm` | Serialized `CGEvent` hardware-faithful key & modifier injection, `SkyLight` character translation, and `TISSelectInputSource` cycling |
| `src/TouchHidEngine.h/.mm` | Dual-path `IOHIDManager` 10-finger TouchScreen engine (generic HID Digitizer + UniXNU fast Report ID 3) and paired `CGEventTap` mouse suppressor |
| `src/FocusMonitor.h/.mm` | `AXObserver` editable-control focus detector + external USB/Bluetooth/UniXNU magnetic keyboard detection |
| `src/CandidateMonitor.h/.mm` | Event-driven `AXObserver` capture for macOS IMK remote candidate panels (`SCIM`/`TCIM`/etc.) + `AXWindows` polling fallback for 3rd-party IMEs, direct `kAXPressAction` commit (with digit fallback), paging, and content-generation commit debouncing |
| `src/main.mm` | Non-activating HUD `NSPanel`, smooth slide animations, draggable trigger pill, and menu bar controls |

---

## License

[MIT](LICENSE)
