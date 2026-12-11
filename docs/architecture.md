> 当前架构已改为干净宿主加四个独立功能插件。以下业务设计中的旧 `MacTool/Features`、`MacTool/Shared` 与设置路径现已迁到 `Plugins/NativeFeatures/Runtime`，业务图中的应用委托由插件侧 `FeatureRuntimeController` 承担。生产宿主不链接这些实现。安装、构建及数据边界以 [原生功能插件](native-feature-plugins.md) 为准。

# MacTool 架构设计

> 文档日期：2026-12-09（2026-12-11 刷新基线与布局）
> 代码基线：`748a331`（`chore(release): bump MacTool to 2.0.6`）
> 工程版本：2.0.6，Build 17
> 范围：当前仓库已实现的架构；演进建议单列，不代表已完成。

## 0. 当前架构速览（v2.0.6）

生产形态是"干净宿主 + 独立进程插件"，与第 2 节的单体图不同，阅读旧正文时以本节为准：

- **宿主 `MacTool`** 只链接平台库（`PluginKernel`、`PluginSDK`、`PlatformServices`、`ExtensionTransport`、`CoreTypes`、`ServiceContracts`、`PluginUI`），负责插件安装/启停/更新事务、统一设置页（插件管理、权限、宿主设置、状态菜单定制）、诊断与命令路由；不链接任何业务 Feature 实现，不启动剪贴板/输入监听。
- **原生功能插件**（剪贴板、截图、启动器、滚动）是四个独立签名的 `.app`，共用 `Plugins/NativeFeatures/Runtime` 经 `NativeFeatureProcess` 按 `MacToolFeatureID` 装配单个 Feature 后以子进程运行，数据隔离在 `MacTool-Data/plugins/<pluginID>/`。已知结构问题：四插件当前全量链接同一运行时后仅装配其一，体积几乎相同——拆分进度见第 9 节。
- **平台测试面**：`MacToolPlatformTests`（平台库独立测试）、`MacToolCoreTests`（宿主核心测试，经 TEST_HOST 加载）、`NativeFeatureRuntimeTests`（原生运行时测试，经全量功能测试宿主加载）、`MacToolPluginToolTests`（打包工具），CI 三套件均已覆盖（见 `.github/workflows/check.yml`）。
- **签名现状**：默认 ad-hoc 分发；插件包验签仍为 development 模式（未签名只记诊断），真实签名/公证通道待凭据接入（见[发布就绪报告](release-readiness.md) L1/L2）。

第 1 节起的正文是 v1.1.1 单体时代的设计快照，业务概念（采集、去重、投递、编辑链路）仍有效，但路径、入口与部署形态以本节和原生插件文档为准。

## 1. 系统定位与设计约束

MacTool 是常驻菜单栏的 macOS 效率工具，将剪贴板历史、鼠标与滚动增强、应用启动器和截图整合到一个应用中。当前采用**单进程、单应用 Target、按功能目录组织的模块化单体架构**，没有独立后端、插件装载机制或跨进程业务服务。

主要约束如下：

| 维度 | 当前设计 |
| --- | --- |
| 系统平台 | macOS 14.0 起；Apple Translation 路径要求 macOS 15 起 |
| 语言与 UI | Swift，工程语言模式为 Swift 5；AppKit 与 SwiftUI 混合 |
| 应用形态 | `LSUIElement = true`，以 accessory 模式运行，共用一个可见菜单栏图标 |
| 模块边界 | `App`、`Features`、`Shared` 是源码组织边界，未拆为独立 Swift Package / Framework |
| 依赖方式 | 业务运行时使用系统框架，无 SwiftPM 运行时包依赖；XcodeGen 等属于开发工具 |
| 数据原则 | 历史与配置优先存于本机；用户选择网络 OCR、翻译或上传后才进入对应服务路径 |
| 分发方式 | 支持 arm64 / x86_64 通用构建，默认 ad-hoc 签名，可选 Developer ID 签名与公证 |

架构的核心取舍是降低部署和常驻成本，同时通过统一生命周期管理全局热键、输入监听、窗口与任务。大量原生窗口交互由 AppKit 完成，设置与部分业务界面使用 SwiftUI 和 Observation 驱动。

