# 密码库（TypeScript 插件）

`com.mactool.ts.passvault`：PassVault 的 100% TypeScript `extensionHost` 插件。它替代
原「109 MB 静态库绑定 + SwiftUI 外壳」，但**不碰加密内核**：SQLCipher 保险库、
钥匙串 DEK 与多设备端到端同步仍由现有 Rust 守护进程（`pwb` / `pwbd.sock`，存量
Swift 插件进程兼任或独立 `pwb-rust daemon`）承载。本插件只是通过 pv-ipc 协议
（Unix Domain Socket 上每行一个 JSON：`{"id":N,"method":"...","params":{...}}` →
`{"id":N,"ok":bool,"result":...,"error":...}`）驱动它的薄外壳。

存量插件 `Plugins/PassVault/**`（Swift/Rust）保持原样兼容，本目录不修改任何
范围外文件。

## 架构与数据流

```
Command Palette / 托管 WebView / MCP 网关
        │
MacTool 宿主（原生 UI、审批浮窗、统一 MCP 网关、热键）
        │  Content-Length JSON-RPC（能力以 pluginToken 隔离）
共享 Node Extension Host
        │
  TSPlugins/passvault/dist/index.mjs ──PvIpcClient──▶ pwbd.sock ──▶ Rust 内核
        │  ui.list 快速搜索 / ui.approval.request / clipboard.write(concealed)
  dist/web（托管 WKWebView 四页签）
```

## 命令

清单共 25 条命令（前缀 `com.mactool.ts.passvault.`，连字符书写；转发到 pv-ipc
时自动还原为下划线方法名）：

| 命令 | 模式 | 说明 |
| --- | --- | --- |
| `open` | view | 打开托管 WebView 主界面（`Option+Command+P`） |
| `quick-search` | view | 命令面板快速搜索（`Option+Shift+P`），渲染 `ui.list` 元数据列表 |
| `status` / `search` / `item-list` / `item-get` / `audit-tail` / `pending-list` / `sync-status` / `sync-devices` | noView | 只读查询，透传守护进程响应 |
| `resolve` | noView | 凭据披露唯一路径：批准后由守护进程投放剪贴板/文件，只回执不回明文 |
| `item-add` / `item-update` / `item-remove` / `item-set-field` / `item-remove-field` | noView | 条目与字段维护 |
| `lock` / `unlock` | noView | 锁定/解锁（解锁可带 `biometric: true` 先过宿主生物识别） |
| `approve-headless` | noView | 用确认口令批准无头披露请求 |
| `sync-now` / `sync-enable` / `sync-relay-update` / `sync-device-remove` / `sync-disable` | noView | 多设备同步管理 |
| `settings` | noView | 打开 WebView 并切到「设置」页签 |

视图：`vault`（webview，`index.html`，标准窗 980×680，不可钉位）。

## 快速搜索与凭据安全

- `quick-search` 只拉取 `item_list`/`search` **元数据**并构造 `ui.list`：
  标题、用户名、URL、tags 徽标与 Markdown 元数据预览。列表与详情预览**绝不
  含任何字段值**；`search`/`item-list` 的回传在 TS 侧还会逐条剥离秘密样式键
  （`password`/`secret`/`token`/…）并只保留元数据字段。
- `searchChanged` 事件实时重新拉取过滤并 `ui.view.update`；守护进程中途不可达
  时回退到本地缓存过滤，视图不崩。
- 选择「复制口令」先弹宿主非激活审批浮窗（`ui.approval.request`，120 秒），
  拒绝时只弹 HUD 提示且**不调用守护进程**；批准后以
  `resolve {ref: "pv://<id>#<字段>", destination: "clipboard", ttl: 30}`
  让守护进程投放剪贴板，TS 侧只收到回执。若个别守护进程实现把明文回传给 TS，
  兜底路径会立刻以 `clipboard.write {concealed: true, ttlSeconds: 30}` 写入
  并把明文从一切回执剥离。
- `resolve` 命令的交互模式（`approval: "popup"` 或 `interactive: true`）同样
  先经宿主审批，拒绝返回 `{ "delivered": false, "reason": "rejected" }`；
  无头模式（`headless: true` / `approval: "headless"`）不弹宿主审批，直接走
  守护进程的 `pending_list` + `approve_headless` 流程。TS 自创旗标转发前剥离。

## 守护进程连接（PvIpcClient）

零外部依赖的 `node:net` 客户端，实现完整 pv-ipc 换行 JSON（顺序 ID、多路复用、
逐行缓冲、超时、错误原文透传）。socket 按优先级探测：

