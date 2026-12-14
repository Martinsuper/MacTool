# MarkReview 插件（MacToolMarkReviewPlugin）

把独立 Tauri 应用 `mark-review` 的 Markdown 审阅能力原生重写为 MacTool 的独立进程原生插件包，由宿主的插件管理完成安装与启停。插件 ID `com.mactool.feature.markreview`，插件版本自 `1.0.0` 起独立递增。完整方案与波次验收记录见仓库 `docs/mark-review-native-plugin-design.md`（第 3 节目标架构、第 8 节执行进度）。

本插件与 VoiceInput 同构管理：宿主单一 Xcode 工程内的 `MacToolMarkReviewPlugin` target 与 scheme、构建脚本 `Scripts/build-markreview-plugin.sh`。前端仍为移植的 Vite + Muya 源码（`Web/`），渲染引擎本身不重写。

## 结构

| 目录 | 内容 |
| --- | --- |
| `Runner/` | 进程入口 `MarkReviewMain.swift`：三模式分流（`--mcp` 在任何 AppKit 初始化之前分流，其次 `--print-manifest` 短路返回清单，其余走 GUI / 宿主协议模式）、主菜单装配与 CLI 文件转发 |
| `Contracts/` | 插件清单生成 `MarkReviewCatalog.swift`（ID、版本、命令集、能力声明、菜单贡献），打包脚本经 `--print-manifest` 取清单 |
| `Runtime/` | 业务与窗口：宿主命令实例、MCP 转发器、HTTP 桥、窗口管理器、WebView 与前端消息桥（逐文件职责见下） |
| `Web/` | 移植的前端源码（`index.html` / `inbox.html`、`src/main.ts` / `inbox.ts` / `diagram-zoom.ts` / `bridge.ts` / `style.css`，`vite.config.ts` 含 `base: './'`）；`bridge.ts` 是 Tauri 接口面的 shim（`invoke` / `listen` / 对话框 / 窗口 label） |
| `Scripts/rpc_smoke.py` | 假宿主冒烟（initialize → activate → status → open → deactivate → 关 stdin），默认指向 Debug 构建产物，可传二进制路径参数覆盖 |
| `Scripts/parity_probe.py` | GUI 对等探针：经 HTTP 桥建窗后用 AX 走钉位 / 评审列表 / 关窗取消 / 退出（A–I 步），默认指向 Debug 构建产物，可传二进制路径参数覆盖 |
| `Generated/` | `MacToolMarkReviewPlugin-Info.plist`（插件 app 的 Info.plist） |

`Runtime/` 逐文件职责：

| 文件 | 职责 |
| --- | --- |
| `MarkReviewInstance.swift` | 宿主命令实例：清单四命令（open / review / inbox / status）的处理器，窗口呈现经 `ReviewPresenting` 落到管理器实例 |
| `MarkReviewInterfaces.swift` | 跨轨道契约：文档 / 结果数据类型（字段名与旧版逐字对等）与 `ReviewPresenting` 窗口呈现协议 |
| `MarkReviewMCP.swift` | `--mcp` 转发器：声明 `review_markdown` / `open_markdown_file` 两工具，确保 GUI 在线后经 HTTP 桥转发并原样回传响应体，含注册表登记与父进程看门狗 |
| `MarkReviewRegistry.swift` | MCP 进程注册表（`~/.mark-review/mcp/<pid>.json`）与本地数据路径定义（`MarkReviewPaths`：server.json / window-state.json） |
| `ReviewHTTPClient.swift` | `server.json` 读取器与回环 HTTP 桥客户端（健康探查、审阅请求、远程模式转发） |
| `ReviewHTTPServer.swift` | 本地 HTTP 桥：仅绑 `127.0.0.1` 随机端口，端口与进程号写 `~/.mark-review/server.json`；主路由 `GET /api/health`、`POST /api/review`，另有从模式内部转发端点（`/api/status`、`/api/open`、`/api/open-inbox`、`/api/focus`） |
| `ReviewWindowManager.swift` | 窗口管理器：多窗口 / 文档 / pending 通道 / 钉位槽位 / 层级降级 / Dock 徽标 / 状态持久化；桥所有权经 `server.lock` flock 选主，非所有者经 HTTP 转发到主实例 |
| `ReviewPanel.swift` | 评审浮窗的 `NSPanel` 子类：非激活浮窗，成为 key 时由管理器恢复激活策略 |
| `ReviewSlots.swift` | 钉位槽位常量与中文标签（上限 6 窗、紧凑尺寸、槽位顺序，抄录旧版常量） |
| `ReviewWebView.swift` | WKWebView 装配、自定义 scheme 供给包内前端资源（只读 dist、拒绝路径逃逸）、前端资源目录解析（`MARKREVIEW_WEB_DIST` 覆盖优先，其次包内 `Contents/Resources/dist`） |
| `WebBridgeHandler.swift` | 前端 `invoke` 命令的原生实现（命令名与参数键与旧版逐字对等）+ 对话框 + `open-document` 事件面 |

