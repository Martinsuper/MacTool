# 迷你代码审查（标杆插件 2 · TS + ManagedWebView + Approval + MCP）

后端运行在共享 Extension Host（`extensionHost`），前端是 Vite 打包到
`dist/web/` 的静态页，由宿主以 `mactool-plugin://<pluginID>/` 托管为
非激活置顶浮窗（`floatingPanel`，可钉位）。

## 结构

| 文件 | 说明 |
| --- | --- |
| `manifest.json` | 清单：3 个命令、`review-panel` WebView 视图、2 个 MCP 工具、6 项标准能力 |
| `src/index.ts` | 后端入口：打开面板/推送、列条目、审批决策并回写 KV |
| `web/index.html` / `web/main.ts` | 前端页面，经 `@mactool/sdk/web` 用宿主桥 |
| `vite.config.ts` | `root: "web"`、`base: "./"`、`outDir: "../dist/web"`，产物与 `webviewRoot` 对齐 |

## 命令

- `com.mactool.example.mini-review.open`（`view`）：打开 `review-panel`
  并以 `items:updated` 事件推送待审列表，返回 `{ windowID, items }`。
- `com.mactool.example.mini-review.list-items`（`noView`）：读取 KV
  `review.items` 返回 `{ items }`（KV 为空时返回内置示例条目）。
  MCP 工具 `mini_review_list` 路由到本命令。
- `com.mactool.example.mini-review.decide`（`noView`）：对 `id` 指定条目
  发起 `ui.approval.request` 审批，按结果回写 KV 状态（`approved` /
  `rejected`）并弹 HUD，返回 `{ id, approved, status }`。
  MCP 工具 `mini_review_submit` 路由到本命令。

前端工具栏的钉位/取消钉位/展开/关闭分别调用宿主桥的
`pin`/`unpin`/`expand`/`close`；列表经 `invoke("list-items")` 拉取、
`on("items:updated")` 热更新，每条「审批」按钮调 `invoke("decide")`。
普通浏览器打开时自动降级为静态示例数据。

## 构建

```sh
npm install --no-package-lock
npm run build        # esbuild -> dist/index.mjs；vite build -> dist/web/index.html
npm run typecheck    # tsc --noEmit（后端 + 前端 + vite.config.ts）
```

端到端验证：仓库根目录执行 `./Scripts/verify-ts-plugin-platform.sh`。