1. 环境变量 `MACTOOL_PASSVAULT_SOCKET`；
2. `~/Library/Application Support/MacTool-Data/plugins/com.mactool.feature.passvault/pwbd.sock`
   （仅当路径 ≤100 字节，macOS `sun_path` 上限口径与 Swift 侧 `PassVaultPaths` 一致）；
3. `~/Library/Application Support/passvault/pwbd.sock`（旧版短路径）。

守护进程未运行时所有命令返回清晰可读的引导错误（说明先打开原密码库插件并解锁，
或设置 `MACTOOL_PASSVAULT_SOCKET`），Extension Host 不会崩溃；`open` /
`quick-search` 在守护进程不可达时仍能打开窗口并渲染错误视图。

前提：MacTool 运行中、原密码库插件已激活并解锁（或独立的 `pwb-rust daemon`
在监听），否则保险库数据面不可用——本插件不持有 DEK，也不做任何加解密。

## WebView 主界面（`web/`）

四页签经 `@mactool/sdk/web` 宿主桥（`window.mactool.invoke`）调用后端命令：

- **保险库**：搜索、条目列表、详情字段元数据、复制字段（审批后投放）、
  新增/编辑条目、字段设置/删除、锁定/解锁按钮；
- **审计**：`audit_tail` 日志表；
- **同步**：同步状态、立即同步、设备列表与撤销、停用同步；
- **设置**：socket 路径说明、守护进程状态探测（`status` + 可选 `pwb` CLI
  探测）、统一 MCP 网关配置指引。

顶部待批准横幅每 5 秒轮询 `pending_list`，可就地输确认口令
`approve-headless`。普通浏览器打开时是降级静态页（无宿主桥接）。

## MCP 工具（统一网关）

清单声明 5 个工具，全部只返回元数据或投放回执，**明文口令绝不进入 MCP 输出**：

| 工具 | 命令 |
| --- | --- |
| `passvault_status` | `status` |
| `passvault_search` | `search` |
| `passvault_resolve` | `resolve`（只回 `delivered` 回执；拒绝回 `delivered:false`） |
| `passvault_item_list` | `item-list` |
| `passvault_audit_tail` | `audit-tail` |

特意不暴露 `item-get`、条目写入与同步管理给 MCP（仍走存量
`pwb` MCP 服务，见 `Plugins/PassVault/AGENT-GUIDE.md`）。

## 构建、测试与打包验证

```bash
# 仓库根目录先构建 SDK（本插件以 file: 依赖引用其 dist 类型）
cd SDK/TypeScript/sdk && npm install --no-package-lock && npm run build

cd TSPlugins/passvault
npm install --no-package-lock
npm run typecheck && npm run build && npm test
```

`npm run build` 产出 `dist/index.mjs`（esbuild）与 `dist/web/index.html`
（vite，`root: "web"`、`base: "./"`、`outDir: "../dist/web"`）。
`npm test` 跑 `node --test test/*.test.mjs`，覆盖：

- `PvIpcClient` 单测（连字符→下划线路由、顺序 ID、错误透传、socket 缺失降级、
  超时、候选路径优先级）；
- 全部核心命令的转发/透传、秘密剥离、`quick-search` 的 `InteractiveUIView`
  与 `onUIEvent`（搜索过滤、复制口令审批批准/拒绝、复制用户名）、
  `resolve` 审批批准/拒绝/无头三条路径；
- 真实 `Runtime/ExtensionHost/dist/host.mjs` 端到端加载测试（未构建宿主时跳过）；
- 真实 `pwb-rust` 集成测试（仅当 `Plugins/PassVault/Lib/pwb-rust` 存在时运行：
  `/tmp` 隔离临时库 → daemon → `status`/`item_add`/`item_list`/`search`/
  `audit_tail`/`lock` → 杀停并清理；不存在时跳过）。

清单校验/打包（需先构建 `MacToolPluginTool`，见仓库根 `Scripts/verify-ts-plugin-platform.sh`
的 DerivedData 约定）：

```bash
MacToolPluginTool validate TSPlugins/passvault
MacToolPluginTool package <无 node_modules 的暂存副本> <输出目录>
MacToolPluginTool verify <输出目录>   # integrity.json 应声明 noarch
```

## 能力声明

清单只声明插件实际需要的标准能力（均为点分 kebab-case）：
`clipboard.write`、`ui.hud`、`ui.toast`、`ui.view.render`、`ui.view.update`、
`ui.webview.open`、`ui.webview.post-message`、`ui.webview.close`、
`ui.approval.request`、`auth.biometric`、`storage.kv.get`、`storage.kv.set`，
以及 `process.exec`（destinations 白名单 `pwb`、`pwb-rust`，仅用于
`status`/`settings` 入参 `probePwb: true` 时的 CLI 探测）。
