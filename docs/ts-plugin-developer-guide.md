# MacTool 统一 TypeScript 插件开发指南

面向插件作者与团队维护者：如何用统一 TypeScript 平台从零编写、调试、打包与发布 MacTool 插件，如何经宿主能力调用系统功能，如何把插件工具暴露到统一 MCP 网关，以及存量插件何时迁移、何时保留原生。

本文所有命令、字段、能力 ID 与 SDK 导出均以源码为准。协议冻结原文见 [统一 TypeScript 插件平台架构与契约设计](unified-ts-plugin-platform-design.md)；能力常量真源见 [StandardCapabilities.swift](../MacTool/PluginSDK/Public/StandardCapabilities.swift)，清单贡献真源见 [ManifestContributions.swift](../MacTool/PluginSDK/Manifest/ManifestContributions.swift)，SDK 使用概览见 [@mactool/sdk README](../SDK/TypeScript/sdk/README.md)。存量原生插件的独立指南见 [插件开发者指南](plugin-developer-guide.md)，两者并存、互不替代。

## 1. 架构分层速览

```
┌──────────────────────────────────────────────────────────────┐
│ MacTool 宿主（Swift 原生）                                      │
│ Command Palette · 交互视图容器 · 托管 WKWebView · 审批浮窗     │
│ 系统能力后端（剪贴板/钥匙串/对话框/进程…）· 热键 · MCP 网关    │
└───────────────┬──────────────────────────────┬───────────────┘
                │ Content-Length JSON-RPC       │ Unix Socket
                │ (stdin/stdout，诊断走 stderr)   │ mcp.sock
┌───────────────▼──────────────────┐   ┌────────▼───────────────┐
│ 单共享 Node.js Extension Host     │   │ MCP 客户端               │
│ 1 个常驻子进程运行全部已启用       │   │ Claude Code / Cursor /   │
│ extensionHost 插件（模块作用域     │   │ Claude Desktop 等        │
│ 隔离，宿主签发 pluginToken）       │   └────────────────────────┘
└───────────────┬──────────────────┘
                │ import "@mactool/sdk"
┌───────────────▼──────────────────┐
│ 统一 TypeScript 插件（noarch）     │
│ esbuild → dist/index.mjs          │
│ 可选 vite → dist/web/             │
└──────────────────────────────────┘
```

| 层 | 职责 | 关键事实 |
| --- | --- | --- |
| Swift 原生宿主 | 全部 macOS 原生能力、安全鉴权、Command Palette、原生交互视图容器、托管 `WKWebView` 面板、非激活审批浮窗、统一 MCP 网关、热键注册 | 继续兼容运行存量 `process` / `inProcess` / `declarative` 插件 |
| 共享 Extension Host | 宿主懒启动 **1 个**常驻 Node 子进程（Node ≥ 20，ESM），运行所有已启用的 `extensionHost` 插件；插件在独立模块作用域内运行，经宿主签发的独占 `pluginToken` 隔离权限边界 | 线缆为 `Content-Length` JSON-RPC 2.0，单帧上限对齐 `RPCLimits.standard`（1 MiB），`protocolVersion = 1` |
| `@mactool/sdk` 插件 | 所有新插件使用统一 SDK 编写，经 esbuild（及可选 vite）构建为轻量 `dist/index.mjs`（与可选 `dist/web/`），标记 `noarch`，支持毫秒级热重载 | 插件不直接接触 `pluginToken` 与线缆信封，那是 Extension Host 运行时适配层的职责 |

### 四种执行方式并存

`execution.mode` 共四种（[PluginExecutionModels.swift](../MacTool/PluginSDK/Manifest/PluginExecutionModels.swift)），每种方式只接受自己的字段集合，交叉字段在校验期显式拒绝：

| `mode` | 字段 | 适用 |
| --- | --- | --- |
| `extensionHost` | `entry`（必填）、`webviewRoot`（可选） | 统一 TS 插件，共享 Node Extension Host |
| `process` | `protocolVersion`、`entrypoints`（平台/架构 → 入口映射，非空） | 独立进程原生插件（如需自有进程与原生窗口生命周期） |
| `inProcess` | `module`、`entrySymbol`（均可选，Swift 标识符风格） | 与宿主共同构建的原生模块 |
| `declarative` | `workflowPath` 或 `workflowInline`（必填其一） | 无自定义代码入口、由宿主解释执行的工作流 |

四种执行方式平滑并存：同一宿主可同时运行 TS 插件与存量原生插件，统一经清单 `capabilities` 申请能力、经 `contributions` 贡献命令。

## 2. 五分钟快速上手

前置：Node ≥ 20（SDK 与模板的 `package.json` 均声明 `engines.node >= 20`）。仓库内联调（以 `file:` 方式依赖本地 SDK，见 §2.3）时须先构建 SDK：

```sh
cd SDK/TypeScript/sdk && npm install --no-package-lock && npm run build
```

### 2.1 用 MacToolPluginTool 创建模板

`MacToolPluginTool` 的真实子命令如下（`MacToolPluginTool --help` 可随时核对）：

```text
validate <dir>                            校验插件清单与执行入口
package <srcDir> <outDir> [--arch <a|macos-universal>]    校验并打包（输出目录须不存在或为空；extensionHost 缺省 noarch）
verify <dir>                              按完整性清单核验包
install <pkg|zip> --data-dir <dir> [--trust-development] [--dev]    安装插件包到数据目录
new <outDir> --template swift|declarative|swift-process|ts|ts-webview 生成模板（输出目录须不存在或为空）
mcp [--socket <path>]                     MCP stdio 代理（逐行转发至统一 MCP 网关 Unix Socket，缺省 MacTool-Data/mcp.sock）
dev <dir>                                 开发调试会话（监听变更重载，SIGINT/SIGTERM 停会话退出）
test [--mode native|external|all]         合规测试（缺省 all）
```

以下示例中 `<MacToolPluginTool>` 表示你构建出的工具二进制绝对路径（构建方式见仓库脚本对 DerivedData 的约定，如 `Scripts/build-ts-plugins.sh` 中的 `MACTOOL_PLUGIN_TOOL` 环境变量）：

```sh
TOOL_BIN="<MacToolPluginTool 绝对路径>"

# 纯 TS 模板（无 WebView）
"$TOOL_BIN" new my-plugin --template ts

# TS + 托管 WebView 模板（等价写法：new --template ts-webview <outDir>）
"$TOOL_BIN" new my-web-plugin --template ts-webview
"$TOOL_BIN" new --template ts-webview my-web-plugin-2
```

> 说明：`new --template ts|ts-webview` 已直接生成 `definePlugin` 入口（见 §4.1）；`ts-webview` 模板的 `vite.config.ts` 已配置 `root: "web"`、`base: "./"` 与 `outDir: "../dist/web"` 以适配宿主 `mactool-plugin://` 资源加载。若需要更完整的命令面板交互列表或 WebView 双端桥接示例，也可参考仓库内的官方模板骨架：[TS 模板](../SDK/TypeScript/templates/ts/src/index.ts) 与 [TS WebView 模板](../SDK/TypeScript/templates/ts-webview/src/index.ts)，两者 `package.json` 使用 `file:` 依赖本地 SDK。

### 2.2 完整开发闭环（真实命令）

```sh
TOOL_BIN="<MacToolPluginTool 绝对路径>"
DATA_DIR="$HOME/Library/Application Support/MacTool-Data"

# 1) 安装依赖（仓库口径：--no-package-lock，见 §2.3）
cd my-web-plugin
npm install --no-package-lock

# 2) 类型检查 + 构建（esbuild → dist/index.mjs；含 vite.config.ts 时再 vite → dist/web）
npm run typecheck
npm run build

# 3) 校验清单与入口（须先构建：entry 产物 dist/index.mjs 必须存在）
"$TOOL_BIN" validate .

# 4) 打包：暂存副本排除构建期依赖 node_modules（SDK 已由 esbuild 打进 dist），
#    输出目录须不存在或为空，且不能是源目录本身或其祖先
mkdir -p /tmp/my-stage
rsync -a --exclude 'node_modules/' --exclude '.DS_Store' ./ /tmp/my-stage/
"$TOOL_BIN" package /tmp/my-stage ../my-web-plugin.mactool-plugin --arch noarch

# 5) 按完整性清单核验
"$TOOL_BIN" verify ../my-web-plugin.mactool-plugin

# 6) 开发覆盖安装（--dev 等价 --trust-development，且同版本目录已存在时
#    在新包全量校验通过后才移除旧目录；新包非法则旧安装原样保留）
"$TOOL_BIN" install ../my-web-plugin.mactool-plugin --data-dir "$DATA_DIR" --dev

# 7) 开发调试会话：监听构建产物变更并触发重载（见 §2.4），Ctrl-C 停会话
"$TOOL_BIN" dev .
```

