// 密码库（TS extensionHost 插件）：Rust 加密内核薄守护进程之上的 100% TypeScript 外壳。
//
// 数据面仍由现有 pwb / pwbd.sock 守护进程承载（SQLCipher、钥匙串 DEK、多设备
// 同步都不在 Node 侧实现）；本插件只做三件事：
//   1. 命令转发：清单命令的连字符后缀还原为下划线 pv-ipc 方法名后转发到
//      pwbd.sock，并透传结构化响应（search/item-list 在回传前剥离任何秘密样式键）；
//   2. 快速搜索：Command Palette 中的 ui.list 只展示元数据（标题/用户名/URL/标签），
//      复制凭据必须先经宿主 ui.approval.request 审批，再由守护进程 resolve
//      投放隐秘剪贴板；明文若出现在 resolve 回执中（个别守护进程实现），
//      立即 concealed 写入剪贴板并从一切回执中剥离，绝不进入宿主输出/MCP；
//   3. 托管 WebView 主界面（dist/web）：保险库/审计/同步/设置四页签。
//
// 安全边界：
//   - MCP 工具（passvault_*）只返回元数据或投放回执；resolve 的 MCP 路径同样
//     只返回 { delivered, ... } 回执，审批被拒返回 { delivered:false, reason }；
//   - pwbd.sock 未运行时抛 PvIpcUnavailableError 引导文案（Extension Host 只
//     把它变成一次业务失败，不崩溃）；open/quick-search 则渲染错误视图继续可用。

import { definePlugin, ui } from "@mactool/sdk";
import type {
  CommandContext,
  InteractiveListView,
  InteractiveUIView,
  JsonValue,
  PluginContext,
} from "@mactool/sdk";
import { PvIpcClient, ipcMethodName } from "./pvIpcClient.js";

export {
  PLUGIN_ID,
  LEGACY_PLUGIN_ID,
  SOCKET_ENV,
  PvIpcClient,
  PvIpcUnavailableError,
  PvIpcRemoteError,
  PvIpcTimeoutError,
  createPvIpcClient,
  resolveSocketCandidates,
  ipcMethodName,
  commandSuffix,
  toIpcMethod,
} from "./pvIpcClient.js";

const PREFIX = "com.mactool.ts.passvault.";
const VIEW_ID = "vault";
const QUICK_SEARCH_VIEW_ID = "passvault-quick-search";
const LAST_QUERY_KEY = "quickSearch.lastQuery";
/** 凭据在隐秘剪贴板中的自动清除秒数（quick-search 复制与 resolve 回执兜底共用）。 */
export const CREDENTIAL_CLIPBOARD_TTL_SECONDS = 30;
/** resolve/unlock 等可能等待用户在场（Touch ID/审批）的请求超时。 */
const LONG_REQUEST_TIMEOUT_MS = 130_000;

export const COMMAND_SUFFIXES = [
  "open",
  "quick-search",
  "status",
  "search",
  "resolve",
  "item-add",
  "item-update",
  "item-remove",
  "item-get",
  "item-list",
  "item-set-field",
  "item-remove-field",
  "audit-tail",
  "lock",
  "unlock",
  "pending-list",
  "approve-headless",
  "sync-status",
  "sync-now",
  "sync-devices",
  "sync-enable",
  "sync-relay-update",
  "sync-device-remove",
  "sync-disable",
  "settings",
] as const;

export type CommandSuffix = (typeof COMMAND_SUFFIXES)[number];

export const ARRAY_OUTPUT_SUFFIXES: ReadonlySet<string> = new Set(["search", "item-list", "audit-tail"]);
const LONG_TIMEOUT_SUFFIXES = new Set(["resolve", "unlock", "approve-headless", "sync-now"]);

function commandID(suffix: string): string {
  return `${PREFIX}${suffix}`;
}

// ---------------------------------------------------------------------------
// 守护进程客户端（单例懒连接；环境变量变化时自动重连，见 PvIpcClient）
// ---------------------------------------------------------------------------

let sharedClient: PvIpcClient | undefined;

export function getPvIpcClient(): PvIpcClient {
  sharedClient ??= new PvIpcClient();
  return sharedClient;
}

