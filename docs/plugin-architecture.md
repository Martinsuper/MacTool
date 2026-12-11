# MacTool 插件化架构设计

> 目标架构方案 · 修订待审阅 · 2026-12-09

**MacTool = 轻量宿主 + 插件内核 + 平台服务 + 可安装插件。** 业务功能由插件提供，宿主通过统一契约组织入口、资源和调用。

## 1 整体架构

```plantuml
@startuml
 top to bottom direction
 skinparam componentStyle rectangle
 actor 用户 as U
 package 宿主应用 as Host {
   component "菜单栏与快捷键" as Entry
   component "设置与工具界面" as UI
   component 插件管理 as Manager
 }
 package 插件内核 as Kernel {
   component "发现与贡献注册" as Registry
   component "依赖与生命周期" as Runtime
   component "命令与服务路由" as Router
   component "任务与资源管理" as Tasks
 }
 package 业务插件 as Plugins {
   component "剪贴板 · 输入增强\n启动器 · 截图" as Features
   component "OCR · 翻译 · 上传 · 搜索" as Providers
   component "文本与图像工具\n自动化工作流" as Tools
 }
 package 平台服务 as Platform {
   component "剪贴板 · 屏幕 · 输入 · 窗口" as System
   component "权限 · 存储 · 凭据\n网络 · 诊断" as Infra
 }
 node macOS as OS
 U --> Host
 Host --> Kernel
 Kernel --> Plugins
 Plugins --> Platform
 Platform --> OS
@enduml
```

| 层   | 负责什么           | 不承担什么      |
| --- | -------------- | ---------- |
| 宿主  | 统一入口、界面容器、插件管理 | 具体功能和服务商逻辑 |
| 内核  | 注册、路由、启停、依赖、资源 | 业务规则和业务数据  |
| 插件  | 用户功能、处理工具、服务实现 | 宿主内部状态     |
| 平台  | 受管理的系统能力和基础设施  | 功能使用策略     |

上图表示逻辑调用层次。插件可以独立安装、配置和启停；禁用保留数据。新增外部插件通过已公开扩展点接入，无需修改或重编译宿主。

## 2 插件如何扩展系统

```plantuml
@startuml
 left to right direction
 skinparam componentStyle rectangle
 component 插件包 as Package
 component "清单与能力声明" as Manifest
 component 贡献注册表 as Registry
 component 命令 as C
 component "菜单与快捷键" as M
 component "设置与工具页面" as S
 component 服务实现 as P
 component 工作流 as W
 component "命令与服务路由" as Router
 component 插件执行器 as Execute
 Package --> Manifest
 Manifest --> Registry
 Registry --> C
 Registry --> M
 Registry --> S
 Registry --> P
 Registry --> W
 C --> Router
 M --> Router
 S --> Router
 P --> Router
 W --> Router
 Router --> Execute
@enduml
```

| 插件职责 | 例子         | 对外提供       |
| ---- | ---------- | ---------- |
| 功能   | 截图、剪贴板、启动器 | 命令、设置、交互界面 |
| 服务   | OCR、翻译、上传  | 带版本的服务契约   |
| 工具   | 文本整理、图像处理  | 带类型的输入和输出  |
| 自动化  | 多命令组合      | 触发条件、流程、结果 |

清单声明稳定 ID、版本、兼容范围、执行入口、激活条件、能力、依赖和贡献。命令、设置与服务 ID 均使用插件命名空间；冲突拒绝注册，禁止静默覆盖。

描述先注册，运行实例按需创建。打开静态设置、展示菜单不启动后台监听，也不触发系统授权。

## 3 插件在哪里执行

```plantuml
@startuml
 top to bottom direction
 skinparam componentStyle rectangle
 component 统一调用接口 as Router
 rectangle 宿主进程 {
   component 进程内执行器 as Native
   component 外部执行器 as Remote
   component 声明式工作流执行器 as Declarative
   component 共同构建的原生插件 as Official
   component 已授权命令节点 as Nodes
   component 通信与能力代理 as Broker
 }
 node 独立插件进程 {
   component 可安装插件 as Worker
 }
 Router --> Native : inProcess
 Router --> Remote : process
 Router --> Declarative : declarative
 Native --> Official
 Declarative --> Nodes
 Remote --> Broker
 Broker <--> Worker : 版本化消息
@enduml
```

| 执行方式          | 适用能力               | 边界                |
| ------------- | ------------------ | ----------------- |
| `inProcess`   | SDK 内嵌适配与开发测试 | Swift 接口；与宿主共享故障域，生产宿主不注册旧业务 |
| `process`     | 可安装功能、工具和 Provider | 独立进程；声明式 UI 或插件自己的原生窗口 |
| `declarative` | 配置和工作流             | 无自定义代码；节点调用统一路由   |

