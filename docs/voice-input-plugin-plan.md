# voice-input-ble 改造成 MacTool 独立插件包方案

> 目标：把 `voice-input-ble` 的 Swift 原生版电脑端（`mac/Sources/AIVoiceInput/`）改造成一个不修改 MacTool 宿主源码的独立原生插件包，由 MacTool 宿主的插件管理完成安装、启停与授权。本文以当前代码为准：MacTool 插件契约见 [插件开发者指南](plugin-developer-guide.md) 与 [原生功能插件](native-feature-plugins.md)；语音端现状见 voice-input-ble 仓库 README。
>
> 本文档已经 2026-12-11 的逐题审查决议（共 16 项）修订：SDK 以 Xcode 工程引用宿主 targets（非 SwiftPM 路径依赖，宿主仓库无 `Package.swift`）；插件 ID `com.folo.voiceinput`；能力声明复用 `input.post` 并新增三个 ID；菜单栏状态动画接受降级；密码凭据重新录入；双跑手动切换；ad-hoc 签名、版本起点 `1.0.0`；真机验收核心项分级熔断；TCC 归属前置到阶段一真机验证；原独立 App 双轨保留一个版本周期。
>
> 落地状态（2026-12-11）：插件已迁入 MacTool 仓库 `Plugins/VoiceInput/`（`VoiceInputPlugin` target + `Scripts/build-voiceinput-plugin.sh`，与 PassVault 同构），ai-passport 仓内原 `mactool-plugin/` 独立工程已删除，独立 App 不再纳入迁移考虑。下文「独立包工程结构」一节为迁移前形态，仅作历史记录。

## 1 结论与选型依据

| 决策 | 选择 | 依据 |
| --- | --- | --- |
| 改造源 | Swift 原生版（`mac/Sources/AIVoiceInput/`，25 个文件） | 与 MacTool 原生插件同为 macOS 14+ 菜单栏原生进程，核心代码同构，改造集中在外围 |
| 落地形态 | 独立插件包（不改 MacTool 宿主源码） | 插件包是 `.mactool-plugin` 目录，可独立构建、独立版本；签名与宿主当前发布同口径（ad-hoc） |
| 工程与依赖 | XcodeGen `project.yml` 管理工程；以 Xcode 工程引用 MacTool 的 `.xcodeproj` targets（`PluginSDK` / `ExtensionTransport` 等） | MacTool 仓库没有 `Package.swift`，四个模块是 XcodeGen 工程的 target，SwiftPM 路径依赖不成立；引用宿主 targets 与其构建链一致，只引用不修改宿主源码 |
| Python 调试版（`pc/companion/`） | 不采用 | 仓库已定位为排障通道；其 BLE 栈依赖 Bleak 与 Python 运行时，`process` 模式虽可托管任意可执行文件，但需自带解释器与三方依赖，违背单二进制优势 |

## 2 两边现状对照

### 2.1 语音端（Swift 版）现状

- 入口：`@main struct AIVoiceApp: App`，`MenuBarExtra` 托盘面板（连接状态、录音脉冲）+ 独立设置窗口；配置热读 `~/Library/Application Support/AIVoice/voice-config.json`（`Log.swift` 的 `configFile`）。
- 业务核心：`BLELink`（CoreBluetooth 扫描/订阅）、`VoiceConnection`（状态机）、`ADPCM` / `VoiceFrames`（解码与分片）、`AudioSink` + `EngineAudioOutput`（写入 BlackHole 2ch 虚拟设备）、`KeyInjector`（辅助功能模拟按键）、`Forwarder`（按前台应用配置快捷键触发外部语音识别）、`PasswordInput`（钥匙串密码填充，keychain service 前缀 `com.folo.voice-input.passwords`）。
- 平台依赖：登录自启靠 `packaging/` 脚本在 `~/Library/LaunchAgents/` 注册 LaunchAgent；单一 TCC 身份 `com.folo.voice-input`（蓝牙 + 辅助功能各授权一次）；无任何 SwiftPM 外部依赖。

### 2.2 MacTool 原生插件契约现状