要点：

- `package` 对 `extensionHost` 插件缺省架构即 `noarch`（`PackageToolCore.package` 中 `defaultArch = "noarch"`）；显式写 `--arch noarch` 与缺省等价，也可写 `--arch=<值>`。
- unpacked 安装落位为 `--data-dir` 下的 `packages/<插件ID>/<版本>/`，且不创建 `current` 软链（由宿主启动对齐）；未签名开发包安装须显式 `--trust-development`，`--dev` 已包含该信任且允许覆盖。
- 安装后在 MacTool 插件管理中启用插件（安装本身不自动启用）。

### 2.3 依赖安装：`--no-package-lock` 与 `file:` 本地联调

- **避免未跟踪锁文件**：仓库内无已提交 `package-lock.json` 的目录统一使用 `npm install --no-package-lock`（SDK、Extension Host 与 `TSPlugins/*` 的 README 与构建脚本均为此口径）；对已有已提交锁文件的目录，脚本则改用 `npm ci`（见 [build-ts-plugins.sh](../Scripts/build-ts-plugins.sh) 的 `ensure_deps`）。
- **`file:` 本地联调**：仓库内插件以 `"@mactool/sdk": "file:../../SDK/TypeScript/sdk"` 引用本地 SDK（自 `TSPlugins/<插件>` 向上两级到仓库根）。使用前须先构建 SDK 产出其 `dist`（`main`/`types` 均指向 `dist/index.mjs` 与 `dist/index.d.ts`，`./web` 子路径指向 `dist/web.mjs`）；插件构建时 esbuild 把 SDK 打进 `dist/index.mjs`，故打包暂存副本须排除 `node_modules/`。
- `MacToolPluginTool new` 生成的 `package.json` 中 `@mactool/sdk` 写为协议主版本派生的版本范围（`^1.0.0`，由工具的版本锁定常量派生）。在仓库内离线联调时，将其改为指向本地 SDK 的 `file:` 相对路径（相对深度按你的插件目录位置计算），再先构建 SDK 后 `npm install --no-package-lock`。

### 2.4 `dev` 热重载会话（与 `npm run dev` 不同）

`MacToolPluginTool dev <dir>` 对 `extensionHost` 插件走 TS 专用会话（其余执行方式走既有 DevSession）：

- 构建器经进程直启（无 shell、不联网安装）：定位 `esbuild` 的顺序为本地 `node_modules/.bin/esbuild` → PATH → `/opt/homebrew/bin/esbuild`、`/usr/local/bin/esbuild`；执行 `src/index.ts --bundle --platform=node --format=esm --outfile=dist/index.mjs`；包内存在 `vite.config.ts` 时再用本地 `node_modules/.bin/vite build` 构建前端。
- 会话路径为「构建 → 校验 → 代次递增 → 回调通知宿主重载」；构建或校验失败时**保留旧代次运行且不触发回调**，不会向宿主发送半截状态。
- 模板 `package.json` 的 `npm run dev` 是另一件事：`ts` 模板为 `esbuild --watch`，`ts-webview` 模板为 `vite` 开发服务器，仅服务前端单页调试，不等于宿主重载会话。

## 3. `manifest.json` 完整清单规范

清单顶层字段（[PluginManifest.swift](../MacTool/PluginSDK/Manifest/PluginManifest.swift)，`manifestVersion` 冻结值为 1）：

| 字段 | 必填 | 说明 |
| --- | --- | --- |
| `manifestVersion` | 是 | 恒为 `1` |
| `id` | 是 | 插件稳定命名空间 ID（如 `com.example.my-tool`） |
| `name` | 是 | 展示名称，非空，最长 64 个 Unicode 码点 |
| `version` | 是 | 语义化版本 |
| `hostAPI` | 是 | 兼容宿主 API 版本范围，如 `>=1.0.0 <2.0.0` |
| `execution` | 是 | 执行方式对象；TS 插件为 `{ mode: "extensionHost", entry, webviewRoot? }`，仅允许这三个键 |
| `platform` | 否 | `{ os: "macos", minimumVersion?: "14.0" }` |
| `activation` | 否 | 激活事件字符串数组：`onStartup`、`onCommand:<CommandID>`、`onService:<ServiceContractID>` |
| `capabilities` | 否 | 能力申请：`[{ id, purpose, destinations? }]`，`purpose` 非空最长 256 码点，`destinations` 最多 64 项 |
| `requires` | 否 | 服务依赖：`[{ contract, versionRange, optional }]` |
| `provides` | 否 | 服务提供：`[{ contract, contractVersion, providerID, capabilities? }]` |
| `contributions` | 否 | 贡献集合：`commands` / `menus` / `settings` / `workflows` / `hotkeys` / `views` / `mcpTools` |

### 3.1 TS 插件最小完整清单示例

```json
{
  "manifestVersion": 1,
  "id": "com.example.my-tool",
  "name": "示例工具",
  "version": "1.0.0",
  "hostAPI": ">=1.0.0 <2.0.0",
  "execution": {
    "mode": "extensionHost",
    "entry": "dist/index.mjs",
    "webviewRoot": "dist/web"
  },
  "platform": { "os": "macos", "minimumVersion": "14.0" },
  "activation": ["onCommand:com.example.my-tool.search"],
  "capabilities": [
    { "id": "clipboard.read", "purpose": "读取剪贴板文本" },
    { "id": "clipboard.write", "purpose": "写入格式化后的文本" },
    { "id": "ui.hud", "purpose": "展示操作提示" }
  ],
  "contributions": {
    "commands": [
      {
        "id": "com.example.my-tool.search",
        "title": "搜索条目",
        "subtitle": "快速查找并复制",
        "keywords": ["search", "find"],
        "mode": "view",
        "inputSchema": { "type": "object" },
        "outputSchema": { "type": "object" },
        "effect": "pure"
      }
    ],
    "hotkeys": [
      { "command": "com.example.my-tool.search", "defaultShortcut": "Option+Command+P" }
    ],
    "views": [
      {
        "id": "main",
        "title": "主窗口",
        "command": "com.example.my-tool.open",
        "kind": "webview",
        "entry": "index.html",
        "window": { "style": "floatingPanel", "width": 960, "height": 680, "pinnable": true }
      }
    ],
    "mcpTools": [
      {
        "name": "my_tool_query",
        "description": "供 Agent 调用的查询工具",
        "command": "com.example.my-tool.search",
        "inputSchema": { "type": "object" }
      }
    ]
  }
}
```

### 3.2 `execution`（extensionHost）

- `mode` 恒为 `"extensionHost"`；此模式下仅允许 `mode`、`entry`、`webviewRoot` 三个键，其余键在校验期显式拒绝。
- `entry` 必填，为包相对路径（如 `dist/index.mjs`），受包根约束（`PackagePathConfinement`）。
- `webviewRoot` 可选（如 `dist/web`），同样受包根约束；声明了 `kind: "webview"` 的视图时必须非空（见 §3.5 的语义校验）。

### 3.3 `activation`

字符串数组，元素仅允许三种形态：`onStartup`、`onCommand:<完整命令ID>`、`onService:<服务契约ID>`。`onCommand` / `onService` 引用的 ID 必须已在清单中声明，否则校验失败。缺省不自动激活。

### 3.4 `contributions.commands`

每项必填 `id`、`title`、`inputSchema`、`outputSchema`（受限 JSON Schema 子集）；可选字段（[ManifestContributions.swift](../MacTool/PluginSDK/Manifest/ManifestContributions.swift) 中 `CommandContribution`）：

| 字段 | 说明 |
| --- | --- |
| `effect` | 副作用类别，仅允许 `pure` / `localMutation` / `remoteMutation`；声明后不得单方面提升为可重试 |
| `timeoutMs` | 默认期限（毫秒）整数，如 MarkReview 的 `review` 命令声明 `1800000` 以挂起等待用户裁决 |
| `maxConcurrency` | 该命令最大并发数（整数） |
| `mode` | 呈现模式，`CommandDisplayMode`：`noView`（无视图，如纯查询/MCP 工具命令）\| `view`（在 Command Palette 打开交互视图或托管窗口）\| `menuBar`（菜单栏入口） |
| `subtitle` | 命令副标题，非空，最长 128 码点 |
| `keywords` | 检索关键词，最多 16 项，每项非空最长 64 码点 |

