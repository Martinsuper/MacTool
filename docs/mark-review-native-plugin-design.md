# Mark Review 原生插件重写设计

## 1 背景与目标

Mark Review 目前是独立 Tauri 应用，安装在 `/Applications/mark-review.app`，以 `--mcp`
参数为 OpenCode 等 Agent 客户端提供 `review_markdown` / `open_markdown_file` 两个工具。
随着独立安装的 macOS 应用变多，统一管理（安装、升级、启停、卸载、版本跟随）不方便。

本设计将 Mark Review **原生重写**为 MacTool 插件（Swift 实现，位于 `Plugins/MarkReview/`），
功能与现行 Tauri 版对等；同时识别并补齐重写过程中暴露的 MacTool 插件机制短板。

目标：

1. 功能完全对等：MCP 工具语义、审阅窗口交互（编辑/渲染/批准/提出修改/保存）、
   多窗口、钉位槽位、评审列表、HTTP 桥接、进程注册表、CLI 转发全部保留。
2. 纳入 MacTool 插件生命周期：以 `.mactool-plugin` 包形式安装到
   `MacTool-Data/packages/com.mactool.feature.markreview/`，由 MacTool 统一管理；
   OpenCode 的 MCP 配置改指向包内 `current/` 路径，版本更新自动跟随。
3. 机制完善：趁重写把插件平台缺失的标准件补齐（SDK MCP 入口、main 模式公共助手、
   脚手架模板、parity 检查），使后续插件不再逐个手写。

非目标：不重写 Muya/KaTeX/Mermaid/PlantUML 渲染引擎本身（见 3.5）；不改动
PassVault/VoiceInput 的既有实现（新 SDK 能力先行供新插件使用，存量迁移另行评估）。

## 2 现状分析

### 2.1 Mark Review（Tauri 版）结构

仓库 `~/claude-workspace/mark-review`（Tauri + Vite，版本 0.2.0），同一二进制三种角色：

| 角色 | 入口 | 说明 |
| --- | --- | --- |
| GUI | 无参数启动 | Muya 编辑器窗口（多窗口，每评审一窗）、置顶 NSPanel、评审列表窗（inbox）、本地 HTTP 桥 |
| MCP Server | `--mcp` | stdio JSON-RPC 实现 MCP `2024-11-05`，仅是转发器：确保 GUI 在线后 HTTP POST 审阅请求 |
| CLI 转发 | `mark-review <file> [--wait]` | 已有 GUI 实例时把文件转发给它；否则以该文件为初始文档启动 GUI |

关键实现（`src-tauri/src/mcp.rs`、`bridge.rs`、`lib.rs`）：

- **窗口管理**：评审窗口用 NSPanel（level 25、`canJoinAllSpaces` + `fullScreenAuxiliary`、
  非激活面板，`orderFrontRegardless` 唤起不抢焦点）；窗口尺寸 1040×760；
  同时打开的评审窗口上限 6（超限窗口置 `over_limit`，前端提示一次）。
  主窗口关闭后 GUI 进程不退出，常驻提供桥接，下次唤起重建主窗口。
- **钉位系统**：3×3 共 8 个边角槽位（`SLOT_ORDER`：top-right、top-left、bottom-right、
  bottom-left、middle-right、middle-left、top-center、bottom-center）。
  钉住收为紧凑尺寸 440×620（边距 10pt，按槽位贴边；小屏幕下限 280×320），
  展开为屏幕 75%×80% 居中；未钉时几何记忆，取消钉位恢复记忆几何；
  程序化移动后 800ms 内抑制拖拽吸附；拖到槽位附近（距离 <48）自动吸附钉住。
- **层级降级**：全局左键监听，点击落在未钉窗口之外时将该窗口降级（退出置顶层级与
  全 Space 集合）；窗口被点击成为 key 时恢复 Regular 激活策略并恢复层级。
- **窗口状态持久化**：`~/.mark-review/window-state.json` 保存每窗口 meta；
  重启后仅主窗口恢复钉位（评审窗口不恢复）。
- **HTTP 桥**：仅绑 `127.0.0.1` 随机端口，端口与 PID 写 `~/.mark-review/server.json`。
  路由只有两个：`GET /api/health` → `{"ok":true}`；
  `POST /api/review`（请求体见 3.4）：等待模式阻塞至用户裁决后返回结果 JSON，
  非等待模式直接返回 `{"status":"opened"}`。
- **MCP 注册表**：`~/.mark-review/mcp/<pid>.json`（pid/started_at/exe），MCP 进程启动时
  登记并顺带清理残留，GUI 退出时遍历终止注册进程，MCP 进程正常退出时注销。
- **MCP 转发细节**：`ensure_gui_running` 先读 server.json 探活，不在线则当前 exe
  无 stdio 后台拉起 GUI 并轮询（150ms，超时 12s）；父进程死亡看门狗（5s 轮询 ppid
  变化即退出）、可选空闲回收（`MARK_REVIEW_MCP_IDLE_SECS>0` 才启用，默认关）、
  SIGTERM/SIGINT 直接 `_exit(0)`。
- **审阅提交语义**（`lib.rs submit_review`）：批准且有 file_path 时把编辑后内容写回原文件
  （写失败忽略）；结果经 pending 通道回给 HTTP 调用方；非主窗口提交后 1.2s 自动关闭；
  窗口在裁决前被关闭 → 结果 `status=cancelled`、批注「审阅窗口已关闭，该评审已取消。」；
  GUI 全体退出时未决请求统一以「审阅提交前窗口已关闭。」取消。

### 2.2 前端结构（`src/`，共约 2640 行）

- `main.ts`（673 行）：Muya WYSIWYG 编辑器全窗 + 顶部工具栏（打开/保存/全屏/钉位）+
  底部审阅坞（批注输入、确认通过/提出修改、状态徽标、提示文案、⌘Enter 提交）。
  渲染能力来自 Muya 内建（math/KaTeX、Mermaid、代码高亮）与图片工具栏。
- `diagram-zoom.ts`（575 行）：Mermaid/PlantUML/Vega 图表灯箱（缩放/平移/1:1），
  MutationObserver 自动给新渲染图表补放大按钮。
- `inbox.ts`（156 行）：评审列表窗，轮询 `get_review_list`，点击聚焦对应窗口、
  显示已等待时长与钉位/降级状态。
- Tauri 接口面（移植时需替换）：`invoke` 命令 11 个（见 3.5 表）、
  `listen('open-document')` 事件、`plugin-dialog` 的 open/save、`getCurrentWindow().label`、
  `isTauri` 环境探测（`'__TAURI_INTERNALS__' in window`）。
- `vite.config.ts` 有三个定制插件（Muya Mermaid 动态导入修复、Prism min 打桩、
  字体格式裁剪），移植时原样保留。

### 2.3 MacTool 插件机制现状与先例

- 插件形态只有一种：`execution.mode: process`，入口是懂宿主 stdio 协议的独立进程
  （Content-Length 帧 RPC，握手→activate→命令分派→deactivate→EOF 退出；
  入口装配在 `ExternalPluginProcessEntry.runStandardIO`）。
- 清单由插件 `--print-manifest` 自报；打包链：`--print-manifest` → `MacToolPluginTool
  validate` → `package`（生成 `.mactool-plugin` 与 integrity.json）→ `verify` → 安装进
  `MacTool-Data/packages/<id>/<version>/` + `current/`。
- 贡献类型：commands（带 input/output schema、effect、可选 `timeoutMs`）、menus、
  settings、workflows、服务提供/需求；激活事件 `onStartup` / `onCommand:<id>` /
  `onService:<contract>`。宿主按 CommandID 路由并在首个命令到达时按需激活插件进程
  （`ExternalCommandRouter`），菜单位置字符串由清单自报、宿主通用渲染。
