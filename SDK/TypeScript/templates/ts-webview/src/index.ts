// MacTool TS + WebView 模板（后端，Node Extension Host）：
// - `open-panel`：view 命令，打开 manifest 中声明的托管 WebView 视图；
// - `query`：供前端 `window.mactool.invoke("query", …)` 调用的后端命令。
//
// 命令 ID 必须与 manifest.json 的 contributions.commands 完全一致；
// 前端 invoke 可用完整命令 ID，也可用唯一的命令后缀（如 "query"）。

import { definePlugin } from "@mactool/sdk";
import type { CommandContext } from "@mactool/sdk";

interface QueryInput {
  keyword?: string;
}

const ITEMS = [
  { id: "welcome", title: "欢迎使用 WebView 模板" },
  { id: "pin", title: "试试点右上角的钉位/展开按钮" },
  { id: "dialog", title: "试试点打开文件对话框" },
];

async function openPanel(_input: unknown, ctx: CommandContext): Promise<object> {
  const { windowID } = await ctx.api.ui.openWebView({
    viewID: "main",
    title: "主窗口",
    style: "floatingPanel",
    width: 960,
    height: 680,
    pinnable: true,
  });
  return { windowID };
}

async function query(input: unknown, _ctx: CommandContext): Promise<object> {
  const keyword = (input as QueryInput | undefined)?.keyword?.trim() ?? "";
  const items = keyword
    ? ITEMS.filter((item) => item.title.includes(keyword))
    : ITEMS;
  return { items };
}

export default definePlugin({
  commands: {
    "com.example.mactool-ts-webview-template.open-panel": openPanel,
    "com.example.mactool-ts-webview-template.query": query,
  },
});
