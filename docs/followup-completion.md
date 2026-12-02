# MacTool 后续任务收尾（2026-12-02）

基线：`origin/main` @ `5a98c4f`。工作分支：`codex/complete-followups`。
目标版本：`1.1.0-beta.2`（build 8）；旧版本标签不移动。

## 实现

| 项目 | 当前行为 |
| --- | --- |
| 快捷短语 | 首尾空白归一化、忽略大小写的完整匹配；所有候选按顺序显示在历史前面，支持方向键、回车、双击与复制/粘贴菜单。新增和编辑时拒绝空触发词、空候选及重复触发词；失败保留草稿。 |
| Finder 批量钉图 | 快捷键和功能菜单共用后台串行管线。持续显示已处理/总数，可取消；取消保留已打开的窗口，迟到解码结果丢弃，不继续下一张；停用截图功能会静默取消。 |
| 大图显示 | 后台生成有内存预算的预览（编辑器通常 1024px，Finder 最大 2048px）。画布与钉图按设备尺寸选用预览，放大超过预览时回用原图；导出始终使用原始位深、色彩与分辨率。撤销与变换共享预算，不重复计数。 |
| 启动 | ImageIO/ColorSync 预热不再在主线程同步 join，后台解码器异步等待预热完成。 |
| 应用重新激活 | 已打开的剪贴板面板优先恢复焦点，避免系统激活请求意外打开设置并中断键盘复制。 |
| 文件选择器 | 工具菜单关闭后，焦点留给已打开的文件选择 sheet；截图事件监听不再截获 sheet 中的文件名、回车、Esc 和右键。 |
| 发布 | 按项目负责人选择，默认免证书 `ad-hoc` 路径；无需签名/公证 secrets。DMG/ZIP/校验清单带 `ad-hoc` 标记，附首次打开说明。Developer ID 作为可选路径保留。 |
| 发布预检 | 修复 Bash 中变量名紧接中文标点的 `unbound variable` 问题及本机 `lipo -verify_arch` 无法识别输入的问题（改为检查 `lipo -archs` 的完整架构列表）；证书路径在构建前汇总缺少的 secret 名称，不输出值。 |

## 验证

- Debug 核心测试：168 项，0 失败；其中 10 张真实大图逐张开窗及可见 toast 测试通过。
- SwiftLint 0.65.1：0 违规；SwiftFormat 0.64.7：172 文件，0 文件需格式化。
- 版本回归：9/9 通过；脚本 Bash 语法、工作流 YAML 和互斥签名参数校验通过。
- arm64 / x86_64 通用 Release 构建通过，启用 Hardened Runtime，`Signature=adhoc`。
- Release 性能按本轮 beta 门槛通过：首帧 50.62ms，后续最大 6.68ms，原子提交最大 0.15ms；离屏位图绘制最大 13.04ms。
- DMG 镜像校验、挂载后应用签名验证、ZIP 解包后应用签名验证和 SHA-256 清单校验通过；包内包含首次打开说明。
- 完整 UI 回归：12 项，0 失败；覆盖原有 9 项冒烟及新增大图、短语 CRUD 和真实面板键盘复制。
- 最终 ZIP 解包后的应用在隔离的 UI 测试模式中启动并持续运行 3 秒，未异常退出；这不替代浏览器下载后的 Gatekeeper/全新账户安装测试。

- `QuickPhraseTests`：完整匹配、多个候选顺序、重启持久化、编辑删除、非法输入与冲突回滚、复制不回录及不推断拼音。
- `QuickPhraseFlowTests`：真实 UI 新增多个候选、重复拒绝且保留草稿、非完整匹配、键盘选择复制、编辑删除。
- `FinderImportCancellationTests`：查询/解码期间取消、旧批次迟到结果与重启隔离、已开窗口保留及内存预算释放。
- `FinderBatchAcceptanceTests`：10 张 5000×5000 实际文件，经生产解码器和呈现器逐张开窗；仅 Finder 选择查询注入，检查可见 toast、窗口数及关闭后预算归零。
- `ImageDisplayPreviewTests`：显示尺寸和预算上限、变换共享、原图分辨率及 P3 导出保留、内存不足时回退。
- `ImageImportFlowTests`：真实 NSOpenPanel 选择 5000×5000 图片并插入，撤销/重做保持一致。

## 性能验收（2026-12-02 经项目负责人确认调整）

项目负责人明确同意放宽原有 16ms 标准。本次采用：**首次冷绘制 <500ms，后续九次 <16ms**；
具体数值由本轮按 beta 口径设定；原子提交仍要求 <16ms，独立离屏位图绘制同样区分首次和后续。没有删除首次样本、跳过用例或改写旧失败结果。

新基准使用真实 `EditWindowController`、`SelectionView`、工具条与原始 DeviceRGB 底图，
在已显示的编辑器中进行 10 次 5000×5000 seeded RGBA PNG 导入，连续记录 1ms 主队列采样。
真实屏幕提交与离屏 `cacheDisplay` 分别计时；界面准备和生命周期样本也保留在原始 JSON 中。
实际呈现的像素由 `ImageImportFlowTests` 的窗口截图另外检查，避免把状态更新等同于像素已出现。

隔夜复验的首次主线程区间达 235.32ms，未通过曾拟定的 100ms 冷启动门槛；[该失败记录](performance/followup-cold-100ms-attempt.json) 保留。500ms 只适用于进程首次冷绘制，后续门槛保持 16ms。

原 PASI-154 harness 及早期复跑的严格 16ms 结论仍为失败；曾出现的单轮 8.18ms 不代表稳定通过，
该通过结论已撤回。独立复核指出延后执行的 Core Animation / ColorSync 首次渲染开销；
没有保留未经验证的异步图层、图标重绘或窗口色彩空间改动。当前仅保留后台预览与原图分离等功能改动。

最终结果见 [性能数据](performance/followup-import-release.json)。
复现：`./Scripts/benchmark-image-import.sh`，完整采样写到 `DerivedData/acceptance/image-import-responsiveness.json`。

复验命令：`./Scripts/run-ui-smoke.sh`；本轮结果包：
`DerivedData/Logs/Test/Test-MacTool-2026.12.02_08-21-04-+0800.xcresult`。
核心测试和最终通用构建分别使用 Debug 与 Release；性能测试的注入签名配置仅用于测试，不进入安装包。

## 免证书交付

`./make-dmg.sh --ad-hoc`。该包只有临时完整性签名，没有 Apple 开发者身份认证或公证。
首次打开可能需要在“系统设置 → 隐私与安全性”中手动“仍要打开”；具体见 [安装说明](INSTALL-AD-HOC.txt)。
[Apple 官方说明](https://support.apple.com/zh-cn/102445)。受管理的 Mac 可能禁止用户自行允许。

## 验证范围

本机为 Apple Silicon / macOS 27.2.1；通用二进制可构建并校验架构，Intel 真机、macOS 14、全新账户、
真实 Finder 首次自动化授权、VoiceOver 实际声音及组织管理策略下的安装尚未在本环境实测。
这些平台限制不会被自动化测试的通过数替代。Leases 的确定性释放也不等同于系统所有组件的 Leaks 零报告。
