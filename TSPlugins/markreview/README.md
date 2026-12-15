# MarkReview（统一 TS 插件）

`com.mactool.ts.markreview` —— 存量 Swift 插件 `Plugins/MarkReview` 的 100%
TypeScript 等价实现，运行于共享 Node Extension Host（`execution.mode:
"extensionHost"`），不改动存量插件任何文件。

## 构建与测试

前置：先构建根仓库的 SDK 与 Extension Host（产物被 git 忽略）：

```sh
cd SDK/TypeScript/sdk && npm install --no-package-lock && npm run build
cd Runtime/ExtensionHost && npm install --no-package-lock && npm run build
```

本插件：

```sh
cd TSPlugins/markreview
npm install --no-package-lock
npm run typecheck
npm run build   # esbuild -> dist/index.mjs；vite -> dist/web/{index,inbox}.html
npm test        # node --test test/*.test.mjs（含拉起真实 Extension Host 的端到端测试）
```

注意 `@mactool/sdk` 依赖为 `file:../../SDK/TypeScript/sdk`（自
`TSPlugins/markreview` 向上两级）。

## 清单与命令

见 `manifest.json`：

- 主命令：`open`（view）、`review`（view，`timeoutMs: 1800000`，挂起等待裁决）、
  `inbox`（view）、`status`（noView）；快捷键 `Option+Command+M` → `open`。
- 审阅页桥接命令（kebab-case）：`get-document`、`submit-review`、`open-file`、
  `save-file`、`get-review-list`、`focus-window`、`get-pin-state`、`set-pin`、
  `pin-next`、`set-expanded`、`get-slot-occupancy`。
- 视图：`review`（`index.html`，1040×760 浮窗）、`inbox`（`inbox.html`，520×640 浮窗）。
- MCP 工具（经宿主统一网关，无独立守护进程）：`review_markdown` → `review`，
  `open_markdown_file` → `open`。

## 结构

- `src/index.ts` —— 命令处理器与插件工厂（`createMarkReviewPlugin`）。
- `src/reviewStore.ts` —— 会话表、挂起 review Promise（超时/取消清理）、状态快照。
- `src/pinSlots.ts` —— 8 槽位钉位状态表（`pin-next` 取首个空闲槽，已钉则取消）。
- `web/` —— 双栏审阅页（`marked` 渲染：代码高亮、任务列表、表格、数学块占位）与
  待审列表页，经 `@mactool/sdk/web` 使用宿主桥。
- `test/` —— 单元测试 + 拉起真实 `Runtime/ExtensionHost/dist/host.mjs` 的端到端测试。

本地文件读写由插件在 Extension Host 内以 UTF-8 直接完成（与存量行为一致）；
「确认通过」且存在原文件时写回原文件，写失败不阻断裁决回传。
