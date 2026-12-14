# JSON 工具箱（标杆插件 1 · 纯 TS 无 WebView）

在共享 Extension Host 中以 `extensionHost` 模式运行：剪贴板驱动的 JSON
格式化/压缩、声明式 List 交互视图检查、热键与 MCP 工具，全部经
`@mactool/sdk` 的强类型能力门面调用宿主，未直接接触线缆协议。

## 结构

| 文件 | 说明 |
| --- | --- |
| `manifest.json` | 清单：3 个命令、热键、`json_format` MCP 工具、7 项标准能力 |
| `src/index.ts` | 插件入口：命令处理器与 `onUIEvent`（搜索过滤 + 复制） |
| `package.json` / `tsconfig.json` | 构建与类型检查配置（`@mactool/sdk` 本地 path 依赖） |

## 命令

- `com.mactool.example.json-toolbox.format`（`noView`）：`input.text` 缺省时
  读取剪贴板 JSON，美化缩进（`indent`，缺省 2）后写回剪贴板并弹 HUD，
  返回 `{ formatted, keysCount }`。默认热键 `Option+Command+J`；
  MCP 工具 `json_format` 路由到本命令。
- `com.mactool.example.json-toolbox.minify`（`noView`）：压缩 JSON 写回
  剪贴板，返回 `{ minified, bytes }`（UTF-8 字节数）。
- `com.mactool.example.json-toolbox.inspect`（`view`）：渲染 `ui.list`，
  逐顶层字段展示类型、副标题预览与 `detailMarkdown` 代码块；搜索框输入
  经 `onUIEvent(searchChanged)` 过滤并以 `ui.view.update` 刷新；列表项
  提供宿主原生 `copy` 动作与 `copy-field` 回调复制。

最近一次处理的文本缓存在 KV `lastText`：剪贴板为空时命令回退到缓存。

## 构建

```sh
npm install --no-package-lock
npm run build        # esbuild -> dist/index.mjs
npm run typecheck    # tsc --noEmit
```

端到端验证：仓库根目录执行 `./Scripts/verify-ts-plugin-platform.sh`。