/** 测试缝隙：注入自定义客户端（真实时序测试仍走默认单例 + 环境变量）。 */
export function setPvIpcClientForTesting(client: PvIpcClient | undefined): void {
  sharedClient = client;
}

async function ipc(
  suffix: string,
  params: Record<string, unknown>,
  timeoutMs?: number,
): Promise<unknown> {
  const client = getPvIpcClient();
  const effectiveTimeout =
    timeoutMs ?? (LONG_TIMEOUT_SUFFIXES.has(suffix) ? LONG_REQUEST_TIMEOUT_MS : undefined);
  return client.request(ipcMethodName(suffix), params, {
    ...(effectiveTimeout !== undefined ? { timeoutMs: effectiveTimeout } : {}),
  });
}

// ---------------------------------------------------------------------------
// 输入/输出归一化与秘密剥离
// ---------------------------------------------------------------------------

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

/** 命令入参统一成参数对象：非对象入参包一层 { value }，空入参为 {}。 */
export function asParams(input: unknown): Record<string, unknown> {
  if (isRecord(input)) return { ...input };
  if (input === undefined || input === null) return {};
  return { value: input };
}

function asString(value: unknown): string {
  if (typeof value === "string") return value;
  if (typeof value === "number" || typeof value === "boolean") return String(value);
  return "";
}

/** 递归剥离秘密样式键（防御守护进程回执意外夹带明文字段）。 */
const SECRET_KEYS = new Set([
  "password",
  "passwd",
  "secret",
  "secrets",
  "token",
  "access_token",
  "refresh_token",
  "private_key",
  "dek",
  "key",
  "credential",
  "credentials",
]);

export function stripSecretKeys(value: unknown): unknown {
  if (Array.isArray(value)) return value.map((entry) => stripSecretKeys(entry));
  if (!isRecord(value)) return value;
  const out: Record<string, unknown> = {};
  for (const [key, entry] of Object.entries(value)) {
    if (SECRET_KEYS.has(key.toLowerCase())) continue;
    out[key] = stripSecretKeys(entry);
  }
  return out;
}

/** 条目元数据（与 pv-ipc ItemMeta 对齐；剥离其余一切字段）。 */
export interface ItemMeta {
  id: number | string;
  title: string;
  username?: string;
  url?: string;
  tags: string[];
  ref?: string;
}

export function sanitizeItemMeta(raw: unknown): ItemMeta | null {
  if (!isRecord(raw)) return null;
  const idRaw = raw.id;
  if (typeof idRaw !== "number" && !(typeof idRaw === "string" && idRaw.length > 0)) return null;
  const title = asString(raw.title);
  if (!title) return null;
  const meta: ItemMeta = {
    id: idRaw,
    title,
    tags: Array.isArray(raw.tags)
      ? raw.tags.filter((tag): tag is string => typeof tag === "string" && tag.length > 0)
      : [],
  };
  const username = asString(raw.username);
  if (username) meta.username = username;
  const url = asString(raw.url);
  if (url) meta.url = url;
  const ref = asString(raw.ref);
  if (ref) meta.ref = ref;
  return meta;
}

/** item_list/search 结果归一化：数组直取，{items:[...]} 亦可；逐条剥离秘密键。 */
export function sanitizeItemList(raw: unknown): ItemMeta[] {
  const list = Array.isArray(raw)
    ? raw
    : isRecord(raw) && Array.isArray(raw.items)
      ? raw.items
      : [];
  const out: ItemMeta[] = [];
  for (const entry of list) {
    const meta = sanitizeItemMeta(entry);
    if (meta) out.push(meta);
  }
  return out;
}

/**
 * item-get 结果消毒：fields[] 只保留字段名与敏感标记（值一律剥离），
 * 其余元数据字段原样保留（notes 是普通文本元数据，非秘密）。
 */
export function sanitizeItemDetail(raw: unknown): unknown {
  if (!isRecord(raw)) return stripSecretKeys(raw);
  const out: Record<string, unknown> = {};
  for (const [key, entry] of Object.entries(raw)) {
    if (SECRET_KEYS.has(key.toLowerCase()) || key === "value") continue;
    if (key === "fields" && Array.isArray(entry)) {
      out[key] = entry.map((field) => {
        if (!isRecord(field)) return field;
        const clean: Record<string, unknown> = {};
        for (const [fieldKey, fieldValue] of Object.entries(field)) {
          if (SECRET_KEYS.has(fieldKey.toLowerCase()) || fieldKey === "value") continue;
          clean[fieldKey] = fieldValue;
        }
        return clean;
      });
    } else {
      out[key] = entry;
    }
  }
  return out;
}

