# MacTool UI 参考图

这些 PNG 采集自实际运行的 MacTool，而非设计稿。基准为 2026-11-29 执行时远端 `main` 的 `81b28e74969d4476d3f4c38d0b0b7cd9508cbe7d`；macOS 27.2.1、Xcode 27.2、Retina 2×、浅色外观。语言、权限、设置、窗口大小和系统版本会影响界面；图中开关、权限提示及 F1 快捷键是本次环境的状态，不代表默认配置。

| 文件 | 画面 |
| --- | --- |
| `01-overview.png` | 设置概览 |
| `02-clipboard-recent.png`、`03-clipboard-history.png` | 最近剪贴板与完整历史（测试内存库为空） |
| `04-mouse-scroll.png`、`05-launcher.png`、`06-menu-bar.png` | 鼠标滚动、启动器、菜单栏设置 |
| `07-screenshot-settings.png` | 截图设置的当前可见区域；下方需滚动 |
| `08-screenshot-editor.png` | 截图编辑器；纯色画布是 UI 测试生成的图片 |
| `09-screenshot-ocr.png` | OCR 结果面板；文字由测试直接提供，并非识别结果 |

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

本次构建成功，以上 4 项 UI 测试均通过（0 失败）。这只验证所列测试覆盖的界面及行为，不等于完整功能验收。