## 2. 总体架构

```mermaid
flowchart TB
    User[用户：菜单栏 / 快捷键 / 设置] --> App[App 层：MacToolAppDelegate]
    App --> Settings[UnifiedSettings / SettingsRootView]
    App --> Life[Feature 生命周期]
    Life --> Clip[ClipboardController]
    Life --> Scroll[ScrollController]
    Life --> Launcher[LauncherController]
    Life --> Shot[ScreenshotController]
    Clip --> DB[ClipboardLibrary / SQLite FTS5]
    Scroll --> Input[CGEvent Tap / WheelDelivery]
    Launcher --> Workspace[NSWorkspace / apps.json]
    Shot --> Capture[采集 / 编辑 / 导入 / OCR / 上传]
    Clip --> Shared[Shared：热键 / 权限 / 凭据 / 通知]
    Scroll --> Shared
    Launcher --> Shared
    Shot --> Shared
    Settings --> Shared
    Shared --> OS[macOS：Carbon / TCC / Keychain / ServiceManagement]
    Capture --> Media[ScreenCaptureKit / ImageIO / Vision / VisionKit]
    Capture --> Network[可选 OCR / 翻译 / 对象存储服务]
```

图中箭头表达主要调用与依赖关系，全部本地组件运行于同一应用进程。当前没有强制的分层访问限制：例如设置页会访问具体 Controller，共享权限服务也会定位输入 Controller 进行重连。

### 2.1 源码与工程布局

```text
MacTool/                       平台库（静态库 Target，见 project.yml）
├── App/                       宿主入口、AppDelegate、统一设置宿主页面
│   └── PluginPlatform/        插件管理/权限/设置页、声明式 UI、状态栏渲染
├── CoreTypes/                 JSON 值/模式、标识符等基础类型
├── ServiceContracts/          能力服务契约
├── PluginSDK/                 插件清单、协议、公开 SDK
├── PluginKernel/              目录、生命周期、命令路由、更新事务
├── PlatformServices/          系统能力后端（文件/网络/应用/剪贴板等）
├── ExtensionTransport/        宿主↔插件进程传输
├── PluginUI/                  声明式设置表单、管理页模型、设置设计系统
├── FeaturePlugins/            示例/内置声明式功能插件（非生产宿主业务）
└── ProviderPlugins/           Provider 目录与契约实现
Plugins/NativeFeatures/
├── Contracts/                 四功能插件清单契约
├── Runner/                    插件进程入口（按 MacToolFeatureID 分发）
└── Runtime/
    ├── Shared/                全局热键、权限、凭据、诊断、单实例、通用 UI
    ├── Settings/              功能设置桥接
    └── Features/
        ├── Clipboard/         采集、存储（SQLite FTS5）、搜索、粘贴与界面
        ├── Scroll/            输入监听、滚动投递、规则与设置
        ├── Launcher/          应用目标、热键、启动与隐藏
        └── Screenshot/
            ├── Capture/       冻结快照、窗口检测、选区浮层
            ├── Editor/        AppKit 编辑器、标注、长截图、美化
            ├── Import/          图片后台解码、预览、内存预算、Finder 批量钉图
            ├── OCR/             OCR、翻译及结果面板
            ├── Upload/          上传适配器、签名、进度与历史
            ├── Support/         截图偏好、编码、文件名、输出等支持能力
            ├── Utilities/       截止时间与主 RunLoop 调度等工具
            └── UI/              截图专用 UI
Plugins/PassVault/             密码库插件（含 Rust pv_ffi + pwb 助手）
Plugins/VoiceInput/            语音输入插件
MacToolCoreTests/              宿主核心与平台测试（Platform/ 子集独立成测试 Target）
MacToolNativeFeatureTests/     原生运行时测试（经全量功能测试宿主）
VoiceInputPlatformTests/       语音输入平台测试
MacToolUITests/                设置、剪贴板、导入、OCR / 上传等交互测试
Scripts/                       发布预检、签名、插件构建、清理与校验脚本
project.yml                    XcodeGen 工程配置源
.github/workflows/             检查与发布工作流
docs/                          架构、性能、验收与发布文档
```