// ---------------------------------------------------------------------------
// 转发命令（透传 pv-ipc 结构化响应）
// ---------------------------------------------------------------------------

async function forwardCommand(suffix: string, input: unknown): Promise<unknown> {
  const params = asParams(input);
  delete params.probePwb;
  delete params.biometric;
  const result = await ipc(suffix, params);
  if (suffix === "search" || suffix === "item-list") {
    // MCP 安全边界：列表类结果只回元数据（守护进程本就不返回明文，此处双保险）。
    return sanitizeItemList(result) as unknown as JsonValue;
  }
  if (suffix === "item-get") return sanitizeItemDetail(result);
  return stripSecretKeys(result);
}

async function statusCommand(input: unknown, ctx: CommandContext): Promise<unknown> {
  const result = await forwardCommand("status", input);
  const probe = asParams(input).probePwb;
  if (probe === true) {
    return {
      ...(isRecord(result) ? result : { status: result }),
      pwbProbe: await probePwbCli(ctx),
    };
  }
  return result;
}

/**
 * 可选的 pwb CLI 探测（status/settings 入参 probePwb=true 时）：经 process.exec
 * 调用清单 destinations 白名单内的 pwb，只回退出码与截断输出，失败不影响主结果。
 */
async function probePwbCli(
  ctx: CommandContext,
): Promise<{ exitCode: number | null; stdout: string; stderr: string }> {
  try {
    const out = await ctx.api.process.exec({
      executable: "pwb",
      args: ["--help"],
      timeoutMs: 5_000,
    });
    return {
      exitCode: typeof out.exitCode === "number" ? out.exitCode : null,
      stdout: (out.stdout ?? "").slice(0, 500),
      stderr: (out.stderr ?? "").slice(0, 500),
    };
  } catch (error) {
    return {
      exitCode: null,
      stdout: "",
      stderr: (error instanceof Error ? error.message : String(error)).slice(0, 500),
    };
  }
}

/**
 * 从 resolve 回执中提取可能被个别守护进程实现直接回传的明文（正常路径下
 * resolve 只投放剪贴板/文件并回执 {delivered}，此处仅作兜底防御）。
 */
function extractReceiptSecret(result: unknown): string | undefined {
  if (!isRecord(result)) return undefined;
  for (const key of ["value", "text", "secret", "password"]) {
    const candidate = result[key];
    if (typeof candidate === "string" && candidate.length > 0) return candidate;
  }
  return undefined;
}

interface ResolveMode {
  headless: boolean;
  interactive: boolean;
  cleanedParams: Record<string, unknown>;
}

/**
 * resolve 入参的 TS 侧控制旗标归一化：
 * - 无头：headless=true / approval="headless" / approvalMode|mode="headless"
 *   → 不弹宿主审批，直接转发（守护进程走 pending_list + approve_headless 流程）；
 * - 交互：interactive=true / approval="popup"|"interactive" /
 *   approvalMode|mode="interactive"|"popup" / requireApproval|hostApproval=true
 *   → 先经宿主 ui.approval.request，批准后才转发，拒绝立即回执；
 * - 其余（无旗标）→ 直接转发，遵循守护进程自身 policy.json 路由。
 * TS 侧自创旗标（interactive/headless 布尔、approvalMode、mode、hostApproval、
 * requireApproval）在转发前剥离；approval 原样保留（popup/headless 是 pv-ipc 语义）。
 */