同清单命令 ID 不得重复；命令处理器输入在执行前按 `inputSchema` 校验，输出在提交前校验。

### 3.5 `contributions.hotkeys` 与 `contributions.views`

热键（`HotkeyContribution`）：`{ command, defaultShortcut }`。`command` 必须引用本清单已声明命令；`defaultShortcut` 非空最长 64 码点。同一命令不得重复声明热键。

视图（`ViewContribution`）：

| 字段 | 说明 |
| --- | --- |
| `id` | 仅 ASCII 字母/数字/`.`/`-`/`_`，最长 64 字节，插件内唯一 |
| `title` | 非空最长 128 码点 |
| `command` | 必须引用本清单已声明命令 |
| `kind` | `declarative`（宿主原生声明式视图）\| `webview`（托管 WebView 面板） |
| `entry` | 可选包相对路径，受包根约束；`kind == "webview"` 时**必填**（如 `index.html`），且 `execution.webviewRoot` 必须非空 |
| `window` | 可选窗口规格（见下） |

`window`（托管 WebView 窗口继承规格，`ViewWindowOptions`，全部可选；插件在 `ctx.api.ui.openWebView` 时传入的同名字段亦遵循此口径）：

- `style`：`"standard"` | `"floatingPanel"`（非激活置顶浮窗）。
- `width`：200...3840；`height`：160...2160（整数）。
- `pinnable`：是否可钉位到屏幕槽位（8 槽位，见 §5.3）。

声明顺序即宿主汇总顺序：视图贡献决定窗口的默认形态，运行时 `openWebView` 入参可覆盖标题/尺寸/样式/钉位能力。

### 3.6 `contributions.mcpTools`

（`MCPToolContribution`）：`{ name, description, command, inputSchema }`，全部必填。

- `name`：1...64 字节，仅 `[a-zA-Z0-9_-]`，插件内唯一（同清单内重复工具名在清单校验期即被拒绝，见 §6.3 的跨插件区分）。
- `description`：非空最长 512 码点——这是给 Agent 的工具说明，应写清参数与副作用边界。
- `command`：必须引用本清单已声明命令；网关 `tools/call` 正是路由到该命令。
- `inputSchema`：受限 JSON Schema 子集；网关在转发前按其校验参数，且绝不改写输入（不注入缺省值）。

另两个存量贡献项（TS 插件可选声明）：`menus` 为 `[{ location, command }]`，`location` 仅小写 ASCII 字母/数字/连字符最长 64 字节且引用已声明命令；`settings` 为 `[{ route, title, schema }]`，`route` 为命名空间 ID，`schema` 的 `default` 仅作元数据、由配置层显式应用（校验器不自动注入）；`workflows` 为 `[{ path }]`，供 `declarative` 插件声明工作流文件。

### 3.7 `capabilities` 声明

清单只声明插件**实际需要**的标准能力（均为点分 kebab-case 能力 ID，见 §4.2 全部 28 项），每项须有非空 `purpose`（最长 256 码点）。`process.exec` 例外：其 `destinations` 即允许的可执行文件白名单（基名或绝对路径，见 §4.3）。能力声明是申请面；运行时授权以宿主权威上下文为准，插件在输入中自报的身份一律不被采信。

## 4. `@mactool/sdk` 与 `@mactool/sdk/web` API 速查

### 4.1 主入口（`@mactool/sdk`）

插件唯一入口约定（[index.ts](../SDK/TypeScript/sdk/src/index.ts)）：

```ts
import { definePlugin } from "@mactool/sdk";

export default definePlugin({
  commands: {
    "com.example.my-tool.search": async (input, ctx) => {
      await ctx.api.ui.hud({ message: "已处理" });
      return { hits: 3 };
    },
  },
  mcpTools: {
    my_tool_query: async (input, _ctx) => ({ hits: 3 }),
  },
  async activate(ctx) { /* 可选：插件级初始化 */ },
  async deactivate(ctx) { /* 可选：清理 */ },
  async onUIEvent(event, ctx) {
    if (event.kind === "actionTriggered") return { handled: true };
    return { handled: false };
  },
});
```

实际导出（以 `src/index.ts`、`src/types.ts`、`src/ui.ts` 为准）：

| 导出 | 说明 |
| --- | --- |
| `definePlugin(definition)` | 身份函数 + 轻量校验：归一化 `commands`/`services`/`mcpTools` 并校验 `activate`/`deactivate`/`onUIEvent` 为函数，非法抛 `TypeError` 并指明字段；校验通过原样返回定义 |
| `ui` | 声明式 UI DSL 构造器命名空间（见 §5.1）；另独立导出 `action` |
| `StandardCapabilityID` / `CAPABILITY_IDS` / `StandardCapabilityIDs` | 28 项标准能力 ID 常量（键名与 Swift `StandardCapabilityID` 一一对应） |
| `ALL_STANDARD_CAPABILITY_IDS` | 全部 28 项能力 ID 字面量列表，顺序与 Swift `.all` 一致 |
| `createMacToolAPI(bridge, options?)`（别名 `createAPI`） | 由宿主桥接层构造 `MacToolAPI` 门面；插件通常不直接构造，而是用命令上下文里的 `ctx.api`。桥接层按 `invokeCapability` / `capability` / `requestCapability` / `call("extHost.inbound.capability", …)` 顺序适配 |
| `createPluginContext` / `createCommandContext` | Extension Host 运行时与测试用的上下文构造助手（插件代码无需调用） |
| `getCommandHandlers` / `getServiceHandlers` / `getMCPToolHandlers` / `getCommandIDs` / `getMCPToolNames` | 把 `PluginDefinition` 的记录/数组两种写法归一化为处理器表（键为命令 ID / 工具名） |
| `encodeBase64` / `isInteractiveUIEvent` | 工具函数（手动 UTF-8→base64 编码、UI 事件类型守卫） |
| 类型 | `PluginDefinition` / `PluginContext` / `CommandContext` / `MacToolAPI` 及各能力 DTO（`ClipboardWriteInput`、`WebViewOpenInput` 等全部类型导自 `src/types.ts`） |

`PluginDefinition` 四面：

- `commands`：记录（键即命令 ID）或条目数组（条目自带 `id` 与 `handler`）；处理器签名 `(input, ctx: CommandContext) => output | Promise<output>`，`ctx.api` 的每次调用绑定本操作上下文，`ctx.checkCancellation()` 可查取消。
- `services`：记录或条目数组，供 `providerID/contractID/contractVersion/methodID` 路由的服务处理器。
- `mcpTools`：记录（键即工具名）或条目数组（`{ name, command?, handler? }`，`command` 必须已在清单与本定义中声明）；清单 `mcpTools[].command` 路由到命令时，也可用 `{ name, command }` 只声明路由而不重复实现。
- `activate(ctx)` / `deactivate(ctx)` / `onUIEvent(event, ctx)`：生命周期与交互事件回调；`onUIEvent` 返回新的 `InteractiveUIView` 即更新该视图，返回 `{ handled, view }` 亦可。

`MacToolAPI` 门面（`ctx.api`，别名 `ctx.mactool`；每组另有小写/单数别名，均同对象）：