外部插件可新增工具页面和完整命令流程，通过表单、列表、表格、文本、图像和按钮组织交互。外部代码不动态加载到宿主，也不直接嵌入原生视图。

本机可执行插件采用显式信任模型。独立进程隔离故障；宿主能力代理管理宿主持有的资源，不构成任意原生代码的系统沙箱。

## 4 插件内核如何协作

```plantuml
@startuml
 top to bottom direction
 skinparam componentStyle rectangle
 component "PluginCatalog\n发现清单" as Catalog
 component "DependencyResolver\n解析依赖" as Resolver
 component "ContributionRegistry\n注册描述" as Registry
 component 命令与服务路由 as Router
 component "PluginRuntime\n按需激活" as Runtime
 component 执行器 as Execute
 component "TaskCoordinator\n跟踪操作" as Tasks
 component "PluginScope\n记录资源" as Scope
 component 停用时统一回收 as Release
 Catalog --> Resolver
 Resolver --> Registry
 Registry --> Router
 Router --> Runtime
 Runtime --> Execute
 Execute --> Tasks
 Runtime --> Scope
 Tasks --> Scope
 Scope --> Release
@enduml
```

- 必需服务形成无环依赖图，按依赖顺序启动、逆序停止；可选服务缺失只影响对应能力。
- Provider 优先使用用户明确选择；缺少确定选择时要求配置，不自动换云服务发送内容。
- 激活前预留贡献 ID，成功后整体发布处理器；失败撤销该次注册和资源。
- 停用必需服务前展示受影响插件；共享服务在仍有使用者时保持运行。

## 5 插件生命周期

```plantuml
@startuml
 state "未启用" as Disabled
 state "休眠" as Dormant
 state "启动中" as Starting
 state "运行中" as Active
 state "停止中" as Stopping
 state "故障" as Failed
 state "已卸载" as Removed
 [*] --> Disabled
 Disabled --> Dormant : 启用
 Dormant --> Starting : 命令或服务触发
 Starting --> Active : 启动成功
 Starting --> Stopping : 启动失败或取消
 Active --> Stopping : 空闲回收或停用
 Stopping --> Dormant : 回收完成且保持启用
 Stopping --> Disabled : 回收完成且已停用
 Stopping --> Failed : 清理失败或超时
 Failed --> Dormant : 确认无残留后恢复
 Dormant --> Disabled : 停用
 Disabled --> Removed : 卸载
 Removed --> [*]
@enduml
```

持续监听型插件可声明启动激活；其余插件按命令或服务调用激活。用户启用意图、运行状态、健康状态与权限分别管理。

```plantuml
@startuml
 start
 :停止接收新调用;
 :撤销热键与事件入口;
 :取消任务并废弃旧代次;
 :关闭运行界面并保存状态;
 :释放资源与服务租约;
 stop
@enduml
```

每个实例拥有运行代次和 `PluginScope`，跟踪热键、监听、Timer、窗口、任务和文件租约。启停按插件串行协调且幂等，旧代次回调不得进入新实例。

外部插件停止超时后撤销能力并终止进程。原生插件清理失败时阻止重复激活，提示重启。应用退出按依赖逆序清理，并设置统一总期限。

## 6 一次功能调用如何完成

```plantuml
@startuml
 actor 用户 as U
 participant 宿主入口 as H
 participant 命令路由 as K
 participant 插件执行器 as P
 participant "平台或服务" as S
 U -> H : 菜单、快捷键或页面动作
 H -> K : 命令 ID 与输入
 K -> K : 校验参数、权限和依赖
 K -> P : 按需激活并执行
 P -> S : 请求能力或调用 Provider
 S --> P : 结果或数据句柄
 P --> K : 进度与最终结果
 K --> H : 任务状态与结果视图
 H --> U : 展示结果与后续动作
@enduml
```

一次调用生成 `operationID`，关联调用者、插件代次、期限、取消和资源。终态为成功、失败、取消或结果未知，最终结果最多确认一次。

同一交互会话默认串行，独占屏幕交互由平台协调。副作用操作不默认重试；取消上传不能保证远端未收到文件，无法判断时显示结果未知。

## 7 业务插件与服务如何划分