export function resolveModeOf(input: unknown): ResolveMode {
  const params = asParams(input);
  const approval = asString(params.approval).toLowerCase();
  const approvalMode = asString(params.approvalMode).toLowerCase();
  const mode = asString(params.mode).toLowerCase();
  const headless =
    params.headless === true ||
    approval === "headless" ||
    approvalMode === "headless" ||
    mode === "headless";
  const interactive =
    !headless &&
    (params.interactive === true ||
      params.requireApproval === true ||
      params.hostApproval === true ||
      approval === "popup" ||
      approval === "interactive" ||
      approvalMode === "interactive" ||
      approvalMode === "popup" ||
      mode === "interactive" ||
      mode === "popup");
  const cleanedParams: Record<string, unknown> = { ...params };
  delete cleanedParams.interactive;
  delete cleanedParams.headless;
  delete cleanedParams.requireApproval;
  delete cleanedParams.hostApproval;
  delete cleanedParams.approvalMode;
  delete cleanedParams.mode;
  return { headless, interactive, cleanedParams };
}

function resolveApprovalFields(params: Record<string, unknown>): { label: string; value: string }[] {
  const fields: { label: string; value: string }[] = [];
  const ref = asString(params.ref);
  if (ref) fields.push({ label: "引用", value: ref });
  const destination = asString(params.destination);
  if (destination) fields.push({ label: "投放目标", value: destination });
  const caller = asString(params.caller);
  if (caller) fields.push({ label: "调用方", value: caller });
  return fields;
}

async function resolveCommand(input: unknown, ctx: CommandContext): Promise<object> {
  const { headless, interactive, cleanedParams } = resolveModeOf(input);
  if (interactive && !headless) {
    const approval = await ctx.api.ui.requestApproval({
      title: "允许披露凭据",
      reason: "即将把所选凭据投放到剪贴板（隐秘模式，自动清除）。请确认条目与字段无误。",
      fields: resolveApprovalFields(cleanedParams),
      timeoutSeconds: 120,
      approveLabel: "允许投放",
      rejectLabel: "拒绝",
    });
    if (!approval.approved) {
      return { delivered: false, reason: "rejected" };
    }
  }
  const result = await ipc("resolve", cleanedParams, LONG_REQUEST_TIMEOUT_MS);
  const secret = extractReceiptSecret(result);
  if (secret !== undefined) {
    // 兜底：守护进程把明文回给了 TS，则立即隐秘写入剪贴板且回执中剥离明文。
    await ctx.api.clipboard.write({
      text: secret,
      concealed: true,
      ttlSeconds: CREDENTIAL_CLIPBOARD_TTL_SECONDS,
    });
    const clean = isRecord(result) ? { ...result } : {};
    delete clean.value;
    delete clean.text;
    delete clean.secret;
    delete clean.password;
    return { delivered: true, clearedBy: "concealed-clipboard", ...clean };
  }
  return (isRecord(result) ? stripSecretKeys(result) : { result }) as object;
}

// ---------------------------------------------------------------------------
// open / settings（托管 WebView）
// ---------------------------------------------------------------------------

async function openWebViewCommand(
  suffix: "open" | "settings",
  input: unknown,
  ctx: CommandContext,
): Promise<object> {
  const params = asParams(input);
  const { windowID } = await ctx.api.ui.openWebView({
    viewID: VIEW_ID,
    title: "密码库",
    entry: "index.html",
    style: "standard",
    width: 980,
    height: 680,
    pinnable: false,
  });

  let status: unknown;
  let daemonError: string | undefined;
  try {
    status = await ipc("status", {});
  } catch (error) {
    daemonError = error instanceof Error ? error.message : String(error);
  }

  try {
    await ctx.api.ui.postWebViewMessage({
      windowID,
      event: suffix === "settings" ? "vault:tab" : "vault:ready",
      payload: {
        tab: suffix === "settings" ? "settings" : "vault",
        ...(status !== undefined ? { status } : {}),
        ...(daemonError !== undefined ? { daemonError } : {}),
      } as unknown as JsonValue,
    });
  } catch {
    // WebView 已打开；初始消息失败由页面自举拉取补偿，不让 open 整体失败。
  }

  if (daemonError !== undefined) {
    try {
      await ctx.api.ui.toast({
        title: "密码库守护进程不可用",
        message: daemonError,
        style: "failure",
      });
    } catch {
      /* toast 失败不影响窗口已打开 */
    }
  }
  void params;
  return {
    windowID,
    viewID: VIEW_ID,
    tab: suffix === "settings" ? "settings" : "vault",
    ...(status !== undefined ? { status } : {}),
    ...(daemonError !== undefined ? { daemonError } : {}),
  };
}

