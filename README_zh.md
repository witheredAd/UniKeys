<p align="center">
  <img src="assets/icon.png" width="112" height="112" alt="UniKeys 图标" />
</p>

<h1 align="center">UniKeys</h1>

<p align="center">
  <strong>专为 UniXNU macOS 平板打造的原生 iPadOS 风格多指屏幕键盘</strong>
</p>

<p align="center">
  <a href="README.md">English</a> ·
  <a href="#核心特性">核心特性</a> ·
  <a href="#编译与安装">编译与安装</a> ·
  <a href="#权限配置">权限配置</a> ·
  <a href="#模块架构">模块架构</a>
</p>

---

苹果从未发布过触控屏 macOS 平板。**[UniXNU](https://github.com/UniXNU)** 将原生 macOS 带到了 ARM 平板上，而 **UniKeys** 补齐了脱离磁吸键盘后的核心交互——一个 100% 纯用户态、原生 AppKit / CoreGraphics 编写的 iPadOS 风格 macOS 屏幕键盘。

### 输入法候选栏（深色模式）

![UniKeys 输入法候选栏](assets/unikeys-candidates-dark.png)

### 深色模式（Dark Mode）

![UniKeys 深色模式](assets/unikeys-dark.png)

### 浅色模式（Light Mode）

![UniKeys 浅色模式](assets/unikeys-light.png)

---

## 核心特性

- **100% 纯用户态应用** — 不依赖任何内核扩展或私有 entitlement，无需关闭 SIP，支持 macOS 14+（包括 UniXNU ARM64 平板以及任意外接 USB-C 触控屏的 Mac）。
- **10 指原生多点触控引擎** — 通过 `IOHIDManager` 直接读取触控屏原始多点上报（同时支持标准 HID Digitizer 触控屏与 UniXNU 紧凑 10 指 Report ID 3 快速路径），配合严格配对的 `CGEventTap` 鼠标事件抑制，实现真多指快速打字、组合键按住触发且不打断中文输入法组字。
- **iPad Pro 5 行布局、下滑符号手势与空格触控板** — 完整数字行、独立方向键、顶部快捷工具栏（`Esc` / 撤销 / 重做 / 剪切 / 复制 / 粘贴 / 全选），支持向下轻滑按键快速输入右上角次级符号，长按空格进入触控板光标模式（配合 `Shift` 滑动选字）。
- **事件驱动实时输入法候选词栏** — 纯用户态通过 `AXObserver` 直接订阅系统输入法 `IMKUICandidateListView` 的 `AXLayoutChanged` / `AXSelectedChildrenChanged` 事件（完美兼容 macOS 26/27 基于 `NSRemoteView` 远程渲染、`AXWindows` 为空的 `SCIM` / `TCIM` 等原生输入法，并保留第三方 IMK 输入法如鼠须管的窗口轮询回退），在键盘顶部自动切换为大尺寸触控候选栏，支持无闪烁更新、直接 `AXPress` 点选上屏、`‹` / `›` 翻页及上屏/取消后自动收起。
- **真物理 `Fn` 键、原生输入法与系统快捷键全兼容** — 完整模拟物理键盘 `FlagsChanged → KeyDown → KeyUp → FlagsChanged` 时序；左下角 `🌐 fn` 键发送真物理 `Fn`（`kVK_Function` + `kCGEventFlagMaskSecondaryFn`），兼容绑定 `Fn` 键的第三方应用（如语音输入/启动器），右上角 `🌐` 按钮独立切换输入法；完整支持中文全角标点与 `Control + 左右` 桌面空间切换。
- **智能自动弹出与收起** — 通过 macOS 辅助功能（`AXObserver`）感知输入框焦点（兼容原生输入框、Safari/Chrome/Electron 网页编辑器、终端），点击空白处自动收起，并支持检测到外置/磁吸物理键盘时自动隐藏。
- **不抢焦点的毛玻璃浮窗** — 基于 Non-activating `NSPanel`，点击键盘永不夺走当前 App 焦点；自动适配系统浅色/深色外观；收起后可化为右下角可拖拽小胶囊随时呼出。

---

## 编译与安装

需要 macOS 14+ 与 Xcode Command Line Tools（`xcode-select --install`）。

```bash
git clone https://github.com/witheredAd/UniKeys.git
cd UniKeys
make
```

编译完成后会在 `build/UniKeys.app` 生成已完成 ad-hoc 签名的应用包：

```bash
# 直接运行
make run

# 或安装到 /Applications/UniKeys.app
make install
```

如需构建 Universal（`arm64` + `x86_64`）通用二进制：

```bash
make ARCHS="arm64 x86_64"
```

---

## 权限配置

首次启动后，请在 **系统设置 → 隐私与安全性**（也可直接点顶部菜单栏 `⌨` 图标直达）中为 **UniKeys** 授权：

1. **辅助功能（Accessibility）** *（必选）* — 用于硬件级按键注入、触控/鼠标防重拦截、点击输入框自动弹出以及实时输入法候选词栏捕获。*（注：本地重新编译会变更 ad-hoc 签名的 CDHash；替换安装新版本后仅开关无法刷新签名记录，需先点 `-` 删除旧条目再点 `+` 重新添加 `UniKeys.app`，或执行 `tccutil reset Accessibility org.unixnu.unikeys` 后重新授权。）*
2. **输入监控（Input Monitoring）** *（触控屏强烈推荐）* — 开启 10 指原生 HID 多点触控引擎；未授权时自动降级为单点模式。

---

## 模块架构

| 文件 | 职责 |
| :--- | :--- |
| `src/KeyLayout.h/.mm` | iPad Pro 5 行键位模型、下滑符号映射与顶部快捷栏布局计算 |
| `src/KeyboardView.h/.mm` | 自定义翻转坐标系 `NSView` 绘制、多指状态机、下滑手势、按键气泡与修饰键锁定 |
| `src/KeyInjector.h/.mm` | 串行硬件级 `CGEvent` 注入、修饰键掩码补全、输入法切换与状态监听 |
| `src/TouchHidEngine.h/.mm` | 双路径 `IOHIDManager` 10 指触控引擎（通用 HID Digitizer + UniXNU Report ID 3 快速路径）与配对 `CGEventTap` 抑制 |
| `src/FocusMonitor.h/.mm` | `AXObserver` 焦点监听与外置 USB/蓝牙/UniXNU 磁吸物理键盘检测 |
| `src/CandidateMonitor.h/.mm` | 基于 `AXObserver` 的原生 IMK 远程候选面板事件捕获 + 第三方输入法 `AXWindows` 轮询回退、直接 `AXPress` 选词（含数字键回退）、翻页与按内容代数防抖收起 |
| `src/main.mm` | Non-activating HUD 毛玻璃浮窗、滑入/滑出动画、可拖拽悬浮呼出胶囊与菜单栏管理 |

---

## 开源协议

[MIT](LICENSE)