工程包含 `MacTool` 应用、`MacToolCoreTests` 宿主单元测试和 `MacToolUITests` UI 测试三个 Target。`MacToolCoreTests` 通过 `TEST_HOST` / `BUNDLE_LOADER` 加载应用，并非独立的 Core 库。

## 3. 应用入口与生命周期

`MacToolApp` 使用 `@NSApplicationDelegateAdaptor` 将启动交给 `MacToolAppDelegate`。SwiftUI 保留一个不插入菜单栏的 `MenuBarExtra` Scene，实际可见图标由 AppDelegate 创建 `NSStatusItem`。

正常启动流程：

1. `AppRuntime` 判断是否运行在测试宿主中。正常运行时执行 `SingleInstanceGuard`，发现同 Bundle ID 的既有实例则激活它、通知其显示设置并退出新实例。
2. 将应用设为 accessory，后台预热图片导入框架，注册既有实例激活通知。
3. 创建菜单栏图标，构造剪贴板、启动器、滚动、截图四个 Controller。
4. 顺序调用各功能的 `boot()`，由功能读取配置并按启用状态启动运行资源。
5. 首次运行或带 `--show-settings` 参数时显示统一设置。
6. 应用退出时调用所有功能的 `applicationWillTerminate()` 清理资源。

`Feature` 协议受 `@MainActor` 隔离，定义 `id`、`title`、`isEnabled`、`boot/start/stop`、设置入口、菜单动作和退出回调。`FeatureFlags` 将开关保存在 `feature.<id>.enabled`，未设置时默认启用。禁用功能会停止对应监听或任务，配置继续保留；`boot()` 仍可能执行数据初始化，因此“禁用”不等于“不构造模块”。

左键图标打开剪贴板弹层；剪贴板禁用时回退到控制菜单。右键菜单按当前启用功能动态构造：最近剪贴板和截图优先，其余图片工具、启动器和设置按组呈现。

`UnifiedSettings.shared` 复用一个 `NSWindow`，用 `NSHostingController` 承载 `SettingsRootView`。`SettingsPaneID` 描述侧栏、功能内标签页与 Feature 的映射；可直接定位权限页面并聚焦某项权限。

关键源码：[应用入口](../MacTool/App/MacToolApp.swift)、[AppDelegate](../MacTool/App/MacToolAppDelegate.swift)、[Feature](../MacTool/App/Feature.swift)、[统一设置](../MacTool/App/UnifiedSettingsController.swift)。

## 4. 功能模块设计

### 4.1 剪贴板

`ClipboardController` 同时承担功能生命周期、可观察界面状态和操作协调；扩展文件承载轮询、导入导出及面板支持等职责。`ClipboardLibrary` 封装 SQLite 数据访问，`ClipboardCapture` 将系统剪贴板转为多格式内容与去重指纹。

```mermaid
sequenceDiagram
    participant PB as NSPasteboard
    participant C as ClipboardController
    participant L as ClipboardLibrary
    participant V as 剪贴板面板
    C->>PB: 单次 Timer 检查 changeCount
    alt 内容发生变化
        C->>C: 应用规则 / 内容类型 / 机密标记过滤
        C->>PB: 读取多 item、多 UTI 内容
        C->>C: 生成标题、类型及 SHA-256 指纹
        C->>L: record：去重、写入、保留策略
        C->>C: entriesStale = true
        opt 面板可见
            C->>L: reload
            C->>V: Observation 更新
        end
    end
    C->>C: 根据活跃程度安排下一次轮询
```

- **采集调度**：`NSPasteboard` 路径采用自适应一次性 Timer；默认配置约为活跃 150 ms、短突发 99 ms、空闲 500 ms，Timer tolerance 为延迟的 20%。打开面板时主动补采，减少空闲轮询带来的可见延迟。
- **过滤与去重**：处理暂停记录、应用名单、内容规则、支持类型和机密 / 临时标记；按内容指纹去重并更新最近使用时间。
- **读取策略**：面板未打开时采集只标记数据过期，避免每次复制都重读完整列表；打开面板或结构变更时再加载条目、集合、关联和短语。
- **搜索**：`ClipboardSearchTokenizer` 预处理中文与拉丁文本，FTS5 通过触发器与 `entry.search` 同步。MATCH 失败时回退到标题子串查询；搜索结果默认上限 500。
- **粘贴**：支持复制、多条合并和按序粘贴；`PasteActivationWaiter` 协调目标应用激活后再模拟粘贴。自动粘贴依赖辅助功能权限。