// ---------------------------------------------------------------------------
// quick-search（Command Palette ui.list，绝不暴露明文口令）
// ---------------------------------------------------------------------------

let lastQuickSearchItems: ItemMeta[] = [];
let lastQuickSearchQuery = "";

function truncateText(text: string, maxChars: number): string {
  return text.length <= maxChars ? text : `${text.slice(0, maxChars)}…`;
}

function itemDetailMarkdown(item: ItemMeta): string {
  const lines = [`## ${item.title}`, ""];
  lines.push(`- 条目 ID：${String(item.id)}`);
  if (item.username) lines.push(`- 用户名：${item.username}`);
  if (item.url) lines.push(`- URL：${item.url}`);
  if (item.tags.length > 0) lines.push(`- 标签：${item.tags.join("、")}`);
  lines.push("", "> 口令等字段值不在此显示；选择「复制口令」将请求审批后由守护进程投放隐秘剪贴板。");
  return lines.join("\n");
}

/** 元数据条目 → ui.list 项（标题/用户名/URL/tags 徽标 + Markdown 预览 + 复制动作）。 */
export function buildQuickSearchItem(item: ItemMeta) {
  const subtitleParts: string[] = [];
  if (item.username) subtitleParts.push(item.username);
  if (item.url) subtitleParts.push(item.url);
  const accessories = item.tags.slice(0, 5).map((tag) => ({ text: tag }));
  const actions = [
    ui.action.callback("copy-password", "复制口令", {
      payload: { itemID: String(item.id), field: "password", title: item.title },
    }),
  ];
  if (item.username) {
    actions.push(
      ui.action.callback("copy-username", "复制用户名", {
        payload: { itemID: String(item.id), field: "username", title: item.title },
      }),
    );
  }
  if (item.url) {
    actions.push(ui.action.openURL("open-url", "打开 URL", item.url));
  }
  return ui.item({
    id: String(item.id),
    title: truncateText(item.title, 200),
    ...(subtitleParts.length > 0
      ? { subtitle: truncateText(subtitleParts.join(" · "), 200) }
      : {}),
    ...(accessories.length > 0 ? { accessories } : {}),
    detailMarkdown: itemDetailMarkdown(item),
    actions,
  });
}

export function buildQuickSearchView(
  items: ItemMeta[],
  query: string,
  errorMessage?: string,
): InteractiveListView {
  if (errorMessage !== undefined) {
    return ui.list({
      id: QUICK_SEARCH_VIEW_ID,
      navigationTitle: "密码库快速搜索",
      searchPlaceholder: "搜索标题、用户名、URL 或标签",
      ...(query ? { searchText: query } : {}),
      throttleSearchMs: 150,
      sections: [
        ui.section(
          "error",
          [
            ui.item({
              id: "error",
              title: "无法连接密码库守护进程",
              detailMarkdown: [
                "## 暂时无法搜索",
                "",
                errorMessage,
                "",
                "请打开原密码库插件确认已解锁，然后重试。",
              ].join("\n"),
            }),
          ],
          "提示",
        ),
      ],
    });
  }
  return ui.list({
    id: QUICK_SEARCH_VIEW_ID,
    navigationTitle: "密码库快速搜索",
    searchPlaceholder: "搜索标题、用户名、URL 或标签",
    ...(query ? { searchText: query } : {}),
    throttleSearchMs: 150,
    sections: [
      ui.section(
        "items",
        items.map((item) => buildQuickSearchItem(item)),
        items.length > 0 ? "条目" : undefined,
      ),
    ],
  });
}

async function fetchQuickSearchItems(query: string, limit?: number): Promise<ItemMeta[]> {
  const trimmed = query.trim();
  if (trimmed) {
    const params: Record<string, unknown> = { query: trimmed };
    if (typeof limit === "number" && Number.isFinite(limit)) params.limit = limit;
    return sanitizeItemList(await ipc("search", params));
  }
  return sanitizeItemList(await ipc("item-list", { query: "" }));
}

function filterItemsLocally(items: ItemMeta[], query: string): ItemMeta[] {
  const needle = query.trim().toLowerCase();
  if (!needle) return items;
  return items.filter((item) =>
    [item.title, item.username ?? "", item.url ?? "", item.tags.join(" ")]
      .join(" ")
      .toLowerCase()
      .includes(needle),
  );
}