- 既有原生插件先例：
  - **PassVault**（`Plugins/PassVault/`）：Swift GUI 守护 app 即入口，Rust 核心经 FFI
    链入同一二进制；MCP 工具 `pwb` 是包内 tiny C launcher（置环境变量后 exec 主二进制
    的 MCP 分支，分支必须在 AppKit 初始化之前且不污染 stdout）。这是「一个二进制
    多模式」的现成样板（宿主协议 / 守护 / MCP）。
  - **VoiceInput**（`Plugins/VoiceInput/`）：入口镜像「`--print-manifest` 最先短路、
    SIGPIPE 忽略、stdio fd 备份」三件套，打包脚本 `Scripts/build-voiceinput-plugin.sh`
    是最简打包模板（构建→ditto→re-sign→print-manifest→validate→package→verify→zip）。
- 机制短板（本设计 §4 逐项处理）：
  1. 没有 SDK 级 MCP stdio 入口：PassVault 靠手写 C launcher + 环境变量模式分流；
     新插件要做 MCP 必须从零重写一遍 JSON-RPC 分发与看门狗逻辑。
  2. `--print-manifest` 短路与 SIGPIPE 处理在每个插件 main 里手写重复。
  3. `MacToolPluginTool new` 的 swift 模板只是库式入口桩，不产出可构建的进程插件
     app 骨架（开发者指南第 1、12 节已诚实标注此缺口）。
  4. `check-plugin-target-parity.py` 只覆盖四个 NativeFeature 插件目标，
     PassVault/VoiceInput 等 process 插件目标不在检查面，漂移无报警。
  5. 长耗时命令（人工审阅等待）的期限上限需核对宿主默认值（贡献字段 `timeoutMs`
     已存在，见 §4.5）。

## 3 目标架构

### 3.1 身份与落点

| 项 | 值 |
| --- | --- |
| 插件 ID / Bundle ID | `com.mactool.feature.markreview` |
| 目标名 / Scheme | `MacToolMarkReviewPlugin` |
| 源码 | `Plugins/MarkReview/{Runner,Runtime,Contracts,Web,Generated}` |
| 产物 | `MacToolMarkReviewPlugin.app`（ad-hoc 签名、universal 双架构、LSUIElement） |
| 安装位置 | `MacTool-Data/packages/com.mactool.feature.markreview/<version>/` + `current/` |
| 插件版本 | `1.0.0` 起独立递增（与 Tauri 版 0.2.0 无关）；MCP serverInfo.version 用此版本 |
| 数据目录 | 继续沿用 `~/.mark-review/`（server.json、window-state.json、mcp/），与旧版数据兼容、便于排障 |

### 3.2 进程模式分流（镜像 PassVault 多模式二进制）

入口 `MarkReviewMain` 按参数顺序分流，MCP 分支必须在任何 AppKit 初始化之前：

1. `--mcp` 存在 → **MCP 转发器模式**：SDK MCP stdio 入口（§4.1）+ 转发逻辑（§3.4），
   不弹窗、不初始化 AppKit，stdout 只允许 MCP 帧。
2. `--print-manifest` 存在 → 输出清单 JSON 到 stdout 后退出（§4.2 公共助手）。
3. 其余 → **GUI / 宿主协议模式**：NSApplication（accessory 起步，主菜单含应用/文件/编辑/
   显示/窗口，与 Tauri 版菜单对等：`Cmd+Shift+L` 开评审列表）；启动 HTTP 桥并写
   server.json；装配宿主协议入口（`runStandardIO`，特性 `typedCommands`、
   `nativeWindows`）；处理 CLI 文件参数（转发已运行实例或以初始文档示主窗口）。

GUI 常驻模型与旧版一致：主窗口关闭不退出进程（继续提供桥接）；宿主停用插件或进程
stdin EOF 时走 deactivate 清理并退出。

### 3.3 组件划分（文件布局）

```
Plugins/MarkReview/
  Runner/MarkReviewMain.swift          # 模式分流 + 菜单装配
  Contracts/MarkReviewCatalog.swift    # 清单（ID/版本/能力/命令/菜单/激活）
  Runtime/
    MarkReviewInstance.swift           # NativePlugin + PluginModule（命令绑定）
    MarkReviewMCP.swift                # --mcp 转发器（ensure GUI/HTTP POST/注册表/看门狗）
    ReviewHTTPServer.swift             # 回环 HTTP 桥（Network.framework NWListener）
    ReviewWindowManager.swift          # 窗口/文档/pending/钉位/槽位/降级/徽标/状态持久化
    ReviewPanel.swift                  # NSPanel 子类（成为 key 时恢复激活）
    ReviewWebView.swift                # WKWebView 装配 + 消息桥注入
    WebBridgeHandler.swift             # 前端 invoke 命令的原生实现
    InboxWindowController.swift        # 评审列表窗
  Web/                                  # 移植的前端源码（见 3.5），构建产物 dist/ 不入仓库
  Generated/MacToolMarkReviewPlugin-Info.plist
  README.md                             # 结构与构建说明（仿 VoiceInput）
```

SDK 侧新增（§4）位于 `MacTool/ExtensionTransport/ProcessEntry/`：
`ExternalPluginMCP.swift`、`ExternalPluginMainModes.swift`。

### 3.4 数据与 IPC 契约（与旧版逐字对等）

文档与结果 JSON（字段名沿用 snake_case，保证 Agent 侧与脚本零感知）：

```jsonc
DocumentPayload  { "content": string, "file_path": string|null,
                   "title": string|null, "request_id": string|null }
ReviewRequest    { "content": string|null, "file_path": string|null,
                   "title": string|null, "wait_for_review": bool = true }
ReviewResult     { "status": "approved"|"changes_requested"|"cancelled"|"opened",
                   "content": string, "comment": string|null, "file_path": string|null }
ServerInfo       { "port": int, "pid": int }        // ~/.mark-review/server.json
WindowMeta       { request_id, pinned, slot, expanded, degraded,
                   saved_geometry:[x,y,w,h]|null, created_at, over_limit,
                   programmatic_move_until }        // ~/.mark-review/window-state.json
ReviewListItem   { label, title, pinned, slot, degraded, waiting_secs, state }
McpProcessInfo   { pid, started_at, exe }           // ~/.mark-review/mcp/<pid>.json
SlotOccupancy    { slot, label, title }
```

HTTP 桥（`ReviewHTTPServer`，绑 `127.0.0.1:0`，每连接独立线程/队列处理）：

| 路由 | 行为（与 bridge.rs 一致） |
| --- | --- |
| `GET /api/health` | 200 `{"ok":true}` |
| `POST /api/review` | 解析 ReviewRequest；content 缺省时读 file_path 文件；两者皆无 → 400 `{"error":"必须提供 content 或 file_path 之一"}`；文件读失败 → 400「无法读取文件 {path}：{err}」；JSON 解析失败 → 400「JSON 解析失败：{err}」 |
| 等待模式 | 建 pending 通道→建窗口→挂起至裁决；结果序列化为 ReviewResult JSON 返回 200；通道被取消关闭 → 500 `{"error":"审阅通道已关闭"}` |
| 非等待模式 | 建窗后立即返回 `{"status":"opened"}` |
| 其余 | 404 `{"error":"接口不存在"}` |

MCP 工具（名称、描述、schema、错误文案与旧版逐字一致；转发器逻辑见 Phase 5）：

- `review_markdown`：content/file_path 二选一必填（缺失时 isError 文本
  「必须提供 `content` 或 `file_path` 之一。」）、title 可选、wait_for_review 默认 true；
  成功时 text 内容为 HTTP 响应体原文（ReviewResult JSON 或 `{"status":"opened"}`）。
- `open_markdown_file`：file_path 必填（缺失 isError「缺少必填参数 `file_path`。」）、
  title 可选；等价于 wait=false 的 review_markdown。
- HTTP 状态 ≥400 → isError 文本 `Mark Review 返回 HTTP {status}：{resp_body}`。

宿主命令（manifest 贡献，菜单仅 open/inbox）：

| 命令 ID | 输入 | 输出 | 说明 |
| --- | --- | --- | --- |
| `…markreview.open` | `{file_path?, content?, title?}` | `{label, opened}` | 等价非等待打开；激活事件为 onCommand 本命令 |
| `…markreview.review` | 同上（不含 wait） | ReviewResult 对象 | 等待人工裁决；`timeoutMs` 设为人工级长超时（§4.5 核定值） |
| `…markreview.inbox` | `{}` | `{opened}` | 打开/聚焦评审列表窗 |
| `…markreview.status` | `{}` | `{running, windows, pending}` | 状态查询 |

