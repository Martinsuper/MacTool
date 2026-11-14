# 截图功能移植分析（参考 capcap）

> 调研日期：2026-11-14。结论基于 capcap @ main（MIT，Copyright (c) 2026 realskyrin），
> 本地克隆位于 /tmp/capcap-analysis/capcap 供比对，行号均指该克隆。

## 一、为什么选 capcap

- **MIT 许可**：代码可直接移植，仅需保留版权声明。对比之下 macshot（GPL-3.0）只能参考交互。
- **形态一致**：同为 macOS 14+ 菜单栏常驻应用，纯 Swift、零第三方依赖，模块划分清晰。
- **带测试**：40+ 单测覆盖截图/编辑/历史关键路径。

备选参考：Snapzy（BSD-3，ScreenCaptureKit 封装与录屏管线）、ScrollSnap（MIT，滚动长截图）。
Flameshot / macshot / ksnip（GPL 系）仅作交互对照，不搬代码。

## 二、capcap 模块盘点与移植判定

### 可直接搬（近乎原样）

| 文件 | 行数 | 说明 |
| --- | --- | --- |
| `Capture/ScreenSnapshotProvider.swift` | 387 | SCK 全屏快照层：SCShareableContent actor 缓存 + epoch 失效。零外部依赖，去单例改名即可 |
| `Capture/WindowCaptureSource.swift` | 27 | 单次会话窗口枚举 loader 工厂，随 ScreenCapturer 搬 |
| `Capture/SelectionView.swift` | 1086 | 选区交互全部绘制（挖洞暗化、虚线框、8 手柄、尺寸标签、窗口 hover 高亮），纯 AppKit+CG，零模块依赖。砍掉 `scrollCaptureActive` 分支 |
| `Utilities/MainRunLoopScheduler.swift` / `AsyncDeadline.swift` | 小 | 极小工具类，顺手搬 |
| `ImageUtilities.swift` 中 `cgImagePreservingBacking()` | ~10 | NSImage 扩展，ScreenCapturer/WindowEffects 依赖 |

### 需改造

| 文件 | 行数 | 改造点 |
| --- | --- | --- |
| `Capture/ScreenCapturer.swift` | 355 | 排除窗口参数 `ToastWindow.captureExcludedWindowNumbers` 改为注入；其余可直接搬。SCScreenshotManager 需屏幕录制权限，走 MacTool AppPermissions |
| `Capture/WindowDetector.swift` | 198 | 删除 `displaysWithFocusSensitiveWindows`（依赖 capcap 的 ScreenSnapshotTarget 概念）；复核魔法数（screenSaverWindow 阈值、80% 全屏过滤）。核心算法纯 `CGWindowListCopyWindowInfo`，**不需要辅助功能权限** |
| `Capture/WindowEffects.swift` | 589 | 保留 `roundedCorners`、`withShadow`、`applyingAlphaMask`/`compositedWindowImage`（窗口一点即截需要 alpha 合成）；其余为编辑器后处理，不搬 |
| `Capture/OverlayPanelPool.swift` | 379 | 保留 `OverlayPanel` 类（.screenSaver level、nonactivatingPanel、canJoinAllSpaces）+ lease/recycle；warmup 预热与首帧追踪（CADisplayLink）MVP 可简化为直接 makePanel |
| `Trigger/KeyMonitor.swift` | 197 | 可选。双击 ⌘ 触发的实现（CGEventTap 失败降级 global monitor）。**MacTool 已用 KeyboardShortcuts 库，不需要 capcap 的 HotkeyManager** |

### 摘核心重写

- `Capture/OverlayWindowController.swift`（2235 行）：**MVP 最大的工作量**。
  - 保留：`activate` / `beginOverlaySession` / `presentOverlay` / `tearDown`、坐标转换（`convertToScreenRect`/`convertToCGRect`）、完成流程（选区 → crop → 复制/保存）。预计收敛到 600–800 行。
  - 砍掉：编辑器链路（SuspendedEditDraft、showEditor、escLocalMonitor 键盘分发，约 500–600 行）、历史切换（约 180 行）、OCR/Pin/录制分支、放大镜（MagnifierLensPanelWindow 784 行整砍）、取色器联动、`enterPresetSelection`、PresentationBlocker、CaptureLatencyTrace（空壳）。
- `Capture/WindowCapturePreparation.swift`（83 行）：与 WindowEffects 合成强耦合，仅借鉴其观察者模式。

### 不搬（与截图核心无关）

`Trigger/HotkeyManager.swift`（1488 行，Carbon 注册，KeyboardShortcuts 替代）、HistoryManager、Editor 全链路、OCR/Translation、Upload、Agent/CLI。

## 三、MacTool 侧对接设计

1. **Feature 接入**：`FeatureID` 增加 `.screenshot`；新建 `MacTool/Features/Screenshot/ScreenshotFeature.swift` 实现 `Feature` 协议（boot/start/stop 与既有四功能一致，`App/MacToolAppDelegate.swift` 的 boot 逻辑无需改）。
2. **权限中心**：`Shared/AppPermissions.swift` 增加 `screenRecording` 字段——预检 `CGPreflightScreenCaptureAccess()`，请求用 `CGRequestScreenCaptureAccess()`，`refresh()` 同步刷新；「权限与系统」页加一行。授权前不 prewarm，无权限时静默失败（SCK 抛错 → 返回 nil），提示走权限中心。
3. **快捷键**：`KeyboardShortcuts.Name("screenshot.captureRegion")` 注册，设置页复用启动器同款 Recorder 控件。不搬 capcap 的 Carbon HotkeyManager。
4. **构建**：xcodegen 的 project.yml 已包含整个 Features/ 目录，无新增依赖、无 entitlement 变更（屏幕录制由 TCC 管理，不需要 Info.plist 键）。
5. **剪贴板联动**：截图完成写入 `NSPasteboard` 后，MacTool 剪贴板历史自动捕获——无需额外调用，是整合后的免费卖点。

## 四、MVP 范围

全局快捷键 → 全屏暗化 Overlay → 窗口 hover 磁吸 + 拖拽选区（Retina 原生分辨率、多显示器）→ 复制剪贴板 + 按规则保存。

二期再考虑：标注编辑器、钉图 Pin、滚动长截图（ScrollSnap）、OCR、美化。

## 五、许可合规

MIT 要求保留版权与许可声明。移植的每个文件头加注：

```
// Source: capcap (https://github.com/realskyrin/capcap)
// Copyright (c) 2026 realskyrin — MIT License
```

或集中到 docs/THIRD_PARTY_NOTICES.md 一份清单。
