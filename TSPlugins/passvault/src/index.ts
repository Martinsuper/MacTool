// 密码库（TS extensionHost 插件）：100% 纯 TypeScript 独立加密内核 + 多设备 E2EE 同步。
//
// 零外部守护进程 / 二进制依赖：
//   - 密钥管理：macOS Keychain（ctx.api.secrets.*）+ Touch ID（ctx.api.auth.biometric）
//   - 存储加密：Node 内置 node:crypto（AES-256-GCM + HKDF-SHA256 + scrypt）
//   - 多设备同步：fs 文件夹（iCloud/Syncthing 等）与 S3 兼容对象存储（纯 TS AWS SigV4）
//   - 统一入口：命令面板 quick-search（ui.list）、托管 WebView 四页签、宿主 MCP 网关（7 工具）
//   - 旧版迁移：仅用户显式点击「从旧版密码库迁移」时按需临时读取 pwbd.sock 与 sync.json

import { randomBytes } from "node:crypto";
import { chmod, unlink, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";

import { definePlugin, ui } from "@mactool/sdk";
import type {
  CommandContext,
  InteractiveListView,
  InteractiveUIView,
  JsonValue,
  PluginContext,
} from "@mactool/sdk";
import { migrateFromLegacy, probeLegacySource } from "./legacyMigration.js";
import { SyncEngine } from "./syncEngine.js";
import { VaultStore, parseResolveTarget, type PublicItemMeta } from "./vaultStore.js";

export * from "./vaultCrypto.js";
export * from "./s3Client.js";
export * from "./vaultStore.js";
export * from "./syncEngine.js";
export * from "./legacyMigration.js";
export * from "./pvIpcClient.js";

const PREFIX = "com.mactool.ts.passvault.";
const VIEW_ID = "vault";
const QUICK_SEARCH_VIEW_ID = "passvault-quick-search";
const LAST_QUERY_KEY = "quickSearch.lastQuery";
export const CREDENTIAL_CLIPBOARD_TTL_SECONDS = 30;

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
  "sync-code",
  "sync-join",
  "vault-init",
  "vault-settings",
  "vault-export",
  "vault-import",
  "legacy-probe",
  "migrate-legacy",
  "settings",
] as const;

export type CommandSuffix = (typeof COMMAND_SUFFIXES)[number];

function commandID(suffix: string): string {
  return `${PREFIX}${suffix}`;
}

// ---------------------------------------------------------------------------
// 单例运行时（停用/热重载时销毁并清零内存 DEK 与临时文件定时器）
// ---------------------------------------------------------------------------

interface RuntimeInstance {
  store: VaultStore;
  sync: SyncEngine;
}

let sharedRuntime: RuntimeInstance | undefined;
let runtimeDataDirOverride: string | undefined;
let requestedInitialTab: "vault" | "settings" = "vault";
const activeTempFiles = new Map<string, ReturnType<typeof setTimeout>>();

export function getRuntime(): RuntimeInstance {
  if (!sharedRuntime) {
    const store = new VaultStore(
      runtimeDataDirOverride ? { dataDir: runtimeDataDirOverride } : {},
    );
    const sync = new SyncEngine(store);
    store.setOnMutation(() => sync.notifyLocalMutation());
    sharedRuntime = { store, sync };
  }
  return sharedRuntime;
}

export function resetRuntimeForTesting(dataDirOverride?: string): void {
  requestedInitialTab = "vault";
  runtimeDataDirOverride = dataDirOverride;
  if (sharedRuntime) {
    void sharedRuntime.sync.dispose();
    void sharedRuntime.store.dispose();
    sharedRuntime = undefined;
  }
}

/**
 * 免锁模式自动解锁：当用户在安全偏好中关闭「解锁需要 Touch ID」后，
 * 命令入口在执行前先从钥匙串读回 DEK 解锁（无需生物识别），使密码库
 * 打开即达工作区。加密盘（AES-256-GCM）与钥匙串中的 DEK 存储不变；
 * 未初始化、已解锁、或偏好仍要求生物识别时直接放行原有锁定语义。
 */
export async function ensureUnlockedForCommand(ctx: CommandContext): Promise<void> {
  const { store } = getRuntime();
  const status = await store.getStatus();
  if (status.needsSetup || !status.locked) return;
  if (status.settings?.requireBiometricOnUnlock === false) {
    await store.unlock(ctx, {
      skipBiometric: true,
      actor: "com.mactool.ts.passvault/autounlock",
    });
  }
}