以四个内置 feature（剪贴板 / 截图 / 启动器 / 输入增强）为参照：

- 每个插件是一个独立 `.app` 进程（`LSUIElement`），入口 `NativeFeatureMain` 读取 Info.plist 的 `MacToolFeatureID` 后调 `NativeFeatureProcess.run(feature:)`。
- 进程内通过 stdin/stdout 的 Content-Length 帧 RPC 与宿主通信（`MacTool/ExtensionTransport/ProcessEntry/ExternalPluginProcessEntry.swift` 的 `runStandardIO`）：握手 `pluginInitialize` → 激活 `pluginActivate` → 命令调用 → `pluginDeactivate`；宿主关闭 stdin 时插件优雅停用后退出。宿主用 `Foundation.Process` 直接拉起 entrypoint 二进制（`ExtensionTransport/Process/ExternalProcessLauncher.swift`），不是 `open .app`；蓝牙等 TCC 弹窗的归属（responsible process）取决于 `.app` bundle 解析，是需要真机前置验证的已识别风险（见第 9 节）。
- 插件侧实现 `PluginModule` 的 `register(in:)` / `activate(context:)` / `deactivate(reason:)`（见 `Plugins/NativeFeatures/Runtime/NativeFeatureProcess.swift` 的 `NativeFeatureInstance`）。
- 打包：`Scripts/build-native-plugins.sh` 构建每个 `.app`，执行 `<app binary> --print-manifest` 生成 `manifest.json`，再经 `MacToolPluginTool` 的 `validate` / `package` / `verify` 生成 `.mactool-plugin` 目录并打 ZIP。
- 数据隔离：`~/Library/Application Support/MacTool-Data/plugins/<pluginID>/`；偏好按插件 bundle ID；凭据用 `com.mactool.plugin.credentials.<bundleID>` 钥匙串服务。

**关键约束**：`NativeFeatureRuntime` 的 `NativeFeatureKind` 是写死四种 feature 的枚举，`NativeFeatureProcess` 与 `NativeFeatureCatalog` 均不可扩展。独立插件包不能链接它直接复用，必须自带精简 Runner 与 Catalog（见第 4 节）。

## 3 RPC 与生命周期契约（插件侧需实现面）

独立包的 `.app` 入口需要完成四件事：

1. **启动期**：若命令行含 `--print-manifest`，把自身清单 JSON 写到 stdout 后退出（打包脚本依赖此约定）；否则以 accessory 策略起 `NSApplication`，并先 dup 备份 0/1 号 fd 给 RPC 通道（`ExternalPluginProcessEntry(descriptor:inputHandle:outputHandle:)` 注入），再进入主循环。备份仅作防御层——阶段二实测证明业务侧对 stdout 的 freopen（原独立 App 的日志重定向习惯）会令 activate 后的 RPC 通道整体静默（channel finalize、响应永不写出），dup 也救不了；根治办法是业务日志全量改道 stderr（见第 9 节同名风险行）。
2. **握手**：向宿主声明 `PluginIdentity`（pluginID + 版本）、`supportedFeatures = ["typedCommands", "nativeWindows"]` 与所声明的命令 ID 列表，与清单 `contributions.commands` 逐字一致；不一致时宿主拒绝激活。
3. **激活**：宿主发 `pluginActivate` 后，插件在此刻才允许开始 BLE 扫描、创建音频引擎、读配置——异步文件与权限请求一律放激活回调内，`register` 只登记命令定义与处理器闭包。
4. **停用**：收到 `pluginDeactivate`（用户在插件管理里停用）执行正常停止（断开 BLE、停音频、关窗口）；宿主退出走 stdin EOF，`reason == .shutdown` 分支执行应用终止清理。停用后命令调用须以 `PluginError.invalidState("插件未激活")` 拒绝，与内置插件行为一致。

命令处理器：`register` 时为每条清单命令登记 `CommandDefinition<JSONValue, JSONValue>`，处理器做两段校验——未激活拒绝、命令 ID 前缀匹配后才分发到业务方法。返回值沿用内置插件的回执对象：`feature`、`active`、`testMode`、`processID` 四个字段（测试模式由宿主在集成测试时注入环境变量 `MACTOOL_PLUGIN_TEST_MODE=1`，此时 `activate` 只置位不启真实监听）。