## 构建与打包

```bash
Scripts/build-markreview-plugin.sh                # Release 通用二进制（默认，macos-universal）
Scripts/build-markreview-plugin.sh --release      # 同上，显式 Release 通用双架构
Scripts/build-markreview-plugin.sh --debug        # Debug arm64 快速验证
Scripts/build-markreview-plugin.sh --output DIR   # 指定产物目录（默认 dist/markreview-plugin）
```

产物为 `markreview.mactool-plugin/` 与同名 `.zip`（位于 `dist/markreview-plugin/`）。脚本流程：前端先构建（`Web/` 下缺 `node_modules` 时先 `npm ci`，再 `npm run build` 生成 `Web/dist/`，该目录不入仓库、作为 folder 资源打入插件包的 `Contents/Resources/dist`）→ `xcodegen generate` → 构建插件（`MacToolMarkReviewPlugin`）与 `MacToolPluginTool`（同工程同次构建，不复用旧工具二进制）→ `--print-manifest` → `validate` / `package` / `verify`（Release 通用包另行 lipo 核验双架构）。产物目录已存在且非空时脚本拒绝覆盖，请换用新的 `--output` 目录。

## 安装

脚本打出的包可用同次构建的 `MacToolPluginTool` 脚本化安装（开发未签名包须显式信任）：

```bash
build/MarkReviewPlugin/Build/Products/Release/MacToolPluginTool.app/Contents/MacOS/MacToolPluginTool \
  install dist/markreview-plugin/markreview.mactool-plugin.zip \
  --data-dir MacTool-Data --trust-development
```

`install` 接受包目录或 ZIP，`--data-dir` 为必填参数；它复刻宿主管理页安装事务的非交互部分（完整性校验 → 落位 `packages/com.mactool.feature.markreview/<version>/` → 写管理记录），但不创建 `current` 软链——该软链由宿主在启动时对齐。安装记录的启用意图恒为停用，所以装完插件在管理页呈停用状态，需在 MacTool 菜单栏「设置…」进入「插件管理」页将本插件启用一次后才可使用。也可以在同一页面选择 ZIP 走 UI 安装。

## 运行时入口

