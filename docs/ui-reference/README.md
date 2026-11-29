# MacTool UI 参考图

这些 PNG 采集自实际运行的 MacTool，而非设计稿。当前基准为 2026-11-29 经典截图恢复合并入 `main` 后的提交 `1f9bfb403233fea820dd1e5be9a450019da54e1a`（[PR #12](https://github.com/Martinsuper/MacTool/pull/12)）；macOS 27.2.1、Xcode 27.2、Retina 2×、浅色外观。语言、权限、设置、窗口大小和系统版本会影响界面；图中开关、权限提示及 F1 快捷键是本次环境的状态，不代表默认配置。

| 文件 | 画面 |
| --- | --- |
| `01-overview.png` | 设置概览 |
| `02-clipboard-recent.png`、`03-clipboard-history.png` | 最近剪贴板与完整历史（测试内存库为空） |
| `04-mouse-scroll.png`、`05-launcher.png`、`06-menu-bar.png` | 鼠标滚动、启动器、菜单栏设置 |
| `07-screenshot-settings.png` | 截图设置的当前可见区域；下方需滚动 |
| `08-screenshot-editor.png` | 截图编辑器；纯色画布是 UI 测试生成的图片 |
| `09-screenshot-ocr.png` | OCR 结果面板；文字由测试直接提供，并非识别结果 |

相对旧基准 `81b28e7` 的刷新范围：`01`–`06` 沿用原图——`81b28e7..1f9bfb4` 的 82 个产品源码改动全部位于 `MacTool/Features/Screenshot/`，非截图界面源码未变。`07`–`09` 在合并后的 `main` 上重新采集：编辑器工具栏的文字工具显示为“格式”并新增“裁剪”，OCR 结果页改为经典遮罩面板（右侧竖向工具条与底部标注工具条），不再是旧的浅色结果卡片。

编辑器底部“测试上传”“测试上传历史”只在 UI 测试模式出现，不属于普通使用界面。截图选择遮罩、长截图、钉图、上传进度及真实识别流程未在本次图集中展示；这些图不证明对应功能端到端可用。采集时屏幕录制未授权，故没有声称展示真实屏幕选择过程。

## 更新方式

1. 在隔离的、可交互的 macOS 桌面上检出待记录的目标提交，记录 `git rev-parse HEAD`、系统与 Xcode 版本；确保没有其他 MacTool 实例。安装 XcodeGen 并完成 Xcode UI 自动化授权。
2. `xcodegen generate --spec project.yml`。项目的 `MacToolUITests/MacToolUITests.swift` 中 `testSettingsVisualAudit` 和 `testMenuBarPanelVisualAudit` 已保存窗口截图。为采集编辑器与 OCR，在**临时源码副本**中分别在 `testScreenshotEditorOpensWithAnImage` 的 `screenshot-editor-copy` 断言后加 `capture("screenshot-editor", app: app)`，在 `testOCRResultToolsEndToEnd` 中 OCR 结果出现的断言后加 `capture("screenshot-ocr", app: app)`；不要把这两处临时插入当作产品代码提交。
3. 对临时副本运行以下命令（结果路径必须不存在）：

   ```sh
   xcodebuild -project MacTool.xcodeproj -scheme MacTool -configuration Debug \
     -destination 'platform=macOS,arch=arm64' -parallel-testing-enabled NO \
     -only-testing:MacToolUITests/MacToolUITests/testSettingsVisualAudit \
     -only-testing:MacToolUITests/MacToolUITests/testMenuBarPanelVisualAudit \
     -only-testing:MacToolUITests/MacToolUITests/testScreenshotEditorOpensWithAnImage \
     -only-testing:MacToolUITests/MacToolUITests/testOCRResultToolsEndToEnd \
     -resultBundlePath /tmp/mactool-ui.xcresult test
   xcrun xcresulttool export attachments --path /tmp/mactool-ui.xcresult --output-path /tmp/mactool-ui-attachments
   ```

4. 依据导出目录 `manifest.json` 的 `suggestedHumanReadableName` 选择对应 PNG。设置页是窗口截图；其他测试的 `app.screenshot()` 可能包含整个桌面。**不要发布原始全屏图**：按同次附件的 accessibility 文本中目标窗口 `{{x,y},{width,height}}` 坐标和显示器缩放倍数裁切。随附 `crop-window.swift` 可用于本次 2× 桌面：`swift crop-window.swift 输入.png 输出.png x y width height`；它将窗口外的圆角设为透明。不同缩放或窗口形状时请调整并核对。逐张检查边缘、背景、个人数据和实际界面后再替换图片，更新本说明的基准及限制。

## 本次验证

- 核心测试：`xcodebuild ... -only-testing:MacToolCoreTests test` 执行 120 条，0 失败。
- UI 测试：上述 4 项在合并后 `main` 上运行，设置审计、菜单栏审计、截图编辑器通过；OCR 端到端在同批出现一次 `Lost connection to the application` 的瞬时中断，单独复跑通过（11.4 秒，0 失败）。OCR 截图在中断前已写入附件。
- SwiftLint / SwiftFormat 未在本地安装，本轮未重跑；该门禁由 PR #12 处理。
