# MacTool 统一 TypeScript 插件平台架构与契约设计（方案 A）

> 状态：W0–W4 已落地基线（W0 契约冻结于 2026-12-14，W1–W4 实现与验证已落地） · 本文档仍为唯一协议真源；插件作者操作手册见 [TypeScript 插件开发指南](ts-plugin-developer-guide.md)。

## 1. 架构总览

**Swift 原生宿主 + 单共享 Node.js Extension Host + 100% 统一 TypeScript 插件架构。**

- **MacTool 宿主（Swift）**：承担所有 macOS 原生能力（系统能力后端、安全鉴权、Command Palette、原生交互视图容器、托管 `WKWebView` 面板、非激活审批浮窗、统一 MCP 网关、热键注册），并继续兼容运行存量 `process` / `inProcess` / `declarative` 插件。
- **共享 Extension Host（Node.js ≥ 20，ESM）**：宿主懒启动 **1 个**常驻子进程运行所有已启用 `extensionHost` 插件。各插件在独立模块作用域内运行，通过宿主签发的独占 `pluginToken` 隔离权限边界。
- **插件开发（TypeScript）**：所有新插件使用统一 `@mactool/sdk` 编写、`esbuild`（及可选 `vite`）构建为轻量 `dist/index.mjs`（与可选 `dist/web/`），包体通常为数十 KB，标记为 `noarch`，支持毫秒级热重载。

### 模块依赖边界（必须通过 `Scripts/check-module-boundaries.sh`）

| 模块 | 允许导入的内部模块 | AppKit / SwiftUI |
| --- | --- | --- |
| `CoreTypes` | 无 | 禁止 |
| `ServiceContracts` | `CoreTypes` | 禁止 |
| `PluginSDK` | `ServiceContracts`, `CoreTypes` | 禁止 |
| `PluginKernel` | `PluginSDK` | 禁止 |
| `ExtensionTransport` | `PluginSDK` | 禁止（严禁 import `PluginKernel`） |
| `PlatformServices` | `PluginSDK` | 允许 AppKit / Security / LocalAuthentication / Carbon；禁止 SwiftUI 与 `PluginKernel` |
| `PluginUI` | `PluginSDK` | 允许 AppKit / SwiftUI / WebKit；禁止 `PluginKernel` / `PlatformServices` / `ExtensionTransport` / `MacTool` |
| `MacTool` (App) | 上述全部平台模块 | 允许（禁止导入业务 Feature 库） |

跨模块解耦全部通过 `PluginSDK` 中冻结的协议与 DTO 完成：
- `ExtensionTransport` ↔ `PluginKernel`：`ExtensionHostTransportClient`（`MacTool/PluginSDK/Protocol/ExtensionHostMessages.swift`）
- `PlatformServices` ↔ `PluginKernel`：`PlatformCapabilityHandling`（`MacTool/PluginSDK/Public/StandardCapabilities.swift`）
- `PluginUI` ↔ `MacTool` / `PluginKernel`：值类型模型与回调闭包（`MacTool/PluginSDK/Public/InteractiveUIModels.swift`）

---

## 2. 清单与完整性扩展规范（`manifestVersion: 1`）

