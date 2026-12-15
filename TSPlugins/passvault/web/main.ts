// 密码库托管 WebView 前端（经 @mactool/sdk/web 使用宿主桥）。
//
// 三态主控（由 status 命令驱动）：
//   - needsSetup：首次引导（旧版迁移 / 新建库 / 配对码入网），隐藏工作区；
//   - locked：锁定卡片，DOM 中的列表/详情缓存被清空；
//   - 已初始化且已解锁：保险库 / 审计 / 同步 / 设置四页签工作区。
//
// 安全约定：
//   - 字段复制只调 resolve 拿投放回执（caller=.../web 不传 approval，
//     由 WebView 本身直接隐秘投放剪贴板），页面永远不渲染口令明文；
//   - 创建条目 / 设置字段 / 备份 / 无头口令等密码框在提交瞬间立即清空；
//   - 配对码仅内存持有，隐藏/锁定/加入成功后立即清空；
//   - 非宿主环境（普通浏览器）渲染静态降级示例并提示去 MacTool 面板打开。

import {
  MacToolWebBridgeUnavailableError,
  invoke as rawBridgeInvoke,
  isMacToolHosted,
  mactool,
  on,
} from "@mactool/sdk/web";
import "./style.css";

async function invoke<T = unknown>(command: string, args?: Record<string, unknown>): Promise<T> {
  const result = await rawBridgeInvoke<unknown>(command, args);
  if (
    isRecord(result) &&
    typeof result.__mactoolBridgeError === "string" &&
    result.__mactoolBridgeError.length > 0
  ) {
    throw new Error(result.__mactoolBridgeError);
  }
  if (
    isRecord(result) &&
    typeof result.error === "string" &&
    result.error.length > 0 &&
    !("vaultId" in result) &&
    !("enabled" in result) &&
    !("running" in result)
  ) {
    throw new Error(result.error);
  }
  return result as T;
}

// ---------------------------------------------------------------------------
// 类型（与后端命令返回对齐，字段名为后端原样）
// ---------------------------------------------------------------------------

interface PublicSettings {
  autoLockMinutes?: number;
  clipboardTtlSeconds?: number;
  requireBiometricOnUnlock?: boolean;
  hasHeadlessPassphrase?: boolean;
}

interface VaultStatus {
  needsSetup?: boolean;
  locked?: boolean;
  requestedTab?: string;
  vaultId?: string;
  itemCount?: number;
  dataDir?: string;
  vaultPath?: string;
  settings?: PublicSettings;
}

interface ItemMeta {
  id: number | string;
  title: string;
  username?: string;
  url?: string;
  tags?: string[];
}

interface VaultField {
  id?: number | string;
  name: string;
  sensitive?: boolean;
}

interface ItemDetail extends ItemMeta {
  notes?: string | null;
  fields?: VaultField[];
}

interface AuditRow {
  ts: number;
  actor: string;
  action: string;
  subject: string;
  detail: string;
}

interface PendingRequest {
  id: string;
  caller?: string;
  reason?: string;
  age_secs?: number;
  expires_secs?: number;
  attempts?: number;
}

interface RelayPublic {
  index?: number;
  kind?: string;
  path?: string;
  endpoint?: string;
  region?: string;
  bucket?: string;
  prefix?: string;
  virtual_host_style?: boolean;
}

interface SyncPeer {
  device_id: string;
  name?: string;
  fingerprint?: string;
  is_self?: boolean;
  added_at?: number;
}

interface SyncStatus {
  enabled?: boolean;
  configured?: boolean;
  vault_id?: string;
  device_id?: string;
  device_name?: string;
  relay_kind?: string;
  relays?: RelayPublic[];
  poll_secs?: number;
  meta_version?: number;
  queued_ops?: number;
  last_sync_at?: number;
  peers?: SyncPeer[];
  relay_lag_objects?: number[];
  error?: string;
  error_kind?: string;
  error_friendly?: string;
}

interface LegacyProbe {
  legacyDir?: string;
  vaultDbExists?: boolean;
  syncConfigExists?: boolean;
  syncRelaysPublic?: RelayPublic[];
  daemonReachable?: boolean;
  legacyLocked?: boolean;
  legacyItemCount?: number;
  message?: string;
}

type TabName = "vault" | "audit" | "sync" | "settings";
type RelayKind = "fs" | "s3";
type RelayEditorMode = { type: "add" } | { type: "edit"; index: number } | null;

const FALLBACK_ITEMS: ItemMeta[] = [
  { id: "fallback-1", title: "（浏览器降级模式示例条目）", tags: [] },
];

let selectedID: string | undefined;
let currentDetail: ItemDetail | undefined;
let currentItems: ItemMeta[] = [];
let pendingTimer: number | undefined;
let activeTab: TabName = "vault";
let vaultReady = false; // 已初始化且已解锁（工作区可见）
let lastStatus: VaultStatus | undefined;
let lastSyncStatus: SyncStatus | undefined;
let syncNoticeKey = "";
let syncNoticeDismissed = false;
let syncNoticeExpanded = false;
let relayEditorMode: RelayEditorMode = null;
let generatedPairingCode: string | undefined;
let backupImportPath: string | undefined;
let setupProbeInFlight = false;
let lastLegacyProbe: LegacyProbe | null = null; // 最近一次旧版探测结果（迁移前置拦截用）

// ---------------------------------------------------------------------------
// 基础工具
// ---------------------------------------------------------------------------

function el<T extends HTMLElement>(selector: string): T {
  const node = document.querySelector<T>(selector);
  if (!node) throw new Error(`页面缺少元素：${selector}`);
  return node;
}

function qs<T extends HTMLElement>(selector: string): T | null {
  return document.querySelector<T>(selector);
}