能力声明：`files.read`（读取待审阅文件）、`files.write`（批准后写回原文件）、
`window.float`（窗口跨 Space 置顶）。

JSON 解析边界：StrictJSON 默认上限 1MiB 不足以承载大文档，MCP 与 HTTP 链路统一使用
放大的 bounds（字节数 ≤64MiB、单串 ≤16M 码点，深度沿用默认）并在 SDK 入口处集中定义。

### 3.5 前端移植方案（WKWebView + bridge shim）

保留全部前端源码与构建配置，仅替换 Tauri 接口面：

- 迁入文件：`index.html`、`inbox.html`、`public/{favicon.png,logo-44.png}`、
  `src/{main.ts,inbox.ts,diagram-zoom.ts,style.css}`、`vite.config.ts`（含三个定制插件）、
  `package.json`（保留 `@muyajs/core` 等依赖与原 `build`/`test` 脚本）。
- 构建改动：`vite.config.ts` 增加 `base: './'`（WKWebView 以 file URL 加载），
  产物 `Web/dist/` 由构建脚本生成、不入仓库，作为 optional resources 打入插件包。
- 接口 shim 新增 `src/bridge.ts`，导出与原导入同名的 `invoke`、`listen`、
  `getCurrentWindow`（返回注入的 label，原生打开对话框用 `openDialog`/`saveDialog`
  替代 `@tauri-apps/plugin-dialog` 的 `open`/`save`）：
  - 注入面：Swift 在文档开始前注入 `window.__MR_NATIVE__ = true`、
    `window.__MR_LABEL__` 与 `__MR_resolve/__MR_reject/__MR_emit` 回调；
    `invoke(cmd,args)` 生成自增 id，经 `webkit.messageHandlers.bridge` 发往原生，
    Promise 由原生回调兑现；`listen('open-document')` 注册表由 `__MR_emit` 派发。
  - `main.ts`/`inbox.ts` 的改动仅限导入行与环境探测
    （`'__TAURI_INTERNALS__' in window` → `window.__MR_NATIVE__ === true`），
    业务逻辑零改动，从而保证 UX 与渲染与现版一致（含 Muya 的 KaTeX/Mermaid、
    PlantUML 图片渲染、图表灯箱）。
- 非原生预览（浏览器直开 dist）仍可降级工作（全屏走 document API 等原有回退分支）。
- 备选纯原生编辑器路线（NSTextView 源码编辑）已评估否决：失去所见即所得，
  Mermaid/PlantUML/KaTeX 纯 Swift 实现成本与质量均不可接受。

### 3.6 窗口管理对等设计（`ReviewWindowManager`）

逐项移植 bridge.rs 语义到 AppKit（常量：上限 6、紧凑 440×620、边距 10、
展开 75%×80%、吸附距离 <48、抑制吸附 800ms、提交后 1.2s 关窗）：

- 每评审一窗（label `review-N` 递增；主窗 label `main`、列表窗 `inbox`）；
  窗口为 NSPanel 子类：level 25（`NSWindow.Level(rawValue: 25)`）、
  collectionBehavior=[.canJoinAllSpaces, .fullScreenAuxiliary]、非激活面板；
  唤起走 `orderFrontRegardless` 不激活；成为 key 时切 Regular 并激活应用、
  若曾降级则恢复层级（对等 `on_window_became_key`）。
- 钉位：`SLOT_ORDER` 首个空闲槽（`pin_next`）；手动指定槽位校验未知/占用错误文案
  与旧版一致（「未知槽位：{slot}」「槽位 {label} 已被 {label} 占用」）；
  紧凑几何按槽位贴边计算，屏幕 rect 取窗口所在显示器（`NSScreen` 按窗口中心定位）；
  拖拽结束时距目标槽位 <48 自动吸附（move 结束事件 + programmatic 抑制期）；
  取消钉位恢复 saved_geometry；展开/收起与旧版规则一致。
- 层级降级：全局左键监听（`NSEvent.addGlobalMonitorForEvents`），落点在窗口外时
  降级未钉窗口（level 降为普通、退出全 Space 集合）；成为 key 时恢复。
- Dock 徽标 = pending 数；窗口关闭时 pending 以 cancelled 结果兑现
  （文案见 §2.1）；插件停用/GUI 退出时全部 pending 以「审阅提交前窗口已关闭。」兑现。
- 状态持久化：`~/.mark-review/window-state.json` 全量保存 meta；启动时仅 `main`
  恢复钉位与几何（对等旧版），并清理孤儿 server.json 与 MCP 注册表残留。
- 列表数据：每窗提供 ReviewListItem（标题回退链：payload.title → 文件名 → 未命名；
  state 字段口径与旧版一致，实施时抄录 `review_list` 实现）供 inbox 前端轮询。

## 4 插件机制改进设计

### 4.1 SDK 标准 MCP 入口（新增 `ExternalPluginMCP.swift`）

在 ExtensionTransport 提供与插件无关的 MCP stdio 标准件，插件只声明工具与回调：

```swift
public struct ExternalMCPTool: Sendable {
    public let name: String
    public let description: String
    public let inputSchema: JSONValue
}

public typealias ExternalMCPToolHandler =
    @Sendable (_ name: String, _ arguments: JSONValue) async throws -> String

public struct ExternalMCPDispatcher: Sendable {
    public init(serverName: String, serverVersion: String,
                protocolVersion: String = "2024-11-05",
                tools: [ExternalMCPTool],
                handler: @escaping ExternalMCPToolHandler)
    /// 纯分发：通知（无 id）返回 nil；不可解析由调用方跳过。
    public func handle(_ message: JSONValue) async -> JSONValue?
}

public enum ExternalPluginMCP {
    /// 逐行 stdio 主循环（顺序处理，与旧转发器语义一致）；非法 JSON 行跳过。
    public static func run(dispatcher: ExternalMCPDispatcher,
                           input: FileHandle = .standardInput,
                           output: FileHandle = .standardOutput) async
    /// 父进程看门狗：ppid 变化时回调（插件负责注销与退出）。
    public static func startParentWatchdog(intervalSecs: UInt32 = 5,
                                           onParentReplaced: @escaping @Sendable () -> Void)
}
```

语义与旧 `mcp.rs` 对等并补强：`initialize` 回显客户端请求的 protocolVersion
（缺省回退 2024-11-05）、`ping` 返回 `{}`、未知方法回 JSON-RPC 错误 -32601
「未找到方法：{method}」、handler 抛错映射 `isError` 文本结果、tools/call 缺省
arguments 视为空对象。PassVault 的 pwb launcher 形态不动（其核心在 Rust 侧，
§4.1 只服务 Swift 插件），文档中标注新插件的推荐路径。

### 4.2 Main 模式公共助手（新增 `ExternalPluginMainModes.swift`）

- `printManifestIfRequested(arguments:makeManifest:write:)`：统一
  「`--print-manifest` 最先短路、输出后退出」三行样板（现 PassVault/VoiceInput
  各手写一份），返回 `notRequested/printed/failed` 三态供 main 决策。
- `ignoreSIGPIPE()`：吸收 VoiceInput 的实测教训（对端关管道时进程被信号杀死），
  MCP 与宿主协议两种模式都应调用。
- MarkReview 率先使用；PassVault/VoiceInput 后续可逐步迁移（不在本设计范围强制改造）。

### 4.3 PluginTool `new` 模板升级

现 swift 模板仅生成库式入口桩（§2.3）。新增模板类型 `swift-process`：
生成的骨架包含 `Runner`（三种模式分流：`--print-manifest`/`--mcp`/宿主协议）、
`Contracts`（清单样板）、`Runtime`（最小实例：status 命令回显）、
`project.yml` 目标片段说明与构建脚本模板、README 里的打包走查命令。
旧 `swift` 模板保留不动；模板内容由 `PackageToolTemplates` 生成，
并补模板合规测试断言（沿用 ComplianceRunner 的模板校验用例）。