- **宿主命令**：清单贡献四命令 `com.mactool.feature.markreview.open`（打开审阅，不等待）、`.review`（审阅并等待结论，`timeoutMs` 声明 1800000 毫秒即 30 分钟）、`.inbox`（评审列表）、`.status`（状态查询）；仅 open / inbox 贡献到宿主菜单（位置 `native-markreview`），激活事件为 `onCommand:` 本插件 open 命令；能力声明为 `files.read`、`files.write`、`window.float`。
- **MCP（Agent 链路）**：构建产物 `.app` 内的入口二进制即 MCP 服务器，路径模式为 `<MacToolMarkReviewPlugin.app>/Contents/MacOS/MacToolMarkReviewPlugin --mcp`（安装后经宿主对齐的包内 `current/` 路径下同一 `.app` 内的入口二进制）。该分支经 SDK 的 `ExternalPluginMCP` 分发，提供 `review_markdown` / `open_markdown_file` 两工具；自身不弹窗、不初始化 AppKit，工具调用先确保 GUI 在线（探活 `server.json`，缺失则以同一二进制拉起独立 GUI 并轮询等待），再经 HTTP 桥转发。
- **本地 HTTP 桥**：GUI / 宿主协议模式启动时由 `ReviewHTTPServer` 提供回环桥，绑 `127.0.0.1` 随机端口并把 `{port, pid}` 写 `~/.mark-review/server.json`。主路由 `GET /api/health`、`POST /api/review` 与旧版对等（等待模式阻塞至裁决，非等待模式立即返回 opened）；单例选主后第二个实例不写 `server.json`，经内部端点转发到主实例。
- **独立 GUI / CLI**：stdin 为管道时为宿主协议模式（stdin EOF 即退出并收尾），终端 / Finder / MCP 拉起（stdin 非管道）时为独立 GUI 常驻；带文件参数启动时已有健康实例则把文件转发给它（`--wait` 时把响应体打印到 stdout），无实例则以该文件为初始文档建主窗。无文件参数的独立启动不自动弹主窗，靠菜单 / Dock Reopen / MCP 唤起。
- **数据目录兼容**：沿用旧版 `~/.mark-review/`（`server.json`、`window-state.json`、`mcp/` 注册表与 `server.lock`），与旧 Tauri 版数据格式兼容；窗口状态全量保存，重启时仅主窗恢复钉位与几何。

## 测试与开发说明

```bash
# 宿主协议假冒烟（默认 Debug 产物，可传二进制路径覆盖；open 断言为真实建窗）
python3 Plugins/MarkReview/Scripts/rpc_smoke.py
python3 Plugins/MarkReview/Scripts/rpc_smoke.py <binary-path>

# GUI 对等探针（默认 Debug 产物，可传二进制路径覆盖；核心步 A/B/G/H/I 全 PASS 时退出 0）
python3 Plugins/MarkReview/Scripts/parity_probe.py
python3 Plugins/MarkReview/Scripts/parity_probe.py <binary-path>
```

- 前端单独重建：在 `Plugins/MarkReview/Web/` 下执行 `npm run build`（缺依赖先 `npm ci`）即可把产物写入 `Web/dist/`；完整打包不必单独执行，`Scripts/build-markreview-plugin.sh` 已包含该步。`Web/` 内的前端测试为 `npm test`（`tests/*.test.mjs`）。
- 免打包调试前端：运行插件二进制时设置环境变量 `MARKREVIEW_WEB_DIST=<dist 目录绝对路径>`，`ReviewWebView.swift` 优先取该目录而非包内 `Contents/Resources/dist`（仅开发覆盖用，未设置时恒走包内资源）。
- 模式纪律：`--mcp` 与 `--print-manifest` 两条捷径都在 AppKit 初始化之前，stdout 在 MCP 分支只允许逐行 MCP 消息、在清单分支只允许清单字节，诊断走 stderr。

## 已知约束

- stdin 类型决定进程寿命：管道（宿主拉起）时 EOF 即退出；tty / `/dev/null`（终端、Finder、MCP 拉起）时独立 GUI 常驻。同机只应有一个桥所有者——flock 选主写 `server.json`，其余实例远程转发；发现主实例已死则接管。
- 打包产物包括整套 `Web/dist/` 前端资源作为 folder 资源，干净检出（无 `Web/dist/` 与 `node_modules/`）须先经构建脚本生成前端；`project.yml` 中该资源为 optional，干净检出直接构建不会因此失败，但产物不含前端资源。
- 脚本化安装后插件默认停用，且 `current` 软链要等宿主启动对齐；在这两件事发生前，MCP 配置指向的 `current/` 路径尚不存在，须先启动一次宿主并在插件管理页启用本插件再验活。
- 窗口内的批准 / 修改按钮点击路径依赖 WKWebView 交互，自动化探针覆盖不到真实点击与写回原文件的端到端结果，列入人工走查项。