### 2.1 `execution.mode = "extensionHost"`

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
        "description": "供 Agent 调用的工具",
        "command": "com.example.my-tool.search",
        "inputSchema": { "type": "object" }
      }
    ]
  }
}
```

校验约束（全部由 `ManifestSchemas` + `ManifestValidator` 强制执行）：
- `execution.mode == "extensionHost"` 时，仅允许 `["mode", "entry", "webviewRoot"]`；`entry` 必填且经 `PackagePathConfinement.validate`；`webviewRoot` 可选且经 `PackagePathConfinement.validate`。
- `contributions.commands[]` 可选增量字段：
  - `mode`: `"noView" | "view" | "menuBar"`
  - `subtitle`: 字符串，1...128 Unicode 码点
  - `keywords`: 字符串数组，最多 16 项，每项 1...64 码点
- `contributions.hotkeys[]`（最多 64 项）：`{ command: CommandID, defaultShortcut: String (1...64 码点) }`；引用的 `command` 必须声明于 `contributions.commands`，且同一 `command` 不重复声明热键。
- `contributions.views[]`（最多 64 项）：
  - `id`: 1...64 字节（仅 ASCII 字母/数字/`.`/`-`/`_`，插件内唯一）
  - `title`: 1...128 码点
  - `command`: `CommandID`（必须已声明于 `contributions.commands`）
  - `kind`: `"declarative" | "webview"`
  - `entry`: 可选包相对路径（经 `PackagePathConfinement`；`kind == "webview"` 时必填）
  - `window`: 可选 `{ style?: "standard" | "floatingPanel", width?: Int (200...3840), height?: Int (160...2160), pinnable?: Bool }`
  - 语义规则：`kind == "webview"` 且 `execution.mode == "extensionHost"` 时，`execution.webviewRoot` 必须非空。
- `contributions.mcpTools[]`（最多 128 项）：
  - `name`: 1...64 字节（仅 `[a-zA-Z0-9_-]`，插件内唯一）
  - `description`: 1...512 码点
  - `command`: `CommandID`（必须已声明于 `contributions.commands`）
  - `inputSchema`: `JSONSchema`
- `integrity.json`：`declaredArchitectures` 允许 `"noarch"`；`PackageIntegrityVerifier` 在 `hostArchitecture` 命中或 `declaredArchitectures.contains("noarch")` 时放行。`entrypointPaths(from:)` 对 `.extensionHost` 返回 `[entry]`。

---

## 3. 单共享 Node Extension Host 线缆协议（`Content-Length` JSON-RPC 2.0）

- 传输：`stdin` / `stdout` 专用于 `Content-Length: <bytes>\r\n\r\n<UTF-8 JSON>` 帧（Node 侧**必须**使用 `Buffer.byteLength(payload, "utf8")` 计算字节长度）；诊断日志一律输出到 `stderr`。
- 单帧上限对齐 `RPCLimits.standard`（1 MiB）。
- 协议版本：`protocolVersion = 1`。

### 3.1 宿主 → Extension Host 方法

| 方法名 | 参数 JSON | 响应 JSON |
| --- | --- | --- |
| `extHost.initialize` | `{ "hostSessionID": string, "protocolVersion": 1 }` | `{ "runtime": "node", "runtimeVersion": string, "protocolVersion": 1 }` |
| `extHost.plugin.load` | `{ "pluginID": string, "pluginVersion": string, "entryPath": string, "packageDir": string, "dataDir": string, "pluginToken": string, "grantedCapabilities": string[], "webviewRoot"?: string }` | `{ "loaded": true, "commandIDs": string[], "mcpTools": string[] }` |
| `extHost.plugin.activate` | `{ "pluginID": string, "generation": string, "pluginToken": string, "grantedCapabilities": string[] }` | `{ "generation": string, "commandIDs": string[], "providerIDs": string[] }` |
| `extHost.plugin.deactivate` | `{ "pluginID": string, "generation": string, "reason": "disabled"\|"idle"\|"shutdown"\|"update"\|"activationFailed"\|"fault" }` | `{ "generation": string, "released": true, "residuals": [] }` |
| `extHost.plugin.reload` | `{ "pluginID": string, "generation": string, "entryPath": string, "pluginToken": string, "grantedCapabilities": string[] }` | `{ "generation": string, "commandIDs": string[], "providerIDs": string[] }` |
| `extHost.plugin.health` | `{ "pluginID": string }` | `{ "state": "ready"\|"activating"\|"active"\|"stopping", "generation"?: string, "activeOperations": number, "resourceCount": number, "memoryRSSBytes"?: number }` |
| `extHost.command.execute` | `{ "pluginID": string, "context": OperationWireContext, "commandID": string, "input": any, "streams"?: StreamDescriptor[] }` | `InvocationResult` (`{ "operationID": string, "output": any, "streams": [], "warnings"?: string[] }`) |
| `extHost.service.invoke` | `{ "pluginID": string, "context": OperationWireContext, "providerID": string, "configurationID": string, "contractID": string, "contractVersion": string, "methodID": string, "input": any, "streams"?: StreamDescriptor[] }` | `InvocationResult` |
| `extHost.ui.event` | `{ "pluginID": string, "viewSessionID": string, "event": InteractiveUIEvent }` | `{ "handled": true, "view"?: InteractiveUIView }` |
| `extHost.task.cancel` | `{ "pluginID": string, "context": OperationWireContext, "reason": string }` | `{ "operationID": string, "ack": "accepted"\|"alreadyFinished"\|"notFound" }` |

### 3.2 Extension Host → 宿主入站方法

所有入站请求均携带宿主签发的 `pluginToken`。宿主通过 `pluginToken` 查表解析出权威 `(pluginID, generation)`，绝不采信插件参数内自报的插件 ID；若处于活跃操作上下文中，`context` 携带宿主的 `OperationWireContext`，否则宿主为插件级后台交互建立/绑定权威操作上下文。

| 方法名 | 参数 JSON | 响应 JSON |
| --- | --- | --- |
| `extHost.inbound.capability` | `{ "pluginToken": string, "request": CapabilityRequestParams }` | `CapabilityRequestResult` (`{ "operationID": string, "output": any }`) |
| `extHost.inbound.settingsSnapshot` | `{ "pluginToken": string, "request": SettingsSnapshotParams }` | `SettingsSnapshotResult` (`{ "revision": number, "values": object }`) |
| `extHost.inbound.settingsUpdate` | `{ "pluginToken": string, "request": SettingsUpdateParams }` | `SettingsUpdateResult` (`{ "revision": number }`) |
| `extHost.inbound.uiUpdate` | `{ "pluginToken": string, "viewSessionID": string, "view": InteractiveUIView }` | `{ "ok": true }` |

### 3.3 错误码映射

遵循 `ReservedRPCCode`（`CoreTypes/ErrorAndEffectTypes.swift`）：
- `invalidState = 1001`, `permissionDenied = 1002`, `dependencyUnavailable = 1003`, `cancelled = 1004`, `deadlineExceeded = 1005`, `resourceExpired = 1006`, `quotaExceeded = 1007`, `outcomeUnknown = 1008`, `staleGeneration = 1009`, `businessFailure = 1100`, `revisionConflict = 1101`。
- 错误 `data`：`{ "kind": string, "operationID"?: string, "outcome": "none"|"committed"|"unknown", "retry": "never"|"safe"|"afterUserAction", "details"?: object }`。

---

## 4. v1 标准能力目录与精确 JSON 契约

注意：MacTool `CapabilityID` 采用 `.namespaced` 格式（仅允许小写 ASCII、数字、`.` 与 `-`，**不允许大写字母与下划线**）。所有能力 ID 均严格采用点分 + 短横线命名：

| 能力 ID | 副作用 | 输入 JSON | 输出 JSON |
| --- | --- | --- | --- |
| `clipboard.read` | `pure` | `{}` | `{ "text"?: string, "imageBase64"?: string, "changeCount": number }` |
| `clipboard.write` | `localMutation` | `{ "text"?: string, "imageBase64"?: string, "concealed"?: boolean, "ttlSeconds"?: number, "pasteToFrontmost"?: boolean }` | `{ "written": true, "changeCount": number }` |
| `ui.hud` | `localMutation` | `{ "message": string, "icon"?: string, "durationMs"?: number }` | `{ "shown": true }` |
| `ui.toast` | `localMutation` | `{ "title": string, "message"?: string, "style"?: "info"\|"success"\|"failure" }` | `{ "shown": true }` |
| `ui.view.render` | `localMutation` | `{ "viewSessionID"?: string, "view": InteractiveUIView }` | `{ "viewSessionID": string }` |
| `ui.view.update` | `localMutation` | `{ "viewSessionID": string, "view": InteractiveUIView }` | `{ "updated": true }` |
| `ui.webview.open` | `localMutation` | `{ "viewID": string, "title"?: string, "entry"?: string, "width"?: number, "height"?: number, "style"?: "standard"\|"floatingPanel", "pinnable"?: boolean }` | `{ "windowID": string }` |
| `ui.webview.post-message` | `localMutation` | `{ "windowID": string, "event": string, "payload"?: any }` | `{ "delivered": boolean }` |
| `ui.webview.close` | `localMutation` | `{ "windowID": string }` | `{ "closed": boolean }` |
| `ui.approval.request` | `localMutation` | `{ "title": string, "reason": string, "fields"?: [{"label": string, "value": string}], "timeoutSeconds"?: number, "approveLabel"?: string, "rejectLabel"?: string }` | `{ "approved": boolean, "reason"?: string }` |
| `ui.dialog.open-file` | `pure` | `{ "title"?: string, "canChooseFiles"?: boolean, "canChooseDirectories"?: boolean, "allowsMultipleSelection"?: boolean, "allowedContentTypes"?: string[] }` | `{ "cancelled": boolean, "paths": string[] }` |
| `ui.dialog.save-file` | `localMutation` | `{ "title"?: string, "defaultName"?: string }` | `{ "cancelled": boolean, "path"?: string }` |
| `network.egress` | `remoteMutation` | `{ "account": string, "url": string, "method"?: string, "headers"?: Record<string,string>, "bodyBase64"?: string, "credentialRef"?: string }` | 复用 `FileNetworkCapabilityHandler` 输出 |
| `storage.kv.get` | `pure` | `{ "key": string }` | `{ "found": boolean, "value"?: any }` |
| `storage.kv.set` | `localMutation` | `{ "key": string, "value": any }` | `{ "saved": true }` |
| `storage.kv.delete` | `localMutation` | `{ "key": string }` | `{ "deleted": boolean }` |
| `storage.kv.list` | `pure` | `{ "prefix"?: string }` | `{ "keys": string[] }` |
| `file.read` | `pure` | `{ "account": string, "path": string, "maximumBytes"?: number }` | 复用 `FileNetworkCapabilityHandler` 输出 |
| `file.write` | `localMutation` | `{ "account": string, "path": string, "dataBase64": string }` | 复用 `FileNetworkCapabilityHandler` 输出 |
| `secrets.get` | `pure` | `{ "key": string }` | `{ "found": boolean, "value"?: string }` |
| `secrets.set` | `localMutation` | `{ "key": string, "value": string }` | `{ "saved": true }` |
| `secrets.delete` | `localMutation` | `{ "key": string }` | `{ "deleted": boolean }` |
| `auth.biometric` | `pure` | `{ "reason": string }` | `{ "authenticated": boolean, "error"?: string }` |
| `system.open` | `localMutation` | `{ "target": string }` | `{ "opened": boolean }` |
| `system.frontmost-app` | `pure` | `{}` | `{ "bundleID"?: string, "name"?: string, "pid"?: number }` |
| `system.selected-text` | `pure` | `{}` | `{ "text"?: string }` |
| `status-bar.update` | `localMutation` | `{ "title"?: string, "fraction"?: number, "rings"?: number[][], "tooltip"?: string }` | `{ "updated": true }` |
| `process.exec` | `localMutation` | `{ "executable": string, "args"?: string[], "stdin"?: string, "timeoutMs"?: number }` | `{ "exitCode": number, "stdout": string, "stderr": string, "timedOut": boolean }` |

约束说明：
- `process.exec` 必须在插件 manifest 的 `capabilities` 里将该能力的 `destinations` 声明允许的可执行文件基名或绝对路径白名单；运行时由 `CapabilityAuthorizationRouter` + `SafeProcessExecHandler` 双重核验并直接 `Foundation.Process` 启动（严禁 shell）。
- `system.open` 仅允许 `http`、`https`、`file` 三类 scheme。
- `storage.kv.*` 单值限制 ≤ 256 KiB、单插件 KV 总量 ≤ 4 MiB，文件落盘在 `<dataRoot>/<pluginID>/kv.json`。

---

## 5. 交互式声明式 UI 与托管 WebView 协议

### 5.1 `InteractiveUIView`

三种根视图类型（`kind` 字段区分）：
1. **`list`**：
   - `id`: string, `navigationTitle`?: string, `searchPlaceholder`?: string, `searchText`?: string, `isLoading`?: bool, `throttleSearchMs`?: int
   - `sections`: `[{ id, title?, items: [InteractiveListItem] }]`
   - `InteractiveListItem`: `{ id, title, subtitle?, icon?, accessories?: [{ text?, tag?, color?, icon? }], detailMarkdown?, actions: [InteractiveAction] }`
2. **`detail`**：
   - `id`: string, `navigationTitle`?: string, `markdown`: string, `metadata`?: `[{ label, value, color? }]`, `actions`: `[InteractiveAction]`
3. **`form`**：
   - `id`: string, `navigationTitle`?: string, `submitTitle`?: string, `fields`: `[InteractiveFormField]`, `actions`?: `[InteractiveAction]`
   - `InteractiveFormField`: `{ id, kind: "text"|"password"|"textArea"|"toggle"|"dropdown"|"filePicker", title, placeholder?, value?, required?, options?: [{ label, value }] }`

`InteractiveAction`:
- `{ id, title, kind: "copy"|"paste"|"openURL"|"runCallback"|"submit", shortcut?: string, style?: "default"|"destructive", payload?: object }`

`InteractiveUIEvent`（宿主持有交互视图时回调至 `extHost.ui.event`）：
- `{ kind: "searchChanged", query: string }`
- `{ kind: "actionTriggered", actionID: string, itemID?: string, values?: Record<string, any> }`
- `{ kind: "formSubmitted", values: Record<string, any> }`
- `{ kind: "viewClosed" }`

### 5.2 托管 WebView (`mactool-plugin://<pluginID>/...`)