async function rememberQuery(ctx: CommandContext, query: string): Promise<void> {
  try {
    await ctx.api.storage.kv.set(LAST_QUERY_KEY, query);
  } catch {
    /* 记忆查询词失败不影响搜索 */
  }
}

async function quickSearchCommand(input: unknown, ctx: CommandContext): Promise<object> {
  const params = asParams(input);
  let initialQuery = asString(params.query);
  if (!initialQuery) {
    try {
      const stored = await ctx.api.storage.kv.get<string>(LAST_QUERY_KEY);
      if (stored.found && typeof stored.value === "string") initialQuery = stored.value;
    } catch {
      /* 无历史查询词也无妨 */
    }
  }
  const limit = typeof params.limit === "number" ? params.limit : undefined;

  try {
    const items = await fetchQuickSearchItems(initialQuery, limit);
    lastQuickSearchItems = items;
    lastQuickSearchQuery = initialQuery;
    void rememberQuery(ctx, initialQuery);
    const view = buildQuickSearchView(items, initialQuery);
    const { viewSessionID } = await ctx.api.ui.renderView({ view });
    return { viewSessionID, query: initialQuery, count: items.length, items };
  } catch (error) {
    const message = error instanceof Error ? error.message : String(error);
    lastQuickSearchItems = [];
    lastQuickSearchQuery = initialQuery;
    const view = buildQuickSearchView([], initialQuery, message);
    const { viewSessionID } = await ctx.api.ui.renderView({ view });
    return { viewSessionID, query: initialQuery, count: 0, items: [], error: message };
  }
}

/** 经审批后让守护进程把凭据投放隐秘剪贴板；回执含明文时兜底 concealed 写入并剥离。 */
async function deliverSecretViaDaemon(
  ctx: PluginContext,
  item: ItemMeta,
  field: string,
): Promise<boolean> {
  const result = await ipc(
    "resolve",
    {
      ref: `pv://${String(item.id)}#${field}`,
      destination: "clipboard",
      ttl: CREDENTIAL_CLIPBOARD_TTL_SECONDS,
      caller: "com.mactool.ts.passvault/quick-search",
    },
    LONG_REQUEST_TIMEOUT_MS,
  );
  const secret = extractReceiptSecret(result);
  if (secret !== undefined) {
    await ctx.api.clipboard.write({
      text: secret,
      concealed: true,
      ttlSeconds: CREDENTIAL_CLIPBOARD_TTL_SECONDS,
    });
  }
  return true;
}

async function onQuickSearchUIEvent(
  event: { kind: string; query?: string; actionID?: string; itemID?: string; values?: Record<string, JsonValue> },
  ctx: PluginContext & { viewSessionID?: string },
): Promise<{ handled: boolean; view?: InteractiveUIView }> {
  if (event.kind === "searchChanged") {
    const query = event.query ?? "";
    let items: ItemMeta[];
    try {
      items = await fetchQuickSearchItems(query);
    } catch {
      items = filterItemsLocally(lastQuickSearchItems, query);
    }
    lastQuickSearchItems = items;
    lastQuickSearchQuery = query;
    void rememberQuery(ctx as CommandContext, query);
    const view = buildQuickSearchView(items, query);
    const viewSessionID = ctx.viewSessionID;
    if (viewSessionID) {
      try {
        await ctx.api.ui.updateView(viewSessionID, view);
        return { handled: true };
      } catch {
        return { handled: true, view };
      }
    }
    return { handled: true, view };
  }

  if (event.kind === "actionTriggered") {
    const actionID = event.actionID ?? "";
    const payload = isRecord(event.values) ? event.values : {};
    const itemID = event.itemID ?? asString(payload.itemID);
    const item = lastQuickSearchItems.find((entry) => String(entry.id) === itemID);

    if (actionID === "copy-username") {
      const username = item?.username;
      if (!username) return { handled: false };
      await ctx.api.clipboard.write({ text: username });
      await ctx.api.ui.hud({ message: `已复制用户名：${username}` });
      return { handled: true };
    }

    if (actionID === "copy-password") {
      if (!item) return { handled: false };
      const field = asString(payload.field) || "password";
      const approval = await ctx.api.ui.requestApproval({
        title: "允许复制口令",
        reason: "即将把口令投放到剪贴板（隐秘模式，30 秒后自动清除）。",
        fields: [
          { label: "条目", value: item.title },
          { label: "字段", value: field },
        ],
        timeoutSeconds: 120,
        approveLabel: "复制口令",
        rejectLabel: "拒绝",
      });
      if (!approval.approved) {
        await ctx.api.ui.hud({ message: "已取消复制口令" });
        return { handled: true };
      }
      await deliverSecretViaDaemon(ctx, item, field);
      await ctx.api.ui.hud({ message: `已复制「${item.title}」的${field}，30 秒后自动清除` });
      return { handled: true };
    }

    // open-url 等动作由宿主原生处理。
    return { handled: false };
  }

  if (event.kind === "viewClosed") return { handled: true };
  return { handled: false };
}