### 4.4 parity 检查器扩展

`check-plugin-target-parity.py` 现只比对四个 NativeFeature 目标。改进：检查面
增加一组 process 插件目标（PassVault / VoiceInput / MarkReview），组内共性只比对
「编译设置 + 依赖形态 + sources 分组顺序」等同构项，插件特有项（桥接头、Lib 路径、
Web 资源）按白名单归一；或退而求其次：对未登记的插件形态目标打印提醒，
避免静默漏检。实施时二选一，优先做提醒（改动小、零误报），同构比对视结构差异再定。

### 4.5 长耗时命令期限核对（MECH-4 已审计，2026-12-14）

审计结论（证据见 `.helpers/oc-w1b-research-report.md` §1）：

- 清单 `timeoutMs` 仅有下限 `>=1`、无上限（`ManifestSchemas.swift:200`）；
  运行时硬上限 `ProtocolDeadlines.maxTotalBudgetMs = 3_600_000`（`ProtocolQuotas.swift:56`），
  由 CallOptions 守卫与 OperationCoordinator 双重把关。
- 有效预算 = `min(调用方预算, 清单 timeoutMs)`（`CommandRouter.swift:277-285`）：
  清单值是 cap 而非下限保证。机制层 30 分钟可达（调用方传 `>=1_800_000`），
  但默认无参入口硬编码 30 秒（`ProductionPluginActivator.swift:131-133`），
  管理页/工作流同为 30 秒——默认路径跑不通人工等待。
- 传输层与插件侧无额外计时器（生产 RPC 不传 timeout、入口只 await Handler），
  唯一硬时钟是宿主 `ManagedOperation` 截止期限。

机制修复 **MECH-8**（不动内核合成语义）：无参 `executeCommand`（`ProductionPluginActivator.swift:131-133`）
改为按目录贡献查询 `timeoutMs` 并夹紧到 `1...maxTotalBudgetMs` 作为调用方预算
（catalog 已在同文件带参重载中现成可用），缺省仍 30 秒。补对应单测。
`review` 不进宿主菜单，修复后经无参入口调用同样可等待人工裁决。

### 4.6 文档同步

- `docs/plugin-developer-guide.md`：新增「MCP 模式」一节（§4.1 用法 + 模式分流顺序纪律）；
  删除/修正第 1、12 节关于 swift 模板的「待接入」标注（与 §4.3 落地同步）。
- `docs/plugin-sdk-protocol.md`：新增 §15「插件 MCP 模式（非宿主协议面）」说明边界。
- `Plugins/MarkReview/README.md`：结构、构建、安装、与旧版数据兼容说明。

### 4.7 PluginTool 安装子命令（MECH-9，源自 G0 调研）

调研定版（`.helpers/oc-w1b-research-report.md` §2）：官方安装只有宿主管理页一条路
（选包→校验→信任确认→移入 `packages/<id>/<version>/`→写 `plugin-management.json` 记录；
安装本身不建 `current`，由启动扫描/激活前对齐相对软链）；`MacToolPluginTool` 无
`install` 子命令，脚本化安装与自动回归无入口。

机制改进 **MECH-9**：为 MacToolPluginTool 增加 `install <packageDir|zip> --data-dir <MacTool-Data>`
子命令，复刻管理页安装事务的非交互部分（完整性校验→落位→写管理记录），
开发包信任以显式参数（如 `--trust-development`）表达。实施前先做小范围设计确认：
复用 `PluginInstallTransaction` 的可行性（PluginTool 的依赖面）、记录文件 schema、
重复安装语义与管理页保持一致。Phase 7 安装 MarkReview 时以此命令验收。

## 5 任务拆分

说明：MR-* 为 MarkReview 任务，MECH-* 为机制改进任务；每项含主要文件与验证方式。
阶段内任务可并行，阶段间按依赖推进。

### Phase 0 — 设计确认（本文档）

| ID | 任务 | 验证 |
| --- | --- | --- |
| MR-0 | 本设计文档评审定稿（身份、数据目录兼容、版本起点、前端路线） | 文档合入后即冻结口径 |

### Phase 1 — SDK 机制（独立可交付）

| ID | 任务 | 主要文件 | 验证 |
| --- | --- | --- | --- |
| MECH-1 | MCP 分发器核心（纯逻辑） | `ExtensionTransport/ProcessEntry/ExternalPluginMCP.swift`（Dispatcher 部分） | 新增单元测试全绿（initialize/ping/tools/list/call 成功与抛错/未知方法/通知/缺省 arguments） |
| MECH-2 | MCP stdio 主循环 + 父看门狗 | 同上文件 | 单测 + 本地管道手测（printf 喂 initialize 拿回应） |
| MECH-3 | MainModes 助手（print-manifest 三态、SIGPIPE） | `ExtensionTransport/ProcessEntry/ExternalPluginMainModes.swift` | 单测覆盖三态 |
| MECH-4 | 长命令期限核对（§4.5 三处上限） | 只读核对，结论回填本文档 §4.5 | 结论明确：现有上限数值或需修复的点 |

### Phase 2 — 前端移植

| ID | 任务 | 主要文件 | 验证 |
| --- | --- | --- | --- |
| MR-1 | 迁入前端源码（html/src/public/vite.config/package.json）并加 `base: './'` | `Plugins/MarkReview/Web/**` | 目录齐备、依赖锁文件在位 |
| MR-2 | bridge shim（invoke/listen/dialog/label）+ main.ts/inbox.ts 最小改动 | `Web/src/bridge.ts`、`main.ts`、`inbox.ts` | `npm ci && npm run build && npx tsc --noEmit` 通过；原有 node 测试（如迁入）通过 |
| MR-3 | 明确 Web 构建产物边界（dist 不入仓库、optional resources） | `Web/.gitignore`（或仓库根规则）、构建脚本占位 | 干净检出下 xcodegen 不报错（Phase 3 验证） |

### Phase 3 — 插件骨架与打包链

| ID | 任务 | 主要文件 | 验证 |
| --- | --- | --- | --- |
| MR-4 | Contracts 清单（catalog）与 Runner 模式分流（先 stub 业务） | `Plugins/MarkReview/{Contracts,Runner}/**` | 构建产物 `--print-manifest` 输出与 catalog 一致 |
| MECH-5 | project.yml 新增目标 MacToolMarkReviewPlugin + scheme（镜像 VoiceInput 块） | `project.yml`、`Plugins/MarkReview/Generated/*-Info.plist` | `xcodegen generate` 成功；`python3 Scripts/check-plugin-target-parity.py` 通过（§4.4 提醒扩展一并） |
| MR-5 | 打包脚本（前端构建→xcodebuild 双架构→re-sign→validate→package→verify→zip） | `Scripts/build-markreview-plugin.sh` | 脚本端到端产出 `dist/markreview-plugin/*.mactool-plugin(.zip)` 且 verify 通过 |
| MR-6 | 插件 README | `Plugins/MarkReview/README.md` | 与 VoiceInput README 结构对齐 |

### Phase 4 — 窗口与 WebView（核心体验）

| ID | 任务 | 主要文件 | 验证 |
| --- | --- | --- | --- |
| MR-7 | 窗口管理器骨架：多窗口/main/inbox 生命周期、文档存储、pending 通道 | `Runtime/ReviewWindowManager.swift` | status 命令返回窗口表；开/关窗不泄漏 pending |
| MR-8 | NSPanel 与 WKWebView 装配（含注入脚本、导航策略、外链走系统浏览器） | `Runtime/{ReviewPanel,ReviewWebView}.swift` | 手动冒烟：打开含公式/Mermaid/PlantUML 的样本文档能渲染；编辑后 dirty 态正确 |
| MR-9 | WebBridge 命令对等：11 个 invoke 命令 + open-document 事件 + 对话框 | `Runtime/WebBridgeHandler.swift` | 逐项冒烟：打开/保存/全屏/提交批准回传/提交修改回传/窗口关闭 cancelled |