当前 Controller 与 Library 均为 `@MainActor`，数据库查询和写入是同步执行。自适应轮询和延迟刷新降低常驻开销，但大历史库的搜索、迁移或归档仍可能占用主线程。

关键源码：[Controller 与采集模型](../MacTool/Features/Clipboard/ClipboardController.swift)、[轮询执行](../MacTool/Features/Clipboard/ClipboardPolling.swift)、[数据存储](../MacTool/Features/Clipboard/ClipboardLibrary.swift)、[FTS 查询](../MacTool/Features/Clipboard/ClipboardLibrarySearch.swift)。

### 4.2 鼠标与滚动

`ScrollController` 创建会话级 `CGEventTap`，挂接主 RunLoop，处理滚轮、鼠标按键、键盘按键和修饰键事件。`InputSettings` 保存滚轮参数与规则，规则按输入组合匹配，并映射为快捷键、点击、打开目标或执行脚本等动作。当前 `InputRule` 不包含按应用限定范围的字段。

离散滚轮可进行方向反转、增益和平滑处理；连续滚动事件取消既有平滑任务并交还系统。`WheelDelivery` 将滚动增量拆成按时间推进的脉冲，用约 16 ms 的主队列 Timer 投递合成事件；无任务后停止 Timer。合成事件写入专用 marker，监听器识别后跳过，防止输入反馈循环。

辅助功能未授权时不建立 Tap；Tap 失效、应用重新激活或用户重试时可执行重连。`stop()` 移除观察者、Tap、RunLoop Source、录制状态和滚动任务，权限页分别展示授权状态与监听器健康状态。

关键源码：[输入 Controller 与滚动投递](../MacTool/Features/Scroll/InputController.swift)、[配置和规则模型](../MacTool/Features/Scroll/InputSettings.swift)。

### 4.3 应用启动器

`LauncherController` 维护 `[LaunchTarget]`，包含应用 URL 和展示名称，列表保存在 `apps.json`。每个应用使用基于 URL 的 `GlobalHotkeys.Name` 注册快捷键，由 `NSWorkspace` 启动或激活；再次触发前台目标时可隐藏该应用。

功能关闭时撤销热键及修饰键监听。应用列表读取失败时保留原文件并向界面提供错误状态，保存采用原子替换。启停和快捷键刷新集中在 Controller，界面负责目标管理和配置。

关键源码：[启动器](../MacTool/Features/Launcher/AppLauncher.swift)。

### 4.4 截图与图像处理

`ScreenshotController` 是 Feature 入口，负责热键、权限检查、采集任务和窗口生命周期。当前存在两条实际可达的编辑链路，不能将其视为已经统一的编辑服务。

| 路径 | 入口与核心对象 | 主要服务调用 |
| --- | --- | --- |
| 默认截图 | 快捷键 / “开始截图…” → `OverlayWindowController` → `EditWindowController` / `EditCanvasView` | `OCRService`、`TranslationService`、`UploadManager` / `UploaderProtocol` |
| 独立编辑器 | “截图到独立编辑器…” → `ScreenSelectionOverlay` → `ScreenImageSource` → `ScreenshotSession` / `ScreenshotEditor` | `CaptureEdits`、`ScreenshotServices`、`ScreenshotUpload`、`UploadHistory` |
| 剪贴板图片编辑 | `ScreenshotController.editClipboardImage()` → 独立编辑器 | 同独立编辑器服务路径 |

**采集与编辑。** 默认链路通过 `ScreenSnapshotProvider` 冻结屏幕快照、检测窗口，再把选区交给 AppKit 编辑器；快照提供器缓存 `SCShareableContent`，通过 epoch 失效与 session generation 防止旧回调污染新会话。独立链路在选区后调用 ScreenCaptureKit 获取图像，再用 `CaptureEdits` 管理编辑状态。AppKit 链路另有 `Annotations`、撤销 / 重做、马赛克、旋转、裁剪与美化等实现。

