# 干净宿主与原生插件验证

本轮将旧业务从宿主移到 `Plugins/NativeFeatures/Runtime`，由四个独立应用插件承载。宿主不再注册内嵌功能或自动启动业务监听。下列检查在本地 macOS / Xcode 环境完成。

| 检查 | 结果 |
| --- | --- |
| 宿主核心与真实安装链路 | 17 项通过，0 失败；四个最终 Release 包分别安装、启用、激活、执行命令、停用和卸载，PID 各不相同 |
| 原有业务回归 | 174 项通过，0 失败 |
| 插件平台独立测试 | 1,047 项通过，0 失败 |
| 打包工具 | 43 项通过，0 失败，含双架构 integrity 声明回归 |
| 数据迁移补充验证 | 2 项通过；WAL SQLite 快照、已有设置保护、无关设置过滤、清除后禁止再次导入 |
| 模块边界自检 | 正例通过，16 个违规负例均被检出 |
| 宿主 Debug / Release | 构建通过，检查所有主程序镜像，无业务控制器符号、无内嵌功能应用；Release 为 arm64 + x86_64 |
| 四个原生插件 Release | 双架构构建、清单验证、完整性验证、临时代码签名验证通过 |
| SwiftFormat | 全仓 557 个文件检查通过，26 个文件按配置跳过 |
| Shell / YAML / diff | 新脚本语法、工程与工作流 YAML、git diff --check 通过 |

宿主集成测试使用 `TEST_RUNNER_MACTOOL_NATIVE_PLUGIN_PRODUCTS` 指向 Release products，并以 `TEST_RUNNER_MACTOOL_NATIVE_PLUGIN_PACKAGES` 指向 `dist/native-plugins`，直接复制最终安装包（不在测试中重写其完整性声明）。插件进程开启测试模式，跳过用户目录、监听器及系统权限副作用；迁移测试单独使用临时目录和独立 UserDefaults suite。

构建与复核命令：

```sh
Scripts/build-native-plugins.sh --release
Scripts/check-clean-host.sh /path/to/MacTool.app
Scripts/check-module-boundaries.sh --self-test
xcodebuild -project MacTool.xcodeproj -scheme NativeFeatureRuntime CODE_SIGNING_ALLOWED=NO test
xcodebuild -project MacTool.xcodeproj -scheme PluginPlatform CODE_SIGNING_ALLOWED=NO test
xcodebuild -project MacTool.xcodeproj -scheme MacToolPluginTool CODE_SIGNING_ALLOWED=NO test
```

本地产物为 `dist/MacTool-clean-host-ad-hoc.zip` 与 `dist/native-plugins/*.mactool-plugin.zip`，校验和在 `dist/native-plugins/SHA256SUMS`。这些是本地开发分发包，未发布、未公证、没有发布者签名，不代表完成正式发布验收。

尚未进行交互桌面下的权限弹窗、真实屏幕录制、多显示器与鼠标端到端验收。本机没有 SwiftLint 可执行文件，未声称 SwiftLint 已通过；CI 保留其固定版本检查。Swift 5 模式下部分旧业务仍有并发警告，未将 Swift 6 严格并发迁移纳入本轮范围。

## 插件管理体验优化验证

本轮将启用与启动合并：确认能力后直接启动插件，异常情况下保留真实启用意图并提供重新启动。列表改为图标、名称、功能入口摘要、状态、设置和启停开关；版本、插件 ID、能力授权、发布者签名及运行检查移入详情。「更多」菜单承载卸载、更新和恢复数据。未知内部枚举不再直接显示，错误按安全类别给出中文处理建议、诊断代码和重试入口。

安装支持选择或拖入单个 ZIP / 目录，安装确认展示来源文件、身份及能力用途。ZIP 使用系统 Compression 框架进行有界解码，不调用外部解压程序；限制压缩包 256 MiB、单文件 128 MiB、总解压 1 GiB、10,000 个条目，并检查路径、重复文件、Unix 类型、局部/中央文件名和 CRC。不接受加密、符号链接或 ZIP64。

- 插件平台全量 1,049 项通过，包含新增的失败重试与取消反馈测试。
- 宿主全量 20 项通过，包含四个最终 ZIP 安装、启用即启动、独立 PID、停用及卸载。
- ZIP 专项最终 4 项通过，覆盖正常包、路径穿越、符号链接、大小限制、损坏文件头、CRC 错误及空 deflate 流（与上项有重叠，不累计为独立测试总数）。
- 双架构 Release 构建、代码签名、干净宿主检查、模块边界检查、SwiftFormat 全仓及 git diff --check 通过。
- 本机 `/Applications/MacTool.app` 已更新并重新启动；已核对安装二进制与 Release 构建一致，插件版本、启用意图及能力授权保持不变。旧应用及平台数据备份在 `~/Library/Application Support/MacTool Backups/ui-update-20261211-075913/`。

桌面工具在最终检查时返回 `Sky Computer Use native pipe startup failed`，因此未完成本轮新界面的实际截图、拖放手势和交互视觉验收，不将它们计为已通过。底层 ZIP 安装与生命周期由真实进程测试覆盖。
