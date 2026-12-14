// 迷你代码审查（标杆插件 2：TS + ManagedWebView + Approval + MCP）。
//
// - `open`（view）：经 `ui.webview.open` 打开清单声明的 `review-panel`，
//   再以 `ui.webview.post-message` 推送 `items:updated` 待审列表；
// - `list-items`（noView）：读取 KV `review.items` 并返回 `{ items }`
//   （KV 为空或无此键时返回内置示例条目，保证开箱可演示）；
// - `decide`（noView）：经 `ui.approval.request` 请求用户审批，按结果把
//   条目状态回写 KV（`approved` / `rejected`）并弹 `ui.hud`。
//
// MCP 工具：`mini_review_list` -> `list-items`，`mini_review_submit` ->
// `decide`（声明见 manifest.json）。命令与能力 ID 严格对齐清单。

import { definePlugin } from "@mactool/sdk";
import type { CommandContext, JsonValue } from "@mactool/sdk";

const OPEN_ID = "com.mactool.example.mini-review.open";
const LIST_ITEMS_ID = "com.mactool.example.mini-review.list-items";
const DECIDE_ID = "com.mactool.example.mini-review.decide";
const ITEMS_KEY = "review.items";
const VIEW_ID = "review-panel";

export interface ReviewItem {
  id: string;
  title: string;
  detail: string;
  status: string;
}

const DEFAULT_ITEMS: ReviewItem[] = [
  {
    id: "item-1",
    title: "示例：为解析器补充空输入用例",
    detail: "欢迎条目：确认空字符串应返回空结果而不是抛错。",
    status: "pending",
  },
  {
    id: "item-2",
    title: "示例：收紧文件读取的大小上限",
    detail: "欢迎条目：审核 maximumBytes 默认值是否与文档一致。",
    status: "pending",
  },
];

function asInputRecord(input: unknown): Record<string, unknown> {
  if (input !== null && typeof input === "object" && !Array.isArray(input)) {
    return input as Record<string, unknown>;
  }
  return {};
}

function sanitizeItems(raw: unknown): ReviewItem[] {
  if (!Array.isArray(raw)) return [];
  const items: ReviewItem[] = [];
  for (const entry of raw) {
    if (entry === null || typeof entry !== "object" || Array.isArray(entry)) continue;
    const record = entry as Record<string, unknown>;
    if (typeof record.id !== "string" || record.id.length === 0) continue;
    if (typeof record.title !== "string" || record.title.length === 0) continue;
    items.push({
      id: record.id,
      title: record.title,
      detail: typeof record.detail === "string" ? record.detail : "",
      status: typeof record.status === "string" && record.status.length > 0 ? record.status : "pending",
    });
  }
  return items;
}

async function readItems(ctx: CommandContext): Promise<ReviewItem[]> {
  const stored = await ctx.api.storage.kv.get<unknown>(ITEMS_KEY);
  const items = stored.found ? sanitizeItems(stored.value) : [];
  return items.length > 0 ? items : [...DEFAULT_ITEMS];
}

async function persistItems(ctx: CommandContext, items: ReviewItem[]): Promise<void> {
  await ctx.api.storage.kv.set(ITEMS_KEY, items as unknown as JsonValue);
}

async function openCommand(input: unknown, ctx: CommandContext): Promise<object> {
  const titleInput = asInputRecord(input).title;
  const items = await readItems(ctx);
  const { windowID } = await ctx.api.ui.openWebView({
    viewID: VIEW_ID,
    title: typeof titleInput === "string" && titleInput.length > 0 ? titleInput : "审查面板",
    entry: "index.html",
    style: "floatingPanel",
    width: 960,
    height: 720,
    pinnable: true,
  });
  await ctx.api.ui.postWebViewMessage({
    windowID,
    event: "items:updated",
    payload: { items } as unknown as JsonValue,
  });
  return { windowID, items };
}

async function listItemsCommand(_input: unknown, ctx: CommandContext): Promise<object> {
  const items = await readItems(ctx);
  return { items };
}

async function decideCommand(input: unknown, ctx: CommandContext): Promise<object> {
  const record = asInputRecord(input);
  const id = typeof record.id === "string" ? record.id : "";
  const items = await readItems(ctx);
  const item = items.find((entry) => entry.id === id);
  if (!item) {
    throw new Error(`未找到审查条目：${id.length > 0 ? id : "（缺少 id）"}`);
  }
  const title =
    typeof record.title === "string" && record.title.length > 0
      ? record.title
      : "审查决策";
  const reason =
    typeof record.reason === "string" && record.reason.length > 0
      ? record.reason
      : item.detail.length > 0
        ? item.detail
        : `请确认是否批准「${item.title}」`;
  const approval = await ctx.api.ui.requestApproval({
    title,
    reason,
    fields: [
      { label: "条目", value: item.title },
      { label: "ID", value: item.id },
      { label: "当前状态", value: item.status },
    ],
    timeoutSeconds: 120,
    approveLabel: "批准",
    rejectLabel: "拒绝",
  });
  const status = approval.approved ? "approved" : "rejected";
  const updated = items.map((entry) =>
    entry.id === item.id ? { ...entry, status } : entry,
  );
  await persistItems(ctx, updated);
  await ctx.api.ui.hud({
    message: approval.approved ? `已批准：${item.title}` : `已拒绝：${item.title}`,
  });
  return {
    id: item.id,
    approved: approval.approved,
    status,
    ...(approval.reason !== undefined ? { reason: approval.reason } : {}),
  };
}

export default definePlugin({
  commands: {
    [OPEN_ID]: openCommand,
    [LIST_ITEMS_ID]: listItemsCommand,
    [DECIDE_ID]: decideCommand,
  },
  mcpTools: {
    mini_review_list: listItemsCommand,
    mini_review_submit: decideCommand,
  },
});