async function scheduleTempFileDeletion(filePath: string, ttlSeconds: number): Promise<void> {
  const existingTimer = activeTempFiles.get(filePath);
  if (existingTimer) clearTimeout(existingTimer);
  const delayMs = Math.max(1_000, Math.min(300_000, Math.round(ttlSeconds * 1000)));
  const timer = setTimeout(() => {
    activeTempFiles.delete(filePath);
    void unlink(filePath).catch(() => undefined);
  }, delayMs);
  timer.unref?.();
  activeTempFiles.set(filePath, timer);
}

async function cleanupAllTempFiles(): Promise<void> {
  const paths = [...activeTempFiles.keys()];
  for (const [filePath, timer] of activeTempFiles.entries()) {
    clearTimeout(timer);
    activeTempFiles.delete(filePath);
    await unlink(filePath).catch(() => undefined);
  }
  void paths;
}

// ---------------------------------------------------------------------------
// 输入/输出归一化与秘密剥离
// ---------------------------------------------------------------------------

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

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
  "secret_key",
  "access_key",
  "headlesspassphrasehash",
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

export interface ItemMeta {
  id: number | string;
  uid?: string;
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
    ...(typeof raw.uid === "string" && raw.uid ? { uid: raw.uid } : {}),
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
// resolve 安全边界与投放（剪贴板隐秘模式 / 0600 临时文件）
// ---------------------------------------------------------------------------

interface ResolveMode {
  headless: boolean;
  interactive: boolean;
  cleanedParams: Record<string, unknown>;
}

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

function resolveApprovalFields(params: Record<string, unknown>, title?: string, fieldName?: string): { label: string; value: string }[] {
  const fields: { label: string; value: string }[] = [];
  if (title) fields.push({ label: "条目", value: title });
  if (fieldName) fields.push({ label: "字段", value: fieldName });
  const ref = asString(params.ref);
  if (ref && !title) fields.push({ label: "引用", value: ref });
  const destination = asString(params.destination) || "clipboard";
  fields.push({ label: "投放目标", value: destination === "file" ? "0600 临时文件" : "系统剪贴板（隐秘）" });
  const caller = asString(params.caller);
  if (caller) fields.push({ label: "调用方", value: caller });
  return fields;
}

async function deliverSecretToDestination(
  ctx: CommandContext,
  store: VaultStore,
  secretValue: string,
  title: string,
  field: string,
  destination: "clipboard" | "file",
  ttlSeconds: number,
  actor: string,
): Promise<object> {
  const clampedTtl = Math.min(300, Math.max(1, Math.round(ttlSeconds)));
  if (destination === "file") {
    const filePath = path.join(os.tmpdir(), `pv-secret-${randomBytes(8).toString("hex")}.txt`);
    await writeFile(filePath, secretValue, { encoding: "utf8", mode: 0o600 });
    await chmod(filePath, 0o600).catch(() => undefined);
    await scheduleTempFileDeletion(filePath, clampedTtl);
    await store.appendAudit(actor, "resolve.file", `${title}#${field}`, `ttl=${clampedTtl}s`);
    return {
      delivered: true,
      destination: "file",
      path: filePath,
      ttl: clampedTtl,
    };
  }
  await ctx.api.clipboard.write({
    text: secretValue,
    concealed: true,
    ttlSeconds: clampedTtl,
  });
  await store.appendAudit(actor, "resolve.clipboard", `${title}#${field}`, `ttl=${clampedTtl}s`);
  return {
    delivered: true,
    destination: "clipboard",
    clearedBy: "concealed-clipboard",
    ttl: clampedTtl,
  };
}

async function resolveCommand(input: unknown, ctx: CommandContext): Promise<object> {
  const { store } = getRuntime();
  const { headless, interactive, cleanedParams } = resolveModeOf(input);
  const destinationRaw = asString(cleanedParams.destination).toLowerCase();
  const destination: "clipboard" | "file" = destinationRaw === "file" ? "file" : "clipboard";
  const defaultTtl = store.getPublicSettingsSync().clipboardTtlSeconds || CREDENTIAL_CLIPBOARD_TTL_SECONDS;
  const ttlRaw = typeof cleanedParams.ttl === "number" && Number.isFinite(cleanedParams.ttl)
    ? cleanedParams.ttl
    : defaultTtl;
  const caller = asString(cleanedParams.caller) || (ctx.commandID.includes("passvault") ? "com.mactool.ts.passvault" : "mcp");

  const parsedTarget = parseResolveTarget(cleanedParams);
  // 校验保险库已解锁且条目存在（只读取非秘密详情，未批准前绝不读取字段密文）
  const meta = await store.getItem(parsedTarget.idOrTitle);

  if (headless) {
    return store.createPendingHeadless({
      caller,
      ref: asString(cleanedParams.ref) || `pv://${meta.id}#${parsedTarget.field}`,
      destination,
      ttl: ttlRaw,
    });
  }

  // 非 WebView 界面主动点击复制的调用（如 MCP 网关或显式 interactive/popup）必须经宿主弹窗审批
  const isWebViewDirect = caller === "com.mactool.ts.passvault/web" && !interactive;
  if (!isWebViewDirect || interactive) {
    const approval = await ctx.api.ui.requestApproval({
      title: "允许披露凭据",
      reason:
        destination === "file"
          ? `即将把凭据写入仅本机可读的 0600 临时文件，${Math.round(ttlRaw)} 秒后自动删除。`
          : `即将把凭据以隐秘模式投放剪贴板，${Math.round(ttlRaw)} 秒后自动清除。`,
      fields: resolveApprovalFields(cleanedParams, meta.title, parsedTarget.field),
      timeoutSeconds: 120,
      approveLabel: "允许投放",
      rejectLabel: "拒绝",
    });
    if (!approval.approved) {
      await store.appendAudit(caller, "resolve.denied", `${meta.title}#${parsedTarget.field}`, "用户拒绝披露");
      return { delivered: false, reason: "rejected" };
    }
  }

  const secret = await store.resolveFieldSecret(cleanedParams);
  return deliverSecretToDestination(ctx, store, secret.value, secret.title, secret.field, destination, ttlRaw, caller);
}

// ---------------------------------------------------------------------------
// open / settings（托管 WebView）
// ---------------------------------------------------------------------------

async function openWebViewCommand(
  suffix: "open" | "settings",
  _input: unknown,
  ctx: CommandContext,
): Promise<object> {
  requestedInitialTab = suffix === "settings" ? "settings" : "vault";
  const { store } = getRuntime();
  const { windowID } = await ctx.api.ui.openWebView({
    viewID: VIEW_ID,
    title: "密码库",
    entry: "index.html",
    style: "standard",
    width: 980,
    height: 680,
    pinnable: false,
  });

  const status = await store.getStatus();
  try {
    await ctx.api.ui.postWebViewMessage({
      windowID,
      event: suffix === "settings" ? "vault:tab" : "vault:ready",
      payload: {
        tab: suffix === "settings" ? "settings" : "vault",
        status: status as unknown as JsonValue,
      } as unknown as JsonValue,
    });
  } catch {
    // 页面自举也会拉取 status，不影响窗口已打开。
  }

  return {
    windowID,
    viewID: VIEW_ID,
    tab: suffix === "settings" ? "settings" : "vault",
    status,
  };
}

// ---------------------------------------------------------------------------
// quick-search（Command Palette ui.list，绝不暴露明文口令）
// ---------------------------------------------------------------------------

let lastQuickSearchItems: ItemMeta[] = [];

function truncateText(text: string, maxChars: number): string {
  return text.length <= maxChars ? text : `${text.slice(0, maxChars)}…`;
}

function itemDetailMarkdown(item: ItemMeta): string {
  const lines = [`## ${item.title}`, ""];
  lines.push(`- 条目 ID：${String(item.id)}`);
  if (item.username) lines.push(`- 用户名：${item.username}`);
  if (item.url) lines.push(`- URL：${item.url}`);
  if (item.tags.length > 0) lines.push(`- 标签：${item.tags.join("、")}`);
  lines.push("", "> 口令等字段值不在此显示；选择「复制口令」将请求审批后以隐秘模式投放系统剪贴板。");
  return lines.join("\n");
}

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
    ...(subtitleParts.length > 0 ? { subtitle: truncateText(subtitleParts.join(" · "), 200) } : {}),
    ...(accessories.length > 0 ? { accessories } : {}),
    detailMarkdown: itemDetailMarkdown(item),
    actions,
  });
}