function setStatus(text: string, tone: "info" | "error" = "info"): void {
  const node = qs<HTMLParagraphElement>("#status");
  if (node) {
    node.textContent = text;
    node.dataset.tone = tone;
  }
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

function asString(value: unknown): string {
  return typeof value === "string" ? value : "";
}

function asNumber(value: unknown): number | undefined {
  return typeof value === "number" && Number.isFinite(value) ? value : undefined;
}

function parseTags(text: string): string[] {
  return text
    .split(",")
    .map((tag) => tag.trim())
    .filter((tag) => tag.length > 0);
}

function optionalOrNull(text: string): string | null {
  const trimmed = text.trim();
  return trimmed.length > 0 ? trimmed : null;
}

function errorText(error: unknown): string {
  return error instanceof Error ? error.message : String(error);
}

function guardError(error: unknown): void {
  if (error instanceof MacToolWebBridgeUnavailableError) {
    setStatus("当前不在 MacTool 托管 WebView 中，宿主桥不可用（浏览器降级模式）。", "error");
  } else {
    setStatus(`操作失败：${errorText(error)}`, "error");
  }
}

async function guard(action: () => Promise<unknown>): Promise<void> {
  try {
    await action();
  } catch (error) {
    guardError(error);
  }
}

// 页内两段式确认：不依赖 WKUIDelegate 的 window.confirm（宿主未实际呈现原生
// 对话框时 confirm 会静默返回 false，表现为按钮点了没反应）。首次点击把按钮
// 置为待确认态并在状态行说明影响，5 秒内再次点击才真正执行；执行、超时或
// 页面重绘后自动还原，绝不把「待确认」状态带到下一次无关点击。
const armedConfirmState = new WeakMap<HTMLButtonElement, { label: string; timer: number }>();

function disarmConfirm(button: HTMLButtonElement): void {
  const armed = armedConfirmState.get(button);
  if (!armed) return;
  window.clearTimeout(armed.timer);
  armedConfirmState.delete(button);
  button.textContent = armed.label;
  button.classList.remove("confirm-armed");
}

/** 已待确认时返回 true 并还原按钮；首次点击返回 false 并进入待确认态。 */
async function confirmInline(
  button: HTMLButtonElement,
  message: string,
  confirmLabel = "再次点击确认",
): Promise<boolean> {
  if (armedConfirmState.has(button)) {
    disarmConfirm(button);
    return true;
  }
  const label = button.textContent ?? "";
  const timer = window.setTimeout(() => disarmConfirm(button), 5_000);
  armedConfirmState.set(button, { label, timer });
  button.textContent = confirmLabel;
  button.classList.add("confirm-armed");
  setStatus(message);
  return false;
}

function formatTimestamp(ts: number): string {
  if (!ts) return "—";
  const ms = ts < 10_000_000_000 ? ts * 1000 : ts;
  const date = new Date(ms);
  return Number.isNaN(date.getTime()) ? String(ts) : date.toLocaleString();
}

function displayValue(value: unknown): string {
  if (value === null || value === undefined) return "—";
  if (typeof value === "string") return value.length > 0 ? value : "—";
  if (typeof value === "number" || typeof value === "boolean") return String(value);
  try {
    return JSON.stringify(value);
  } catch {
    return String(value);
  }
}

function renderKeyValues(container: HTMLElement, entries: Array<[string, string]>): void {
  container.replaceChildren(
    ...entries.flatMap(([label, value]) => {
      const dt = document.createElement("dt");
      dt.textContent = label;
      const dd = document.createElement("dd");
      dd.textContent = value;
      return [dt, dd];
    }),
  );
}

// ---------------------------------------------------------------------------
// 三态主控：status -> 引导 / 锁定 / 工作区
// ---------------------------------------------------------------------------

function setVaultBadge(state: "setup" | "locked" | "unlocked" | "unknown"): void {
  const badge = qs<HTMLSpanElement>("#vault-state");
  if (!badge) return;
  if (state === "setup") {
    badge.textContent = "未初始化";
    badge.className = "state-badge setup";
  } else if (state === "locked") {
    badge.textContent = "已锁定";
    badge.className = "state-badge locked";
  } else if (state === "unlocked") {
    badge.textContent = "已解锁";
    badge.className = "state-badge unlocked";
  } else {
    badge.textContent = "状态未知";
    badge.className = "state-badge";
  }
}

/** 锁定/未初始化时清掉 DOM 中的列表、详情与一切敏感输入缓存。 */
function clearSensitiveDom(): void {
  selectedID = undefined;
  currentDetail = undefined;
  currentItems = [];
  generatedPairingCode = undefined;
  backupImportPath = undefined;
  relayEditorMode = null;
  const list = qs<HTMLUListElement>("#items");
  if (list) list.replaceChildren();
  const detailEmpty = qs<HTMLElement>("#detail-empty");
  const detailView = qs<HTMLElement>("#detail-view");
  if (detailEmpty) detailEmpty.hidden = false;
  if (detailView) detailView.hidden = true;
  const joinCode = qs<HTMLTextAreaElement>("#setup-join-code");
  if (joinCode) joinCode.value = "";
  const pairingText = qs<HTMLTextAreaElement>("#pairing-code-text");
  if (pairingText) pairingText.value = "";
  qs<HTMLElement>("#pairing-code-box")?.toggleAttribute("hidden", true);
  qs<HTMLElement>("#pairing-generate-row")?.removeAttribute("hidden");
  for (const selector of [
    "#add-password",
    "#set-field-value",
    "#pref-headless",
    "#backup-export-pass",
    "#backup-import-pass",
  ]) {
    const input = qs<HTMLInputElement>(selector);
    if (input) input.value = "";
  }
  const banner = qs<HTMLElement>("#pending-banner");
  if (banner) banner.hidden = true;
}

function applyStatus(raw: unknown): VaultStatus | undefined {
  const status: VaultStatus = isRecord(raw) ? (raw as VaultStatus) : {};
  lastStatus = status;
  const setupView = qs<HTMLElement>("#setup-view");
  const lockedView = qs<HTMLElement>("#locked-view");
  const workspace = qs<HTMLElement>("#workspace");
  const needsSetup = status.needsSetup === true;
  const locked = !needsSetup && status.locked === true;
  vaultReady = !needsSetup && !locked;

  if (setupView) setupView.hidden = !needsSetup;
  if (lockedView) lockedView.hidden = !locked;
  if (workspace) workspace.hidden = !vaultReady;

  const lockBtn = qs<HTMLButtonElement>("#btn-lock");
  const unlockBtn = qs<HTMLButtonElement>("#btn-unlock");
  if (lockBtn) lockBtn.hidden = !vaultReady;
  if (unlockBtn) unlockBtn.hidden = !locked;

  if (needsSetup) setVaultBadge("setup");
  else if (locked) setVaultBadge("locked");
  else setVaultBadge("unlocked");

  if (!vaultReady) clearSensitiveDom();
  return status;
}

async function refreshStatus(options: { probeIfSetup?: boolean } = {}): Promise<VaultStatus | undefined> {
  const raw = await invoke<unknown>("status", {});
  const status = applyStatus(raw);
  if (status?.needsSetup && options.probeIfSetup) {
    void probeLegacyAll();
  }
  if (vaultReady) {
    renderSettingsStatus();
    if (activeTab === "vault") {
      await refreshItems(qs<HTMLInputElement>("#search-input")?.value ?? "");
    } else if (activeTab === "audit") {
      await refreshAudit();
    } else if (activeTab === "sync") {
      await refreshSync();
    }
    await refreshPending();
  }
  return status;
}

// ---------------------------------------------------------------------------
// 页签
// ---------------------------------------------------------------------------

function switchTab(tab: TabName): void {
  activeTab = tab;
  for (const button of Array.from(document.querySelectorAll<HTMLButtonElement>("[data-tab]"))) {
    button.classList.toggle("active", button.dataset.tab === tab);
  }
  for (const panel of Array.from(document.querySelectorAll<HTMLElement>(".tab-panel"))) {
    panel.hidden = panel.id !== `tab-${tab}`;
  }
  if (!vaultReady) return;
  if (tab === "audit") void guard(() => refreshAudit());
  if (tab === "sync") void guard(() => refreshSync());
  if (tab === "settings") {
    renderSettingsStatus();
    void probeLegacyAll();
  }
}

function requestedTabFromPayload(payload: unknown): TabName | undefined {
  if (!isRecord(payload)) return undefined;
  if (typeof payload.tab === "string") return payload.tab as TabName;
  if (isRecord(payload.status) && typeof payload.status.requestedTab === "string") {
    return payload.status.requestedTab as TabName;
  }
  return undefined;
}

// ---------------------------------------------------------------------------
// 旧版探测与一键迁移（页面与结果绝不显示口令/密钥）
// ---------------------------------------------------------------------------

function relaySummaryText(relay: RelayPublic): string {
  if (relay.kind === "fs") return `fs · ${relay.path || "（无路径）"}`;
  if (relay.kind === "s3") {
    return `s3 · ${relay.endpoint || "—"} / ${relay.bucket || "—"}${relay.prefix ? ` / ${relay.prefix}` : ""}`;
  }
  return displayValue(relay.kind);
}

function renderProbe(container: HTMLElement, probe: LegacyProbe): void {
  const relays = Array.isArray(probe.syncRelaysPublic) ? probe.syncRelaysPublic : [];
  const rows: Array<[string, string]> = [
    ["旧版 vault.db", probe.vaultDbExists ? "存在" : "不存在"],
    ["守护进程可达", probe.daemonReachable ? "可达" : "不可达"],
    ["旧版状态", probe.legacyLocked ? "已锁定（请先在旧版窗口解锁）" : probe.daemonReachable ? "已解锁" : "未运行"],
  ];
  if (typeof probe.legacyItemCount === "number") {
    rows.push(["旧版条目数", String(probe.legacyItemCount)]);
  }
  rows.push([
    "检测到的同步中继",
    relays.length > 0 ? relays.map(relaySummaryText).join("；") : "无（或未配置同步）",
  ]);
  if (probe.legacyDir) rows.push(["旧版数据目录", probe.legacyDir]);
  rows.push(["说明", probe.message || "—"]);
  renderKeyValues(container, rows);
}

function renderProbeLoading(container: HTMLElement): void {
  renderKeyValues(container, [["探测结果", "正在探测旧版…"]]);
}

async function probeLegacyAll(): Promise<void> {
  if (setupProbeInFlight) return;
  setupProbeInFlight = true;
  const setupBox = qs<HTMLElement>("#setup-probe-result");
  const settingsBox = qs<HTMLElement>("#settings-probe-result");
  if (setupBox) renderProbeLoading(setupBox);
  if (settingsBox) renderProbeLoading(settingsBox);
  try {
    const raw = await invoke<unknown>("legacy-probe", {});
    const probe: LegacyProbe = isRecord(raw) ? (raw as LegacyProbe) : {};
    lastLegacyProbe = probe;
    if (setupBox) renderProbe(setupBox, probe);
    if (settingsBox) renderProbe(settingsBox, probe);
  } catch (error) {
    const failed: LegacyProbe = {
      daemonReachable: false,
      legacyLocked: false,
      message: `探测失败：${errorText(error)}`,
    };
    lastLegacyProbe = failed;
    if (setupBox) renderProbe(setupBox, failed);
    if (settingsBox) renderProbe(settingsBox, failed);
  } finally {
    setupProbeInFlight = false;
  }
}

function renderMigrateResult(box: HTMLElement, raw: unknown): void {
  box.hidden = false;
  box.replaceChildren();
  if (!isRecord(raw)) {
    box.textContent = "迁移完成（无详细统计）。";
    return;
  }
  const summary = document.createElement("div");
  summary.textContent = [
    `迁移条目：${displayValue(raw.migratedItems)}`,
    `跳过条目：${displayValue(raw.skippedItems)}`,
    `迁移字段：${displayValue(raw.migratedFields)}`,
    `失败字段：${displayValue(raw.failedFields)}`,
    `同步配置已迁入：${raw.syncMigrated === true ? "是" : "否"}`,
    `中继数量：${displayValue(raw.relayCount)}`,
  ].join("；");
  box.append(summary);
  const warnings = Array.isArray(raw.warnings)
    ? raw.warnings.filter((w): w is string => typeof w === "string")
    : [];
  if (warnings.length > 0) {
    const ul = document.createElement("ul");
    for (const warning of warnings) {
      const li = document.createElement("li");
      li.textContent = warning;
      ul.append(li);
    }
    box.append(ul);
  }
}

async function doMigrateLegacy(source: "setup" | "settings", button: HTMLButtonElement): Promise<void> {
  const prefix = source === "setup" ? "#setup" : "#settings";
  const includeSync = qs<HTMLInputElement>(`${prefix}-include-sync`)?.checked === true;
  const conflict = qs<HTMLSelectElement>(`${prefix}-conflict`)?.value === "overwrite" ? "overwrite" : "skip";
  const resultBox = qs<HTMLElement>(`${prefix}-migrate-result`);

  // 前置探测拦截：守护不可达/已锁定时立即在按钮旁的结果框给出可操作指引，
  // 既不静默无反应，也不会先创建一个空库再报错留下半截状态。
  const showGuidance = (text: string): void => {
    if (resultBox) {
      resultBox.hidden = false;
      resultBox.textContent = text;
    }
    setStatus(text, "error");
  };
  if (lastLegacyProbe && !lastLegacyProbe.daemonReachable) {
    showGuidance(
      "旧版守护进程未运行，暂时无法迁移。请先在 MacTool「设置」中启用旧版「密码库」插件并打开其窗口解锁，然后点击「探测旧版」确认显示已解锁，再点击迁移。",
    );
    return;
  }
  if (lastLegacyProbe?.legacyLocked) {
    showGuidance("旧版密码库已锁定。请先在旧版密码库窗口解锁，然后点击「探测旧版」确认已解锁，再点击迁移。");
    return;
  }

  const confirmed = await confirmInline(
    button,
    source === "setup"
      ? "确定从旧版密码库迁移全部数据吗？旧版数据不会被删除或修改。再次点击按钮确认。"
      : "确定从旧版密码库增量迁移吗？旧版数据不会被删除或修改。再次点击按钮确认。",
    "再次点击确认迁移",
  );
  if (!confirmed) return;

  if (resultBox) {
    resultBox.hidden = false;
    resultBox.textContent = "正在连接旧版守护进程并迁移数据…";
  }
  button.disabled = true;
  try {
    const raw = await invoke<unknown>("migrate-legacy", {
      includeSyncRelays: includeSync,
      includeSecrets: true,
      conflictPolicy: conflict,
    });
    if (resultBox) renderMigrateResult(resultBox, raw);
    setStatus("旧版数据迁移完成。");
    await refreshStatus({ probeIfSetup: false });
    await probeLegacyAll();
  } catch (error) {
    if (resultBox) {
      resultBox.hidden = false;
      resultBox.textContent = `迁移失败：${errorText(error)}`;
    }
    throw error;
  } finally {
    button.disabled = false;
  }
}

// ---------------------------------------------------------------------------
// 条目列表与详情
// ---------------------------------------------------------------------------

function normalizeItems(raw: unknown): ItemMeta[] {
  const list = Array.isArray(raw)
    ? raw
    : isRecord(raw) && Array.isArray(raw.items)
      ? raw.items
      : [];
  const out: ItemMeta[] = [];
  for (const entry of list) {
    if (!isRecord(entry)) continue;
    const id = entry.id;
    if (typeof id !== "number" && typeof id !== "string") continue;
    const title = asString(entry.title);
    if (!title) continue;
    out.push({
      id,
      title,
      ...(asString(entry.username) ? { username: asString(entry.username) } : {}),
      ...(asString(entry.url) ? { url: asString(entry.url) } : {}),
      tags: Array.isArray(entry.tags)
        ? entry.tags.filter((tag): tag is string => typeof tag === "string")
        : [],
    });
  }
  return out;
}

function renderItems(items: ItemMeta[]): void {
  const list = qs<HTMLUListElement>("#items");
  if (!list) return;
  if (items.length === 0) {
    const li = document.createElement("li");
    li.textContent = vaultReady ? "没有匹配的条目。" : "（保险库未解锁或尚未初始化）";
    list.replaceChildren(li);
    return;
  }
  list.replaceChildren(
    ...items.map((item) => {
      const li = document.createElement("li");
      li.dataset.id = String(item.id);
      if (String(item.id) === selectedID) li.className = "selected";
      const title = document.createElement("div");
      title.className = "item-title";
      title.textContent = item.title;
      li.append(title);
      const subtitleParts = [item.username ?? "", item.url ?? ""].filter((part) => part.length > 0);
      if (subtitleParts.length > 0) {
        const subtitle = document.createElement("div");
        subtitle.className = "item-subtitle";
        subtitle.textContent = subtitleParts.join(" · ");
        li.append(subtitle);
      }
      if (item.tags && item.tags.length > 0) {
        const tags = document.createElement("div");
        tags.className = "item-tags";
        for (const tag of item.tags) {
          const span = document.createElement("span");
          span.className = "tag";
          span.textContent = tag;
          tags.append(span);
        }
        li.append(tags);
      }
      li.addEventListener("click", () => {
        void guard(() => selectItem(String(item.id)));
      });
      return li;
    }),
  );
}

function renderDetail(detail: ItemDetail): void {
  currentDetail = detail;
  const empty = qs<HTMLElement>("#detail-empty");
  const view = qs<HTMLElement>("#detail-view");
  if (empty) empty.hidden = true;
  if (view) view.hidden = false;
  const titleEl = qs<HTMLHeadingElement>("#detail-title");
  if (titleEl) titleEl.textContent = detail.title;

  const meta = qs<HTMLElement>("#detail-meta");
  if (meta) {
    const rows: Array<[string, string]> = [
      ["ID", String(detail.id)],
      ["标题", detail.title],
    ];
    if (detail.username) rows.push(["用户名", detail.username]);
    if (detail.url) rows.push(["URL", detail.url]);
    if (detail.tags && detail.tags.length > 0) rows.push(["标签", detail.tags.join("、")]);
    renderKeyValues(meta, rows);
  }

  const notesEl = qs<HTMLDivElement>("#detail-notes");
  if (notesEl) notesEl.textContent = detail.notes ?? "";

  const fieldsEl = qs<HTMLUListElement>("#detail-fields");
  if (!fieldsEl) return;
  const fields = Array.isArray(detail.fields) ? detail.fields : [];
  if (fields.length === 0) {
    const li = document.createElement("li");
    li.textContent = "（无字段）";
    fieldsEl.replaceChildren(li);
    return;
  }
  fieldsEl.replaceChildren(
    ...fields.map((field) => {
      const li = document.createElement("li");
      const name = document.createElement("span");
      name.textContent = field.name;
      li.append(name);
      if (field.sensitive === true) {
        const badge = document.createElement("span");
        badge.className = "sensitive-badge";
        badge.textContent = "敏感";
        li.append(badge);
      }
      const copyBtn = document.createElement("button");
      copyBtn.type = "button";
      copyBtn.textContent = "复制";
      copyBtn.addEventListener("click", () => {
        void guard(async () => {
          // WebView 直接隐秘投放：不传 approval，让界面本身完成投放（后端默认 TTL）。
          const receipt = await invoke<unknown>("resolve", {
            ref: `pv://${String(detail.id)}#${field.name}`,
            destination: "clipboard",
            caller: "com.mactool.ts.passvault/web",
          });
          const delivered = isRecord(receipt) ? receipt.delivered : undefined;
          const reason = isRecord(receipt) ? asString(receipt.reason) : "";
          setStatus(
            delivered === false
              ? `未投放：${reason || "已拒绝审批"}`
              : `已复制字段 ${field.name} 到剪贴板，将按设置自动清除。`,
          );
        });
      });
      const removeBtn = document.createElement("button");
      removeBtn.type = "button";
      removeBtn.textContent = "删除字段";
      removeBtn.className = "danger";
      removeBtn.addEventListener("click", () => {
        void guard(async () => {
          if (!(await confirmInline(removeBtn, `确定删除字段「${field.name}」吗？再次点击删除确认。`))) return;
          await invoke("item-remove-field", {
            id_or_title: String(detail.id),
            name: field.name,
          });
          setStatus(`已删除字段 ${field.name}。`);
          await selectItem(String(detail.id));
        });
      });
      li.append(copyBtn, removeBtn);
      return li;
    }),
  );
}

function clearDetail(): void {
  currentDetail = undefined;
  selectedID = undefined;
  const empty = qs<HTMLElement>("#detail-empty");
  const view = qs<HTMLElement>("#detail-view");
  if (empty) empty.hidden = false;
  if (view) view.hidden = true;
}

async function selectItem(id: string): Promise<void> {
  selectedID = id;
  renderItems(currentItems);
  const raw = await invoke<unknown>("item-get", { id_or_title: id });
  if (!isRecord(raw)) throw new Error("读取条目详情失败：响应不是对象");
  const detail: ItemDetail = {
    id: (raw.id as number | string | undefined) ?? id,
    title: asString(raw.title) || id,
    ...(asString(raw.username) ? { username: asString(raw.username) } : {}),
    ...(asString(raw.url) ? { url: asString(raw.url) } : {}),
    notes: typeof raw.notes === "string" ? raw.notes : null,
    tags: Array.isArray(raw.tags)
      ? raw.tags.filter((tag): tag is string => typeof tag === "string")
      : [],
    fields: Array.isArray(raw.fields)
      ? raw.fields.flatMap((field) => {
          if (!isRecord(field) || typeof field.name !== "string") return [];
          return [
            {
              name: field.name,
              sensitive: field.sensitive === true,
              ...(typeof field.id === "number" || typeof field.id === "string"
                ? { id: field.id }
                : {}),
            },
          ];
        })
      : [],
  };
  renderDetail(detail);
}

async function refreshItems(query = ""): Promise<void> {
  if (!vaultReady) return;
  const raw = query.trim()
    ? await invoke<unknown>("search", { query: query.trim() })
    : await invoke<unknown>("item-list", { query: "" });
  currentItems = normalizeItems(raw);
  renderItems(currentItems);
}

// ---------------------------------------------------------------------------
// 待批准横幅
// ---------------------------------------------------------------------------

function normalizePending(raw: unknown): PendingRequest[] {
  const list = Array.isArray(raw)
    ? raw
    : isRecord(raw) && Array.isArray(raw.requests)
      ? raw.requests
      : [];
  const out: PendingRequest[] = [];
  for (const entry of list) {
    if (!isRecord(entry) || typeof entry.id !== "string") continue;
    out.push({
      id: entry.id,
      caller: asString(entry.caller) || undefined,
      reason: asString(entry.reason) || undefined,
      age_secs: asNumber(entry.age_secs),
      expires_secs: asNumber(entry.expires_secs),
      attempts: asNumber(entry.attempts),
    });
  }
  return out;
}

async function refreshPending(): Promise<void> {
  const banner = qs<HTMLElement>("#pending-banner");
  const list = qs<HTMLUListElement>("#pending-list");
  if (!banner || !list) return;
  if (!vaultReady) {
    banner.hidden = true;
    return;
  }
  let requests: PendingRequest[];
  try {
    requests = normalizePending(await invoke<unknown>("pending-list", {}));
  } catch {
    banner.hidden = true;
    return;
  }
  banner.hidden = requests.length === 0;
  list.replaceChildren(
    ...requests.map((request) => {
      const li = document.createElement("li");
      const label = document.createElement("span");
      const remaining =
        typeof request.expires_secs === "number" && typeof request.age_secs === "number"
          ? Math.max(0, request.expires_secs - request.age_secs)
          : undefined;
      label.textContent = [
        request.caller ? `调用方：${request.caller}` : "",
        request.reason ?? "",
        remaining !== undefined ? `剩余 ${remaining} 秒` : "",
      ]
        .filter((part) => part.length > 0)
        .join(" · ");
      const input = document.createElement("input");
      input.type = "password";
      input.placeholder = "确认口令";
      input.autocomplete = "off";
      const button = document.createElement("button");
      button.type = "button";
      button.textContent = "批准";
      button.addEventListener("click", () => {
        void guard(async () => {
          const passphrase = input.value;
          input.value = "";
          if (!passphrase) throw new Error("请输入确认口令");
          await invoke("approve-headless", { request_id: request.id, passphrase });
          setStatus("已批准待确认请求。");
          await refreshPending();
        });
      });
      li.append(label, input, button);
      return li;
    }),
  );
}

// ---------------------------------------------------------------------------
// 审计
// ---------------------------------------------------------------------------

async function refreshAudit(): Promise<void> {
  if (!vaultReady) return;
  const btn = qs<HTMLButtonElement>("#btn-audit-refresh");
  if (btn) btn.disabled = true;
  try {
    const raw = await invoke<unknown>("audit-tail", { limit: 100 });
    const rows = (Array.isArray(raw) ? raw : []).flatMap((entry): AuditRow[] => {
      if (!isRecord(entry)) return [];
      return [
        {
          ts: asNumber(entry.ts) ?? 0,
          actor: asString(entry.actor),
          action: asString(entry.action),
          subject: asString(entry.subject),
          detail: asString(entry.detail),
        },
      ];
    });
    const meta = qs<HTMLElement>("#audit-meta");
    if (meta) {
      meta.textContent = rows.length > 0
        ? `共 ${rows.length} 条 · 更新于 ${new Date().toLocaleTimeString()}`
        : `暂无记录 · 更新于 ${new Date().toLocaleTimeString()}`;
    }
    const tbody = qs<HTMLTableSectionElement>("#audit-rows");
    if (!tbody) return;
    if (rows.length === 0) {
      const tr = document.createElement("tr");
      const td = document.createElement("td");
      td.colSpan = 5;
      td.textContent = "暂无审计日志。";
      tr.append(td);
      tbody.replaceChildren(tr);
      return;
    }
    tbody.replaceChildren(
      ...rows.map((row) => {
        const tr = document.createElement("tr");
        for (const text of [
          row.ts ? formatTimestamp(row.ts) : "—",
          row.actor || "—",
          row.action || "—",
          row.subject || "—",
          row.detail || "—",
        ]) {
          const td = document.createElement("td");
          td.textContent = text;
          tr.append(td);
        }
        return tr;
      }),
    );
  } finally {
    if (btn) btn.disabled = false;
  }
}

// ---------------------------------------------------------------------------
// 中继表单构建（主/第二/编辑器共用同一套字段生成）
// ---------------------------------------------------------------------------

type RelayFormValues = Record<string, unknown> & { kind: RelayKind };

function buildRelayFields(containerSelector: string, prefix: string): void {
  const container = qs<HTMLElement>(containerSelector);
  if (!container) return;
  container.replaceChildren();

  const kindLabel = document.createElement("label");
  kindLabel.textContent = "中继类型";
  const kindSelect = document.createElement("select");
  kindSelect.id = `${prefix}-kind`;
  for (const [value, label] of [["fs", "文件夹 (fs)"], ["s3", "S3 对象存储 (s3)"]] as const) {
    const option = document.createElement("option");
    option.value = value;
    option.textContent = label;
    kindSelect.append(option);
  }
  kindSelect.addEventListener("change", () => updateRelayKindUI(prefix));
  kindLabel.append(kindSelect);
  container.append(kindLabel);

  // fs 字段组
  const fsWrap = document.createElement("div");
  fsWrap.id = `${prefix}-fs-fields`;
  const fsLabel = document.createElement("label");
  fsLabel.textContent = "文件夹路径";
  const fsInput = document.createElement("input");
  fsInput.id = `${prefix}-path`;
  fsInput.type = "text";
  fsInput.placeholder = "/path/to/relay";
  fsInput.autocomplete = "off";
  fsLabel.append(fsInput);
  const pickBtn = document.createElement("button");
  pickBtn.type = "button";
  pickBtn.id = `${prefix}-pick`;
  pickBtn.textContent = "选择文件夹";
  pickBtn.addEventListener("click", () => {
    void guard(async () => {
      const result = await mactool.dialog.open({
        title: "选择同步文件夹",
        canChooseFiles: false,
        canChooseDirectories: true,
      });
      if (!result.cancelled && result.paths[0]) {
        fsInput.value = result.paths[0];
      }
    });
  });
  fsWrap.append(fsLabel, pickBtn);
  container.append(fsWrap);

  // s3 字段组
  const s3Wrap = document.createElement("div");
  s3Wrap.id = `${prefix}-s3-fields`;
  const s3Fields: Array<[string, string, string, string]> = [
    ["endpoint", "Endpoint", "https://s3.example.com", "text"],
    ["region", "Region", "region", "text"],
    ["bucket", "Bucket", "bucket", "text"],
    ["prefix", "Prefix（可空）", "prefix", "text"],
    ["accesskey", "Access Key", "access key", "text"],
    ["secretkey", "Secret Key", "secret key", "password"],
  ];
  for (const [key, labelText, placeholder, type] of s3Fields) {
    const label = document.createElement("label");
    label.textContent = labelText;
    const input = document.createElement("input");
    input.id = `${prefix}-${key}`;
    input.type = type;
    input.placeholder = placeholder;
    input.autocomplete = "off";
    label.append(input);
    s3Wrap.append(label);
  }
  const vhostLabel = document.createElement("label");
  vhostLabel.className = "inline-check";
  const vhostInput = document.createElement("input");
  vhostInput.id = `${prefix}-vhost`;
  vhostInput.type = "checkbox";
  const vhostText = document.createElement("span");
  vhostText.textContent = "虚拟主机寻址（virtual-host-style；阿里云 OSS 等三级域名端点必需）";
  vhostLabel.append(vhostInput, vhostText);
  s3Wrap.append(vhostLabel);
  container.append(s3Wrap);
}

function updateRelayKindUI(prefix: string): void {
  const kind = (qs<HTMLSelectElement>(`#${prefix}-kind`)?.value as RelayKind | undefined) ?? "fs";
  const fsWrap = qs<HTMLElement>(`#${prefix}-fs-fields`);
  const s3Wrap = qs<HTMLElement>(`#${prefix}-s3-fields`);
  if (fsWrap) fsWrap.hidden = kind !== "fs";
  if (s3Wrap) s3Wrap.hidden = kind !== "s3";
}

/** 读取中继表单并立即清空 Secret Key 输入；返回后端中继对象。 */
function captureRelay(prefix: string): RelayFormValues {
  const kind = (qs<HTMLSelectElement>(`#${prefix}-kind`)?.value as RelayKind | undefined) ?? "fs";
  if (kind === "fs") {
    return { kind: "fs", path: (qs<HTMLInputElement>(`#${prefix}-path`)?.value ?? "").trim() };
  }
  const secretInput = qs<HTMLInputElement>(`#${prefix}-secretkey`);
  const secretKey = secretInput?.value ?? "";
  if (secretInput) secretInput.value = "";
  return {
    kind: "s3",
    endpoint: (qs<HTMLInputElement>(`#${prefix}-endpoint`)?.value ?? "").trim(),
    region: (qs<HTMLInputElement>(`#${prefix}-region`)?.value ?? "").trim(),
    bucket: (qs<HTMLInputElement>(`#${prefix}-bucket`)?.value ?? "").trim(),
    prefix: (qs<HTMLInputElement>(`#${prefix}-prefix`)?.value ?? "").trim(),
    access_key: (qs<HTMLInputElement>(`#${prefix}-accesskey`)?.value ?? "").trim(),
    secret_key: secretKey,
    virtual_host_style: qs<HTMLInputElement>(`#${prefix}-vhost`)?.checked === true,
  };
}

function validateRelay(relay: RelayFormValues): string | undefined {
  if (relay.kind === "fs") {
    return asString(relay.path).trim() ? undefined : "请填写中继文件夹路径";
  }
  for (const key of ["endpoint", "region", "bucket", "access_key", "secret_key"] as const) {
    if (!asString(relay[key]).trim()) return `S3 中继缺少必填字段：${key}`;
  }
  return undefined;
}

function fillRelayForm(prefix: string, relay: RelayPublic | undefined): void {
  const kindSelect = qs<HTMLSelectElement>(`#${prefix}-kind`);
  const set = (id: string, value: string) => {
    const input = qs<HTMLInputElement>(`#${prefix}-${id}`);
    if (input) input.value = value;
  };
  if (!kindSelect) return;
  if (!relay) {
    kindSelect.value = "s3";
    set("path", "");
    set("endpoint", "");
    set("region", "");
    set("bucket", "");
    set("prefix", "passvault");
    set("accesskey", "");
    set("secretkey", "");
    const vhost = qs<HTMLInputElement>(`#${prefix}-vhost`);
    if (vhost) vhost.checked = false;
  } else {
    kindSelect.value = relay.kind === "s3" ? "s3" : "fs";
    set("path", relay.path ?? "");
    set("endpoint", relay.endpoint ?? "");
    set("region", relay.region ?? "");
    set("bucket", relay.bucket ?? "");
    set("prefix", relay.prefix ?? "");
    set("accesskey", "");
    set("secretkey", "");
    const vhost = qs<HTMLInputElement>(`#${prefix}-vhost`);
    if (vhost) vhost.checked = relay.virtual_host_style === true;
  }
  updateRelayKindUI(prefix);
}

// ---------------------------------------------------------------------------
// 同步页签
// ---------------------------------------------------------------------------

function renderSyncNotice(status: SyncStatus): void {
  const box = qs<HTMLElement>("#sync-notice");
  if (!box) return;
  const friendly = asString(status.error_friendly) || asString(status.error);
  if (!friendly) {
    box.hidden = true;
    syncNoticeKey = "";
    syncNoticeDismissed = false;
    syncNoticeExpanded = false;
    return;
  }
  const kind = asString(status.error_kind) || "other";
  const raw = asString(status.error);
  const key = `${kind}|${friendly}|${raw}`;
  if (key !== syncNoticeKey) {
    syncNoticeKey = key;
    syncNoticeDismissed = false;
    syncNoticeExpanded = false;
  }
  if (syncNoticeDismissed) {
    box.hidden = true;
    return;
  }
  box.hidden = false;
  box.className = `sync-notice ${kind === "network" ? "network" : "error"}`;
  const textEl = qs<HTMLElement>("#sync-notice-text");
  if (textEl) textEl.textContent = friendly;
  const detailWrap = qs<HTMLElement>("#sync-notice-detail-wrap");
  const detailEl = qs<HTMLElement>("#sync-notice-detail");
  const toggleBtn = qs<HTMLButtonElement>("#btn-sync-notice-toggle");
  const hasDetail = raw.length > 0 && raw !== friendly;
  if (detailWrap) detailWrap.hidden = !hasDetail;
  if (detailEl) {
    detailEl.hidden = !syncNoticeExpanded;
    detailEl.textContent = raw;
  }
  if (toggleBtn) toggleBtn.textContent = syncNoticeExpanded ? "收起详情" : "展开详情";
}

function normalizePeers(raw: unknown): SyncPeer[] {
  if (!Array.isArray(raw)) return [];
  const out: SyncPeer[] = [];
  for (const entry of raw) {
    if (!isRecord(entry) || typeof entry.device_id !== "string") continue;
    out.push({
      device_id: entry.device_id,
      name: asString(entry.name) || undefined,
      fingerprint: asString(entry.fingerprint) || undefined,
      is_self: entry.is_self === true,
      added_at: asNumber(entry.added_at),
    });
  }
  return out;
}

function renderSyncDevices(peers: SyncPeer[]): void {
  const list = qs<HTMLUListElement>("#sync-devices");
  if (!list) return;
  if (peers.length === 0) {
    const li = document.createElement("li");
    li.className = "no-click";
    li.textContent = "暂无设备信息。";
    list.replaceChildren(li);
    return;
  }
  list.replaceChildren(
    ...peers.map((peer) => {
      const li = document.createElement("li");
      li.className = "no-click";
      const title = document.createElement("div");
      title.className = "item-title";
      title.textContent = peer.name || peer.device_id;
      if (peer.is_self) {
        const badge = document.createElement("span");
        badge.className = "self-badge";
        badge.textContent = "本机";
        title.append(badge);
      }
      const subtitle = document.createElement("div");
      subtitle.className = "item-subtitle fingerprint";
      subtitle.textContent = [
        peer.device_id,
        peer.fingerprint ? `指纹 ${peer.fingerprint}` : "",
      ]
        .filter((part) => part.length > 0)
        .join(" · ");
      li.append(title, subtitle);
      if (!peer.is_self) {
        const removeBtn = document.createElement("button");
        removeBtn.type = "button";
        removeBtn.textContent = "撤销设备";
        removeBtn.className = "danger";
        removeBtn.addEventListener("click", () => {
          void guard(async () => {
            if (!(await confirmInline(removeBtn, `确定撤销设备「${peer.name || peer.device_id}」吗？再次点击撤销确认。`))) return;
            await invoke("sync-device-remove", { device_id: peer.device_id });
            setStatus("已撤销设备。");
            await refreshSync();
          });
        });
        li.append(removeBtn);
      }
      return li;
    }),
  );
}

function renderSyncRelays(status: SyncStatus): void {
  const list = qs<HTMLUListElement>("#sync-relays");
  const addBtn = qs<HTMLButtonElement>("#btn-relay-add");
  if (!list) return;
  const relays = Array.isArray(status.relays) ? status.relays : [];
  const lags = Array.isArray(status.relay_lag_objects) ? status.relay_lag_objects : [];
  if (addBtn) addBtn.hidden = relays.length >= 2;
  if (relays.length === 0) {
    const li = document.createElement("li");
    li.className = "no-click";
    li.textContent = `中继类型：${displayValue(status.relay_kind)}`;
    list.replaceChildren(li);
    return;
  }
  list.replaceChildren(
    ...relays.map((relay) => {
      const index = typeof relay.index === "number" ? relay.index : 0;
      const li = document.createElement("li");
      li.className = "no-click";
      const row = document.createElement("div");
      row.className = "relay-row";
      const grow = document.createElement("div");
      grow.className = "grow";
      const title = document.createElement("div");
      title.className = "item-title";
      title.textContent = index === 0 ? "主中继" : "副中继";
      const subtitle = document.createElement("div");
      subtitle.className = "item-subtitle";
      subtitle.textContent = relaySummaryText(relay);
      grow.append(title, subtitle);
      row.append(grow);
      const lag = lags[index];
      if (typeof lag === "number" && lag > 0) {
        const lagEl = document.createElement("span");
        lagEl.className = "lag-badge";
        lagEl.textContent = `滞后 ${lag} 对象`;
        row.append(lagEl);
      }
      const kindEl = document.createElement("span");
      kindEl.className = "fingerprint";
      kindEl.textContent = relay.kind ?? "—";
      row.append(kindEl);
      const editBtn = document.createElement("button");
      editBtn.type = "button";
      editBtn.textContent = "编辑替换";
      editBtn.addEventListener("click", () => openRelayEditor({ type: "edit", index }));
      row.append(editBtn);
      if (index > 0) {
        const removeBtn = document.createElement("button");
        removeBtn.type = "button";
        removeBtn.textContent = "移除副中继";
        removeBtn.className = "danger";
        removeBtn.addEventListener("click", () => {
          void guard(async () => {
            if (!(await confirmInline(removeBtn, "确定移除副中继吗？主中继不受影响。再次点击移除确认。"))) return;
            await invoke("sync-relay-update", { kind: "remove", index });
            setStatus("副中继已移除。");
            await refreshSync();
          });
        });
        row.append(removeBtn);
      }
      li.append(row);
      return li;
    }),
  );
}

function openRelayEditor(mode: Exclude<RelayEditorMode, null>): void {
  relayEditorMode = mode;
  const editor = qs<HTMLElement>("#relay-editor");
  const title = qs<HTMLElement>("#relay-editor-title");
  const hint = qs<HTMLElement>("#relay-editor-hint");
  if (!editor) return;
  editor.hidden = false;
  if (mode.type === "add") {
    if (title) title.textContent = "添加第二中继";
    if (hint) hint.hidden = true;
    fillRelayForm("re", undefined);
  } else {
    if (title) title.textContent = mode.index === 0 ? "编辑替换主中继" : "编辑替换副中继";
    if (hint) hint.hidden = false;
    const relays = lastSyncStatus?.relays ?? [];
    fillRelayForm("re", relays.find((r) => (r.index ?? 0) === mode.index) ?? relays[mode.index]);
  }
}

function closeRelayEditor(): void {
  relayEditorMode = null;
  const editor = qs<HTMLElement>("#relay-editor");
  if (editor) editor.hidden = true;
}

async function refreshSync(): Promise<void> {
  if (!vaultReady) return;
  const raw = await invoke<unknown>("sync-status", {});
  const status: SyncStatus = isRecord(raw) ? (raw as SyncStatus) : {};
  lastSyncStatus = status;
  renderSyncNotice(status);

  const enabled = status.enabled === true;
  const enableForm = qs<HTMLElement>("#sync-enable-form");
  const enabledView = qs<HTMLElement>("#sync-enabled-view");
  if (enableForm) enableForm.hidden = enabled;
  if (enabledView) enabledView.hidden = !enabled;
  if (!enabled) return;

  const relays = Array.isArray(status.relays) ? status.relays : [];
  const lags = Array.isArray(status.relay_lag_objects) ? status.relay_lag_objects : [];
  const lagText = lags.some((n) => typeof n === "number" && n > 0)
    ? lags.map((n, i) => (typeof n === "number" && n > 0 ? `中继${i}：${n}` : undefined))
        .filter((part): part is string => part !== undefined)
        .join("，")
    : "0";
  const overview = qs<HTMLElement>("#sync-overview");
  if (overview) {
    renderKeyValues(overview, [
      ["保险库 ID", displayValue(status.vault_id)],
      ["设备名称", displayValue(status.device_name)],
      ["设备 ID", displayValue(status.device_id)],
      ["中继类型", displayValue(status.relay_kind)],
      ["中继数量", String(relays.length > 0 ? relays.length : 1)],
      ["轮询间隔（秒）", displayValue(status.poll_secs)],
      ["元数据版本", displayValue(status.meta_version)],
      ["待推送操作", displayValue(status.queued_ops)],
      ["最近同步", status.last_sync_at ? formatTimestamp(status.last_sync_at) : "—"],
      ["滞后对象", lagText],
    ]);
  }
  renderSyncRelays(status);

  let peers = normalizePeers(status.peers);
  if (peers.length === 0) {
    try {
      const devicesRaw = await invoke<unknown>("sync-devices", {});
      if (isRecord(devicesRaw)) peers = normalizePeers(devicesRaw.peers);
    } catch {
      peers = [];
    }
  }
  renderSyncDevices(peers);
}

// ---------------------------------------------------------------------------
// 设置页签
// ---------------------------------------------------------------------------

function setInputValueIfNotFocused(selector: string, value: string): void {
  const input = qs<HTMLInputElement>(selector);
  if (input && document.activeElement !== input) input.value = value;
}

function renderSettingsStatus(): void {
  const status = lastStatus;
  if (!status) return;
  const setText = (selector: string, text: string) => {
    const node = qs<HTMLElement>(selector);
    if (node) node.textContent = text;
  };
  setText("#settings-engine", "纯 TypeScript 独立引擎（AES-256-GCM + 钥匙串 DEK）");
  setText("#settings-datadir", status.dataDir || "—");
  setText("#settings-vaultpath", status.vaultPath || "—");
  setText("#settings-vaultid", status.vaultId || "—");
  setText("#settings-itemcount", typeof status.itemCount === "number" ? String(status.itemCount) : "—");
  setText(
    "#settings-headless-state",
    status.settings?.hasHeadlessPassphrase ? "已设置" : "未设置",
  );
  const settings = status.settings;
  if (settings) {
    if (typeof settings.autoLockMinutes === "number") {
      setInputValueIfNotFocused("#pref-autolock", String(settings.autoLockMinutes));
    }
    if (typeof settings.clipboardTtlSeconds === "number") {
      setInputValueIfNotFocused("#pref-clipboard-ttl", String(settings.clipboardTtlSeconds));
    }
    const biometric = qs<HTMLInputElement>("#pref-biometric");
    if (biometric && document.activeElement !== biometric) {
      biometric.checked = settings.requireBiometricOnUnlock === true;
    }
  }
}

// ---------------------------------------------------------------------------
// 解锁 / 锁定 / 初始化 / 入网
// ---------------------------------------------------------------------------

async function unlockVault(): Promise<void> {
  await invoke("unlock", { caller: "com.mactool.ts.passvault/web" });
  generatedPairingCode = undefined;
  await refreshStatus();
  setStatus("保险库已解锁。");
  if (vaultReady && currentItems.length > 0 && !currentDetail) {
    await selectItem(String(currentItems[0].id));
  }
}

async function lockVault(): Promise<void> {
  await invoke("lock", { caller: "com.mactool.ts.passvault/web" });
  applyStatus({ needsSetup: false, locked: true, ...lastStatus });
  clearSensitiveDom();
  setStatus("保险库已锁定。");
}

// ---------------------------------------------------------------------------
// 事件接线
// ---------------------------------------------------------------------------

function wireEvents(): void {
  buildRelayFields("#relay-primary-fields", "rp");
  buildRelayFields("#relay-secondary-fields", "rs");
  buildRelayFields("#relay-editor-fields", "re");
  for (const prefix of ["rp", "rs", "re"]) updateRelayKindUI(prefix);

  for (const button of Array.from(document.querySelectorAll<HTMLButtonElement>("[data-tab]"))) {
    button.addEventListener("click", () => switchTab(button.dataset.tab as TabName));
  }

  qs<HTMLButtonElement>("#btn-close")?.addEventListener("click", () => {
    void guard(() => mactool.close());
  });
  qs<HTMLButtonElement>("#btn-refresh")?.addEventListener("click", () => {
    void guard(async () => {
      await refreshStatus();
      setStatus("已刷新。");
    });
  });
  qs<HTMLButtonElement>("#btn-lock")?.addEventListener("click", () => {
    void guard(() => lockVault());
  });
  qs<HTMLButtonElement>("#btn-unlock")?.addEventListener("click", () => {
    void guard(() => unlockVault());
  });
  qs<HTMLButtonElement>("#btn-locked-unlock")?.addEventListener("click", () => {
    void guard(() => unlockVault());
  });

  // 首次引导
  qs<HTMLButtonElement>("#btn-setup-probe")?.addEventListener("click", () => {
    void guard(() => probeLegacyAll());
  });
  qs<HTMLButtonElement>("#btn-setup-migrate")?.addEventListener("click", (event) => {
    const button = event.currentTarget as HTMLButtonElement;
    void guard(async () => {
      await doMigrateLegacy("setup", button);
    });
  });
  qs<HTMLButtonElement>("#btn-vault-init")?.addEventListener("click", () => {
    void guard(async () => {
      await invoke("vault-init", { caller: "com.mactool.ts.passvault/web" });
      await refreshStatus();
      setStatus("全新纯 TS 密码库已创建并解锁。");
    });
  });
  qs<HTMLButtonElement>("#btn-sync-join")?.addEventListener("click", () => {
    void guard(async () => {
      const codeInput = qs<HTMLTextAreaElement>("#setup-join-code");
      const code = codeInput?.value ?? "";
      if (codeInput) codeInput.value = ""; // 提交瞬间清空，DOM 不留配对码。
      const deviceName = qs<HTMLInputElement>("#setup-join-device")?.value.trim() ?? "";
      const resultBox = qs<HTMLElement>("#setup-join-result");
      try {
        const raw = await invoke<unknown>("sync-join", {
          code: code.trim(),
          device_name: deviceName || undefined,
        });
        if (resultBox) {
          resultBox.hidden = false;
          const joined = isRecord(raw) ? raw : {};
          resultBox.textContent = `已加入同步网格：保险库 ${displayValue(joined.vault_id)}，共 ${displayValue(joined.item_count)} 个条目。`;
        }
        if (codeInput) codeInput.value = "";
        await refreshStatus();
        setStatus("已通过配对码加入同步网格。");
      } catch (error) {
        if (resultBox) {
          resultBox.hidden = false;
          resultBox.textContent = `加入失败：${errorText(error)}（配对码输入已清空，请重新粘贴）。`;
        }
        throw error;
      }
    });
  });

  // 保险库
  qs<HTMLFormElement>("#search-form")?.addEventListener("submit", (event) => {
    event.preventDefault();
    void guard(async () => {
      clearDetail();
      await refreshItems(qs<HTMLInputElement>("#search-input")?.value ?? "");
      setStatus(`已加载 ${currentItems.length} 个条目。`);
    });
  });
  qs<HTMLButtonElement>("#btn-add-toggle")?.addEventListener("click", () => {
    const form = qs<HTMLFormElement>("#add-form");
    if (form) form.hidden = !form.hidden;
  });
  qs<HTMLFormElement>("#add-form")?.addEventListener("submit", (event) => {
    event.preventDefault();
    void guard(async () => {
      const passwordInput = qs<HTMLInputElement>("#add-password");
      const password = passwordInput?.value ?? "";
      if (passwordInput) passwordInput.value = ""; // 先清口令输入，再发请求。
      const created = await invoke<unknown>("item-add", {
        title: qs<HTMLInputElement>("#add-title")?.value.trim() ?? "",
        username: optionalOrNull(qs<HTMLInputElement>("#add-username")?.value ?? ""),
        url: optionalOrNull(qs<HTMLInputElement>("#add-url")?.value ?? ""),
        notes: optionalOrNull(qs<HTMLTextAreaElement>("#add-notes")?.value ?? ""),
        tags: parseTags(qs<HTMLInputElement>("#add-tags")?.value ?? ""),
        fields: password ? [{ name: "password", value: password, sensitive: true }] : [],
      });
      const form = qs<HTMLFormElement>("#add-form");
      form?.reset();
      if (form) form.hidden = true;
      setStatus("已新增条目。");
      await refreshStatus();
      await refreshItems(qs<HTMLInputElement>("#search-input")?.value ?? "");
      const newID = isRecord(created) ? created.id : undefined;
      if (typeof newID === "number" || typeof newID === "string") {
        await selectItem(String(newID));
      }
    });
  });
  qs<HTMLButtonElement>("#btn-edit-toggle")?.addEventListener("click", () => {
    if (!currentDetail) return;
    const setVal = (selector: string, value: string) => {
      const input = qs<HTMLInputElement | HTMLTextAreaElement>(selector);
      if (input) input.value = value;
    };
    setVal("#edit-title", currentDetail.title);
    setVal("#edit-username", currentDetail.username ?? "");
    setVal("#edit-url", currentDetail.url ?? "");
    setVal("#edit-tags", (currentDetail.tags ?? []).join(", "));
    setVal("#edit-notes", currentDetail.notes ?? "");
    const form = qs<HTMLFormElement>("#edit-form");
    if (form) form.hidden = !form.hidden;
  });
  qs<HTMLFormElement>("#edit-form")?.addEventListener("submit", (event) => {
    event.preventDefault();
    void guard(async () => {
      if (!currentDetail) throw new Error("尚未选中条目");
      await invoke("item-update", {
        id_or_title: String(currentDetail.id),
        title: qs<HTMLInputElement>("#edit-title")?.value.trim() ?? "",
        url: optionalOrNull(qs<HTMLInputElement>("#edit-url")?.value ?? ""),
        username: optionalOrNull(qs<HTMLInputElement>("#edit-username")?.value ?? ""),
        notes: optionalOrNull(qs<HTMLTextAreaElement>("#edit-notes")?.value ?? ""),
        tags: parseTags(qs<HTMLInputElement>("#edit-tags")?.value ?? ""),
      });
      const form = qs<HTMLFormElement>("#edit-form");
      if (form) form.hidden = true;
      setStatus("已保存修改。");
      await refreshItems(qs<HTMLInputElement>("#search-input")?.value ?? "");
      await selectItem(String(currentDetail.id));
    });
  });
  qs<HTMLFormElement>("#set-field-form")?.addEventListener("submit", (event) => {
    event.preventDefault();
    void guard(async () => {
      if (!currentDetail) throw new Error("尚未选中条目");
      const valueInput = qs<HTMLInputElement>("#set-field-value");
      const value = valueInput?.value ?? "";
      if (valueInput) valueInput.value = ""; // 提交瞬间清空字段值。
      const name = qs<HTMLInputElement>("#set-field-name")?.value.trim() ?? "";
      if (!name) throw new Error("请填写字段名");
      if (!value) throw new Error("请填写字段值");
      await invoke("item-set-field", {
        id_or_title: String(currentDetail.id),
        name,
        value,
        sensitive: qs<HTMLInputElement>("#set-field-sensitive")?.checked === true,
      });
      setStatus(`已更新字段 ${name}。`);
      await selectItem(String(currentDetail.id));
    });
  });
  qs<HTMLButtonElement>("#btn-remove-item")?.addEventListener("click", (event) => {
    const button = event.currentTarget as HTMLButtonElement;
    void guard(async () => {
      if (!currentDetail) throw new Error("尚未选中条目");
      if (!(await confirmInline(button, `确定删除条目「${currentDetail.title}」吗？再次点击删除确认。`))) return;
      await invoke("item-remove", { id_or_title: String(currentDetail.id) });
      clearDetail();
      await refreshItems(qs<HTMLInputElement>("#search-input")?.value ?? "");
      setStatus("已删除条目。");
    });
  });

  // 审计
  qs<HTMLButtonElement>("#btn-audit-refresh")?.addEventListener("click", () => {
    void guard(() => refreshAudit());
  });

  // 同步：错误条
  qs<HTMLButtonElement>("#btn-sync-notice-hide")?.addEventListener("click", () => {
    syncNoticeDismissed = true;
    const box = qs<HTMLElement>("#sync-notice");
    if (box) box.hidden = true;
  });
  qs<HTMLButtonElement>("#btn-sync-notice-toggle")?.addEventListener("click", () => {
    syncNoticeExpanded = !syncNoticeExpanded;
    if (lastSyncStatus) renderSyncNotice(lastSyncStatus);
  });

  // 同步：启用表单
  qs<HTMLInputElement>("#sync-add-secondary")?.addEventListener("change", (event) => {
    const wrap = qs<HTMLElement>("#sync-secondary-wrap");
    if (wrap) wrap.hidden = !(event.target as HTMLInputElement).checked;
  });
  qs<HTMLFormElement>("#sync-enable-form")?.addEventListener("submit", (event) => {
    event.preventDefault();
    void guard(async () => {
      const deviceName = qs<HTMLInputElement>("#sync-device-name")?.value.trim() ?? "";
      if (!deviceName) throw new Error("请填写设备名称");
      const primary = captureRelay("rp");
      const primaryError = validateRelay(primary);
      if (primaryError) throw new Error(primaryError);
      const relays: RelayFormValues[] = [primary];
      if (qs<HTMLInputElement>("#sync-add-secondary")?.checked === true) {
        const secondary = captureRelay("rs");
        const secondaryError = validateRelay(secondary);
        if (secondaryError) throw new Error(`第二中继：${secondaryError}`);
        relays.push(secondary);
      }
      const pollSecs = Math.max(5, Math.round(Number(qs<HTMLInputElement>("#sync-poll-secs")?.value) || 300));
      await invoke("sync-enable", {
        device_name: deviceName,
        relays,
        poll_secs: pollSecs,
      });
      setStatus("同步已启用。");
      await refreshSync();
    });
  });

  // 同步：中继管理
  qs<HTMLButtonElement>("#btn-relay-add")?.addEventListener("click", () => {
    openRelayEditor({ type: "add" });
  });
  qs<HTMLButtonElement>("#btn-relay-editor-cancel")?.addEventListener("click", () => {
    closeRelayEditor();
    // 取消编辑时一并清掉可能已填的 Secret Key。
    const secret = qs<HTMLInputElement>("#re-secretkey");
    if (secret) secret.value = "";
  });
  qs<HTMLButtonElement>("#btn-relay-editor-save")?.addEventListener("click", () => {
    void guard(async () => {
      if (!relayEditorMode) throw new Error("尚未打开中继编辑器");
      const relay = captureRelay("re");
      const relayError = validateRelay(relay);
      if (relayError) throw new Error(relayError);
      if (relayEditorMode.type === "add") {
        await invoke("sync-relay-update", { kind: "add", relay });
        setStatus("第二中继已添加并完成回填。");
      } else {
        await invoke("sync-relay-update", {
          kind: "replace",
          index: relayEditorMode.index,
          relay,
        });
        setStatus("中继已替换。");
      }
      closeRelayEditor();
      await refreshSync();
    });
  });

  // 同步：配对码
  qs<HTMLButtonElement>("#btn-pairing-generate")?.addEventListener("click", () => {
    void guard(async () => {
      const raw = await invoke<unknown>("sync-code", {});
      const code = isRecord(raw) ? asString(raw.code) : "";
      if (!code) throw new Error("生成配对码失败：后端未返回配对码");
      generatedPairingCode = code;
      const text = qs<HTMLTextAreaElement>("#pairing-code-text");
      if (text) text.value = code;
      qs<HTMLElement>("#pairing-code-box")?.removeAttribute("hidden");
      qs<HTMLElement>("#pairing-generate-row")?.toggleAttribute("hidden", true);
      setStatus("配对码已生成。请通过安全渠道发给新设备，并妥善保管（等同密码）。");
    });
  });
  qs<HTMLButtonElement>("#btn-pairing-copy")?.addEventListener("click", () => {
    void guard(async () => {
      const code = generatedPairingCode;
      if (!code) throw new Error("配对码已隐藏，请重新生成");
      if (navigator.clipboard?.writeText) {
        await navigator.clipboard.writeText(code);
      } else {
        const text = qs<HTMLTextAreaElement>("#pairing-code-text");
        text?.select();
        document.execCommand("copy");
      }
      setStatus("配对码已复制到剪贴板，请尽快通过安全渠道发送给新设备。");
    });
  });
  qs<HTMLButtonElement>("#btn-pairing-hide")?.addEventListener("click", () => {
    generatedPairingCode = undefined;
    const text = qs<HTMLTextAreaElement>("#pairing-code-text");
    if (text) text.value = "";
    qs<HTMLElement>("#pairing-code-box")?.toggleAttribute("hidden", true);
    qs<HTMLElement>("#pairing-generate-row")?.removeAttribute("hidden");
  });

  // 同步：通用操作
  qs<HTMLButtonElement>("#btn-sync-refresh")?.addEventListener("click", () => {
    void guard(() => refreshSync());
  });
  qs<HTMLButtonElement>("#btn-sync-now")?.addEventListener("click", () => {
    void guard(async () => {
      const raw = await invoke<unknown>("sync-now", {});
      const summary = isRecord(raw)
        ? `同步完成：拉取 ${displayValue(raw.pulled_ops)}，推送 ${displayValue(raw.pushed_ops)}，应用 ${displayValue(raw.applied)}，冲突重命名 ${displayValue(raw.renamed_conflicts)}`
        : "同步完成。";
      setStatus(summary);
      await refreshSync();
    });
  });
  qs<HTMLButtonElement>("#btn-sync-disable")?.addEventListener("click", (event) => {
    const button = event.currentTarget as HTMLButtonElement;
    void guard(async () => {
      if (!(await confirmInline(button, "确定停用同步吗？本地数据不受影响，远端对象保留。再次点击停用确认。"))) return;
      await invoke("sync-disable", {});
      generatedPairingCode = undefined;
      setStatus("同步已停用。");
      await refreshSync();
    });
  });

  // 设置：安全偏好
  qs<HTMLFormElement>("#prefs-form")?.addEventListener("submit", (event) => {
    event.preventDefault();
    void guard(async () => {
      const headlessInput = qs<HTMLInputElement>("#pref-headless");
      const headlessValue = headlessInput?.value ?? "";
      if (headlessInput) headlessInput.value = ""; // 提交瞬间清空口令输入。
      const clearHeadless = qs<HTMLInputElement>("#pref-headless-clear")?.checked === true;
      const patch: Record<string, unknown> = {
        autoLockMinutes: Math.max(0, Math.round(Number(qs<HTMLInputElement>("#pref-autolock")?.value) || 0)),
        clipboardTtlSeconds: Math.min(
          300,
          Math.max(1, Math.round(Number(qs<HTMLInputElement>("#pref-clipboard-ttl")?.value) || 30)),
        ),
        requireBiometricOnUnlock: qs<HTMLInputElement>("#pref-biometric")?.checked === true,
      };
      if (clearHeadless) {
        patch.headlessPassphrase = null;
        const clearBox = qs<HTMLInputElement>("#pref-headless-clear");
        if (clearBox) clearBox.checked = false;
      } else if (headlessValue.length > 0) {
        patch.headlessPassphrase = headlessValue;
      }
      await invoke("vault-settings", patch);
      setStatus("安全偏好已保存。");
      await refreshStatus();
    });
  });

  // 设置：旧版迁移
  qs<HTMLButtonElement>("#btn-settings-probe")?.addEventListener("click", () => {
    void guard(() => probeLegacyAll());
  });
  qs<HTMLButtonElement>("#btn-settings-migrate")?.addEventListener("click", (event) => {
    const button = event.currentTarget as HTMLButtonElement;
    void guard(async () => {
      await doMigrateLegacy("settings", button);
    });
  });

  // 设置：加密备份导出 / 导入
  qs<HTMLButtonElement>("#btn-backup-export")?.addEventListener("click", () => {
    void guard(async () => {
      const passInput = qs<HTMLInputElement>("#backup-export-pass");
      const passphrase = passInput?.value ?? "";
      if (passInput) passInput.value = ""; // 提交瞬间清空备份口令。
      if (!passphrase) throw new Error("请填写备份加密口令");
      const resultBox = qs<HTMLElement>("#backup-result");
      const dialog = await mactool.dialog.save({
        title: "导出加密备份",
        defaultName: "passvault-backup.json",
      });
      if (dialog.cancelled || !dialog.path) {
        setStatus("已取消导出（备份口令已清空，请重新输入）。");
        return;
      }
      const raw = await invoke<unknown>("vault-export", {
        passphrase,
        filePath: dialog.path,
      });
      if (resultBox) {
        resultBox.hidden = false;
        const info = isRecord(raw) ? raw : {};
        resultBox.textContent = `导出完成：${displayValue(info.path)}，共 ${displayValue(info.itemCount)} 个条目。`;
      }
      setStatus("加密备份导出完成。");
    });
  });
  qs<HTMLButtonElement>("#btn-backup-import-pick")?.addEventListener("click", () => {
    void guard(async () => {
      const dialog = await mactool.dialog.open({
        title: "选择备份文件",
        canChooseFiles: true,
        canChooseDirectories: false,
      });
      if (dialog.cancelled || !dialog.paths[0]) return;
      backupImportPath = dialog.paths[0];
      const display = qs<HTMLInputElement>("#backup-import-path-display");
      if (display) display.value = backupImportPath;
    });
  });
  qs<HTMLButtonElement>("#btn-backup-import")?.addEventListener("click", () => {
    void guard(async () => {
      const passInput = qs<HTMLInputElement>("#backup-import-pass");
      const passphrase = passInput?.value ?? "";
      if (passInput) passInput.value = ""; // 提交瞬间清空备份口令。
      if (!passphrase) throw new Error("请填写备份解密口令");
      if (!backupImportPath) throw new Error("请先选择备份文件");
      const conflictPolicy =
        qs<HTMLSelectElement>("#backup-import-policy")?.value === "overwrite" ? "overwrite" : "skip";
      const resultBox = qs<HTMLElement>("#backup-result");
      const raw = await invoke<unknown>("vault-import", {
        passphrase,
        filePath: backupImportPath,
        conflictPolicy,
      });
      if (resultBox) {
        resultBox.hidden = false;
        const info = isRecord(raw) ? raw : {};
        resultBox.textContent = `导入完成：新增 ${displayValue(info.imported)}，更新 ${displayValue(info.updated)}，跳过 ${displayValue(info.skipped)}。`;
      }
      setStatus("加密备份导入完成。");
      await refreshItems(qs<HTMLInputElement>("#search-input")?.value ?? "");
    });
  });
}

// ---------------------------------------------------------------------------
// 启动
// ---------------------------------------------------------------------------

async function main(): Promise<void> {
  const app = qs<HTMLDivElement>("#app");
  wireEvents();
  switchTab("vault");

  if (!isMacToolHosted()) {
    if (app) app.dataset.hostStatus = "browser";
    setVaultBadge("unknown");
    // 浏览器降级：直接展示工作区与静态示例，桥接调用均会明确报错。
    const setupView = qs<HTMLElement>("#setup-view");
    const lockedView = qs<HTMLElement>("#locked-view");
    const workspace = qs<HTMLElement>("#workspace");
    if (setupView) setupView.hidden = true;
    if (lockedView) lockedView.hidden = true;
    if (workspace) workspace.hidden = false;
    vaultReady = true;
    setStatus(
      "浏览器降级模式：未检测到 window.mactool，以下为静态示例条目。" +
        "请在 MacTool 密码库面板中打开以获得完整功能。",
    );
    currentItems = [...FALLBACK_ITEMS];
    renderItems(currentItems);
    return;
  }

  if (app) app.dataset.hostStatus = "mactool";
  const offReady = on("vault:ready", (payload) => {
    if (isRecord(payload) && isRecord(payload.status)) {
      applyStatus(payload.status);
    }
    const tab = requestedTabFromPayload(payload);
    if (vaultReady && tab) {
      switchTab(tab);
    }
  });
  const offTab = on("vault:tab", (payload) => {
    if (isRecord(payload) && isRecord(payload.status)) {
      applyStatus(payload.status);
    }
    const tab = requestedTabFromPayload(payload);
    if (vaultReady && tab) {
      switchTab(tab);
    }
  });
  window.addEventListener(
    "pagehide",
    () => {
      offReady();
      offTab();
      if (pendingTimer !== undefined) window.clearInterval(pendingTimer);
    },
    { once: true },
  );

  pendingTimer = window.setInterval(() => {
    void refreshPending().catch(() => undefined);
  }, 5_000);

  try {
    const status = await refreshStatus({ probeIfSetup: true });
    if (vaultReady && status?.requestedTab === "settings") {
      switchTab("settings");
    }
    if (vaultReady) {
      await refreshPending();
      if (currentItems.length > 0 && !currentDetail) {
        await selectItem(String(currentItems[0].id));
      }
      setStatus("已连接纯 TS 独立密码库。");
    } else if (status?.needsSetup) {
      setStatus("密码库尚未初始化，请选择迁移、新建或配对码加入。");
    } else if (status?.locked) {
      setStatus("密码库已锁定，请通过 Touch ID 解锁。");
    }
  } catch (error) {
    setVaultBadge("unknown");
    setStatus(`获取保险库状态失败：${errorText(error)}`, "error");
  }
}

void main();