### Phase 5 — HTTP 桥与 MCP 转发器（Agent 链路）

| ID | 任务 | 主要文件 | 验证 |
| --- | --- | --- | --- |
| MR-10 | ReviewHTTPServer（NWListener）+ server.json 生命周期 | `Runtime/ReviewHTTPServer.swift` | curl health/review（等待与非等待/三种错误文案）逐项对等 |
| MR-11 | MCP 转发模式：ensure GUI（探活→拉起→12s 轮询）、POST 转发、注册表登记/注销、看门狗与空闲回收 | `Runtime/MarkReviewMCP.swift`（用 MECH-1/2） | python MCP 探针全序列通过：initialize/tools/list/tools/call(open)；杀 GUI 后自动拉起；父进程消失后自退 |
| MR-12 | CLI 转发模式（文件参数/--wait） | `Runner/MarkReviewMain.swift` | 有实例/无实例两路径各冒烟一次 |

### Phase 6 — 完整对等（钉位/列表/持久化）

| ID | 任务 | 主要文件 | 验证 |
| --- | --- | --- | --- |
| MR-13 | 钉位槽位：pin/unpin/expand（几何公式与常量抄录 bridge.rs）、拖拽吸附、占用校验 | `Runtime/ReviewWindowManager.swift` | 象棋盘逐项手动冒烟 + occupancy 接口返回正确 |
| MR-14 | 层级降级/恢复（全局点击监听、成为 key 恢复）、Dock 徽标 | 同上 + `Runtime/ReviewPanel.swift` | 点击外部应用降级、点回窗口恢复的手动冒烟 |
| MR-15 | 评审列表窗（inbox 数据口径、聚焦、等待时长、over_limit 提示） | `Runtime/InboxWindowController.swift` | 多窗并行下列表内容与旧版口径一致 |
| MR-16 | 窗口状态持久化（仅 main 恢复）+ 数据目录兼容（~/.mark-review） | `Runtime/ReviewWindowManager.swift` | 重启恢复主窗钉位；旧版遗留文件可读 |
| MR-17 | 应用菜单与快捷键对等（Cmd+Shift+L 等） | `Runner/MarkReviewMain.swift` | 菜单走查 |

### Phase 7 — 宿主集成与安装

| ID | 任务 | 主要文件 | 验证 |
| --- | --- | --- | --- |
| MR-18 | 安装到 MacTool-Data（先核对官方安装路径：PluginTool 子命令或宿主 UI 安装流，见 §6） | 安装产物 + 版本目录/`current/` 布局 | `MacTool-Data/packages/com.mactool.feature.markreview/current/` 内容与 integrity 一致 |
| MR-19 | 宿主协议冒烟（仿 `Plugins/VoiceInput/Scripts/rpc_smoke.py`）：握手→open→status→inbox→deactivate | `Plugins/MarkReview/Scripts/rpc_smoke.py` | 脚本退出 0 |

### Phase 8 — 切换、收尾与机制文档

| ID | 任务 | 主要文件 | 验证 |
| --- | --- | --- | --- |
| MR-20 | 切换 OpenCode MCP 配置到包内 `current/` 路径（先备份配置） | `~/.config/opencode/opencode.json`（备份文件留痕） | `opencode mcp list` 全绿；真实 Agent 调用 review_markdown 走通（含人工点通过） |
| MR-21 | 卸载旧应用并核对其他客户端引用（grep 旧路径的 MCP 配置，如 ~/.claude.json） | `/Applications/mark-review.app` | `opencode mcp list` 仍全绿后移除；残留引用清单向用户报告 |
| MECH-6 | PluginTool `new` 新增 `swift-process` 模板（§4.3） | `MacToolPluginTool/PackageToolTemplates.swift` + 合规测试 | `new` 生成骨架可构建、`test --mode all` 通过 |
| MECH-7 | 文档同步（§4.6 三处） | `docs/plugin-developer-guide.md`、`docs/plugin-sdk-protocol.md` | 文档与实现一致（模板口径已更新） |
| MR-22 | 全量收尾：swiftlint/swiftformat、parity 检查、MacToolCoreTests 回归、宿主 build-and-run 冒烟 | 全量 | 各项命令退出 0；清单逐项打勾 |

### 5.1 并行工作流拆分（轨道 / 批次 / 依赖）

除 Phase 划分外，任务按「轨道」并行推进：先冻结跨轨道接口契约（T0），
各轨道在各自文件边界内独立工作，批次节点统一集成验证。
文件所有权约定：同一文件只有一个轨道可写，跨轨道只经契约接口交互。

**T0 契约冻结（主会话先行，解锁全部并行）**

| ID | 任务 | 产出 | 解锁 |
| --- | --- | --- | --- |
| T0.1 | 窗口管理器公共接口（建窗/pending 兑现与取消/列表/钉位状态）以协议存根落盘 | `Plugins/MarkReview/Runtime/MarkReviewInterfaces.swift`（仅签名） | D、E 并行开发 |
| T0.2 | WebBridge 协议表（11 个 invoke 命令签名 + 事件 + 对话框，§3.5） | 本文档 3.5 表细化为逐命令签名 | B、D 并行 |
| T0.3 | Catalog 四命令的输入/输出 schema 定稿 | `MarkReviewCatalog` 草案字段 | C、E、宿主冒烟并行 |

**轨道划分**

| 轨道 | 任务 | 文件边界 | 前置 | 内部并行 |
| --- | --- | --- | --- | --- |
| A SDK 机制 | MECH-1（分发器）、MECH-2（循环+看门狗）、MECH-3（MainModes）、MECH-4（期限核对） | `MacTool/ExtensionTransport/**`、`MacToolCoreTests/Platform/ExternalPluginMCPTests.swift` | 无（API 已在 §4.1/4.2 定型） | MECH-1/3/4 并行，MECH-2 接 MECH-1 |
| B 前端移植 | MR-1、MR-2、MR-3 | `Plugins/MarkReview/Web/**` | T0.2 | 链内串行，与其余轨道全并行 |
| C 骨架与打包 | MR-4、MR-5、MR-6、MECH-5 | `Plugins/MarkReview/{Contracts,Runner,Generated}/**`、`project.yml`、`Scripts/build-markreview-plugin.sh`、`Scripts/check-plugin-target-parity.py`（仅 MECH-5 提醒扩展） | T0.3 | C1 与 MECH-5 并行，C2/C3 接 C1 |
| D 窗口与 WebView | MR-7、MR-8、MR-9 | `Plugins/MarkReview/Runtime/{ReviewWindowManager,ReviewPanel,ReviewWebView,WebBridgeHandler}.swift` | C1（目标存在）、T0.1，渲染验证接 B3 | MR-7 与 MR-8 并行，MR-9 接两者 |
| E HTTP 与 MCP | MR-10、MR-11、MR-12 | `Plugins/MarkReview/Runtime/{ReviewHTTPServer,MarkReviewMCP}.swift`、`Runner/MarkReviewMain.swift`（仅模式分流段，与 C 串行 owns） | T0.1；MR-11 接 MECH-2 | MR-10 可对假管理器接口先行，MR-12 接 MR-11 |
| F 对等功能 | MR-13、MR-14、MR-15、MR-16、MR-17 | `Runtime/ReviewWindowManager.swift`（与 D 同文件，F 阶段独占）、`InboxWindowController.swift`、`Runner` 菜单段 | D 完成 | MR-13/15 并行起步，MR-14/16/17 随后 |
| G 集成研究 | MR-18 前置核对、MR-19 冒烟脚本 | 只读研究 → `.helpers/` 报告；`Plugins/MarkReview/Scripts/rpc_smoke.py` | 无（研究立即并行）；脚本接 C2 存根 | 与所有轨道并行 |
| H 机制文档与模板 | MECH-6（swift-process 模板）、MECH-7（文档三处） | `MacToolPluginTool/PackageToolTemplates.swift`、`docs/plugin-*.md` | MECH-6 接 D 的实测形态；MECH-7 文档章接 A | MECH-7 可与 D/F 并行起草 |
| I 集成切换 | MR-18（安装）、MR-20（切换配置）、MR-21（卸载旧版）、MR-22（全量回归） | `MacTool-Data` 安装产物、opencode 配置 | C4 打包回路、G 研究结论、E/F 验证 | I 内部串行（末段汇合） |