**长截图。** AppKit 链路由 `ScrollCapturer` 等对象协调滚动与拼接；独立链路由 `ScreenshotSession` 配合 `ScrollImageBuilder` actor 追加、匹配和渲染帧。自动滚动复用带 marker 的合成输入投递。

**图像导入。** 编辑器插图及 Finder 批量钉图复用 `BackgroundImageLoader` actor 和 `SystemImageDecoder`。调用时冻结文件 URL 或剪贴板数据，以及画布几何和屏幕缩放；后台完成读取、解码及显示预览生成，保留原始尺寸、源色彩与位深供导出。`EditorImageImportCoordinator` 限制单编辑器同时一个导入，并通过 generation token 屏蔽窗口关闭后的迟到结果。

`ImportMemoryBudget` 使用共享 lease 统计保留位图，避免撤销快照共享同一图像时重复计费；同时限制编码体积、像素数、解码体积和工作集。Finder 批量钉图冻结触发时布局，串行协调图片解码，提供进度和取消，取消后保留已打开的窗口。

**OCR 与翻译。** 默认编辑器由 `OCRService` 路由 Apple Vision / VisionKit 或 `NetworkOCRProvider`，并有识别截止时间；`OCRTranslatePanel` 承载结果与翻译，`TranslationService` 统一输出 `AsyncThrowingStream`，适配聊天模型 SSE、直接翻译 API 和 Apple Translation 会话。独立编辑器通过 `ScreenshotServices` 执行本机 OCR、二维码识别及其网络服务逻辑。两套路径存在并行的 Provider 枚举与配置封装。

**上传。** 默认编辑器由 `UploadManager` 编码图片、显示进度，再交给五类 `UploaderProtocol` 适配器；独立编辑器及 `FinderUploadPanel` 使用 async `ScreenshotUpload` 路径，支持腾讯 COS、七牛、阿里 OSS、S3 和 R2。`ProviderConfigStore` 桥接到相同上传配置存储，但两套调度和签名实现仍并存。

**上传历史边界。** `UploadHistory` 由独立编辑器和 `FinderUploadPanel` 成功上传后追加；默认编辑器的 `UploadManager` 中，历史写入位置目前仍是“截图历史库未移植”的占位。因此上传历史尚未覆盖全部上传入口。仓库还保留 `FinderUploadWindowController`，它与菜单实际使用的 SwiftUI `FinderUploadPanel` 应分开理解。

关键源码：[截图入口](../MacTool/Features/Screenshot/ScreenshotController.swift)、[默认浮层](../MacTool/Features/Screenshot/Capture/OverlayWindowController.swift)、[AppKit 编辑器](../MacTool/Features/Screenshot/Editor/EditWindowController.swift)、[独立编辑会话](../MacTool/Features/Screenshot/ScreenshotEditor.swift)、[图片后台加载](../MacTool/Features/Screenshot/Import/BackgroundImageLoader.swift)、[导入协调](../MacTool/Features/Screenshot/Import/EditorImageImportCoordinator.swift)。

## 5. 数据模型与持久化

### 5.1 剪贴板数据库

数据库路径为 `~/Library/Application Support/MacTool/ClipboardLibrary.sqlite`，当前 `user_version = 2`，持久连接启用 WAL 与外键。通过 `SQLiteDatabase` 对 SQLite C API 进行语句绑定、事务和校验封装。

| 表 | 职责与关键关系 |
| --- | --- |
| `entry` | 元信息、标题、来源、创建 / 使用时间、固定状态、类型、唯一指纹、搜索文本 |
| `format` | `entry_id` 外键；保存各 item 位置、UTI 和原始 BLOB，删除条目时级联删除 |
| `collection` | 集合标识和名称 |
| `membership` | 集合与条目的多对多关系，以两列作为联合主键 |
| `phrase` | 快捷短语标识和触发文本 |
| `phrase_value` | 快捷短语候选值及其顺序 |
| `entry_fts` | 基于 `entry` 的 FTS5 外部内容索引，通过触发器同步 |