export function buildQuickSearchView(
  items: ItemMeta[],
  query: string,
  stateHint?: { kind: "needsSetup" | "locked" | "error"; message?: string },
): InteractiveListView {
  if (stateHint?.kind === "needsSetup") {
    return ui.list({
      id: QUICK_SEARCH_VIEW_ID,
      navigationTitle: "密码库快速搜索",
      searchPlaceholder: "搜索标题、用户名、URL 或标签",
      sections: [
        ui.section(
          "setup",
          [
            ui.item({
              id: "open-vault-setup",
              title: "密码库尚未初始化",
              subtitle: "点击打开密码库完成初始化、迁入旧版数据或使用配对码入网",
              detailMarkdown:
                "## 欢迎使用纯 TS 独立密码库\n\n请先按 `Option+Command+P` 打开密码库窗口：\n- 从旧版 `com.mactool.feature.passvault` 一键迁移数据\n- 或创建全新纯 TS 密码库\n- 或使用配对码加入已有同步网格",
              actions: [ui.action.callback("open-vault-window", "打开密码库", {})],
            }),
          ],
          "引导",
        ),
      ],
    });
  }
  if (stateHint?.kind === "locked") {
    return ui.list({
      id: QUICK_SEARCH_VIEW_ID,
      navigationTitle: "密码库快速搜索",
      searchPlaceholder: "搜索标题、用户名、URL 或标签",
      sections: [
        ui.section(
          "locked",
          [
            ui.item({
              id: "unlock-vault-item",
              title: "密码库已锁定",
              subtitle: "按回车通过 Touch ID 解锁并继续搜索",
              detailMarkdown: "## 密码库已锁定\n\n选择「Touch ID 解锁」即可就地解锁并展示条目元数据。",
              actions: [
                ui.action.callback("unlock-vault", "Touch ID 解锁", {}),
                ui.action.callback("open-vault-window", "打开密码库", {}),
              ],
            }),
          ],
          "状态",
        ),
      ],
    });
  }
  if (stateHint?.kind === "error") {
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
              title: "暂时无法读取密码库",
              detailMarkdown: `## 暂时无法搜索\n\n${stateHint.message ?? "未知错误"}`,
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

async function fetchQuickSearchItems(query: string, limit?: number): Promise<PublicItemMeta[]> {
  const { store } = getRuntime();
  const trimmed = query.trim();
  if (trimmed) return store.searchItems(trimmed, limit ?? 50);
  return store.listItems("", limit);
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
    /* ignore */
  }
}

async function quickSearchCommand(input: unknown, ctx: CommandContext): Promise<object> {
  const { store } = getRuntime();
  const params = asParams(input);
  let initialQuery = asString(params.query);
  if (!initialQuery) {
    try {
      const stored = await ctx.api.storage.kv.get<string>(LAST_QUERY_KEY);
      if (stored.found && typeof stored.value === "string") initialQuery = stored.value;
    } catch {
      /* ignore */
    }
  }
  const limit = typeof params.limit === "number" ? params.limit : undefined;
  const status = await store.getStatus();

  if (status.needsSetup) {
    lastQuickSearchItems = [];
    const view = buildQuickSearchView([], initialQuery, { kind: "needsSetup" });
    const { viewSessionID } = await ctx.api.ui.renderView({ view });
    return { viewSessionID, query: initialQuery, count: 0, items: [], needsSetup: true };
  }
  if (status.locked) {
    lastQuickSearchItems = [];
    const view = buildQuickSearchView([], initialQuery, { kind: "locked" });
    const { viewSessionID } = await ctx.api.ui.renderView({ view });
    return { viewSessionID, query: initialQuery, count: 0, items: [], locked: true };
  }

  try {
    const items = await fetchQuickSearchItems(initialQuery, limit);
    lastQuickSearchItems = items;
    void rememberQuery(ctx, initialQuery);
    const view = buildQuickSearchView(items, initialQuery);
    const { viewSessionID } = await ctx.api.ui.renderView({ view });
    return { viewSessionID, query: initialQuery, count: items.length, items };
  } catch (error) {
    const message = error instanceof Error ? error.message : String(error);
    lastQuickSearchItems = [];
    const view = buildQuickSearchView([], initialQuery, { kind: "error", message });
    const { viewSessionID } = await ctx.api.ui.renderView({ view });
    return { viewSessionID, query: initialQuery, count: 0, items: [], error: message };
  }
}

async function onQuickSearchUIEvent(
  event: { kind: string; query?: string; actionID?: string; itemID?: string; values?: Record<string, JsonValue> },
  ctx: PluginContext & { viewSessionID?: string },
): Promise<{ handled: boolean; view?: InteractiveUIView }> {
  const { store, sync } = getRuntime();

  if (event.kind === "searchChanged") {
    const query = event.query ?? "";
    const status = await store.getStatus();
    if (status.needsSetup) {
      const view = buildQuickSearchView([], query, { kind: "needsSetup" });
      if (ctx.viewSessionID) await ctx.api.ui.updateView(ctx.viewSessionID, view).catch(() => undefined);
      return { handled: true, view };
    }
    if (status.locked) {
      const view = buildQuickSearchView([], query, { kind: "locked" });
      if (ctx.viewSessionID) await ctx.api.ui.updateView(ctx.viewSessionID, view).catch(() => undefined);
      return { handled: true, view };
    }
    let items: ItemMeta[];
    try {
      items = await fetchQuickSearchItems(query);
    } catch {
      items = filterItemsLocally(lastQuickSearchItems, query);
    }
    lastQuickSearchItems = items;
    void rememberQuery(ctx as CommandContext, query);
    const view = buildQuickSearchView(items, query);
    if (ctx.viewSessionID) {
      try {
        await ctx.api.ui.updateView(ctx.viewSessionID, view);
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

    if (actionID === "open-vault-window") {
      await openWebViewCommand("open", {}, ctx as CommandContext);
      return { handled: true };
    }

    if (actionID === "unlock-vault") {
      await store.unlock(ctx, { actor: "com.mactool.ts.passvault/quick-search" });
      await sync.onVaultUnlocked();
      const items = await fetchQuickSearchItems("");
      lastQuickSearchItems = items;
      const view = buildQuickSearchView(items, "");
      if (ctx.viewSessionID) {
        await ctx.api.ui.updateView(ctx.viewSessionID, view).catch(() => undefined);
      }
      await ctx.api.ui.hud({ message: "密码库已解锁" });
      return { handled: true, view };
    }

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
      const ttl = store.getPublicSettingsSync().clipboardTtlSeconds || CREDENTIAL_CLIPBOARD_TTL_SECONDS;
      const secret = await store.resolveFieldSecret({ id_or_title: String(item.id), field });
      await deliverSecretToDestination(
        ctx as CommandContext,
        store,
        secret.value,
        secret.title,
        secret.field,
        "clipboard",
        ttl,
        "com.mactool.ts.passvault/quick-search",
      );
      await ctx.api.ui.hud({ message: `已复制「${item.title}」的${field}，${ttl} 秒后自动清除` });
      return { handled: true };
    }

    return { handled: false };
  }

  if (event.kind === "viewClosed") return { handled: true };
  return { handled: false };
}

// ---------------------------------------------------------------------------
// 命令表与插件定义
// ---------------------------------------------------------------------------

function normalizeItemUpdateParams(params: Record<string, unknown>): {
  idOrTitle: string;
  title?: string;
  username?: string | null;
  url?: string | null;
  notes?: string | null;
  tags?: string[];
} {
  let idOrTitle = asString(params.id_or_title ?? params.idOrTitle).trim();
  const ref = asString(params.ref).trim();
  if (!idOrTitle && ref) {
    idOrTitle = parseResolveTarget({ ref }).idOrTitle;
  }
  if (!idOrTitle) throw new Error("缺少 id_or_title 或 ref 参数");

  const out: {
    idOrTitle: string;
    title?: string;
    username?: string | null;
    url?: string | null;
    notes?: string | null;
    tags?: string[];
  } = { idOrTitle };

  if (typeof params.title === "string") out.title = params.title;
  if ("username" in params) out.username = params.username === null ? null : asString(params.username);
  if ("url" in params) out.url = params.url === null ? null : asString(params.url);
  if ("notes" in params) out.notes = params.notes === null ? null : asString(params.notes);
  if (Array.isArray(params.tags)) {
    out.tags = params.tags.filter((t): t is string => typeof t === "string");
  }
  return out;
}

export const passvaultCommands: Record<string, (input: unknown, ctx: CommandContext) => Promise<unknown>> = {
  [commandID("open")]: (input, ctx) => openWebViewCommand("open", input, ctx),
  [commandID("settings")]: (input, ctx) => openWebViewCommand("settings", input, ctx),
  [commandID("quick-search")]: quickSearchCommand,

  [commandID("status")]: async () => ({
    ...(await getRuntime().store.getStatus()),
    requestedTab: requestedInitialTab,
  }),

  [commandID("vault-init")]: async (input, ctx) => {
    const params = asParams(input);
    const { store } = getRuntime();
    return store.initVault(ctx, {
      skipBiometric: params.skipBiometric === true,
      actor: asString(params.caller) || "com.mactool.ts.passvault/ui",
    });
  },

  [commandID("vault-settings")]: async (input) => {
    const params = asParams(input);
    const { store } = getRuntime();
    const patchKeys = [
      "autoLockMinutes",
      "clipboardTtlSeconds",
      "requireBiometricOnUnlock",
      "approvalCacheSeconds",
      "headlessPassphrase",
    ];
    if (patchKeys.some((k) => k in params)) {
      return store.updateSettings(
        {
          ...(typeof params.autoLockMinutes === "number" ? { autoLockMinutes: params.autoLockMinutes } : {}),
          ...(typeof params.clipboardTtlSeconds === "number" ? { clipboardTtlSeconds: params.clipboardTtlSeconds } : {}),
          ...(typeof params.requireBiometricOnUnlock === "boolean"
            ? { requireBiometricOnUnlock: params.requireBiometricOnUnlock }
            : {}),
          ...(typeof params.approvalCacheSeconds === "number"
            ? { approvalCacheSeconds: params.approvalCacheSeconds }
            : {}),
          ...("headlessPassphrase" in params
            ? {
                headlessPassphrase:
                  params.headlessPassphrase === null ? null : asString(params.headlessPassphrase),
              }
            : {}),
        },
        asString(params.caller) || "com.mactool.ts.passvault/web",
      );
    }
    return (await store.getStatus()).settings;
  },

  [commandID("vault-export")]: async (input) => {
    const params = asParams(input);
    const passphrase = asString(params.passphrase);
    const filePath = asString(params.filePath ?? params.path);
    if (!passphrase) throw new Error("请提供备份加密口令 passphrase");
    if (!filePath) throw new Error("请指定导出文件路径 filePath");
    return getRuntime().store.exportEncryptedBackup(
      passphrase,
      filePath,
      asString(params.caller) || "com.mactool.ts.passvault/web",
    );
  },

  [commandID("vault-import")]: async (input) => {
    const params = asParams(input);
    const passphrase = asString(params.passphrase);
    const filePath = asString(params.filePath ?? params.path);
    if (!passphrase) throw new Error("请提供备份解密口令 passphrase");
    if (!filePath) throw new Error("请指定备份文件路径 filePath");
    const policy = params.conflictPolicy === "overwrite" ? "overwrite" : "skip";
    return getRuntime().store.importEncryptedBackup(
      passphrase,
      filePath,
      policy,
      asString(params.caller) || "com.mactool.ts.passvault/web",
    );
  },

  [commandID("unlock")]: async (input, ctx) => {
    const params = asParams(input);
    const { store, sync } = getRuntime();
    const status = await store.unlock(ctx, {
      skipBiometric: params.skipBiometric === true,
      actor: asString(params.caller) || "com.mactool.ts.passvault/ui",
    });
    await sync.onVaultUnlocked();
    return status;
  },

  [commandID("lock")]: async (input) => {
    const params = asParams(input);
    const { store, sync } = getRuntime();
    sync.onVaultLocked();
    return store.lock(asString(params.caller) || "com.mactool.ts.passvault/ui");
  },

  [commandID("search")]: async (input) => {
    const params = asParams(input);
    const query = asString(params.query ?? params.value);
    const limit = typeof params.limit === "number" ? params.limit : 20;
    const rows = await getRuntime().store.searchItems(query, limit);
    return sanitizeItemList(rows) as unknown as JsonValue;
  },

  [commandID("item-list")]: async (input) => {
    const params = asParams(input);
    const query = asString(params.query ?? params.value);
    const limit = typeof params.limit === "number" ? params.limit : undefined;
    const rows = await getRuntime().store.listItems(query, limit);
    return sanitizeItemList(rows) as unknown as JsonValue;
  },

  [commandID("item-get")]: async (input) => {
    const params = asParams(input);
    const target = asString(params.id_or_title ?? params.idOrTitle ?? params.value);
    if (!target) throw new Error("缺少 id_or_title 参数");
    return sanitizeItemDetail(await getRuntime().store.getItem(target));
  },

  [commandID("item-add")]: async (input, ctx) => {
    const params = asParams(input);
    const fields = Array.isArray(params.fields)
      ? params.fields.flatMap((f) => {
          if (!isRecord(f) || typeof f.name !== "string" || typeof f.value !== "string") return [];
          return [{ name: f.name, value: f.value, sensitive: f.sensitive !== false }];
        })
      : [];
    const actor = asString(params.caller) || (ctx.commandID.includes("passvault") ? "com.mactool.ts.passvault" : "mcp");
    return getRuntime().store.addItem(
      {
        title: asString(params.title),
        username: "username" in params ? (params.username === null ? null : asString(params.username)) : undefined,
        url: "url" in params ? (params.url === null ? null : asString(params.url)) : undefined,
        notes: "notes" in params ? (params.notes === null ? null : asString(params.notes)) : undefined,
        tags: Array.isArray(params.tags)
          ? params.tags.filter((t): t is string => typeof t === "string")
          : undefined,
        password: typeof params.password === "string" ? params.password : undefined,
        fields,
      },
      actor,
    );
  },

  [commandID("item-update")]: async (input, ctx) => {
    const params = asParams(input);
    const normalized = normalizeItemUpdateParams(params);
    const actor = asString(params.caller) || (ctx.commandID.includes("passvault") ? "com.mactool.ts.passvault" : "mcp");
    return getRuntime().store.updateItem(normalized, actor);
  },

  [commandID("item-remove")]: async (input) => {
    const params = asParams(input);
    const target = asString(params.id_or_title ?? params.idOrTitle ?? params.value);
    if (!target) throw new Error("缺少 id_or_title 参数");
    return getRuntime().store.removeItem(target, asString(params.caller) || "com.mactool.ts.passvault/web");
  },

  [commandID("item-set-field")]: async (input) => {
    const params = asParams(input);
    const target = asString(params.id_or_title ?? params.idOrTitle);
    const name = asString(params.name);
    const value = typeof params.value === "string" ? params.value : "";
    const sensitive = params.sensitive !== false;
    return getRuntime().store.setField(
      target,
      name,
      value,
      sensitive,
      asString(params.caller) || "com.mactool.ts.passvault/web",
    );
  },

  [commandID("item-remove-field")]: async (input) => {
    const params = asParams(input);
    const target = asString(params.id_or_title ?? params.idOrTitle);
    const name = asString(params.name);
    return getRuntime().store.removeField(
      target,
      name,
      asString(params.caller) || "com.mactool.ts.passvault/web",
    );
  },

  [commandID("resolve")]: resolveCommand,

  [commandID("pending-list")]: async () => getRuntime().store.listPendingHeadless(),

  [commandID("approve-headless")]: async (input, ctx) => {
    const params = asParams(input);
    const requestId = asString(params.request_id ?? params.requestId);
    const passphrase = asString(params.passphrase);
    const { store } = getRuntime();
    const entry = await store.approvePendingHeadless(
      requestId,
      passphrase,
      asString(params.caller) || "com.mactool.ts.passvault/web",
    );
    const secret = await store.resolveFieldSecret({ ref: entry.ref });
    const receipt = await deliverSecretToDestination(
      ctx,
      store,
      secret.value,
      secret.title,
      secret.field,
      entry.destination,
      entry.ttl,
      entry.caller,
    );
    return { approved: true, ...receipt };
  },

  [commandID("audit-tail")]: async (input) => {
    const params = asParams(input);
    const limit = typeof params.limit === "number" ? params.limit : 100;
    return getRuntime().store.auditTail(limit);
  },

  [commandID("sync-status")]: async () => stripSecretKeys(await getRuntime().sync.getStatus()),

  [commandID("sync-now")]: async () => getRuntime().sync.syncNow(),

  [commandID("sync-devices")]: async () => getRuntime().sync.listDevices(),

  [commandID("sync-enable")]: async (input, ctx) => {
    const params = asParams(input);
    return stripSecretKeys(
      await getRuntime().sync.enableSync(
        ctx,
        {
          device_name: asString(params.device_name ?? params.deviceName) || undefined,
          relays: Array.isArray(params.relays) ? params.relays : undefined,
          poll_secs: typeof params.poll_secs === "number" ? params.poll_secs : undefined,
        },
        { skipBiometric: params.skipBiometric === true },
      ),
    );
  },

  [commandID("sync-relay-update")]: async (input, ctx) => {
    const params = asParams(input);
    return stripSecretKeys(
      await getRuntime().sync.updateRelay(ctx, params, {
        skipBiometric: params.skipBiometric === true,
      }),
    );
  },

  [commandID("sync-device-remove")]: async (input, ctx) => {
    const params = asParams(input);
    return getRuntime().sync.removeDevice(
      ctx,
      asString(params.device_id ?? params.deviceId),
      { skipBiometric: params.skipBiometric === true },
    );
  },

  [commandID("sync-disable")]: async (input, ctx) => {
    const params = asParams(input);
    return stripSecretKeys(
      await getRuntime().sync.disableSync(ctx, { skipBiometric: params.skipBiometric === true }),
    );
  },

  [commandID("sync-code")]: async (input, ctx) => {
    const params = asParams(input);
    return getRuntime().sync.generatePairingCode(ctx, {
      skipBiometric: params.skipBiometric === true,
    });
  },

  [commandID("sync-join")]: async (input, ctx) => {
    const params = asParams(input);
    return stripSecretKeys(
      await getRuntime().sync.joinWithPairingCode(
        ctx,
        {
          code: asString(params.code),
          device_name: asString(params.device_name ?? params.deviceName) || undefined,
        },
        { skipBiometric: params.skipBiometric === true },
      ),
    );
  },

  [commandID("legacy-probe")]: async (input) => {
    const params = asParams(input);
    return probeLegacySource({
      socketPath: asString(params.socketPath) || undefined,
      legacyDir: asString(params.legacyDir) || undefined,
      prefixSuffix: asString(params.prefixSuffix) || undefined,
    });
  },

  [commandID("migrate-legacy")]: async (input, ctx) => {
    const params = asParams(input);
    const { store, sync } = getRuntime();
    return migrateFromLegacy(ctx, store, sync, {
      socketPath: asString(params.socketPath) || undefined,
      legacyDir: asString(params.legacyDir) || undefined,
      prefixSuffix: asString(params.prefixSuffix) || undefined,
      includeSecrets: params.includeSecrets !== false,
      includeSyncRelays: params.includeSyncRelays !== false,
      conflictPolicy: params.conflictPolicy === "overwrite" ? "overwrite" : "skip",
      skipBiometric: params.skipBiometric === true,
      deviceName: asString(params.device_name ?? params.deviceName) || undefined,
    });
  },
};

// 命令入口统一前置免锁自动解锁：包装后所有命令（含经 MCP 转发的 search 等）
// 在偏好为「不要求 Touch ID」时自动解锁，未初始化/要求生物识别时保持原语义。
for (const [id, handler] of Object.entries(passvaultCommands)) {
  passvaultCommands[id] = async (input: unknown, ctx: CommandContext) => {
    await ensureUnlockedForCommand(ctx);
    return handler(input, ctx);
  };
}

export default definePlugin({
  commands: passvaultCommands as never,
  mcpTools: {
    passvault_status: async (_input: unknown, ctx: CommandContext) => {
      await ensureUnlockedForCommand(ctx);
      return getRuntime().store.getStatus();
    },
    passvault_search: (input, ctx) => passvaultCommands[commandID("search")](input, ctx),
    passvault_resolve: (input, ctx) => resolveCommand(input, ctx),
    passvault_item_list: (input, ctx) => passvaultCommands[commandID("item-list")](input, ctx),
    passvault_audit_tail: (input, ctx) => passvaultCommands[commandID("audit-tail")](input, ctx),
    passvault_add_item: (input, ctx) => passvaultCommands[commandID("item-add")](input, ctx),
    passvault_update_item: (input, ctx) => passvaultCommands[commandID("item-update")](input, ctx),
  },
  async onUIEvent(event, ctx) {
    return onQuickSearchUIEvent(event as never, ctx as never);
  },
  async deactivate() {
    requestedInitialTab = "vault";
    await cleanupAllTempFiles();
    if (sharedRuntime) {
      await sharedRuntime.sync.dispose();
      await sharedRuntime.store.dispose();
      sharedRuntime = undefined;
    }
    lastQuickSearchItems = [];
  },
});
