# @mactool/sdk

MacTool TypeScript 插件 SDK：强类型能力门面 + 声明式 UI DSL + 托管
WebView 前端桥接。契约真源：`docs/unified-ts-plugin-platform-design.md`
第 4、5 节与 `MacTool/PluginSDK/Public/{StandardCapabilities,InteractiveUIModels}.swift`。

## 快速开始（插件后端，Node Extension Host）

```ts
import { definePlugin, ui } from "@mactool/sdk";

export default definePlugin({
  commands: {
    "com.example.demo.echo": async (input, ctx) => {
      await ctx.api.ui.hud({ message: "已处理" });
      return { echoed: input };
    },
  },
  async onUIEvent(event, ctx) {
    if (event.kind === "actionTriggered") {
      return ui.detail({ id: "main", markdown: "**已点击**" });
    }
  },
});
```

- `ctx.api.clipboard.read/write`、`ctx.api.ui.hud/toast/renderView/updateView/
  openWebView/postWebViewMessage/closeWebView/requestApproval/openFileDialog/
  saveFileDialog`、`ctx.api.http.fetch`（走 `network.egress`，须传 `account`）、
  `ctx.api.storage.kv.get/set/delete/list`、`ctx.api.files.read/write`（走
  `file.read`/`file.write`，须传 `account`）、`ctx.api.secrets.*`、
  `ctx.api.auth.biometric(reason)`、`ctx.api.system.open/frontmostApp/selectedText`、
  `ctx.api.statusBar.update`、`ctx.api.process.exec`、`ctx.api.settings.get/update`
  （设置走快照通道、整份替换 + `expectedRevision` 并发控制）。
- 每个能力方法的线缆 ID 都是 `StandardCapabilityID` 的 kebab-case 字面量，
  可用常量 `StandardCapabilityID.uiWebviewPostMessage`（`ui.webview.post-message`）等引用。
- `ui.list/detail/form` 与 `ui.action.copy/paste/openURL/callback/submit`
  构造器生成的 JSON 与宿主 `InteractiveUIModels` 严格对齐（缺省字段省略、
  空数组省略；`callback` 生成 kind `runCallback`）。

插件定义中 `commands` / `services` / `mcpTools` 既可用记录（键即 ID），
也可用条目数组（`{ id, handler }`）；运行时用导出的
`getCommandHandlers` / `getServiceHandlers` / `getMCPToolHandlers` 归一化。

## 托管 WebView 前端

```ts
import { createMacToolWebBridge } from "@mactool/sdk/web";

const bridge = createMacToolWebBridge();
if (bridge.isHosted) {
  const result = await bridge.invoke("query", {});
  await bridge.pin("top-right");
} else {
  // 浏览器降级：渲染提示/静态数据，不调用宿主能力
}
```

桥接封装宿主注入的 `window.mactool.invoke/on` 与窗口控制
（`pin/unpin/expand/close`）和文件对话框（`openDialog/saveDialog`）；
非宿主环境调用会抛 `MacToolWebBridgeUnavailableError` 并给出明确提示。

## 构建与测试

```sh
npm install
npm run build    # esbuild -> dist/index.mjs + dist/web.mjs；tsc -> .d.ts
npm test         # node --test（假定已构建；脚本会先 build）
```

官方模板见 `../templates/ts/`（无 WebView）与 `../templates/ts-webview/`
（含 Vite 前端）。