迁移时使用 SQLite Backup API 对旧 `Clipboard.sqlite` 建立一致性快照，在临时库中导入旧历史、固定项、集合和短语，重建索引并校验后切换。若遇到比当前版本更新的数据库，先检查实际结构；兼容则复用，不兼容则隔离保存并准备新库。历史数据没有周期备份任务，用户可手动导入导出，迁移 / 隔离仍保留保护快照。

### 5.2 其他存储

| 数据 | 位置 / 机制 | 行为 |
| --- | --- | --- |
| 功能开关、偏好、快捷键 | `UserDefaults` | 部分复杂配置 JSON 编码后保存；保留旧快捷键格式兼容读取 |
| 鼠标输入配置 | `mactool.input.configuration` | `InputSettings.Configuration` JSON，变化时持久化 |
| 启动器列表 | `Application Support/MacTool/apps.json` | JSON，原子写入 |
| 上传历史 | `Application Support/MacTool/upload-history.json` | 最多 200 条；原子写入、文件权限 0600；损坏时移动为 `upload-history.corrupt-*.json` |
| 迁移保护快照 | `Application Support/MacTool/Clipboard Backups` | 保存旧库快照；不自动清除已有备份 |
| OCR / 翻译 / 上传凭据 | 登录钥匙串，Generic Password | Service 为 Bundle ID 加 `.providers`，Account 为对应配置 key |
| 服务普通配置 | `UserDefaults` | 与凭据拆分，加载时合并为可用配置 |

`SecureProviderSettings` 用锁保护配置与钥匙串操作。保存时先写凭据，成功后再写普通配置；加载旧明文配置时，先迁移密钥到钥匙串，再清理偏好设置中的密钥字段。当前剪贴板库使用普通 SQLite，未实现应用层数据库加密。

关键源码：[数据库](../MacTool/Features/Clipboard/ClipboardLibrary.swift)、[兼容性恢复](../MacTool/Features/Clipboard/ClipboardLibraryRecovery.swift)、[钥匙串配置](../MacTool/Shared/SecureProviderSettings.swift)、[上传历史](../MacTool/Features/Screenshot/ScreenshotUploadHistory.swift)。

## 6. 并发、资源与错误处理

| 执行边界 | 当前职责 | 一致性 / 清理方式 |
| --- | --- | --- |
| `MainActor` | Feature 生命周期、可观察 UI 状态、剪贴板数据库、热键、窗口及输入 Tap | 串行修改状态；功能停止时释放监听、Timer 与窗口 |
| `BackgroundImageLoader` actor | 共享图像解码；解码主体同步运行以避免中途交错 | 解码前检查取消；通过内存 lease 管理图像保留量 |
| `SystemFinderSelectionReader` actor | 同步 Finder AppleScript 查询 | 移出主线程，避免授权等待阻塞 UI |
| detached Task / 后台队列 | 屏幕快照、OCR、网络翻译、部分图像处理 | 结果返回主线程；按链路执行取消、截止时间和过期结果过滤 |
| `ScrollImageBuilder` actor | 独立编辑器的长截图数据与渲染 | 隔离拼接状态，结束后释放会话持有关系 |
| URLSession / Delegate | 服务请求、上传字节进度 | 校验响应，按各入口契约回到主线程或 MainActor 更新界面 |

错误呈现按交互范围分布：应用级使用 `AppNoticeCenter`，设置与剪贴板使用可观察错误字段，截图路径使用 toast、结果面板或会话状态。上传历史写入失败只记录错误，不把已成功上传改判失败；剪贴板库初始化失败则保留错误并引导用户进入存储设置。

并发风格尚未完全统一：新组件多使用 actor / async，部分 AppKit 大类依靠主线程约定、锁和回调交付。不能假设截图目录下的所有类都有 `@MainActor` 编译期保护，也不能假设每个同步图像操作都能立即响应取消。

## 7. 系统权限与外部服务边界

`AppPermissions` 统一展示权限，并区分状态检测和用户主动授权；Finder 自动化通过 `FinderAutomationAuthorization` 检测。当前 entitlements 声明 Apple Events 自动化，未启用 App Sandbox；权限控制主要依赖 macOS TCC 与具体服务调用前的检查。

