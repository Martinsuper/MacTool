// MarkReview 统一 TypeScript 插件（extensionHost）。
//
// 存量 Swift 插件 Plugins/MarkReview 的 TS 等价实现：宿主托管 WebView 审阅页
// 与待审列表、本地 Markdown 文件读写、挂起裁决、8 槽位钉位状态，全部经
// @mactool/sdk 能力门面与宿主交互；MCP 工具经宿主统一网关直连本插件命令
// （无需独立守护进程）。命令 ID 严格遵循点分 kebab-case，无下划线。
//
// 线缆字段口径兼容存量前端：文档/结果用 file_path、request_id 等 snake_case，
// 同时接受 camelCase 别名输入（filePath/requestId/windowID）。

import { readFile, writeFile } from "node:fs/promises";

import { definePlugin } from "@mactool/sdk";
import type { CommandContext, JsonValue } from "@mactool/sdk";

import { isPinSlot, type PinSlot } from "./pinSlots.js";
import {
  ReviewStore,
  toDocumentWire,
  type ReviewDocumentRecord,
  type ReviewResultWire,
  type ReviewSession,
  type SessionRef,
} from "./reviewStore.js";

export const PLUGIN_ID = "com.mactool.ts.markreview";

export const COMMAND_IDS = {
  open: `${PLUGIN_ID}.open`,
  review: `${PLUGIN_ID}.review`,
  inbox: `${PLUGIN_ID}.inbox`,
  status: `${PLUGIN_ID}.status`,
  getDocument: `${PLUGIN_ID}.get-document`,
  submitReview: `${PLUGIN_ID}.submit-review`,
  openFile: `${PLUGIN_ID}.open-file`,
  saveFile: `${PLUGIN_ID}.save-file`,
  getReviewList: `${PLUGIN_ID}.get-review-list`,
  focusWindow: `${PLUGIN_ID}.focus-window`,
  getPinState: `${PLUGIN_ID}.get-pin-state`,
  setPin: `${PLUGIN_ID}.set-pin`,
  pinNext: `${PLUGIN_ID}.pin-next`,
  setExpanded: `${PLUGIN_ID}.set-expanded`,
  getSlotOccupancy: `${PLUGIN_ID}.get-slot-occupancy`,
} as const;

export { ReviewStore, DEFAULT_REVIEW_TIMEOUT_MS, MAX_REVIEW_WINDOWS } from "./reviewStore.js";
export type {
  ReviewDocumentRecord,
  ReviewDocumentWire,
  ReviewListItemWire,
  ReviewResultWire,
  ReviewSession,
  ReviewStatusWire,
  SessionRef,
} from "./reviewStore.js";
export { PIN_SLOTS, PIN_SLOT_LABELS, PinSlotTable, isPinSlot, pinSlotLabel } from "./pinSlots.js";
export type { PinSlot, PinStateRecord, PinStateWire, SlotOccupancyWire } from "./pinSlots.js";

// ---------------------------------------------------------------------------
// 输入归一化小工具（同时接受 snake_case 与 camelCase 字段）
// ---------------------------------------------------------------------------

function asRecord(input: unknown): Record<string, unknown> {
  if (input !== null && typeof input === "object" && !Array.isArray(input)) {
    return input as Record<string, unknown>;
  }
  return {};
}

function strField(record: Record<string, unknown>, ...keys: string[]): string | undefined {
  for (const key of keys) {
    const value = record[key];
    if (typeof value === "string") return value;
  }
  return undefined;
}

function boolField(record: Record<string, unknown>, ...keys: string[]): boolean | undefined {
  for (const key of keys) {
    const value = record[key];
    if (typeof value === "boolean") return value;
  }
  return undefined;
}

function intField(record: Record<string, unknown>, ...keys: string[]): number | undefined {
  for (const key of keys) {
    const value = record[key];
    if (typeof value === "number" && Number.isFinite(value)) return value;
  }
  return undefined;
}

/** 从桥接命令入参提取会话引用（label / windowID / requestId 均可选）。 */
function sessionRef(record: Record<string, unknown>): SessionRef {
  return {
    label: strField(record, "label"),
    windowID: strField(record, "windowID", "window_id"),
    requestId: strField(record, "requestId", "request_id"),
  };
}

function baseName(filePath: string): string {
  const parts = filePath.split(/[\\/]/).filter((part) => part.length > 0);
  return parts.at(-1) ?? filePath;
}

function errorText(error: unknown): string {
  return error instanceof Error ? error.message : String(error);
}

// ---------------------------------------------------------------------------
// 插件工厂（测试可注入独立 store/超时；默认导出为生产实例）
// ---------------------------------------------------------------------------

export interface MarkReviewPluginOptions {
  reviewTimeoutMs?: number;
  now?: () => number;
}