**执行批次（波次）**

| 波次 | 并行任务 | 汇合验证点 |
| --- | --- | --- |
| W1 | MECH-1、MECH-3、MECH-4 ∥ MR-1 ∥ C1+MECH-5 ∥ G0 安装路径研究 | SDK 分发器/助手单测绿；清单草案过 ManifestValidator；研究结论回填 §6 |
| W2 | MECH-2 ∥ MR-2 ∥ C2+C3（按已定 SDK/Web 契约编码）∥ MR-19 冒烟脚本（对存根） | MCP 循环管道手测；前端构建产物产出；插件骨架可构建 |
| W3 | MR-3 ∥ C4 打包回路（前端 optional 资源接入）∥ MR-7+MR-8 ∥ MR-10（假管理器）∥ MECH-7 起草 | PluginTool verify 通过；窗口能开能渲染（stub 数据） |
| W4 | MR-9 ∥ MR-11 ∥ MR-12 ∥ MR-13 ∥ MR-15 起步 | WebBridge 全命令冒烟；MCP 探针全序列；HTTP 错误文案逐项对等 |
| W5 | MR-14、MR-16、MR-17 ∥ MECH-6 ∥ MR-18 安装 | 钉位/降级/列表/持久化手动冒烟表过；模板生成骨架可构建；插件装入 MacTool-Data |
| W6 | MR-19 运行 ∥ MR-20 切换 ∥ MR-21 卸载旧版 ∥ MECH-7 定稿 ∥ MR-22 全量回归 | §7 验收清单全绿（见收尾检查） |

**关键路径**：T0 → C1 → C2/C4 → D(MR-7/8/9) → E(MR-11) → W6 切换。
其余轨道（A 的 MECH-3/4、B 链、G 研究、H 文档）不在关键路径上，延迟只影响汇合点质量不影响主链推进。

**资源分配建议**（遵循 `AGENTS.md` 的 hc 代理规则：最多 3 个并发 helper，
opencode 仅用 `glm-5.3-flash` / `deepseek-v4.1-flash`，agy 仅复杂任务）：

| 执行者 | 轨道 | 理由 |
| --- | --- | --- |
| 主会话 | T0、C、D、E、F、I（Swift 核心与集成） | 架构敏感、跨文件耦合最高 |
| helper-oc1（opencode，glm-5.3-flash） | B 前端移植 | 机械性移植 + 构建验证，文件边界独立（`Web/**`） |
| helper-oc2（opencode，deepseek-v4.1-flash） | W1 的 MECH-4 核对 + G0 安装研究（只读报告），W2 起转 MECH-6 模板/文档辅助 | 研究型任务，产出报告主会话核对后回填 |
| as-needed（agy） | 仅当 A 轨道 SDK 实现需要复杂重构时 | 按 AGENTS.md「复杂任务」定义启用，默认不用 |

每个 helper 任务文本须限定文件边界与验收命令，报告写入 `.helpers/<name>-report.md`，
主会话逐项核对 diff 后才合入。

## 6 风险与未决项

| 项 | 说明 | 处理 |
| --- | --- | --- |
| 安装路径已定（MECH-9 待补 CLI） | 官方仅宿主管理页安装（选包→校验→信任确认→落位 `packages/<id>/<version>/`→写 `plugin-management.json`；`current` 为相对软链，由启动扫描/激活前对齐，安装动作本身不创建）；PluginTool 无 install 子命令（证据见 §8 W1 记录） | Phase 7 首选 UI 安装；同阶段以 MECH-9 的 `install` 子命令做脚本化安装并与 UI 路径产物对齐核验；禁止手工拼装管理记录绕过 integrity |
| 长命令期限上限 | 人工审阅等待可能超过宿主默认期限（§4.5） | Phase 1 核对，必要时机制修复 + 测试 |
| WKWebView 动态分块 | Muya 的 Mermaid/Prism 为动态 import 分块，file URL 下相对路径解析需实测（vite base './'） | Phase 2 以真实构建产物本地加载验证，失败则改用自定义 URL scheme 供给资源 |
| NSPanel 焦点模型 | 非激活面板 + 成为 key 切 Regular 的组合对编辑器键盘输入敏感（PassVault 编辑菜单教训） | Phase 4 冒烟重点：粘贴/撤销/快捷键逐项核 |
| StrictJSON 上限 | 默认 1MiB 会拒绝大文档（MCP 参数、HTTP 体、pending 结果） | §3.4 放大 bounds 集中定义，Phase 1/5 验证大文档（数 MB）往返 |
| TCC 归属 | 宿主 exec 插件时 TCC 按宿主定性（VoiceInput 实测教训）；本插件无特殊 TCC 需求（无沙盒、文件经用户对话框选择） | 仅声明 documents 相关用途串（如需）时注意宿主 plist |
| 旧版残留进程 | 切换期间旧 /Applications 版与新版可能同时响应 server.json（同数据目录） | 切换顺序：先停旧版 MCP 连接（opencode 重连）→ 装新版 → 改配置 → 验活 → 卸载旧版 |
| 模板升级范围 | `swift-process` 模板若被合规测试锁定内容，升级需同步测试期望 | Phase 8 按现有测试口径调整，不硬改断言绕过 |

## 7 验收标准（与现版对等清单）

- [ ] MCP：`opencode mcp list` 显示 mark-review connected；Agent 调用两个工具的
      参数/返回/错误文案与旧版逐字一致；GUI 未启动时自动拉起（≤12s）；父进程消失自退。
- [ ] 审阅：批注为空提交=`approved`（且写回原文件）、填写批注=`changes_requested`、
      ⌘Enter 规则、提交后 1.2s 关窗、窗口提前关闭=`cancelled` 结果。
- [ ] 编辑器：Muya 所见即所得、KaTeX 公式、Mermaid 图、PlantUML 图、图表灯箱、
      代码语言选择/表格/链接工具栏等现版能力不回退。
- [ ] 窗口：多窗并行（>6 提示）、8 槽位钉位/吸附/展开/几何恢复、点击外部降级、
      成为 key 恢复、Dock 徽标、主窗关闭保活、重启仅主窗恢复钉位。
- [ ] 列表窗：条目/等待时长/钉位状态与点击聚焦正确（Cmd+Shift+L 可达）。
- [ ] 宿主：MacTool 插件页可见本插件（菜单 `native-markreview` 含打开/评审列表）、
      四条命令经宿主分发可用；停用插件后窗口与 pending 正确收尾。
- [ ] 机制：SDK MCP 新入口有单测覆盖；`new --template swift-process` 产出可构建骨架；
      parity 检查对未登记插件目标 give 提醒（或完成同构组）；开发者指南与协议文档已同步。
- [ ] 仓库纪律：swiftlint/swiftformat 无新增告警；MacToolCoreTests 全绿；
      `check-plugin-target-parity.py` 通过；旧 `/Applications/mark-review.app` 已移除且
      OpenCode/其他客户端无悬空引用。

## 8 执行进度

执行纪律：按波次并行、每波验收通过才进下一波；helper 模型为
`opencode-go/muse-ember-1.1-free`（与主会话相同，用户指定）。

### W1（2026-12-14）验收通过