| 门面 | 方法 | 对应能力 |
| --- | --- | --- |
| `clipboard` | `read()`、`write({ text?, imageBase64?, concealed?, ttlSeconds?, pasteToFrontmost? } \| string)` | `clipboard.read` / `clipboard.write` |
| `ui` | `hud`、`toast`、`renderView`、`updateView`、`openWebView`、`postWebViewMessage`、`closeWebView`、`requestApproval`、`openFileDialog`、`saveFileDialog` | `ui.hud` / `ui.toast` / `ui.view.render` / `ui.view.update` / `ui.webview.open` / `ui.webview.post-message` / `ui.webview.close` / `ui.approval.request` / `ui.dialog.open-file` / `ui.dialog.save-file` |
| `http`（别名 `network`） | `fetch({ account, url, method?, headers?, body?/bodyBase64?, credentialRef? })`，`network` 另有 `egress` 别名 | `network.egress` |
| `storage`（含 `storage.kv`） | `get` / `set` / `delete` / `list(prefix?)` | `storage.kv.get` / `.set` / `.delete` / `.list` |
| `files`（别名 `file`） | `read({ account, path, maximumBytes? })`、`write({ account, path, data?/dataBase64 })` | `file.read` / `file.write` |
| `secrets` | `get(key)`、`set(key, value)`、`delete(key)` | `secrets.get` / `.set` / `.delete` |
| `auth` | `biometric(reason \| { reason })` | `auth.biometric` |
| `system` | `open(target)`、`frontmostApp()`、`selectedText()` | `system.open` / `system.frontmost-app` / `system.selected-text` |
| `statusBar`（别名 `statusbar`） | `update({ title?, fraction?, rings?, tooltip? })` | `status-bar.update` |
| `process` | `exec({ executable, args?, stdin?, timeoutMs? })`（别名 `run`） | `process.exec` |
| `settings` | `get(route)`（别名 `snapshot`）、`update(route, values, expectedRevision)` 或 `update({ route, values, expectedRevision })` | 不走能力通道，走设置快照/更新通道；整份替换 + `expectedRevision` 并发控制，版本不匹配宿主返回 revisionConflict，绝不静默覆盖 |

注意两个输出语义（`src/types.ts` 明示）：`network.egress` 当前后端只返回 `{ host, scheme, statusCode, byteCount, summary }` 目标与规模摘要，**不返回响应正文**；`file.read` / `file.write` 当前后端不回传文件正文，只回 `{ path, byteCount, summary }`。需要正文的插件应改走清单声明后的本地文件处理（见 §8 的 MarkReview 案例）或自有守护进程协议。

### 4.2 全部 28 项标准能力对照表

能力 ID 一律为小写 ASCII 点分 + 短横线命名（如 `ui.webview.post-message`）。下表逐项对齐 [StandardCapabilities.swift](../MacTool/PluginSDK/Public/StandardCapabilities.swift) 的 `StandardCapabilityID` 与 `StandardCapabilities` 描述符（ID / 副作用 / 用途），并给出 SDK 门面入口：

| # | 能力 ID | SDK 门面 | 副作用 | 用途 |
| --- | --- | --- | --- | --- |
| 1 | `clipboard.read` | `api.clipboard.read()` | `pure` | 读取系统剪贴板 |
| 2 | `clipboard.write` | `api.clipboard.write(…)` | `localMutation` | 写入系统剪贴板 |
| 3 | `ui.hud` | `api.ui.hud(…)` | `localMutation` | 显示悬浮提示 HUD |
| 4 | `ui.toast` | `api.ui.toast(…)` | `localMutation` | 显示通知 Toast |
| 5 | `ui.view.render` | `api.ui.renderView(…)` | `localMutation` | 渲染交互式声明视图 |
| 6 | `ui.view.update` | `api.ui.updateView(…)` | `localMutation` | 更新交互式声明视图 |
| 7 | `ui.webview.open` | `api.ui.openWebView(…)` | `localMutation` | 打开宿主托管 WebView 窗口 |
| 8 | `ui.webview.post-message` | `api.ui.postWebViewMessage(…)` | `localMutation` | 向托管 WebView 推送消息 |
| 9 | `ui.webview.close` | `api.ui.closeWebView(…)` | `localMutation` | 关闭托管 WebView 窗口 |
| 10 | `ui.approval.request` | `api.ui.requestApproval(…)` | `localMutation` | 发起用户审批弹窗请求 |
| 11 | `ui.dialog.open-file` | `api.ui.openFileDialog(…)` | `pure` | 显示系统打开文件对话框 |
| 12 | `ui.dialog.save-file` | `api.ui.saveFileDialog(…)` | `localMutation` | 显示系统保存文件对话框 |
| 13 | `network.egress` | `api.http.fetch(…)` / `api.network.egress(…)` | `remoteMutation` | 发起受控网络请求（`account` 必填，由宿主据此隔离凭据与目的地策略） |
| 14 | `file.read` | `api.files.read(…)` | `pure` | 读取插件授权目录文件（`account` 必填） |
| 15 | `file.write` | `api.files.write(…)` | `localMutation` | 写入插件授权目录文件（`account` 必填） |
| 16 | `storage.kv.get` | `api.storage.kv.get(key)` | `pure` | 读取插件隔离键值存储 |
| 17 | `storage.kv.set` | `api.storage.kv.set(key, value)` | `localMutation` | 写入插件隔离键值存储 |
| 18 | `storage.kv.delete` | `api.storage.kv.delete(key)` | `localMutation` | 删除插件隔离键值存储键 |
| 19 | `storage.kv.list` | `api.storage.kv.list(prefix?)` | `pure` | 列举插件隔离键值存储键 |
| 20 | `secrets.get` | `api.secrets.get(key)` | `pure` | 读取插件钥匙串凭据 |
| 21 | `secrets.set` | `api.secrets.set(key, value)` | `localMutation` | 保存插件钥匙串凭据 |
| 22 | `secrets.delete` | `api.secrets.delete(key)` | `localMutation` | 删除插件钥匙串凭据 |
| 23 | `auth.biometric` | `api.auth.biometric(reason)` | `pure` | 请求系统生物识别验证 |
| 24 | `system.open` | `api.system.open(target)` | `localMutation` | 使用系统打开 URL 或文件（仅允许 `http`、`https`、`file` 三类 scheme） |
| 25 | `system.frontmost-app` | `api.system.frontmostApp()` | `pure` | 读取当前前置应用信息 |
| 26 | `system.selected-text` | `api.system.selectedText()` | `pure` | 读取当前选中文本 |
| 27 | `status-bar.update` | `api.statusBar.update(…)` | `localMutation` | 更新宿主状态栏标题槽 |
| 28 | `process.exec` | `api.process.exec(…)` | `localMutation` | 受控执行白名单本地可执行程序 |

### 4.3 隔离与审批安全模型

- **`pluginToken` 权威映射**：Extension Host 运行时为每个插件绑定独占 `pluginToken` 并以之为作用域构造能力门面；宿主通过 `pluginToken` 查表解析出权威 `(pluginID, generation)`，**绝不采信插件参数内自报的插件 ID**。插件代码本身不持有也不应伪造 token——`@mactool/sdk` 明确不直接接触 `pluginToken` 与线缆信封。宿主侧能力上下文的 `callerPluginID` 只取宿主权威值。
- **能力申请面**：清单 `capabilities[]` 声明「申请什么、用途为何」；`ui.approval.request` 等对话框类能力亦须先声明才能调用，未声明一律拒绝。
- **`ui.approval.request` 非激活审批**：经 `api.ui.requestApproval({ title, reason, fields?, timeoutSeconds?, approveLabel?, rejectLabel? })` 发起宿主非激活审批浮窗，返回 `{ approved, reason? }`。敏感操作（凭据披露等）必须先审批、拒绝即短路，不得在拒绝后继续调用底层。浮窗为非激活形态，不抢占用户当前应用焦点。
- **`concealed` 剪贴板**：`clipboard.write` 传 `concealed: true` 时写入 `org.nspasteboard.ConcealedType` 隐秘标记（密码管理器不记录带此标记的条目），可再配 `ttlSeconds` 到期清理。凭据投放剪贴板必须走此路径且不应经命令返回值回传明文。
- **`process.exec` 白名单**：须在清单该能力的 `destinations` 中声明允许的可执行文件基名或绝对路径白名单；运行时由按调用方插件构建的允许集合核验，未命中直接拒绝且绝不启动进程。执行为 `Foundation.Process` 直接启动（`executableURL + arguments`），**严禁 shell**，不存在 `/bin/sh -c` 路径；输出仅 `{ exitCode, stdout, stderr, timedOut }`。
- **密钥链 `auth.biometric` / `secrets.*`**：`secrets.get/set/delete` 的钥匙串按插件隔离——`service = com.mactool.plugin.secret.<pluginID>`（插件 ID 只取宿主权威上下文）、`account = 请求 key`，异插件同一 key 必然命中不同 service、天然互不可见；生产实现为 generic password 条目（`AfterFirstUnlockThisDeviceOnly`）。`auth.biometric({ reason })` 是独立的系统生物识别确认（返回 `{ authenticated, error? }`），与 `secrets.*` 分列为两项能力：需要生物识别门槛时先调 `auth.biometric`，通过后再调 `secrets.*`，两者不可互相替代。
- **存储隔离**：`storage.kv.*` 按插件隔离；`settings` 以 `route` + `expectedRevision` 做整份替换并发控制。