```plantuml
@startuml
 top to bottom direction
 skinparam componentStyle rectangle
 package 功能插件 {
   component 剪贴板 as C
   component 输入增强 as I
   component 启动器 as L
   component 截图 as S
 }
 component "剪贴板与模拟输入能力" as Clipboard
 component "输入监听与事件投递能力" as Input
 component "应用发现与激活能力" as Apps
 component "屏幕采集与图像处理能力" as Capture
 interface "OCR 契约" as OCR
 interface 翻译契约 as Translation
 interface 上传契约 as Upload
 component "本机或网络 Provider" as O1
 component "多个翻译 Provider" as T1
 component "多个存储 Provider" as U1
 C --> Clipboard
 I --> Input
 L --> Apps
 S --> Capture
 S --> OCR
 S --> Translation
 S --> Upload
 O1 ..|> OCR
 T1 ..|> Translation
 U1 ..|> Upload
@enduml
```

| 插件   | 自有业务                  |
| ---- | --------------------- |
| 剪贴板  | 采集策略、历史、集合、搜索、短语、粘贴协调 |
| 输入增强 | 滚动策略、按键规则、录制、设备配置     |
| 启动器  | 应用目录、排序、动作和激活策略       |
| 截图   | 捕获会话、编辑模型、标注、长图、钉图、输出 |

服务契约与 UI 无关，统一描述输入、结果、进度、错误和取消。Provider 与账户配置分离，同一实现可配置多个账户；更换实现不改变调用方契约。

截图使用统一会话与服务模型，交互视图共享模型。预览与原图分离，导出保留原始尺寸和色彩信息。所有上传入口通过协调器记录历史，按操作 ID 去重；远端成功而历史保存失败仍是上传成功。

## 8 权限与数据归谁管理

```plantuml
@startuml
 top to bottom direction
 skinparam componentStyle rectangle
 component "插件及运行代次" as Plugin
 component 能力代理 as Gate
 component "校验身份、能力、用途和额度" as Check
 component 检查系统权限 as Permission
 component 系统操作与受管资源 as Platform
 component 本插件数据与设置接口 as Own
 component 凭据引用 as Credential
 database 系统凭据存储 as Keychain
 database 插件独立目录与数据库 as Store
 component 插件内核 as Kernel
 database 安装授权版本与绑定记录 as Catalog
 Plugin --> Gate
 Gate --> Check
 Check --> Permission
 Permission --> Platform
 Plugin --> Own
 Plugin --> Credential
 Credential --> Keychain
 Own --> Store
 Kernel --> Catalog
@enduml
```

- 系统权限与插件能力授权分别检查；授权只能由明确的用户动作触发，撤回后拒绝新调用。
- 插件拥有业务数据；内核拥有安装、授权和绑定元数据。跨插件访问走服务契约，不共享私有数据库连接。
- 密钥只保存于凭据设施，设置保存引用。停用保留数据，卸载和清除数据是独立操作。
- UI 与状态在 MainActor；数据库由所属 actor 串行访问，网络和图像处理使用后台执行域。

```text
Application Support/MacTool/
  platform/                       安装、授权和全局配置
  plugins/<plugin-id>/            业务数据、设置、schema
  packages/<plugin-id>/<version>/  只读插件包
  staging/                        安装与数据升级暂存
  runtime/                        临时资源
```

## 9 外部插件怎样通信

```plantuml
@startuml
 left to right direction
 skinparam componentStyle rectangle
 component 宿主执行器 as Host
 node 插件进程 as Process
 component 宿主代理 as Broker
 database 授权资源 as Resource
 artifact 诊断日志 as Logs
 Host --> Process : 启动与握手
 Host <--> Process : 标准输入输出\nJSON-RPC
 Process --> Broker : 能力请求与数据句柄
 Broker --> Resource
 Process --> Logs : 标准错误
@enduml
```

| 协议内容 | 约定                                                 |
| ---- | -------------------------------------------------- |
| 连接   | 宿主直接启动已验证入口，不经 shell，不监听公共端口                       |
| 消息   | JSON-RPC 2.0，UTF-8，`Content-Length` 帧；stdout 专用于协议 |
| 握手   | 核对插件 ID、版本、协议、契约和能力                                |
| 方法   | 初始化、激活、命令、服务、能力、资源读写、取消、健康和停用                      |
| 关联   | 请求 ID、操作 ID、运行代次、期限和参数                             |
| 大数据  | 句柄代理分块读写，Base64 块校验长度和摘要                           |
| 流控   | 原始块最多 256 KiB，每资源最多四个在途块，单帧最多 1 MiB                |
| 断开   | 能力令牌失效，未完成任务分类失败或结果未知                              |

宿主校验 schema、句柄归属、消息顺序和资源额度。进度可合并，流式内容保序且受背压约束；迟到消息不重复交付结果。协议不提供访问用户任意目录的能力句柄。