## 4 独立包工程结构

改造工程建议落在 voice-input-ble 仓库 `mac/` 同级新增 `mactool-plugin/` 目录，与现有 SwiftPM 工程并列（不改动原工程，原独立 App 仍可单独构建使用）：

```text
voice-input-ble/mactool-plugin/
├── project.yml                # XcodeGen 声明式工程（与 MacTool 仓库一致的管理方式）
├── Sources/
│   ├── VoiceInputPluginMain.swift   # @main 入口：--print-manifest 分支 + runStandardIO
│   ├── VoiceInputCatalog.swift      # 生成 PluginManifest（枚举写法复制内置 Catalog 的字段口径）
│   ├── VoiceInputInstance.swift     # PluginModule 实现：register/activate/deactivate/命令分发
│   └── Feature/                     # 从 AIVoiceInput 拷入并剥离的业务代码（见第 5 节）
├── Info.plist                 # LSUIElement、bundle id、蓝牙/辅助功能用途描述
├── build-plugin.sh            # 构建 .app → --print-manifest → MacToolPluginTool validate/package/verify → zip
└── README.md
```

依赖方式：`PluginSDK`、`ExtensionTransport`、`CoreTypes`、`ServiceContracts` 是 MacTool 仓库 `.xcodeproj` 内的静态库 target（MacTool 仓库没有 `Package.swift`，不存在 SwiftPM 路径依赖这条路径）；独立工程以 Xcode 工程方式直接引用宿主的 `.xcodeproj` targets，只读引用、不回写宿主源码。升级宿主契约版本时重新构建引用并跑一次 `MacToolPluginTool test` 合规用例回归。

清单口径（`VoiceInputCatalog` 生成时逐字面对应内置插件，差异仅 ID 与命令集）：

| 字段 | 取值 |
| --- | --- |
| `id` | `com.folo.voiceinput`（独立包身份，与 `com.mactool.feature.*` 区分来源） |
| `manifestVersion` / `hostAPI` | `1` / `>=1.0.0 <2.0.0` |
| `execution` | `mode=process`，`protocolVersion=1`，`entrypoints` 两个架构键指向 `.app/Contents/MacOS/<Product>` |
| `activation` | `onStartup`（随宿主启用自动拉起，与内置插件一致） |
| `capabilities` | 复用既有 `input.post`（辅助功能按键注入与回车发送，与内置插件词汇对齐）+ 新增 `bluetooth.access`（BLE 扫描与连接）、`audio.output`（BlackHole 写入）、`keychain.write`（密码填充凭据读写）；每条带非空 `purpose` 中文说明（capabilities 无白名单校验，自创 ID 合法） |
| `contributions.commands` | `open`（打开面板/开始状态查看）、`settings`（打开设置窗口）；其余录音动作由设备按键经 BLE 特征驱动，不经宿主命令 |
| `contributions.menus` | 宿主菜单栏「插件」入口下的两条菜单项，`location` 用 `native-voiceinput` |

## 5 业务代码剥离清单

从 `mac/Sources/AIVoiceInput/` 拷入 `Feature/` 后，按下表处理。原则：核心链路（BLE→ADPCM→音频→注入）不动，只换外围的进程模型、权限身份与配置路径。