### 4.4 Web 入口（`@mactool/sdk/web`）

托管 WebView 前端通过 `@mactool/sdk/web` 使用宿主在 DocumentStart 注入的 `window.mactool`（[web.ts](../SDK/TypeScript/sdk/src/web.ts)）：

| 导出 | 说明 |
| --- | --- |
| `createMacToolWebBridge(target?)`（别名 `createWebBridge`） | 构造归一化桥接门面 `MacToolWebBridge`；缺省每次调用时重新读取全局 `window`，模块在注入前被 import 也无妨 |
| `mactool`（别名 `macToolWeb`） | 默认单例门面 |
| `invoke` / `on` / `pin` / `unpin` / `expand` / `closeMacToolWindow` / `openDialog` / `saveDialog` | 便捷单例方法（与门面同名方法一一对应；`close` 因与全局同名而命名为 `closeMacToolWindow`） |
| `isMacToolHosted(target?)` | 能力探测：是否存在 `window.mactool.invoke` / `on` |
| `getMacToolHostBridge` / `getMacToolHostBridgeOptional` | 取原始注入桥（严格抛错版 / 返回 `undefined` 版） |
| `MacToolWebBridgeUnavailableError` | 非宿主环境抛出的明确错误（`code = "MACTOOL_HOST_BRIDGE_UNAVAILABLE"`） |

`MacToolWebBridge` 门面方法：`isHosted`、`invoke<Result>(command, args?)`、`on(event, handler)`（返回退订函数）、`pin(slot?)` / `unpin()` / `expand()` / `close()`（及 `window.*` 同名嵌套）、`openDialog(opts)` / `saveDialog(opts)`（及 `dialog.open` / `dialog.save` 嵌套）。窗口控件查找顺序兼容两种注入布局：`window.mactool.window.*` → `window.mactool.*` → `window.*`；对话框为 `window.mactool.dialog.*` → `window.dialog.*`。

## 5. 宿主 UI 四件套开发指南

### 5.1 Command Palette 交互视图（`ui.list` / `ui.detail` / `ui.form`）

命令声明 `mode: "view"` 时，处理器经 `api.ui.renderView({ view })` 在命令面板渲染宿主原生交互视图，返回 `{ viewSessionID }`；无需自绘任何原生 UI。视图数据由 `ui` DSL 构造（[ui.ts](../SDK/TypeScript/sdk/src/ui.ts)），与宿主 `InteractiveUIView` 契约严格对齐（缺省字段省略、空数组省略、`isLoading`/`required` 为 `false` 时省略）：

```ts
import { definePlugin, ui } from "@mactool/sdk";

export default definePlugin({
  commands: {
    "com.example.my-tool.list-items": async (_input, ctx) => {
      const { viewSessionID } = await ctx.api.ui.renderView({
        view: ui.list({
          id: "main",
          navigationTitle: "示例列表",
          searchPlaceholder: "搜索示例",
          throttleSearchMs: 150,
          sections: [
            ui.section(
              "main",
              [
                ui.item({
                  id: "item-1",
                  title: "条目一",
                  subtitle: "副标题",
                  detailMarkdown: "### 详情预览\n支持 Markdown。",
                  actions: [ui.action.callback("open-item", "打开")],
                }),
              ],
              "示例分组",
            ),
          ],
        }),
      });
      return { viewSessionID };
    },
  },
  async onUIEvent(event, ctx) {
    // event.kind: "searchChanged" | "actionTriggered" | "formSubmitted" | "viewClosed"
    if (event.kind === "searchChanged") {
      // 用 event.query 过滤后返回新视图即更新；或调 ctx.api.ui.updateView(viewSessionID, view)
      return { handled: true };
    }
    return { handled: false };
  },
});
```

DSL 命名空间实际导出：`ui.list` / `ui.detail` / `ui.form`、`ui.item` / `ui.section`、`ui.field`（别名 `ui.fields`，含 `ui.field.text/password/textArea/toggle/dropdown/filePicker` 快捷构造）、`ui.metadata`（别名 `ui.meta`）、`ui.accessory`、`ui.action.*`。

- **动作**：`ui.action.copy(id, title, text?)`、`paste`、`openURL(id, title, url?)`、`callback(id, title, opts?)`（线缆 kind 为 `runCallback`，另有 `runCallback` 别名）、`submit(id, title, opts?)`、`make(raw)`；通用动作字段 `{ id, title, kind, shortcut?, style?: "default"|"destructive", payload? }`。`copy`/`paste` 把文本写入 `payload.text`、`openURL` 写入 `payload.url`，由宿主按 kind 原生分发，无需回插件。
- **表单字段 kind**：`text` / `password` / `textArea` / `toggle` / `dropdown`（`options: [{ label, value }]`）/ `filePicker`，均经 `ui.field.*` 或 `ui.form({ fields })` 构造。
- **事件回调**：宿主持有视图时把 `InteractiveUIEvent` 回送至插件 `onUIEvent`——`searchChanged { query }`、`actionTriggered { actionID, itemID?, values? }`、`formSubmitted { values }`、`viewClosed`。返回新视图即更新该视图；后台主动更新则用 `api.ui.updateView(viewSessionID, view)`（`ui.view.update` 能力，入参 `{ viewSessionID, view }`）。
- 可运行参照：无 WebView 的 [json-toolbox 标杆插件](../Examples/TSPlugins/json-toolbox/src/index.ts)（`format`/`minify` 为 `noView`、`inspect` 为 `view` + `ui.list` + 搜索过滤与动作回调）。

### 5.2 HUD / Toast

最轻量的反馈通道，`message`/`title` 均可直接传字符串：

```ts
await ctx.api.ui.hud({ message: "已完成", durationMs: 2000 });
await ctx.api.ui.toast({ title: "守护进程不可用", message: "请先打开密码库插件", style: "failure" });
```

`ui.hud` 入参 `{ message, icon?, durationMs? }`，出参 `{ shown: true }`；`ui.toast` 入参 `{ title, message?, style?: "info"|"success"|"failure" }`，出参 `{ shown: true }`。两者均为 `localMutation`，清单须声明 `ui.hud` / `ui.toast`。

### 5.3 托管 WebView（`mactool-plugin://`、钉位、对话框、消息推送）

托管 WebView 是富交互页面的正道：清单声明 `execution.webviewRoot` + `contributions.views[].kind == "webview"` 后，后端命令经 `ui.webview.open` 打开窗口，前端经 `@mactool/sdk/web` 桥调后端命令。

后端打开窗口并推送初始数据（[mini-review 标杆插件](../Examples/TSPlugins/mini-review/src/index.ts) 的真实写法）：

```ts
const { windowID } = await ctx.api.ui.openWebView({
  viewID: "review-panel",          // 对应清单 views[].id
  title: "审查面板",
  entry: "index.html",             // 相对 webviewRoot 的入口路径
  style: "floatingPanel",
  width: 960,
  height: 720,
  pinnable: true,
});
await ctx.api.ui.postWebViewMessage({
  windowID,
  event: "items:updated",
  payload: { items },
});
```