## 10 插件如何安装和更新

```plantuml
@startuml
 start
 :暂存插件包并校验完整性;
 :检查清单、平台、版本与依赖;
 :确认信任与能力授权;
 :停止受影响实例;
 :备份并准备数据;
 :切换包与数据版本;
 :按依赖恢复运行;
 if (健康检查通过？) then (是)
   :完成;
 else (否)
   :恢复兼容版本与数据;
 endif
 stop
@enduml
```

插件包包含 `manifest.json`、架构对应入口、资源、完整性信息和发布者签名。生产插件与显式开启的开发插件分开管理；路径穿越、身份不符、ID 冲突或兼容性失败均拒绝安装。

清单、宿主 API、通信协议、服务契约与业务 schema 分别版本化。安装更新按插件加锁，活动版本与数据切换写入恢复日志。回退必须同时满足数据兼容或恢复备份；新增能力必须重新授权。

生产宿主不携带内置业务。原有四项功能以独立应用进程插件分发，可独立安装、更新、停用和卸载。卸载先处理依赖，再删除包与贡献，数据按用户选择保留或清除。

## 11 代码依赖与开发边界

以下箭头表示源码依赖，区别于第 1 节的运行时调用关系。

```plantuml
@startuml
 top to bottom direction
 skinparam componentStyle rectangle
 component 应用组装入口 as Composition
 component AppHost as Host
 component FeaturePlugins as Feature
 component ProviderPlugins as Provider
 component PlatformServices as Platform
 component ExtensionTransport as Transport
 component PluginKernel as Kernel
 component PluginUI as UI
 component PluginSDK as SDK
 component ServiceContracts as Contracts
 component CoreTypes as Types
 Composition ..> Host
 Composition ..> Feature
 Composition ..> Provider
 Composition ..> Platform
 Composition ..> Transport
 Host ..> Kernel
 Host ..> UI
 Feature ..> UI
 Feature ..> SDK
 Provider ..> SDK
 Kernel ..> SDK
 UI ..> SDK
 Platform ..> SDK
 Transport ..> SDK
 SDK ..> Contracts
 Contracts ..> Types
@enduml
```

各节点是独立库或 Framework Target。组装入口绑定具体实现，其余代码依赖接口。插件不导入宿主或其他插件实现，平台与内核不认识业务 Controller。

`CoreTypes` 定义标识、错误和句柄；`ServiceContracts` 定义服务；`PluginSDK` 定义生命周期、能力和贡献；`PluginUI` 承载原生工厂及公共视觉组件。基础 SDK 不依赖 AppKit 和 SwiftUI。

开发者通过清单、执行器协议或原生工厂、配置 schema、服务契约和测试交付插件。SDK 提供打包、清单校验、模拟能力和契约测试工具。若新增功能必须修改宿主业务分支，应完善公开扩展点。

## 12 架构验收标准

| 场景  | 必须满足                       |
| --- | -------------------------- |
| 扩展  | 安装外部插件即可增加已声明的功能，宿主无需重新编译  |
| 空宿主 | 无业务插件时仍可安装、配置、诊断和退出        |
| 启停  | 正常停止资源归零；重复启停无重复注册或旧结果污染   |
| 权限  | 撤回后停止受影响能力，不擅自更换网络服务       |
| 故障  | 外部进程退出、协议异常和过量输出不会造成无限等待   |
| 更新  | 包与数据版本一致，失败可恢复，恢复流程可重复执行   |
| 输出  | 流式内容完整保序，图像元信息保留，上传结果未知可表达 |

日志关联插件、版本、运行代次和操作 ID，默认不包含正文、图像和密钥。插件管理页展示依赖、授权、健康状态和恢复动作；连续崩溃自动暂停激活。

契约测试覆盖原生与外部执行器的一致行为，集成测试覆盖安装、更新、权限和窗口，性能测试覆盖启动、常驻资源与大数据操作。并发、队列、期限和资源额度由统一策略约束，超过额度返回明确错误。


## 原有功能的独立分发

实现与操作说明见 [原生功能插件](native-feature-plugins.md)。`MacTool/App` 仅负责宿主；`Plugins/NativeFeatures/Runtime` 包含旧业务实现，由四个插件应用复用，宿主不依赖此库。各进程仅启动选定功能，通过标准输入输出 RPC 接受宿主生命周期与命令，原生 UI 由插件进程持有。系统权限按插件 bundle ID 申请，不继承宿主授权。进程隔离不等同于 macOS 沙箱：当前原生插件是受用户信任的本地代码。