- `PluginSchemeHandler` 拦截 `mactool-plugin://<pluginID>/<relativePath>`：严格校验包根路径（`PackagePathConfinement` + 解析符号链接仍在 `webviewRoot` 内），按扩展名映射 MIME 类型（`.html`, `.js`, `.mjs`, `.css`, `.json`, `.svg`, `.png`, `.woff2` 等），缺失返回 404，逃逸返回 403。
- 宿主在 DocumentStart 注入 `window.mactool`：
  - `invoke(commandSuffixOrFullID: string, args?: any): Promise<any>`
  - `on(event: string, handler: (payload: any) => void): () => void`
  - `window.pin(slot?)`, `window.unpin()`, `window.expand()`, `window.close()`
  - `dialog.open(opts)`, `dialog.save(opts)`
- 面板支持标准窗与非激活置顶浮窗（`floatingPanel`），内置 Edit 菜单支持 `Cmd+C/V/X/A/Z`，可选 8 槽位钉位（`top-right`, `top-left`, `bottom-right`, `bottom-left`, `middle-right`, `middle-left`, `top-center`, `bottom-center`）。

---

## 6. 统一 MCP 网关协议

- **服务端（宿主侧 `MCPGatewayServer`）**：
  - 监听 `<MacTool-Data>/mcp.sock`（POSIX `0600` 权限，启动时清理旧 socket）。
  - 接受换行分隔 JSON-RPC 2.0 请求，实现 MCP `2024-11-05` 方法：`initialize`、`ping`、`tools/list`、`tools/call`、`notifications/initialized`（无响应）。
  - `tools/list`：由 `MCPGatewayRegistry` 从 `PluginCatalog` 汇总所有已启用插件的 `contributions.mcpTools`（冲突工具名在启用期检测并拒绝/诊断）。
  - `tools/call`：校验目标工具 `inputSchema`，路由至对应插件命令 `(pluginID, commandID)`，结果封装为 `{ content: [{ type: "text", text }], isError }`。