| 任务 | 结果 | 证据 |
| --- | --- | --- |
| T0.1 契约存根 | 完成 | `Runtime/MarkReviewInterfaces.swift`（文档/结果数据类型 + `ReviewPresenting` 协议） |
| T0.3 / C1 清单与目标 | 完成 | `MacToolMarkReviewPlugin` 目标+scheme、Catalog、`--print-manifest` 输出经解析核对（id/版本/激活/四命令含 review timeoutMs=1800000/菜单 location） |
| MECH-1 MCP 分发器 | 完成 | `ExternalPluginMCP.swift` Dispatcher；新增 12 条单测（含 MECH-3 三态）全绿（PluginPlatform scheme） |
| MECH-2 MCP 循环+看门狗 | 代码完成（W1 提前），验证待 W2 探针 | 同文件 `run`/`startParentWatchdog`；W2 用构建产物 `--mcp` 管道探针验收 |
| MECH-3 MainModes 助手 | 完成 | `ExternalPluginMainModes.swift`，单测覆盖三态；新插件 SPI+SIGPIPE 已采用 |
| MECH-4 期限审计 | 完成 | `.helpers/oc-w1b-research-report.md` §1；结论与修复设计见 §4.5（新任务 MECH-8） |
| MECH-5 parity 提醒 | 完成 | 脚本输出 WARN 列出未登记目标（MarkReview/PassVault/VoiceInput），EXIT 0 |
| MR-1/MR-2 前端迁入+shim | 完成 | helper 报告 `.helpers/oc-w1a-web-report.md`；主会话复验：`npm ci` 干净、`tsc --noEmit`、`vite build` 全过，Tauri 引用零残留；bridge 契约要点：JS 安装 `__MR_resolve/__MR_reject/__MR_emit`，Swift 侧注入 `__MR_NATIVE__/__MR_LABEL__` 并注册 `bridge` handler（见报告 §3 偏差 3） |
| G0 安装路径研究 | 完成 | 同上报告 §2；结论回填 §4.7/§6（新任务 MECH-9） |

W1 遗留转后续波次：MECH-8（无参预算回退清单 timeoutMs）、MECH-9（PluginTool install 子命令，Phase 7 前）、
源仓库 `tests/` 未迁入 Web（`npm test` 在 Web 内空跑，报告已明示；如需在移植后代码上恢复测试，另行立项）。

### W2（2026-12-14）验收通过

| 任务 | 结果 | 证据 |
| --- | --- | --- |
| MECH-2 MCP 循环+看门狗 | 完成 | 构建产物 `--mcp` 管道探针全序列 PASS（initialize 回显版本、通知跳过、tools/list 两工具、stub isError、未知方法 -32601、EOF 干净退出 0） |
| MECH-8 无参预算回退 | 完成 | `ProductionPluginActivator.noArgBudgetMs`（声明值夹紧 1...3_600_000，缺省 30s）+ 单测 `testNoArgBudgetMsFollowsDeclaredTimeout` 通过（MacTool scheme）；内核合成语义未改 |
| MR-5/C3 打包脚本 | 完成 | `Scripts/build-markreview-plugin.sh`（前端构建→双架构构建→validate→package→verify→zip） |
| C4 调试打包回路 | 完成（Release universal 正式回路在 W3） | `--debug` 端到端：validate/package/verify 全过，404 文件（含 Web/dist 产物） |
| MR-19 宿主冒烟脚本 | 完成 | `Plugins/MarkReview/Scripts/rpc_smoke.py`，helper 与主会话复跑均 SMOKE: PASS；注意 open 预期 invalidState 的断言在 W3 接入真实窗口后须同步更新 |
| MECH-7 文档 | 完成 | 协议文档新增 §15、开发者指南新增 §3.4，纯新增 118 行 0 删除，主会话逐行核对与实现一致 |
| MR-3 产物边界 | 完成 | `Web/.gitignore`（node_modules/）；dist 由根规则忽略 |

附带发现（未顺手改，留待相应波次）：`MarkReviewMain.swift` 头注释的模式顺序与代码不一致（W3 修正）；
开发者指南 §3.1/3.2 的 `plugin.lock` 交叉引用「见第 9 节」应为第 10 节（既有笔误）；
协议文档首行目标规范口径与第 15 节已落地实现之间留待维护者决定是否加豁免半句。

波次调整：MR-2 已在 W1 随前端迁入完成；MECH-6（swift-process 模板）提前到 W3 与窗口轨道并行。

### W3（2026-12-14）验收通过

| 任务 | 结果 | 证据 |
| --- | --- | --- |
| MR-7/8/13/14/15/16 窗口管理器+Panel+WebView（含钉位几何/吸附/降级/列表窗/持久化提前并入） | 完成 | AX 探针：窗口以文档标题出现、frame 1040×792；HTTP 探针：health/review 非等待打开、400×2 与 404 文案逐字对等、等待模式阻塞、关窗得 `cancelled` 结果（批注「审阅窗口已关闭，该评审已取消。」）与旧版一致、EOF 干净退出 0 |
| MR-9 WebBridgeHandler 命令全集 | 完成 | 11 个 invoke 命令 + dialog_open/dialog_save + open-document 事件面已实现；批准点击路径未自动化（WKWebView 内按钮在当前环境无自动化手段），列入 W6 人工走查 |
| MR-10 HTTP 桥 | 完成 | NWListener 回环桥 + server.json 生命周期；错误文案/状态码与旧版一致（探针复验） |
| MR-19 smoke 更新 | 完成 | open 改真实建窗断言（{label: review-*, opened}），SMOKE: PASS |
| MECH-6 swift-process 模板 | 完成 | `--template swift-process` 生成六文件骨架（Runner 三态含可运行 MCP echo、Contracts、Instance、README、plugin.lock）；helper 全量 45 测试通过，主会话复跑 PackageToolCommandTests 21/21 |
| 前端源测试移植 | 完成 | `Web/tests/review-lifecycle.test.mjs` 适配 bridge 桩，6/6 通过（主会话复跑 `npm test` 确认非空跑）；install-macos 测试不移植（指向源仓脚本） |
| C4 Release 通用打包 | 完成 | `build-markreview-plugin.sh --release` 端到端：validate/package/verify 通过（402 文件，macos-universal），产物 lipo 确认 x86_64+arm64 |
| 代码纪律 | 通过 | 新增 Swift 文件 swiftlint 无 error（管理器类体超长已通过抽出 ReviewSlots 修复）、swiftformat 0 待格式化 |

进入 W4 的已知形态问题（本波次设计决策）：

- GUI 进程寿命绑定 stdin EOF：MCP 转发器以 null stdio 拉起的 GUI 会立即退出。
  W4 按 stdin 类型分流：FIFO=宿主协议模式（EOF 退出），其余=独立 GUI 模式（常驻）。
- 双实例 server.json 竞争：W4 以 flock 选主（`~/.mark-review/server.lock`），
  从模式经 HTTP 转发到主实例（新增内部端点 `/api/status`、`/api/open-inbox`、`/api/focus`）。
- 截图验收受本机录屏 TCC 限制不可用，以 AX 树证据替代；视觉走查列入 W6 人工清单。

### W4（2026-12-14）验收通过

| 任务 | 结果 | 证据 |
| --- | --- | --- |
| MR-11 MCP 转发器完整实现 | 完成 | 端到端探针全过：校验错误文案逐字、自动拉起 GUI、`wait=true` 关窗得 cancelled 结果、MCP 退出后 GUI 独立存活且健康。期间定位并修复 HTTP 累积器分包完成判定 bug（头解析后正文分段到达永不完成，URLSession 分段发送必触发、curl 单包不触发） |
| MR-12 CLI 转发 | 完成 | 二进制带文件参数转发给在跑 GUI 并退出 0；`--wait` 时关窗后 stdout 打印 cancelled JSON |
| 单例选主（flock+远程转发） | 完成 | 第二宿主实例不覆盖 server.json；内部端点 `/api/status`、`/api/open`、`/api/open-inbox`、`/api/focus` 已实现 |
| MR-17 菜单对等 | 完成 | 应用/文件/编辑/显示/窗口五菜单；`Cmd+Shift+L` 经 AX 实证可开评审列表 |
| MECH-9 PluginTool install | 完成 | 复刻宿主安装事务（校验→信任门槛→落位→管理记录合并→回滚，不建 current）；主会话复跑 MacToolPluginToolTests 51/51 全过 |
| GUI 对等探针（MR-19 扩展） | 完成 | `Scripts/parity_probe.py` Run 3 A–I 全过：钉位弹层→点「左上」→窗口 440×620 贴左上、评审列表开关、关窗取消、EOF 退出 0 |
| stdin 类型分流 | 完成 | FIFO=宿主协议模式（EOF 退出）、其余=独立 GUI 常驻；无参数独立启动不自动弹主窗（配件型定位，避免首窗初始化卡桥） |