| 权限 / 服务 | 使用位置 | 未满足条件时的处理 |
| --- | --- | --- |
| 辅助功能 | 输入 Tap、模拟粘贴、模拟滚动 | 不建立监听或无法执行对应动作；支持权限页授权与重连 |
| 屏幕录制 | 默认截图、独立截图及后续屏幕采集 | 入口检查失败时定位到权限页 |
| Finder 自动化 | 读取当前选中文件以钉图或上传 | 由 Finder 操作触发授权，展示拒绝或不可用状态 |
| 登录项 | `LoginItemSettings` / ServiceManagement | 由设置管理开机启动状态 |
| 网络 OCR | 选中的图片内容 | 根据所选 Provider 和配置调用；默认本机 OCR |
| 网络翻译 | 待翻译文本 | 由用户选择与启用的翻译服务处理 |
| 对象存储 | 用户发起上传的图片 / 文件 | 校验服务配置后上传，成功获得访问链接 |

`ScreenshotHTTP` 使用 ephemeral URLSession，端点要求 HTTPS，允许 localhost 的 HTTP，拒绝带用户信息和 fragment 的 URL，并阻止 HTTP 重定向；这描述的是该客户端的规则，其他 Provider 客户端需分别检查其实现。诊断信息仅汇总版本、系统、权限和数据库体积，不读取剪贴板内容。

关键源码：[权限](../MacTool/Shared/AppPermissions.swift)、[全局热键](../MacTool/Shared/GlobalHotkeys.swift)、[HTTP 与独立截图服务](../MacTool/Features/Screenshot/ScreenshotServices.swift)、[诊断](../MacTool/Shared/Diagnostics.swift)。

## 8. 构建、验证与分发

`project.yml` 定义应用和测试 Target、系统版本、源码目录、版本号及 Release Hardened Runtime。通过 XcodeGen 生成 Xcode 工程，再用 Xcode 构建。`build-and-run.sh` 还会安装并启动应用；只验证源码时可直接使用下面的测试命令。

```bash
xcodegen generate --spec project.yml
xcodebuild -project MacTool.xcodeproj -scheme MacTool \
  -destination 'platform=macOS' \
  CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- \
  -only-testing:MacToolCoreTests test
```

验证体系分为三部分：

1. **核心测试**：存储迁移、搜索、去重、快捷短语、输入规则与投递、权限状态、图片导入 / 取消 / 色彩 / 导出、签名、单实例和诊断等；测试通过内存库、临时文件和可注入依赖降低全局副作用。
2. **UI 测试**：设置、状态菜单、权限、剪贴板弹层、短语、图片导入及 OCR / 上传交互；通过 `--ui-test-mode` 等参数使用固定数据，需交互桌面和自动化权限。
3. **性能与发布检查**：Scripts 中提供剪贴板、空闲能耗、图片导入基准和 UI smoke；历史结果位于 `docs/performance`，它们是特定环境下的测量记录，不代表所有环境的保证。

`AppRuntime.shouldRunAppStartupSideEffects` 在 XCTest 下关闭常规启动副作用，各模块据此跳过全局监听或使用内存数据；测试入口另行构造必要界面。此开关控制的是对应代码路径，不能视为对所有单例和偏好设置写入的全局隔离。

PR / main 检查工作流执行固定版本 SwiftLint / SwiftFormat、脚本语法与版本校验、打包 dry-run 和核心测试。完整 UI 交互验收需要另行运行，不能仅凭该 CI 判断其通过。

标签发布工作流先校验 tag 与 `MARKETING_VERSION`，执行核心测试，构建 arm64 / x86_64 Release，然后生成 DMG、ZIP 和 SHA-256 清单并创建 GitHub Release 草稿。默认 ad-hoc 分发；Developer ID 路径增加签名和 Apple 公证。Release 配置开启 Hardened Runtime，Debug 保持关闭。

关键配置：[工程](../project.yml)、[检查工作流](../.github/workflows/check.yml)、[发布工作流](../.github/workflows/release.yml)。本文基于源码与配置核对编写，本次文档工作未重新运行应用构建、测试或性能基准。

## 9. 已知边界与演进建议