- **客户端转发器（`mactool-plugin mcp [--socket <path>]`）**：
  - stdio 逐行 JSON-RPC 转发至 Unix Socket（无 `--socket` 时默认 `~/Library/Application Support/MacTool-Data/mcp.sock`）。
  - 启动父进程看门狗（`ppid` 变化自动退出）、忽略 `SIGPIPE`、`stdout` 严格只写 JSON-RPC 行、诊断只写 `stderr`。

---

## 7. W1 并行轨道文件所有权表

| 轨道 | 独占目录/文件 | 禁止触碰 |
| --- | --- | --- |
| **Track A** | `Runtime/ExtensionHost/**` | Swift 文件、`project.yml` |
| **Track B** | `SDK/TypeScript/**` | Swift 文件、`project.yml` |
| **Track C** | `MacTool/ExtensionTransport/ExtensionHost/**`, `MacTool/PluginKernel/External/MultiplexedPluginSessionAdapter.swift`, `MacToolCoreTests/Platform/ExtensionHostSessionTests.swift` | `project.yml`, `MacTool/App/**` |
| **Track D** | `MacTool/PlatformServices/Capabilities/**`, `MacTool/PluginKernel/Capabilities/ExternalCapabilityBridge.swift`, `MacToolCoreTests/Platform/CapabilityBackendsTests.swift` | `project.yml`, `MacTool/App/**` |
| **Track E** | `MacTool/PluginUI/{CommandPalette,InteractiveUI,ManagedWebView,Approval}/**`, `MacToolCoreTests/Platform/HostUIContainersTests.swift` | `project.yml`, `MacTool/App/**` |
| **Track F** | `MacTool/PluginKernel/MCP/**`, `MacToolPluginTool/{MCPProxyCLI,TSPluginCLI,PackageToolCore,PackageToolTemplates,PackageToolTypes}.swift`, `MacToolCoreTests/Platform/{MCPGatewayTests,TSPluginToolTests}.swift` | `project.yml`, `MacTool/App/**` |