残留人工项：批准按钮真实点击与写回原文件的端到端验证需人工走查（WKWebView 内按钮无法在当前环境自动化，和 W3 的截图限制同源）。

### W5（2026-12-14）验收通过（独立评审修复 + 正式切换）

独立只读评审（`.helpers/oc-w5a-review-report.md`：1 blocker + 9 major + 19 minor）逐项处理：

- **B1（blocker）HTTP 累积器 Content-Length 陷阱**：负数/巨值/不可解析一律非法值（400），且声明上限 64MiB 后才进入长度算术，杜绝溢出/反区间 trap。
- **M1 远程端口缓存**：命中先探活，失败清缓存并重走解析/接管循环；MCP 拉起前加 pid 存活校验，与远程解析共用判定。
- **M2 split-brain**：有主不可达时 `present` 报错而非本地建窗（区分「已接管」与「确实无主」）；`openInbox`/`focusWindow` 远程失败且已接管时转本地呈现；主窗已存在时 `ensureMainWindow(initialDocument:)` 经 `open-document` emit 投递不再丢弃文档。
- **M3 取消泄漏**：等待路径加 `withTaskCancellationHandler`（取消时摘除 pending 并以 CancellationError 兑现，注册点先判已取消防竞态）；HTTP 侧连接断开取消处理 Task。
- **M4 HTTP 上限**：累积总量上限（超限 413）、头上限（64KiB）、30s 空闲超时、stop 取消全部活跃连接。
- **M5 stdio 行上限**：行累积超过 wireBounds 即丢弃当前行直至换行（内存有界）。注：分块读方案（DispatchIO+AsyncStream）实测在信号量阻塞结构下要等流结束才交付分段，已实证复现并回退逐字节读取，取舍与原因记于代码注释。
- **M6 空闲回收**：在途计数保护，等待裁决期间不退出。
- **M7 install 解压面**：暂存后扫描——符号链接逃逸包根或总量 >256MiB 拒绝（在校验/信任门槛之前执行）。
- **M8 回滚归属**：仅删除本调用成功落位的目录，并发装入者的成果不受误伤。
- **M9 跨进程记录锁**：`PluginManagementStore.mutate` 增加文件锁（目录构造时启用），宿主与 CLI-install 共用同一把锁串行化读改写临界区（同插件既有记录的基线读取仍在锁外，属已知的极小竞窗）。
- Minor 已修：锁 fd 加 O_CLOEXEC、terminateAll 的 exe 名校验、MCP 校验前置于拉起 GUI、SIGPIPE 忽略前置（Main 与 swift-process 模板同步）、恢复主窗时清 degraded、内部端点令牌校验（server.json 0600）、scheme handler 符号链接解析后越界判定、bridge 主 frame 校验、看门狗间隔钳制、构建脚本（参数校验/目标前置检查/总是 npm ci/失败尾日志）、模板清单值改由版本锁生成时插值、指南骨架注释与现状对齐。
- 残留已知项：解压本身仍在扫描前由 ditto 完成（扫描拒绝后暂存整体删除）；批准点击与视觉走查仍为人工项。

代码纪律与回归：swiftlint --strict 27 文件 0 告警；swiftformat 0 待格式化；PluginPlatform 1077/1077（首跑 1 例 flaky 失败未在代码/日志中定位到本次改动文件，复跑全过且失败未复现）、ProductionPluginPlatformTests 14/14、MacToolPluginToolTests 51/51、rpc_smoke 与 MCP 端到端探针五次复跑全过。

正式切换：版本升至 1.0.1 重新 Release 通用打包（verify 通过，双架构确认）；经 MECH-9 的 `install --trust-development` 落位 `packages/com.mactool.feature.markreview/1.0.1`（管理记录 activeVersion=1.0.1）；宿主重启后 `current -> 1.0.1` 自动对齐；OpenCode 与 Codex 的 MCP 路径均切换到包内 `current/` 路径（原配置已备份）；`opencode mcp list` 六项全 connected（mark-review 已重连 1.0.1）；旧 `/Applications/mark-review.app` 已移除（源仓 `scripts/install-macos.sh` 可回退重装）。

待用户一次性操作：MacTool 设置页「插件管理」中启用「Markdown 审阅」并确认能力授权（宿主菜单命令依赖启用态；MCP 直连不依赖此步，现已可用）；人工走查一次批准写回与渲染视觉。（更新：批准提交与写回已由端到端测试实证——批准结果 approved、文件 mtime 刷新、内容完好；仅剩「填写批注 → 提出修改」与视觉渲染的人工走查，AX 自动化对坞内按钮/文本域定位不稳定未覆盖到，该逻辑由移植的前端单元测试 6/6 覆盖。）

### W5 补充（视觉验证发现与两处渲染修复，2026-12-14）

用户授权录屏后截图验证发现渲染层两个真实缺陷，均已修复并打入 1.0.2：

1. **未激活窗口编辑区不绘制**：orderFrontRegardless 呈现的非激活面板在窗口成为 key 前，
   WKWebView 编辑区停留在空白（DOM 已建成、AX 可见但不合成）。修复：建窗后程序化
   `makeKey()`（非激活面板不会把应用切到前台）并以抑制集吞掉这一次程序化
   become-key 的激活行为；修复后不点击即可正常绘制且不抢焦点。
2. **含图片文档整窗空白**：Muya i18n 在当前语言（zh）缺词条时回退读未注册的
   `resources.en` 直接抛错，中断 setContent（图片块调用 `t("Click to add an image")`
   等缺键词条即触发）。修复：Muya 改为先以 en 构造再 `locale(zh)`，双语言包齐备、当前语言不变；
   附带加入门控（环境变量）的控制台错误回传桥命令供后续排障。
   二分定位证据：前言/标题/公式（KaTeX 积分与矩阵）/脚注/Emoji/普通链接/HTML 片段/Mermaid
   流程图与时序图/PlantUML 时序图/Vega-Lite 柱状图均截图实证渲染正常；唯一未视觉覆盖的是
   「填写批注 → 提出修改」的人工点击闭环（前端逻辑有单元测试覆盖）。
   （更新：「填写批注 → 提出修改」已由用户人工点击实证——回传 status=changes_requested
   且 comment 原样到达，至此全部人工项关闭。）

修复后版本升至 1.0.2 重新打包并经 CLI 安装（`current -> 1.0.2`），已安装二进制截图复验绘制正常、
`opencode mcp list` 全 connected。

## 9. 拆回记录（2026-12-15）

MarkReview 的 Swift 原生插件（`Plugins/MarkReview`）与 TS 插件（`TSPlugins/markreview`）已全套拆回独立项目 `~/claude-workspace/mark-review`（Tauri 版）：MacTool 仓库删除对应源码、Xcode Target/Scheme、构建脚本与 release 工作流步骤，MacTool-Data 中的已安装包目录一并清除；SDK 侧标准件（`ExternalPluginMCP`/`ExternalPluginMainModes`、swift-process 模板）保留供后续进程插件复用。本机 OpenCode/Codex 的 MCP 配置改指 `/Applications/mark-review.app/Contents/MacOS/mark-review --mcp`，`~/.mark-review/` 数据目录两版兼容沿用。

移植期间发现、且已合回原项目的变更：前端 Muya i18n 先以 `en` 构造再 `locale(zh)` 的整窗空白修复与控制台错误回传（`console_error` 命令）；Rust HTTP 桥的 Content-Length 严格解析/64MiB 上限（413）/请求头 64KiB 上限、`server.json` 0600；`server.lock` flock 单实例选主（非主实例退出、退出只删自己的 `server.json`）；MCP 参数校验前置于拉起 GUI、空闲回收的在途保护、stdio 行长上限。Swift 版的 WKWebView 适配层（bridge shim、`base: './'`、自定义 scheme 资源服务）不回迁，Tauri 前端仍走原 Tauri 接口面。端到端测试夹具改由纯 TS PassVault 单插件承担（`TSPluginPlatformEndToEndTests`）。
