# MacTool TypeScript + WebView 插件模板

后端运行在共享 Node.js Extension Host（`extensionHost`），前端是打包到
`dist/web/` 的静态页，由宿主以 `mactool-plugin://<pluginID>/` 托管。

## 结构

| 文件 | 说明 |
| --- | --- |
| `manifest.json` | 清单：`execution.webviewRoot = "dist/web"`、WebView 视图声明、命令贡献 |
| `src/index.ts` | 后端入口：`open-panel` 打开托管窗口，`query` 供前端 invoke |
| `web/index.html` / `web/main.ts` | 前端页面（Vite 根目录），经 `@mactool/sdk/web` 用宿主桥 |
| `vite.config.ts` | `root: "web"`、`base: "./"`，产物输出到 `dist/web/` |

> Vite 的 `build.outDir` 相对于 `root`（即 `web/`）解析，所以配置中写
> `outDir: "../dist/web"`，实际产物仍落在模板根目录的 `dist/web/`，
> 与 manifest 的 `webviewRoot` 对齐；如调整 root，须同步改此处。

## 构建

```sh
npm install
npm run build        # esbuild -> dist/index.mjs；vite build -> dist/web/
npm run typecheck    # tsc --noEmit（后端 + 前端 + vite.config.ts）
```

在普通浏览器直接打开 `web/index.html`（或 `npm run dev` 后访问）时，
`window.mactool` 不存在，前端会自动降级为静态示例数据并显示提示；
在 MacTool 托管 WebView 中打开时则通过桥接调用后端 `query` 命令。

## 桥接 API 速览

前端通过 `createMacToolWebBridge()`（或单例 `mactool`）使用：

- `invoke(command, args?)`：调用后端命令（完整 ID 或唯一后缀）
- `on(event, handler)`：订阅后端推送，返回退订函数
- `pin(slot?)` / `unpin()` / `expand()` / `close()`：窗口控制
- `openDialog(opts)` / `saveDialog(opts)`：系统文件对话框

后端要点：`open-panel` 命令调用 `ctx.api.ui.openWebView({ viewID: "main", … })`，
`viewID` 必须与 manifest 中 WebView 视图的 `id` 一致。