| 类别 | 文件 | 处理 |
| --- | --- | --- |
| 直接沿用 | `BLELink.swift`、`VoiceConnection.swift`、`ADPCM.swift`、`VoiceFrames.swift`、`AudioSink.swift`、`EngineAudioOutput.swift`、`KeyInjector.swift`、`RecordingClock.swift`、`Log.swift`（日志实现部分） | 原样拷入，接口不变 |
| 入口重写 | `AIVoiceApp.swift`（`@main` App + `MenuBarExtra` + `PanelView`） | 拆除 SwiftUI App 外壳：状态枚举 `TrayPhase` 与面板视图逻辑保留为插件自有窗口（`NSPanel` 非激活面板承载，不抢焦点、点外面自动收起）；连接状态展示在宿主菜单栏插件入口下以状态文字同步（见风险项）；`AppState` 的启停改为由 `activate`/`deactivate` 驱动 |
| 配置迁移 | `AppConfig.swift`、`Log.swift` 的 `configFile` | 配置目录改为插件数据目录 `~/Library/Application Support/MacTool-Data/plugins/com.folo.voiceinput/`；首次激活时若旧 `AIVoice/voice-config.json` 存在则复制一份（沿用内置插件的「保留旧文件、已存在不覆盖」口径），后续读写只认新目录 |
| 身份替换 | `PasswordInput.swift`（keychain service `com.folo.voice-input.passwords`） | 改为插件命名空间 `com.mactool.plugin.credentials.com.folo.voiceinput`（与宿主数据隔离约定对齐）；已保存的密码不自动迁移，用户在设置里重新绑定一次 |
| 需替换 | 登录自启（`packaging/` 的 LaunchAgent 脚本） | 整体删除：宿主 `onStartup` 激活即随 MacTool 登录项启动；宿主退出插件随之退出，不再需要崩溃自拉起脚本 |
| 需保留独立 | BlackHole 2ch 系统驱动 | 仍为系统级音频驱动，由用户单独安装，与插件包无关；插件激活时检测不到输出设备走既有 `audioIssue` 分支提示 |
| 保留调试 | `Forwarder.swift`、`AppShortcut.swift`、`QuotaMonitor.swift` 及三个配额探针、`PasswordSettingsView.swift`、`QuotaSettingsView.swift`、`SettingsView.swift`、`ShortcutRecorder.swift`、`AppAppearance.swift`、`VoiceTheme.swift` | 原样拷入；设置与配额窗口由插件进程自有窗口打开（`nativeWindows` 能力），不经宿主设置路由 |

## 6 权限与授权迁移

- 新插件 bundle id（建议 `com.folo.voiceinput`）是独立 TCC 身份：蓝牙需用户在首次激活弹窗中允许，辅助功能需在系统设置中为新插件手动开启。原独立 App 的授权不转移，此为 MacTool 全部插件的既有口径（见 [原生功能插件](native-feature-plugins.md) 安装一节），在插件 README 与宿主能力确认文案中明示。
- 独立 App 与插件包可共存安装，但**只可启用一方**：两者同时扫描同一 BLE 服务 UUID 会争抢设备连接。插件设置窗口应检测独立 App 进程在运行，给出提示并拒绝开始 BLE 扫描，避免无提示的静默失败。
- 密码填充的钥匙串条目留在旧命名空间，插件侧重新录入；卸载插件按宿主口径保留或清除凭据二选一。

## 7 构建与打包流水线

独立包自带 `build-plugin.sh`，流程镜像 `Scripts/build-native-plugins.sh` 的单插件子集（宿主明确不入包）：

1. 构建 `.app`（Release，`ARCHS="arm64 x86_64"`，ad-hoc 签名 `CODE_SIGN_IDENTITY=-`，通用二进制校验）。
2. `<app binary> --print-manifest > manifest.json` 生成清单（需预置 Info.plist 与编译期路径，清单内 `entrypoints` 指向包内相对路径）。
3. 用 MacTool 仓库构建出的 `MacToolPluginTool` 依次跑 `validate`、`package --arch macos-universal`、`verify`；`package` 输出即 `.mactool-plugin` 目录，`verify` 须在与打包相同的架构标识下通过（见[插件开发者指南](plugin-developer-guide.md)第 6 节的架构陷阱）。
4. `ditto -c -k --keepParent` 打成 `<kind>.mactool-plugin.zip`，产物目录需不存在或为空，已存在拒绝覆盖。