- **URL 方案**：宿主拦截 `mactool-plugin://<pluginID>/<相对路径>`，严格校验包根与符号链接仍在 `webviewRoot` 内，按扩展名映射 MIME 类型，缺失 404、逃逸 403。前端资源以相对路径引用（vite 构建须 `base: "./"`，见 [ts-webview 模板](../SDK/TypeScript/templates/ts-webview/vite.config.ts) 与 [passvault 构建说明](../TSPlugins/passvault/README.md)）。
- **前端桥**：页面经 `window.mactool` 注入使用 `@mactool/sdk/web`：`bridge.invoke("query", args)` 调后端命令（完整命令 ID 或唯一后缀均可）、`bridge.on(event, handler)` 订阅后端 `ui.webview.post-message` 推送（返回退订函数）；在普通浏览器中调用会抛 `MacToolWebBridgeUnavailableError`，须以 `bridge.isHosted` 先探测并渲染降级 UI（见 [ts-webview 模板前端](../SDK/TypeScript/templates/ts-webview/web/main.ts)）。
- **窗口控制**：`bridge.pin(slot?)` / `bridge.unpin()` / `bridge.expand()` / `bridge.close()`（等价 `bridge.window.*`；宿主注入面即 `window.pin/unpin/expand/close` 四个控件）。`slot` 可选 8 槽位：`top-right`、`top-left`、`bottom-right`、`bottom-left`、`middle-right`、`middle-left`、`top-center`、`bottom-center`（也接受宿主自定义字符串）。
- **文件对话框**：`bridge.openDialog({ title?, canChooseFiles?, canChooseDirectories?, allowsMultipleSelection?, allowedContentTypes? })` → `{ cancelled, paths }`；`bridge.saveDialog({ title?, defaultName? })` → `{ cancelled, path? }`（等价 `bridge.dialog.open/save`）。后端亦可直接调 `api.ui.openFileDialog` / `api.ui.saveFileDialog`（能力 `ui.dialog.open-file` / `ui.dialog.save-file`）。
- **窗口生命周期**：`api.ui.closeWebView(windowID)` 关闭窗口；面板支持标准窗（`standard`）与非激活置顶浮窗（`floatingPanel`），窗口尺寸须落在清单 `window.width` 200...3840、`height` 160...2160 范围内，`pinnable` 决定是否可钉位。

### 5.4 非激活审批浮窗

需要用户亲手确认的敏感操作用非激活审批（不抢夺当前应用焦点的宿主浮窗），如 mini-review 的裁决、passvault 的凭据披露：

```ts
const approval = await ctx.api.ui.requestApproval({
  title: "审查决策",
  reason: "请确认是否批准该条目",
  fields: [
    { label: "条目", value: item.title },
    { label: "当前状态", value: item.status },
  ],
  timeoutSeconds: 120,
  approveLabel: "批准",
  rejectLabel: "拒绝",
});
if (!approval.approved) {
  await ctx.api.ui.hud({ message: "已拒绝" });
  return { approved: false };
}
// 仅在批准后执行后续敏感动作
```

入参 `{ title, reason, fields?: [{ label, value }], timeoutSeconds?, approveLabel?, rejectLabel? }`，出参 `{ approved: boolean, reason?: string }`，能力 `ui.approval.request`。约束：**拒绝必须短路**——被拒后不得继续调用守护进程或披露任何数据（passvault 的 `resolve` 路径正是拒绝时只弹 HUD 且不调用守护进程，见 §8）。

## 6. 统一 MCP 网关接入指南

### 6.1 网关与 stdio 代理

```text
MCP 客户端（Claude Code / Cursor / Claude Desktop）
  │ stdio（逐行 JSON-RPC）
MacToolPluginTool mcp [--socket <path>]
  │ Unix Socket（逐行 JSON-RPC）
~/Library/Application Support/MacTool-Data/mcp.sock
  │
宿主 MCPGatewayServer → 按工具名路由 (pluginID, commandID) → 已启用插件命令
```

- **服务端**：宿主侧监听 `<MacTool-Data>/mcp.sock`（POSIX `0600` 权限，启动时清理旧 socket），缺省即 `~/Library/Application Support/MacTool-Data/mcp.sock`；实现 MCP `2024-11-05` 方法：`initialize`、`ping`、`tools/list`、`tools/call`（`notifications/initialized` 无响应）。`tools/call` 在路由前按工具 `inputSchema` 校验参数，并把结果封装为 `{ content: [{ type: "text", text }], isError }`。
- **客户端转发器**：`MacToolPluginTool mcp [--socket <path>]` 把 stdin 逐行转发到 Unix Socket、响应原样逐行写回 stdout。`stdout` 严格纯净（只写 JSON-RPC 行），一切诊断只写 `stderr`；启动父进程看门狗（ppid 变化约 5 秒内自动退出）、忽略 `SIGPIPE`。无 `--socket` 时默认连接上述 `MacTool-Data/mcp.sock`。
- **声明面**：工具只来自已启用插件清单的 `contributions.mcpTools`（见 §3.6）。插件侧 `definePlugin({ mcpTools })` 可声明同名处理器；清单声明决定网关路由，处理实现仍在插件代码中。

### 6.2 宿主「设置 → MCP 网关」面板

宿主统一设置页内建「**MCP 网关**」固定页签（[HostMCPGatewaySettingsView.swift](../MacTool/App/PluginPlatform/HostMCPGatewaySettingsView.swift)、侧栏路由见 [HostSettingsPageView.swift](../MacTool/App/PluginPlatform/HostSettingsPageView.swift)），提供一站式可视化诊断与接入：

- **网关状态与启停卡**：显示 `mcp.sock` 监听状态（运行中 / 已停止）、手动启动/停止与刷新按钮、Socket 路径等宽展示与一键复制。
- **AI 客户端接入卡**：实时生成开箱可用的 `claude mcp add mactool -- ...` 命令与通用 `mcpServers` JSON（Claude Desktop / Cursor / Codex），支持一键复制到剪贴板；自定义 `--socket` 时自动附带 `--socket <路径>`。
- **已聚合工具列表卡**：展示 `MCPGatewayRegistry.listTools()` 汇总的每个工具名称、归属插件、路由命令 ID 与描述；插件侧设置页（如 [passvault web 设置区](../TSPlugins/passvault/web/index.html)）亦可附带各自工具摘要。
- **冲突诊断告警卡**：仅当跨插件同名冲突发生（`conflicts` 非空）时呈现，标明胜出保留方与被跳过的冲突方。

### 6.3 跨插件工具名冲突：先到保留 + 诊断暴露

- **跨插件冲突（网关注册表）**：注册表按目录清单的 **PluginID 排序**扫描已启用插件、插件内保持声明顺序；同名工具**先到保留**——胜出条目进 `tools/list` 并可被 `tools/call` 路由，后到条目不进列表且**绝不静默覆盖**，逐条记入冲突诊断表（`toolName`、`keptPluginID`、`keptCommandID`、`conflictingPluginID`、`conflictingCommandID`）供宿主展示。启停插件会改变胜出归属，工具名应尽量带插件前缀（如 `review_markdown`、`passvault_status`、`json_format`）以避免冲突。
- **同插件内重复**：同一清单内重复声明同一工具名在清单校验期即被拒绝（`idConflict: 重复 MCP 工具名 …`），不会进入注册表——两类冲突机制不要混淆。

### 6.4 客户端配置示例

前置：MacTool 正在运行且目标插件已启用（注册表只汇总已启用插件）；`<MacToolPluginTool>` 须填构建出的工具二进制绝对路径（如经 `build-ts-plugins.sh` 解析出的 `MACTOOL_PLUGIN_TOOL`）。

Claude Code（命令行添加，参数 `--` 之后是转发器命令与参数）：

```sh
claude mcp add mactool -- "<MacToolPluginTool 绝对路径>" mcp
claude mcp get mactool   # 核对 Command/Args；重启 Claude Code 会话使配置生效
```

Claude Desktop（`claude_desktop_config.json`）与 Cursor（`mcp.json`）通用 JSON（两者都吃 `mcpServers`）：

```json
{
  "mcpServers": {
    "mactool": {
      "command": "<MacToolPluginTool 绝对路径>",
      "args": ["mcp"]
    }
  }
}
```

非缺省 socket 时追加 `--socket` 参数：

```json
{
  "mcpServers": {
    "mactool": {
      "command": "<MacToolPluginTool 绝对路径>",
      "args": ["mcp", "--socket", "<mcp.sock 绝对路径>"]
    }
  }
}
```

改完配置须重启客户端会话（运行中的会话不热加载 MCP 配置；此口径与存量 [PassVault AGENT-GUIDE](../Plugins/PassVault/AGENT-GUIDE.md) 的 MCP 配置章节一致）。

## 7. 统一打包与发布

### 7.1 三个仓库脚本

