// MacTool TS 插件模板（无 WebView）：
// - `clipboard-copy`：noView 命令，读取剪贴板、转大写、写回并 HUD 提示；
// - `list-items`：view 命令，渲染声明式列表；列表动作回调回到 onUIEvent。
//
// 命令 ID 必须与 manifest.json 的 contributions.commands 完全一致。

import { definePlugin, ui } from "@mactool/sdk";
import type { CommandContext } from "@mactool/sdk";

function buildListView(): ReturnType<typeof ui.list> {
  return ui.list({
    id: "main",
    navigationTitle: "示例列表",
    searchPlaceholder: "搜索示例",
    sections: [
      ui.section(
        "main",
        [
          ui.item({
            id: "uppercase",
            title: "将剪贴板文本转为大写",
            subtitle: "触发无视图命令",
            actions: [ui.action.callback("run-uppercase", "运行")],
          }),
        ],
        "示例",
      ),
    ],
  });
}

async function copyUppercase(_input: unknown, ctx: CommandContext): Promise<object> {
  const { text } = await ctx.api.clipboard.read();
  if (!text) {
    await ctx.api.ui.hud({ message: "剪贴板中没有文本" });
    return { copied: false };
  }
  const transformed = text.toUpperCase();
  await ctx.api.clipboard.write({ text: transformed });
  await ctx.api.ui.hud({ message: "已写入大写文本" });
  return { copied: true, length: transformed.length };
}

async function listItems(_input: unknown, ctx: CommandContext): Promise<object> {
  const { viewSessionID } = await ctx.api.ui.renderView({ view: buildListView() });
  return { viewSessionID };
}

export default definePlugin({
  commands: {
    "com.example.mactool-ts-template.clipboard-copy": copyUppercase,
    "com.example.mactool-ts-template.list-items": listItems,
  },
  async onUIEvent(event, ctx) {
    if (event.kind !== "actionTriggered") return;
    if (event.actionID === "run-uppercase") {
      // 事件上下文同样提供 api；操作类工作以新操作语义执行。
      const commandCtx = ctx as CommandContext;
      await copyUppercase({}, commandCtx);
      return ui.list({
        id: "main",
        navigationTitle: "示例列表",
        sections: [
          ui.section("main", [
            ui.item({
              id: "uppercase",
              title: "已执行大写转换",
              subtitle: "再次点击可重复执行",
              actions: [ui.action.callback("run-uppercase", "运行")],
            }),
          ]),
        ],
      });
    }
  },
});