签名口径与宿主当前发布一致：ad-hoc 临时签名（开发模式 `verify` 通过）、清单不含发布者签名；后续如需 Developer ID + 公证，须等宿主侧签名验证器接入（指南第 1 节「待接入」项），本插件不预埋假签名。**工具新鲜度（阶段三实测）**：打包必须用与宿主源码同版构建的 `MacToolPluginTool`——复用宿主 `DerivedData` 旧二进制时，`--arch macos-universal` 不展开双架构声明，Release 包 `verify` 精确比对失败。独立包脚本改为每次增量构建工具到自身目录。版本起点 `1.0.0`：业务核心随独立 App 已实测成熟、插件化仅换宿主；载体风险由真机验收门槛与分级熔断覆盖。

## 8 安装、验收与回滚

**安装路径**：用户下载插件 ZIP → MacTool 菜单栏「插件管理… → 安装插件…」选择 ZIP → 核对能力声明 → 启用。宿主侧完整性校验与本节第 7 步的 `verify` 是同一口径的两段检查。

**验收清单**（须在可交互桌面 + 真实设备上逐项通过，非仅编译通过；处置分级：核心链路项不通过阻塞发布，次要项记录在案可带已知问题发布并在发布说明中透明公示）：

核心阻塞项：BLE 连接与录音出字、▼ 回车发送、宿主退出无残留进程、停用后命令拒绝。次要项：共存提示文案、面板窗口细节风格。

**自动化装配层**（阶段一已落地，进程内、临时目录，不碰真实用户数据）：`VoiceInputPlatformTests` 以生产口径的最小输入（`packages/<ID>/<版本>/manifest.json` + `plugin-management.json`）驱动宿主的 `PluginManagementStore` 与 `PluginMenuSnapshotBuilder`，断言「启用意图→菜单快照含可用条目」与「停用意图→条目禁用（`.pluginNotActivated`）」两条装配行为。GUI 点击状态栏图标的自动化经实测不可行：XCUITest 枚举不到生产宿主的 `NSStatusItem`（元素树无 statusBars），宿主自身的点击测试走 TestHost 的 `--ui-test-open-menu` 直开分支、生产宿主无此分支，当前会话上下文的 System Events 桥接亦拿不到 menu bar 2。此限制是工具枚举能力问题而非产品缺陷；装配快照即生产菜单的唯一数据源（[PluginMenuBuilder.swift:69](/Users/duanluyao/claude-workspace/MacTool/MacTool/App/PluginPlatform/PluginMenuBuilder.swift:69) `makeItems` 直接消费快照构建器结果），故逻辑覆盖成立，GUI 层仅在真机人工验收时目视确认。

| 环节 | 验收点 |
| --- | --- |
| 安装启用 | 宿主列表显示「运行中」、独立 PID；停用后命令被拒绝，卸载后菜单入口消失 |
| 权限 | 首次激活弹出蓝牙授权；辅助功能未开时按键注入降级提示且不崩溃 |
| BLE 链路 | 设备开机 ≤15s 自动连接；按住 ▲ 录音经 BlackHole 在微信输入法/ChatGPT 预设快捷键下出字；▼ 发送回车；OK 断开回广播 |
| 生命周期 | 停用插件即断开 BLE、停音频；宿主退出插件进程随之退出（无残留孤儿进程） |
| 数据 | 旧 `voice-config.json` 首次激活复制成功，后续修改热生效且不回写旧目录 |
| 共存 | 独立 App 在运行且插件尝试连接设备时，插件设置窗口明确提示二选一 |

**回滚**：独立包不触碰宿主源码与原独立 App，问题时停用/卸载插件、改用独立 App 即可恢复，无迁移回滚动作（配置新目录保留备查，旧目录从未被修改）。

## 9 关键风险与取舍