---

## 8. W0–W4 交付索引与验证入口

W0 冻结契约（本文第 1–7 节，原文保留）已由 W1–W4 落地。交付物索引：

| 交付物 | 路径 | 说明 |
| --- | --- | --- |
| TypeScript SDK（`@mactool/sdk` 与 `@mactool/sdk/web`） | [SDK/TypeScript/](../SDK/TypeScript/) | 能力门面、声明式 UI DSL、托管 WebView 前端桥、官方模板骨架（`templates/ts`、`templates/ts-webview`） |
| 单共享 Node Extension Host | [Runtime/ExtensionHost/](../Runtime/ExtensionHost/) | Content-Length JSON-RPC 2.0 多插件运行时、`pluginToken` 作用域 API |
| 标杆示例插件 | [Examples/TSPlugins/](../Examples/TSPlugins/) | `json-toolbox`（纯 TS 无 WebView）、`mini-review`（TS + 托管 WebView + 审批 + MCP） |
| 落地插件 | [TSPlugins/](../TSPlugins/) | `markreview`（纯 TS + 双页托管 WebView）、`passvault`（薄 TS 外壳 + `pwbd.sock` Rust 守护进程） |
| 构建、验证与运行时脚本 | [Scripts/](../Scripts/) | `build-ts-plugins.sh`、`verify-ts-plugin-platform.sh`、`bundle-node-runtime.sh`（及签名密钥生成脚本） |
| 开发者操作手册 | [docs/ts-plugin-developer-guide.md](ts-plugin-developer-guide.md) | 快速上手、清单规范、SDK/API 速查、MCP 网关接入、打包发布与迁移决策 |

验证入口（仓库根目录执行）：

```sh
./Scripts/build-ts-plugins.sh            # 构建并打包 TSPlugins/* 全部插件（--install-dev 可覆盖安装）
./Scripts/verify-ts-plugin-platform.sh   # 全链路端到端验证（SDK/Host 测试、标杆打包 noarch、真实 Host 闭环、MCP 代理往返）
```
