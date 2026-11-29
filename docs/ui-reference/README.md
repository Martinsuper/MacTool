# MacTool UI 参考图

这些 PNG 采集自实际运行的 MacTool，而非设计稿。当前基准为 2026-11-29 合并后的远端 `main` `1f9bfb403233fea820dd1e5be9a450019da54e1a`：`01`–`09` 采集于合并前的 `81b28e74969d4476d3f4c38d0b0b7cd9508cbe7d`，对应界面未随经典截图整合改动，因此继续沿用；`10` 采集于上述合并后基准。环境为 macOS 27.2.1、Xcode 27.2、Retina 2×、浅色外观。语言、权限、设置、窗口大小和系统版本会影响界面；图中开关、权限提示及 F1 快捷键是本次环境的状态，不代表默认配置。

| 文件 | 画面 |
| --- | --- |
| `01-overview.png` | 设置概览 |
| `02-clipboard-recent.png`、`03-clipboard-history.png` | 最近剪贴板与完整历史（测试内存库为空） |
| `04-mouse-scroll.png`、`05-launcher.png`、`06-menu-bar.png` | 鼠标滚动、启动器、菜单栏设置 |
| `07-screenshot-settings.png` | 截图设置的当前可见区域；下方需滚动 |
| `08-screenshot-editor.png` | 截图编辑器；纯色画布是 UI 测试生成的图片 |
| `09-screenshot-ocr.png` | OCR 结果面板；文字由测试直接提供，并非识别结果 |
| `10-classic-editor.png` | 经典截图编辑器：底部标注工具栏、右侧操作栏、画布与选区控点、尺寸标签；画布为测试预置的 320×200 纯色图 |

编辑器底部“测试上传”“测试上传历史”只在 UI 测试模式出现，不属于普通使用界面。截图选择遮罩、长截图、钉图、上传进度及真实识别流程未在本次图集中展示；这些图不证明对应功能端到端可用。采集时屏幕录制未授权，故没有声称展示真实屏幕选择过程。

`10-classic-editor.png` 是同一次真实运行中各元素截图的合成图，而不是单一窗口截图：经典编辑器是无边框透明浮层，直接全屏截图会带入桌面、Finder 窗口与隐私内容。采集时在临时源码副本中加入启动参数 `--ui-test-open-classic-editor`，以预置纯色图打开编辑器，并为画布、标注工具栏、右侧操作栏和选区叠加层临时添加可访问性标识后逐个截取元素，再按同一次运行的坐标合成。合成图展示了真实控件外观，但不代表真实截屏选区、长截图、钉图、上传或 OCR 流程；临时钩子没有提交。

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

5. 经典编辑器 `10` 另走一条临时采集路径：在临时源码副本中给 `MacToolAppDelegate` 增加 `--ui-test-open-classic-editor` 启动参数，以 `OverlayWindowController(presetImage:)` 打开编辑器；在 `EditWindowController` 中为选区叠加层、标注工具栏和侧边工具栏临时设置可访问性标识；新增 `testClassicEditorVisual`，逐个保存元素截图。用上一步的导出命令导出附件后，按同次运行的坐标把画布、尺寸标签、底部工具栏和侧边栏合成到与本次 dim 遮罩一致的灰色底上。合成脚本与钩子都是临时的，不应提交；若要更新此图，请重新采集全部元素，不要复用旧附件拼接。

`01`–`09` 对应的 4 项 UI 测试在采集运行中全部通过（0 失败）；`10` 在单独的 `testClassicEditorVisual` 运行中通过。合并后同批运行里 `testSettingsVisualAudit` 与 `testMenuBarPanelVisualAudit` 曾因桌面环境被打断而失败，对应的两张图来自此前通过的同界面采集，并未因经典截图整合发生界面变化。这些测试只验证所列界面及行为，不等于完整功能验收。