// ---------------------------------------------------------------------------
// 命令表与插件定义
// ---------------------------------------------------------------------------

const forward = (suffix: string) => async (input: unknown) => forwardCommand(suffix, input);

export const passvaultCommands: Record<string, (input: unknown, ctx: CommandContext) => Promise<unknown>> = {
  [commandID("open")]: (input: unknown, ctx: CommandContext) => openWebViewCommand("open", input, ctx),
  [commandID("settings")]: (input: unknown, ctx: CommandContext) => openWebViewCommand("settings", input, ctx),
  [commandID("quick-search")]: quickSearchCommand,
  [commandID("status")]: statusCommand,
  [commandID("resolve")]: resolveCommand,
  [commandID("search")]: forward("search"),
  [commandID("item-add")]: forward("item-add"),
  [commandID("item-update")]: forward("item-update"),
  [commandID("item-remove")]: forward("item-remove"),
  [commandID("item-get")]: forward("item-get"),
  [commandID("item-list")]: forward("item-list"),
  [commandID("item-set-field")]: forward("item-set-field"),
  [commandID("item-remove-field")]: forward("item-remove-field"),
  [commandID("audit-tail")]: forward("audit-tail"),
  [commandID("lock")]: forward("lock"),
  [commandID("unlock")]: async (input: unknown, ctx: CommandContext) => {
    const params = asParams(input);
    if (params.biometric === true) {
      const auth = await ctx.api.auth.biometric("解锁密码库");
      if (auth.authenticated === false) {
        throw new Error("生物识别未通过，已取消解锁");
      }
    }
    return forwardCommand("unlock", input);
  },
  [commandID("pending-list")]: forward("pending-list"),
  [commandID("approve-headless")]: forward("approve-headless"),
  [commandID("sync-status")]: forward("sync-status"),
  [commandID("sync-now")]: forward("sync-now"),
  [commandID("sync-devices")]: forward("sync-devices"),
  [commandID("sync-enable")]: forward("sync-enable"),
  [commandID("sync-relay-update")]: forward("sync-relay-update"),
  [commandID("sync-device-remove")]: forward("sync-device-remove"),
  [commandID("sync-disable")]: forward("sync-disable"),
};

export default definePlugin({
  commands: passvaultCommands as never,
  mcpTools: {
    passvault_status: (input: unknown, ctx: CommandContext) => statusCommand(input, ctx),
    passvault_search: (input: unknown) => forwardCommand("search", input),
    // MCP 安全边界：resolve 只返回投放回执（审批被拒 { delivered:false }），明文绝不回传。
    passvault_resolve: (input: unknown, ctx: CommandContext) => resolveCommand(input, ctx),
    passvault_item_list: (input: unknown) => forwardCommand("item-list", input),
    passvault_audit_tail: (input: unknown) => forwardCommand("audit-tail", input),
  },
  async onUIEvent(event, ctx) {
    return onQuickSearchUIEvent(event as never, ctx as never);
  },
  async deactivate() {
    // 释放守护进程连接；单例清空以便同进程 reload 后按最新环境变量重连。
    sharedClient?.close();
    sharedClient = undefined;
    lastQuickSearchItems = [];
    lastQuickSearchQuery = "";
  },
});