| 脚本 | 用途 | 关键参数/环境 |
| --- | --- | --- |
| [build-ts-plugins.sh](../Scripts/build-ts-plugins.sh) | 统一构建并打包全部 TS 插件：构建 SDK → 每插件 `typecheck` + `build` → `validate` → 暂存副本排除 `node_modules` → `package --arch noarch` → `verify` → zip 到 `dist/ts-plugins/<插件名>.mactool-plugin.zip` | `[<插件名> …]` 只构建指定插件；`--examples` 同时构建 `Examples/TSPlugins/*` 标杆插件；`--install-dev` 打包后 `install --dev` 覆盖安装；`--data-dir <目录>`（缺省 `~/Library/Application Support/MacTool-Data`）；`--output <目录>`（缺省仓库 `dist/ts-plugins`）；环境变量 `MACTOOL_PLUGIN_TOOL` / `MACTOOL_DERIVED_DATA` |
| [verify-ts-plugin-platform.sh](../Scripts/verify-ts-plugin-platform.sh) | 平台全链路端到端验证（6 步）：① SDK 与 Extension Host 构建测试 ② 两标杆插件构建 ③ 工具 `validate → package → verify`（`noarch`）④ 真实 Extension Host JSON-RPC 闭环 ⑤ Unix Socket + `MacToolPluginTool mcp` 代理往返 ⑥ `TSPlugins/markreview` & `TSPlugins/passvault` 构建测试 + `build-ts-plugins.sh --examples` 产出 4 份 ZIP | 环境变量 `MACTOOL_DERIVED_DATA`（缺省 `./DerivedData`） |
| [bundle-node-runtime.sh](../Scripts/bundle-node-runtime.sh) | 将 Node 二进制内置进 `MacTool.app` 的 `Contents/Resources/runtime/node`（可选，发行版） | `<MacTool.app 路径>` 必传；`--node <路径>`、`--dry-run`、`--codesign [--identity <身份>]`；环境变量 `MACTOOL_NODE_BIN` / `CODESIGN_IDENTITY` |

常用入口：

```sh
./Scripts/build-ts-plugins.sh                    # 构建 TSPlugins/* 全部插件并打包
./Scripts/build-ts-plugins.sh markreview         # 只构建指定插件
./Scripts/build-ts-plugins.sh --examples --install-dev   # 含标杆插件并覆盖安装到本机数据目录
./Scripts/verify-ts-plugin-platform.sh           # 全链路验证（6 步）
```

### 7.2 内置 Node：官方自包含二进制与 Homebrew shim 的区别

- **宿主定位顺序**（`NodeRuntimeLocator`）：注入的 bundled 路径（发行版缺省即 `<App>/Contents/Resources/runtime/node`）→ 环境变量 `MACTOOL_NODE_BIN` → `/opt/homebrew/bin/node` → `/usr/local/bin/node` → `/usr/bin/node`。候选须解析符号链接后为普通可执行文件（目录与不可执行文件跳过）；内置缺失时自动回落。
- **官方自包含 Node 二进制**：直接可执行的 Node 本体。脚本复制前以 `lipo` 校验「应用的每个架构都被 Node 覆盖」（universal 应用要求 universal Node），复制后 `chmod 0755` 并复核架构；`--dry-run` 只探测校验不修改 `.app`；`--codesign` 时对内置二进制签名（缺省 ad-hoc 身份 `-`，可用 `--identity` 或 `CODESIGN_IDENTITY` 指定）。发行内置应选此类自包含二进制。
- **Homebrew shim（符号链接）**：Homebrew 的 `/opt/homebrew/bin/node` 是指向 Cellar 目标的符号链接而非本体。脚本用 `cp -L` 复制其目标本质这一步能解链，但脚本明示：**发行内置前请确认所选 Node 为自包含可执行文件**——不要把 shim 路径本身当发行/runtime 交付物到处分发。本机开发允许经上述探测顺序回落到 Homebrew Node 直接启动验证。

### 7.3 可选 Ed25519 插件包签名

签名通道真实可用但默认不启用（[MacToolPluginToolMain.swift](../MacToolPluginTool/MacToolPluginToolMain.swift)）：

- 打包时注入环境变量 `MACTOOL_PLUGIN_SIGNING_KEY_HEX`（32 字节 Ed25519 私钥种子十六进制）→ 工具以真实 Ed25519 签名写出 `integrity.json`；未注入则写出未签名完整性清单（`package` 摘要显示「未签名（开发）」）。
- 验签时注入 `MACTOOL_PLUGIN_PUBLIC_KEY_HEX`（原始公钥十六进制）→ `verify` 走真实验签；未注入则保持未配置验证器（签名存在时明确拒绝、绝不冒充通过）。
- 宿主侧：把公钥经构建设置注入 Info.plist 的 `MacToolPluginPublicKey` 后，宿主据此强制 release 模式拒绝未签名包；不注入则维持 development 模式（完整性自洽、未签名仅记诊断）。密钥对生成：`swift Scripts/generate-plugin-signing-key.swift`（私钥仅存仓库 Secrets/本地环境，绝不入库；轮换密钥后旧签名包将被拒绝）。仓库根 [README](../README.md) 的「插件包签名（可选）」段为发布侧配置口径。

## 8. 存量插件迁移决策矩阵与实战案例

### 8.1 决策矩阵

| 插件特征 | 路线 | `execution.mode` | 说明 |
| --- | --- | --- | --- |
| 纯逻辑 / 文本处理 / 命令编排 / 声明式列表或托管 WebView，无原生框架依赖 | **全量迁移 TS** | `extensionHost` | 28 项标准能力覆盖剪贴板、对话框、审批、存储、网络等日常面；不需要自有进程 |
| 已有成熟原生/后端守护进程（加密内核、同步、IPC 协议），TS 侧只需命令转发、快速搜索、审批与窗口外壳 | **TS 外壳 + 底层守护进程** | `extensionHost`（经 Unix Socket 驱动守护进程，必要时 `process.exec` 白名单探测） | 不碰加密内核与 DEK；安全边界仍在守护进程，TS 只做路由与回执剥离 |
| 依赖实时原生框架与高频回调：`CGEventTap` 事件拦截（鼠标/滚动/键盘增强）、`ScreenCaptureKit` 屏幕捕获、`AVAudioEngine` 音频引擎等 | **保留原生 / 独立进程** | `process` 或 `inProcess` | 这些能力不在 28 项标准能力目录内，且对实时性/权限模型敏感；强迁 TS 只能绕行（见截图/滚动/语音输入等存量实现经 `ScreenCaptureKit`、`CGEventTap`、`AVAudioEngine` 直调系统框架） |
| 无自定义代码，仅步骤编排 | 保持声明式 | `declarative` | `workflowPath`/`workflowInline` 工作流，无需迁 TS |
| 需要自有原生窗口生命周期、独立 App 进程形态 | 保持独立进程 | `process` | `protocolVersion + entrypoints` 路线，与 TS 平台并存 |

判据链：先问「能力是否在 28 项目录内」→ 再问「是否需要实时原生回调」→ 再问「内核是否已在可复用的守护进程中」。前两者均否且内核可复用，走中间路线；全否则全量 TS；任一为是（含实时原生框架），保留原生。

### 8.2 案例一：MarkReview —— 纯 TS + 双页托管 WebView（全量迁移）

[TSPlugins/markreview](../TSPlugins/markreview/README.md)（`com.mactool.ts.markreview`）是存量 Swift 插件 `Plugins/MarkReview` 的 100% TypeScript 等价实现，不改动存量插件任何文件：

- 清单：`extensionHost`，`entry: dist/index.mjs`、`webviewRoot: dist/web`；15 条命令（`open`/`review`/`inbox` 三条 `view`，`review` 声明 `timeoutMs: 1800000` 挂起等裁决，其余 `noView` 桥接命令含 `get-document`、`submit-review`、`open-file`、`save-file`、钉位系列）；热键 `Option+Command+M` → `open`。
- 视图：双页托管 WebView——`review`（`index.html`，`floatingPanel` 1040×760，可钉位）与 `inbox`（`inbox.html`，520×640，可钉位）。
- MCP：`review_markdown` → `review`、`open_markdown_file` → `open`，经宿主统一网关，**无独立守护进程**。
- 实现特征：本地 Markdown 文件以 UTF-8 在 Extension Host 内读写（`src/index.ts` 以 `node:fs/promises` 的 `readFile`/`writeFile` 完成），「确认通过」且存在原文件时写回，写失败不阻断裁决回传；8 槽位钉位状态、挂起 Promise 的超时/取消清理均在 TS 侧状态表内完成。清单仅声明实际使用的 8 项能力（`ui.webview.*` 三项、`ui.dialog.*` 两项、`ui.hud`、`storage.kv.get/set`）。

启示：凡逻辑可由标准能力 + Node 运行时表达、无原生框架强依赖的插件，优先全量 TS，获得 `noarch`、热重载与统一网关的全部收益。

