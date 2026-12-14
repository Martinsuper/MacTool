# MacTool TypeScript 插件模板（无 WebView）

以 `extensionHost` 模式运行在共享 Node.js Extension Host 中，由 `esbuild`
打包为单文件 `dist/index.mjs`。

## 结构

| 文件 | 说明 |
| --- | --- |
| `manifest.json` | 清单：执行入口、能力声明与命令贡献（`noView` + `view` 两个命令） |
| `src/index.ts` | 插件入口：`definePlugin` 默认导出命令处理器与 UI 事件回调 |
| `package.json` | 依赖 `@mactool/sdk`（本地路径 `file:../../sdk`）与构建脚本 |

## 构建

```sh
npm install
npm run build        # esbuild -> dist/index.mjs
npm run typecheck    # tsc --noEmit
```

正式发布时把 `@mactool/sdk` 的依赖改为你们的版本源，并按宿主打包工具
生成 `integrity.json`（TypeScript 插件标记 `noarch`）。

## 命令说明

- `com.example.mactool-ts-template.clipboard-copy`（`noView`）：读取剪贴板
  文本，转大写后写回，并以 HUD 提示结果。能力：`clipboard.read`、
  `clipboard.write`、`ui.hud`。
- `com.example.mactool-ts-template.list-items`（`view`）：用 `ui.list(...)`
  声明式 DSL 渲染列表（能力 `ui.view.render`）；列表中的回调动作经
  `extHost.ui.event` 回到 `onUIEvent`，再次执行大写转换。

注意：每个命令 ID 都必须在 `manifest.json` 的 `contributions.commands`
中声明，且 manifest 中声明的能力须覆盖代码实际用到的能力，宿主会在
运行时按声明拦截未授权调用。