export function createMarkReviewPlugin(options: MarkReviewPluginOptions = {}) {
  const store = new ReviewStore({
    reviewTimeoutMs: options.reviewTimeoutMs,
    now: options.now,
  });

  function ensureActive(): void {
    if (!store.active) {
      throw new Error("插件未激活");
    }
  }

  /** 解析待审阅文档：content 优先，其次读 file_path；两者皆无时报错（与存量一致）。 */
  async function resolveDocument(record: Record<string, unknown>): Promise<{
    content: string;
    filePath: string | null;
    title: string | null;
  }> {
    const content = strField(record, "content");
    const filePath = strField(record, "file_path", "filePath") ?? null;
    const title = strField(record, "title") ?? null;
    if (content !== undefined) {
      return { content, filePath, title };
    }
    if (filePath) {
      try {
        const text = await readFile(filePath, "utf8");
        return { content: text, filePath, title };
      } catch (error) {
        throw new Error(`无法读取文件 ${filePath}：${errorText(error)}`);
      }
    }
    throw new Error("必须提供 content 或 file_path 之一");
  }

  async function openWebView(
    ctx: CommandContext,
    spec: Parameters<CommandContext["api"]["ui"]["openWebView"]>[0],
  ): Promise<string> {
    const opened = await ctx.api.ui.openWebView(spec);
    const windowID = (opened as { windowID?: unknown } | null)?.windowID;
    if (typeof windowID === "string" && windowID.length > 0) return windowID;
    // 宿主按 <pluginID>/<viewID> 命名窗口；回包缺 windowID 时按同一公式兜底。
    return `${PLUGIN_ID}/${spec.viewID}`;
  }

  /** 打开后立刻推送文档（页面就绪时直达，未就绪时由前端 get-document 拉取兜底）。 */
  async function postDocument(
    ctx: CommandContext,
    session: ReviewSession,
  ): Promise<void> {
    if (!session.windowID) return;
    try {
      const payload = {
        ...toDocumentWire(session.document),
        label: session.label,
        windowID: session.windowID,
      };
      await ctx.api.ui.postWebViewMessage({
        windowID: session.windowID,
        event: "document:opened",
        payload: payload as unknown as JsonValue,
      });
    } catch {
      // 页面尚未就绪时推送失败无害，前端会主动拉取文档。
    }
  }

  async function presentDocument(
    input: unknown,
    ctx: CommandContext,
    waitForReview: boolean,
  ): Promise<unknown> {
    ensureActive();
    const record = asRecord(input);
    const resolved = await resolveDocument(record);
    const label = store.nextLabel();
    const requestId = waitForReview ? store.nextRequestId() : null;
    const document: ReviewDocumentRecord = {
      content: resolved.content,
      filePath: resolved.filePath,
      title: resolved.title,
      requestId,
    };
    const session = store.createSession({ label, document, requestId });

    let pendingPromise: Promise<ReviewResultWire> | undefined;
    if (requestId) {
      const timeoutMs = intField(record, "timeoutMs", "timeout_ms") ?? store.defaultTimeoutMs;
      pendingPromise = store.registerPending(requestId, label, {
        timeoutMs,
        signal: ctx.signal,
      });
    }

    const viewID = label;
    const query = [`label=${encodeURIComponent(label)}`];
    if (requestId) query.push(`request_id=${encodeURIComponent(requestId)}`);
    try {
      const windowID = await openWebView(ctx, {
        viewID,
        title: resolved.title ?? (resolved.filePath ? baseName(resolved.filePath) : "Markdown 审阅"),
        entry: `index.html?${query.join("&")}`,
        style: "floatingPanel",
        width: 1040,
        height: 760,
        pinnable: true,
      });
      store.setSessionWindowID(label, windowID);
      await postDocument(ctx, session);
    } catch (error) {
      if (requestId) store.rejectPending(requestId, error instanceof Error ? error : new Error(String(error)));
      store.removeSession(label);
      throw error;
    }

    if (!pendingPromise || !requestId) {
      return { windowID: session.windowID, label, opened: true };
    }

    try {
      const result = await pendingPromise;
      return {
        status: result.status,
        content: result.content,
        comment: result.comment,
        file_path: result.file_path,
      };
    } finally {
      // 超时/取消路径须清理会话；批准/修改路径 submit-review 已清理（幂等）。
      store.removeSession(label);
    }
  }

  function resolveSessionOrThrow(record: Record<string, unknown>): ReviewSession {
    const session = store.findSession(sessionRef(record));
    if (!session) throw new Error("窗口不存在");
    return session;
  }

  // -------------------------------------------------------------------------
  // 命令处理器
  // -------------------------------------------------------------------------

  async function openCommand(input: unknown, ctx: CommandContext): Promise<unknown> {
    return presentDocument(input, ctx, false);
  }

  async function reviewCommand(input: unknown, ctx: CommandContext): Promise<unknown> {
    const record = asRecord(input);
    if (boolField(record, "wait_for_review", "waitForReview") === false) {
      return presentDocument(input, ctx, false);
    }
    return presentDocument(input, ctx, true);
  }

  async function inboxCommand(_input: unknown, ctx: CommandContext): Promise<unknown> {
    ensureActive();
    if (store.inboxWindowID) {
      try {
        await ctx.api.ui.postWebViewMessage({
          windowID: store.inboxWindowID,
          event: "focus",
          payload: { label: "inbox" } as unknown as JsonValue,
        });
      } catch {
        // 聚焦推送失败时窗口已在前台，无害。
      }
      return { windowID: store.inboxWindowID, label: "inbox", opened: true };
    }
    const windowID = await openWebView(ctx, {
      viewID: "inbox",
      title: "评审列表",
      entry: "inbox.html",
      style: "floatingPanel",
      width: 520,
      height: 640,
      pinnable: true,
    });
    store.inboxWindowID = windowID;
    return { windowID, label: "inbox", opened: true };
  }

  async function statusCommand(_input: unknown, _ctx: CommandContext): Promise<unknown> {
    return store.status();
  }

  async function getDocumentCommand(input: unknown, _ctx: CommandContext): Promise<unknown> {
    ensureActive();
    const session = store.findSession(sessionRef(asRecord(input)));
    if (!session) return null;
    return {
      ...toDocumentWire(session.document),
      label: session.label,
      windowID: session.windowID,
    };
  }

  async function submitReviewCommand(input: unknown, ctx: CommandContext): Promise<unknown> {
    ensureActive();
    const record = asRecord(input);
    const status = strField(record, "status") ?? "";
    if (status.length === 0) {
      throw new Error("必须提供 status");
    }
    const session = store.findSession(sessionRef(record));
    const requestId = strField(record, "requestId", "request_id") ?? session?.requestId ?? "";
    if (!requestId) {
      throw new Error("未找到该 request_id 对应的待审阅请求");
    }
    const filePath = strField(record, "file_path", "filePath") ?? session?.document.filePath ?? null;
    const content = strField(record, "content") ?? session?.document.content ?? "";
    const comment = strField(record, "comment") ?? null;

    // 批准且有原文件时写回（与存量一致：写失败不阻断裁决回传）。
    if (status === "approved" && filePath) {
      try {
        await writeFile(filePath, content, "utf8");
      } catch (error) {
        try {
          ctx.log?.warn(`审阅通过后写回文件失败：${filePath}：${errorText(error)}`);
        } catch {
          // 日志失败无害。
        }
      }
    }

    const result: ReviewResultWire = { status, content, comment, file_path: filePath };
    if (!store.resolvePending(requestId, result)) {
      throw new Error("未找到该 request_id 对应的待审阅请求");
    }

    const label = session?.label ?? null;
    const windowID = session?.windowID ?? null;
    if (label) store.removeSession(label);
    if (windowID) {
      try {
        await ctx.api.ui.closeWebView?.(windowID);
      } catch {
        // 窗口已由用户关闭时无害。
      }
    }
    try {
      await ctx.api.ui.hud?.({
        message: status === "approved" ? "已确认通过" : "已提出修改",
      });
    } catch {
      // 提示失败无害。
    }
    return { resolved: true, label, windowID, status, file_path: filePath };
  }

  async function openFileCommand(input: unknown, _ctx: CommandContext): Promise<unknown> {
    ensureActive();
    const record = asRecord(input);
    const filePath = strField(record, "path", "file_path", "filePath");
    if (!filePath) throw new Error("必须提供 path");
    let content: string;
    try {
      content = await readFile(filePath, "utf8");
    } catch (error) {
      throw new Error(`无法读取 ${filePath}：${errorText(error)}`);
    }
    const session = store.findSession(sessionRef(record));
    const document: ReviewDocumentRecord = {
      content,
      filePath,
      title: baseName(filePath),
      requestId: session?.requestId ?? null,
    };
    if (session) {
      store.updateSessionDocument(session.label, {
        ...document,
        content,
        filePath,
        title: document.title,
        requestId: session.requestId,
      });
    }
    return {
      ...toDocumentWire(document),
      ...(session ? { label: session.label, windowID: session.windowID } : {}),
    };
  }

  async function saveFileCommand(input: unknown, _ctx: CommandContext): Promise<unknown> {
    ensureActive();
    const record = asRecord(input);
    const filePath = strField(record, "path", "file_path", "filePath");
    if (!filePath) throw new Error("必须提供 path");
    const content = strField(record, "content");
    if (content === undefined) throw new Error("必须提供 content");
    try {
      await writeFile(filePath, content, "utf8");
    } catch (error) {
      throw new Error(`无法写入 ${filePath}：${errorText(error)}`);
    }
    const session = store.findSession(sessionRef(record));
    if (session) {
      store.updateSessionDocument(session.label, {
        content,
        filePath,
        title: session.document.title ?? baseName(filePath),
        requestId: session.requestId,
      });
    }
    return { saved: true, path: filePath, file_path: filePath };
  }

  async function getReviewListCommand(_input: unknown, _ctx: CommandContext): Promise<unknown> {
    ensureActive();
    return store.reviewList();
  }

  async function focusWindowCommand(input: unknown, ctx: CommandContext): Promise<unknown> {
    ensureActive();
    const record = asRecord(input);
    const labelRef = strField(record, "label");
    if (labelRef === "inbox" && store.inboxWindowID) {
      try {
        await ctx.api.ui.postWebViewMessage({
          windowID: store.inboxWindowID,
          event: "focus",
          payload: { label: "inbox" } as unknown as JsonValue,
        });
      } catch {
        // 无害。
      }
      return { focused: true, label: "inbox", windowID: store.inboxWindowID };
    }
    const session = resolveSessionOrThrow(record);
    if (session.windowID) {
      try {
        await ctx.api.ui.postWebViewMessage({
          windowID: session.windowID,
          event: "focus",
          payload: { label: session.label } as unknown as JsonValue,
        });
      } catch {
        // 无害。
      }
    }
    return { focused: true, label: session.label, windowID: session.windowID };
  }

  async function getPinStateCommand(input: unknown, _ctx: CommandContext): Promise<unknown> {
    ensureActive();
    const session = resolveSessionOrThrow(asRecord(input));
    return store.pinStateWire(session);
  }

  async function setPinCommand(input: unknown, _ctx: CommandContext): Promise<unknown> {
    ensureActive();
    const record = asRecord(input);
    const session = resolveSessionOrThrow(record);
    store.pinStateWire(session);
    const rawSlot: unknown = record.slot;
    if (rawSlot === null || rawSlot === undefined) {
      return store.pins.setPin(session.label, null);
    }
    if (!isPinSlot(rawSlot)) {
      throw new Error(`未知槽位：${String(rawSlot)}`);
    }
    const slot: PinSlot = rawSlot;
    return store.pins.setPin(session.label, slot);
  }

  async function pinNextCommand(input: unknown, _ctx: CommandContext): Promise<unknown> {
    ensureActive();
    const session = resolveSessionOrThrow(asRecord(input));
    store.pinStateWire(session);
    return store.pins.pinNext(session.label);
  }

  async function setExpandedCommand(input: unknown, _ctx: CommandContext): Promise<unknown> {
    ensureActive();
    const record = asRecord(input);
    const session = resolveSessionOrThrow(record);
    const expanded = boolField(record, "expanded", "expand");
    if (expanded === undefined) throw new Error("必须提供 expanded");
    store.pinStateWire(session);
    return store.pins.setExpanded(session.label, expanded);
  }

  async function getSlotOccupancyCommand(_input: unknown, _ctx: CommandContext): Promise<unknown> {
    ensureActive();
    return store.pins.slotOccupancy((label) => store.getSession(label)?.document.title ?? null);
  }

  const plugin = definePlugin({
    commands: {
      [COMMAND_IDS.open]: openCommand,
      [COMMAND_IDS.review]: reviewCommand,
      [COMMAND_IDS.inbox]: inboxCommand,
      [COMMAND_IDS.status]: statusCommand,
      [COMMAND_IDS.getDocument]: getDocumentCommand,
      [COMMAND_IDS.submitReview]: submitReviewCommand,
      [COMMAND_IDS.openFile]: openFileCommand,
      [COMMAND_IDS.saveFile]: saveFileCommand,
      [COMMAND_IDS.getReviewList]: getReviewListCommand,
      [COMMAND_IDS.focusWindow]: focusWindowCommand,
      [COMMAND_IDS.getPinState]: getPinStateCommand,
      [COMMAND_IDS.setPin]: setPinCommand,
      [COMMAND_IDS.pinNext]: pinNextCommand,
      [COMMAND_IDS.setExpanded]: setExpandedCommand,
      [COMMAND_IDS.getSlotOccupancy]: getSlotOccupancyCommand,
    },
    mcpTools: {
      review_markdown: reviewCommand,
      open_markdown_file: openCommand,
    },
    activate: () => {
      store.activate();
    },
    deactivate: () => {
      store.deactivate();
    },
  });

  return Object.assign(plugin, { store });
}

export default createMarkReviewPlugin();