### 8.3 案例二：PassVault —— 薄 TS 外壳 + 复用 `pwbd.sock` Rust 守护进程

[TSPlugins/passvault](../TSPlugins/passvault/README.md)（`com.mactool.ts.passvault`）是与之相对的中间路线：替代原「109 MB 静态库绑定 + SwiftUI 外壳」，但**不碰加密内核**——SQLCipher 保险库、钥匙串 DEK 与多设备同步仍由现有 Rust 守护进程（`pwb` / `pwbd.sock`）承载，TS 插件只是经 pv-ipc 协议（Unix Socket 上每行一个 JSON）驱动它的薄外壳：

- 清单：`extensionHost`；25 条命令（`open`、`quick-search` 两条 `view`，其余 `noView` 转发到守护进程方法，连字符命令 ID 转发时还原为下划线方法名）；视图 `vault`（`index.html`，`standard` 980×680，`pinnable: false`）；热键 `Option+Command+P` → `open`、`Option+Shift+P` → `quick-search`。
- 快速搜索只拉条目**元数据**构造 `ui.list`，列表与详情绝不含字段值，TS 侧还逐条剥离秘密样式键；选「复制口令」先弹 `ui.approval.request`（120 秒），拒绝不调守护进程，批准后凭据由守护进程以 `pv://<id>#<字段>` 引用投放剪贴板，TS 只收回执（兜底明文路径以 `clipboard.write { concealed: true, ttlSeconds: 30 }` 写入并剥离明文）。
- MCP 只暴露 5 个工具（`passvault_status`、`passvault_search`、`passvault_resolve`、`passvault_item_list`、`passvault_audit_tail`），全部只回元数据或投放回执（拒绝回 `delivered: false`），明文口令绝不进入 MCP 输出；`item-get`、写入与同步管理特意不暴露给 MCP。
- 连接：零依赖 `node:net` 客户端按 `MACTOOL_PASSVAULT_SOCKET` → 插件数据目录 `pwbd.sock`（≤100 字节口径）→ 旧版短路径顺序探测；守护进程未运行则命令返回可读引导错误（不崩 Extension Host）。清单 `process.exec` 的 `destinations` 白名单仅 `pwb`、`pwb-rust`（仅 `probePwb` 探测）。
- 前提边界：插件不持有 DEK、不做加解密；保险库数据面可用与否取决于原密码库插件已激活解锁或独立 `pwb-rust daemon` 在监听。

启示：内核已在原生守护进程且安全模型成熟时，不要把内核迁进 TS——迁「外壳与交互面」（命令面板、审批、WebView 四页签、统一网关工具映射），内核原样复用。

### 8.4 何时坚决保留原生

`CGEventTap`（滚动/鼠标/键盘事件拦截）、`ScreenCaptureKit`（屏幕捕获）、`AVAudioEngine`（音频播放/录制引擎）等能力既不在 28 项标准能力目录内，又依赖系统框架的实时回调与权限模型（见 [架构文档](../docs/architecture.md) 对滚动会话 `CGEventTap`、截图链路 `ScreenCaptureKit` 的描述，以及存量实现对三者的直接调用）。这类插件保留 `process` / `inProcess` 原生形态与宿主并存；其 MCP 工具如有需要，经各自存量 MCP 通道或把工具声明同步进清单贡献后由统一网关路由（清单 `mcpTools[].command` 必须引用已声明命令）。

## 9. 常见排障速查

| 现象 | 判因与处置 |
| --- | --- |
| `validate` 报执行入口缺失 | 先 `npm run build` 产出 `dist/index.mjs` 再校验；`validate` 要求 `entry` 产物在包内存在 |
| 入口命令未声明 `definePlugin` 默认导出 | 确认使用 `export default definePlugin({ commands: { ... } })`（见 §4.1）；`new --template ts\|ts-webview` 已默认按此格式生成 |
| `package` 输出目录非空被拒 | 输出目录须不存在或为空；且不能是源目录本身或其祖先；嵌套在源目录内的输出前缀会被整体排除 |
| 包里混入 `node_modules` | 打包前用暂存副本排除 `node_modules/`（SDK 已由 esbuild 打进 `dist`）；直接对源码目录打包会把构建期依赖一并登记 |
| `install` 报目标已存在 | 同 ID 同版本目录已存在且未加 `--dev`：开发迭代用 `--dev`（新包全量校验通过后才覆盖，旧安装不会被半截替换） |
| `dev` 改文件后无重载 | 会话构建/校验失败时保留旧代次且不触发回调（看会话日志的构建或校验诊断）；仅 `extensionHost` 插件走 TS 会话，确认清单回显 `mode=extensionHost` |
| MCP `tools/list` 缺工具 | 插件未启用（注册表只汇总已启用插件）、工具名跨插件冲突被先到保留（见 §6.3 诊断），或客户端未重启加载新配置 |
| WebView 桥调用抛 `MacToolWebBridgeUnavailableError` | 页面不在托管 WebView 内（普通浏览器打开）：先用 `isHosted` 探测降级渲染，在宿主窗口中打开才有钩子 |
| `process.exec` 被拒 | `executable` 未命中清单 `destinations` 白名单（基名精确匹配或绝对路径精确匹配）：补声明后重打包；禁止经 shell 绕行 |
| 审批被拒后仍想继续操作 | 按 §5.4：拒绝即短路，不得以其他通道绕过审批披露数据 |

## 10. 延伸阅读（源码地图）

| 主题 | 入口 |
| --- | --- |
| 冻结协议（线缆、能力目录、UI 与网关口径） | [统一 TypeScript 平台设计](unified-ts-plugin-platform-design.md) |
| SDK 导出与门面实现 | [index.ts](../SDK/TypeScript/sdk/src/index.ts)、[types.ts](../SDK/TypeScript/sdk/src/types.ts)、[ui.ts](../SDK/TypeScript/sdk/src/ui.ts)、[web.ts](../SDK/TypeScript/sdk/src/web.ts)、[SDK README](../SDK/TypeScript/sdk/README.md) |
| 能力常量与副作用目录 | [StandardCapabilities.swift](../MacTool/PluginSDK/Public/StandardCapabilities.swift) |
| 清单模型与贡献结构 | [PluginManifest.swift](../MacTool/PluginSDK/Manifest/PluginManifest.swift)、[ManifestContributions.swift](../MacTool/PluginSDK/Manifest/ManifestContributions.swift)、[PluginExecutionModels.swift](../MacTool/PluginSDK/Manifest/PluginExecutionModels.swift)、[PluginManifestModels.swift](../MacTool/PluginSDK/Manifest/PluginManifestModels.swift) |
| 工具子命令与模板生成 | [PackageToolCore.swift](../MacToolPluginTool/PackageToolCore.swift)、[PackageToolTemplates.swift](../MacToolPluginTool/PackageToolTemplates.swift)、[PackageToolTypes.swift](../MacToolPluginTool/PackageToolTypes.swift)、[TSPluginCLI.swift](../MacToolPluginTool/TSPluginCLI.swift)、[MCPProxyCLI.swift](../MacToolPluginTool/MCPProxyCLI.swift) |
| 官方模板骨架 | [templates/ts](../SDK/TypeScript/templates/ts/src/index.ts)、[templates/ts-webview](../SDK/TypeScript/templates/ts-webview/src/index.ts)、[ts-webview 前端](../SDK/TypeScript/templates/ts-webview/web/main.ts) |
| 标杆插件 | [json-toolbox](../Examples/TSPlugins/json-toolbox/src/index.ts)、[mini-review](../Examples/TSPlugins/mini-review/src/index.ts) |
| 落地插件案例 | [MarkReview README](../TSPlugins/markreview/README.md)、[PassVault README](../TSPlugins/passvault/README.md) |
| 构建/验证/运行时脚本 | [build-ts-plugins.sh](../Scripts/build-ts-plugins.sh)、[verify-ts-plugin-platform.sh](../Scripts/verify-ts-plugin-platform.sh)、[bundle-node-runtime.sh](../Scripts/bundle-node-runtime.sh)、[generate-plugin-signing-key.swift](../Scripts/generate-plugin-signing-key.swift) |
| Extension Host 与清单示例 | [Runtime/ExtensionHost](../Runtime/ExtensionHost/src/main.ts)；[markreview manifest](../TSPlugins/markreview/manifest.json)、[passvault manifest](../TSPlugins/passvault/manifest.json) |