| 风险 | 说明 | 对策 |
| --- | --- | --- |
| 菜单栏状态展示降级（已决议接受） | 原独立 App 的 `MenuBarExtra` 图标（录音脉冲、状态圆点）在宿主菜单下无对应面，插件菜单项只能显示静态文字 | 连接/录音状态写入自有面板窗口与插件菜单项副标题；脉冲动画该效果放弃，不在宿主菜单上模拟 |
| 宿主契约耦合 | 独立包以 Xcode 工程引用 MacTool 的 `PluginSDK` / `ExtensionTransport` targets，宿主升级 `manifestVersion` 或协议版本时独立包需同步重编 | 引用关系锁定到具体仓库提交；每次宿主契约变更先在本包跑一遍 `validate` + 集成启用冒烟再发版 |
| TCC 归属（阶段二实测定性 + 已根治） | 宿主直接 exec entrypoint 时，内核按 responsible process（宿主本身）为插件定性 TCC；插件自身 bundle 的蓝牙描述不被采用，宿主 Info.plist 缺键时首次蓝牙访问即被 SIGKILL（崩溃报告 namespace=TCC 明文指名）。插件侧自 exec 实测无效（exec 不改变 responsible 定性，探针证实触发但报告不变） | 宿主本体 Info.plist 统一声明 `NSBluetoothAlwaysUsageDescription`（`project.yml` MacTool target，插件平台口径）。2026-12-11 真机验证：装新宿主后插件存活、BLE 扫描启动、配额探针正常 |
| stdout 污染（阶段二实测定性） | 独立 App 沿用 `freopen(stdout→日志文件)` 后，插件 activate 响应永不写出、此后 health.ping 亦无应答（channel 在 activate 期间 finalize），且 fd dup 备份实测救不了此组合（lsof 确认备份 fd 完好仍断）。testMode（不启业务、不 redirect）下同链路全通，病灶坐实在 freopen 与通道的时序组合 | 业务 `print` 全量改道 `Log.line` 写 stderr（19 处），打包态 redirect 只动 stderr；stdout 专供帧。入口仍保留 fd dup 备份作防御层。决定性证据：禁 redirect 的真业务冒烟 PASS（phase 回执正常）⇒ 正式改道后无门控复跑仍 PASS |
| 与独立 App 双跑争抢设备 | 见第 6 节 | 激活时检测同进程并弹窗提示，二选一由用户手动关掉另一方，插件不自动杀对方进程 |
| 激活期同步耗时 | 配置复制与旧数据迁移在 `activate` 内同步执行会拖慢宿主握手超时窗口 | 迁移放异步任务，激活先回执，业务监听待迁移完成后开始（参考内置插件 `migrateLegacyData` 的相同位置） |

## 10 分阶段计划

| 阶段 | 内容 | 产出 |
| --- | --- | --- |
| 一、骨架 | 建 `mactool-plugin/` 工程（XcodeGen 管理）：Runner、Catalog、`--print-manifest`、Instance 空壳（命令只回执不启业务）；跑通 `validate` / `package` / `verify` 与宿主安装启用冒烟；**真机前置验证蓝牙 TCC 弹窗归属插件 bundle**（归属错误在此阶段处理，不带入后续业务移植） | 可安装运行的空插件包 + TCC 归属结论 |
| 二、链路移植 | 第 5 节「直接沿用 + 保留调试」文件拷入并接上 `activate` 启停；配置路径与首次迁移落地 | BLE→BlackHole→按键注入端到端在插件进程内跑通 |
| 三、界面与权限 | 面板窗口、设置/配额/密码窗口接入；蓝牙与辅助功能授权引导；双跑检测提示 | 功能与独立版对齐，授权流程完整 |
| 四、验收发布 | 按第 8 节验收清单真机走查（核心项未过不发布，次要项带已知问题公示）；打包 ZIP 与安装说明；原独立 App 双轨保留一个版本周期（README 标注推荐路径），下个大版本按使用反馈评估下线 | 可分发插件包 v1.0.0 |

## 11 明确不做的事项

- 不修改 MacTool 宿主源码（Runtime / Catalog / `project.yml` 均不动）；如将来要收编为内置 feature，另行评审。
- 不移植 Python 调试版（`pc/companion/`）；该通道继续独立用于排障。
- 不改固件侧 GATT 协议（服务 UUID `df56f852-4348-4fe0-925f-803909a5ad09`、ADPCM 分片格式、状态机均保持，插件只是换了宿主）。
- 不处理签名验证器、Developer ID 发布流程（待宿主「待接入」项落地后统一跟进）。