以下是从现有结构得出的改进建议；「2026-12-11 进展」列记录已落地的部分，未完成能力不冒充已交付。

| 当前边界 | 影响 | 建议方向 | 2026-12-11 进展 |
| --- | --- | --- | --- |
| 两套截图编辑与服务链路并存 | OCR、上传、取消及历史行为可能不一致；修改时需确认实际入口 | 保留 UI 差异，逐步抽出共同的捕获、输出、Provider 和历史服务 | 未合并（双链路仍在）；死代码 `FinderUploadWindowController`（622 行）已删除 |
| 默认编辑器上传尚未接入 `UploadHistory` | 历史页面不能完整反映所有成功上传 | 统一成功上传事件与记录入口，覆盖默认编辑器和 Finder 路径 | **已完成**：经典编辑器 `UploadManager` 成功路径写统一历史（与独立编辑器同口径） |
| AppKit 编辑器、浮层和 OCR 面板类较大 | 状态、窗口与任务清理耦合，变更验证范围较大 | 先抽离会话状态和纯逻辑，再逐步拆分视图与服务协调 | 部分完成：`EditWindowController` 6947→1411 行（工具栏/子工具栏/HUD 类型与控制器扩展拆至 14 个同目录文件；类成员 `private` 跨文件需要放宽为 internal，属拆分代价）；`EditCanvasView`/`Annotations`/`PinLauncher` 仍为巨型文件，待续拆 |
| SQLite 在 MainActor 同步执行 | 大库搜索、迁移和归档可能阻塞 UI | 根据基准将数据库连接迁入独立串行执行域，向 UI 返回快照 | 部分完成：`SQLiteDatabase` 改串行队列 confined（同步 API 不变）；搜索/刷新快照/采集写库/保留清理/导入导出改 async 热路径（带代次的搜索、串行采集在飞标记）；全量 actor 化与生命周期协议 async 化仍待后续 |
| 单例与具体 Controller 相互定位 | 功能和共享层存在双向耦合，隔离测试成本上升 | 在新增代码中注入权限、存储、输出与窗口能力，逐步收窄全局依赖 | 部分完成：两处应用级 `shared` IUO 改可选；`Feature` 新增能力协议（主动作/工具菜单/设置视图/输入监听上报/诊断字节/UI 测试钩子），设置壳与权限面不再字面引用具体控制器 |
| 模块边界由目录约定维持 | 编译器不限制跨功能访问 | 先明确接口；在复用、构建耗时或测试需求出现后再评估独立 Target / Package | 部分完成：四插件改为同源运行时按编译条件隔离的四个 Target（产物仅含自身 Feature，`Scripts/build-native-plugins.sh` 符号断言 + `Scripts/feature-file-guards.py` 守卫校验入 CI）；真·多库拆分（Shared 库公开化）待演进 |
| 平台库语言模式停留在 Swift 5 | 并发错误靠约定而非编译器 | 逐 Target 迁 Swift 6 | **已完成**：全部 Target（平台库、宿主、原生运行时、插件与测试）均为 Swift 6；`ExtensionTransport` 会话容器已由 actor 改 `@MainActor` 类消除跨域传递，截图域跨隔离传递以不可变盒子/锁等值迁移 |
| 插件包签名为开发模式未签名 | 不能证明发布者身份 | Ed25519 真实签名 + 宿主 release 强制验签 | 代码已落地（`PackageSigning` + 环境/构建设置注入 + 往返测试），待在 production secrets 中配置密钥对（见[发布就绪报告](release-readiness.md) L1） |

## 10. 维护与相关资料

调整 Feature 注册、截图入口、存储结构、权限、Provider 或发布链路时，应同步更新本文；涉及 schema 或凭据迁移时同时补充兼容性说明与对应验证记录。

- [项目说明与使用方法](../README.md)
- [剪贴板性能](clipboard-performance.md)
- [剪贴板基准](clipboard-benchmark.md)
- [空闲能耗](idle-energy.md)
- [OCR / 上传 UI smoke](ui-smoke-ocr-upload.md)
- [M1 验收记录](m1-acceptance-report.md)
- [后续任务完成记录](followup-completion.md)
- [发布计划](release-beta-plan.md)
