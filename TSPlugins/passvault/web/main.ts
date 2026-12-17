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
let viewSeq = 0; // 视图代次：锁定/失效时递增，过期异步响应不再回写界面
let selectSeq = 0; // 条目选择代次：防止慢返回的旧详情覆盖新选择
let pendingTabRequest: TabName | undefined; // 未解锁时收到的页签请求，解锁后重放
const prefsTouched = new Set<string>(); // 用户已编辑的安全偏好字段，状态刷新不覆盖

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
    node.setAttribute("aria-live", tone === "error" ? "assertive" : "polite");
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

/** 当前视图代次仍有效且保险库处于已解锁状态（异步响应回写前的复检）。 */
function isCurrentView(seq: number): boolean {
  return seq === viewSeq && vaultReady;
}

/** 成功后的刷新失败不推翻已生效的操作结果（吞错，状态行保留成功提示）。 */
async function quiet(action: () => Promise<unknown>): Promise<void> {
  try {
    await action();
  } catch {
    // 刷新失败仅意味着界面暂旧，用户点「刷新」即可恢复。
  }
}

const busyPromises = new WeakMap<HTMLButtonElement, Promise<unknown>>();

/** 执行期间禁用按钮防重复提交；重复触发直接复用在飞的那次结果。 */
async function withBusy<T>(
  button: HTMLButtonElement | null | undefined,
  action: () => Promise<T>,
): Promise<T> {
  if (!button) return action();
  const existing = busyPromises.get(button);
  if (existing) return existing as Promise<T>;
  button.disabled = true;
  const promise = (async (): Promise<T> => {
    try {
      return await action();
    } finally {
      button.disabled = false;
      busyPromises.delete(button);
    }
  })();
  busyPromises.set(button, promise);
  return promise;
}

/** 两段确认 + 执行期禁用：确认后到动作完成前按钮不可再点，杜绝并发重复执行。 */
async function confirmAction(
  button: HTMLButtonElement,
  message: string,
  confirmLabel: string,
  action: () => Promise<unknown>,
): Promise<boolean> {
  if (!(await confirmInline(button, message, confirmLabel))) return false;
  button.disabled = true;
  try {
    await action();
  } finally {
    button.disabled = false;
  }
  return true;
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
    badge.textContent = "尚未创建保险库";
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

/** 顶部同步状态文案（旧版 headerBar 同款，peerCount 不含本机）；仅同步页刷新后更新。 */
function setSyncStateCaption(enabled: boolean, peerCount: number): void {
  const node = qs<HTMLElement>("#sync-state");
  if (!node) return;
  node.hidden = !enabled || !vaultReady;
  node.textContent = peerCount > 0 ? `同步已启用 · ${peerCount} 台设备` : "同步已启用";
}

/** 锁定/未初始化时清掉 DOM 中的列表、详情与一切敏感输入缓存。 */
function clearSensitiveDom(): void {
  selectSeq += 1; // 在飞的条目详情请求回来也不得回写详情
  selectedID = undefined;
  currentDetail = undefined;
  currentItems = [];
  generatedPairingCode = undefined;
  backupImportPath = undefined;
  lastSyncStatus = undefined;
  closeRelayEditor();
  const list = qs<HTMLUListElement>("#items");
  if (list) list.replaceChildren();
  const detailEmpty = qs<HTMLElement>("#detail-empty");
  const detailView = qs<HTMLElement>("#detail-view");
  if (detailEmpty) detailEmpty.hidden = false;
  if (detailView) detailView.hidden = true;
  resetItemForms();
  // 详情已渲染的标题/元数据/备注/字段、审计行、同步概览与设备列表不得在锁定后残留于隐藏 DOM。
  const detailTitle = qs<HTMLElement>("#detail-title");
  if (detailTitle) detailTitle.textContent = "";
  qs<HTMLElement>("#detail-subtitle")?.replaceChildren();
  qs<HTMLElement>("#detail-tags")?.replaceChildren();
  qs<HTMLElement>("#detail-avatar")?.replaceChildren();
  detailTab = "notes";
  applyDetailTab(0);
  setSyncStateCaption(false, 0);
  qs<HTMLElement>("#detail-meta")?.replaceChildren();
  const notesEl = qs<HTMLElement>("#detail-notes");
  if (notesEl) notesEl.textContent = "";
  qs<HTMLElement>("#detail-fields")?.replaceChildren();
  qs<HTMLTableSectionElement>("#audit-rows")?.replaceChildren();
  const auditMeta = qs<HTMLElement>("#audit-meta");
  if (auditMeta) auditMeta.textContent = "";
  qs<HTMLElement>("#sync-overview")?.replaceChildren();
  qs<HTMLUListElement>("#sync-relays")?.replaceChildren();
  qs<HTMLUListElement>("#sync-devices")?.replaceChildren();
  qs<HTMLElement>("#sync-notice")?.toggleAttribute("hidden", true);
  const noticeText = qs<HTMLElement>("#sync-notice-text");
  if (noticeText) noticeText.textContent = "";
  // 设置页状态文本回退占位（解锁后由 renderSettingsStatus 重新填充）。
  for (const selector of ["#settings-vaultid", "#settings-itemcount", "#settings-headless-state"]) {
    const node = qs<HTMLElement>(selector);
    if (node) node.textContent = "—";
  }
  const pairingText = qs<HTMLTextAreaElement>("#pairing-code-text");
  if (pairingText) pairingText.value = "";
  qs<HTMLElement>("#pairing-code-box")?.toggleAttribute("hidden", true);
  qs<HTMLElement>("#pairing-generate-row")?.removeAttribute("hidden");
  // 工作区内全部输入（含中继凭据 rp/rs/re-*、备份路径显示、搜索词、偏好口令）一律清零。
  for (const input of Array.from(
    document.querySelectorAll<HTMLInputElement | HTMLTextAreaElement | HTMLSelectElement>(
      "#workspace input, #workspace textarea, #workspace select",
    ),
  )) {
    if (input instanceof HTMLSelectElement) {
      input.selectedIndex = 0;
    } else if (
      input instanceof HTMLInputElement &&
      (input.type === "checkbox" || input.type === "radio")
    ) {
      input.checked = false;
    } else {
      input.value = "";
    }
  }
  for (const selector of ["#setup-migrate-result", "#settings-migrate-result", "#setup-join-result", "#backup-result"]) {
    const box = qs<HTMLElement>(selector);
    if (box) {
      box.hidden = true;
      box.textContent = "";
    }
  }
  const banner = qs<HTMLElement>("#pending-banner");
  if (banner) banner.hidden = true;
  qs<HTMLUListElement>("#pending-list")?.replaceChildren();
}

function applyStatus(raw: unknown): VaultStatus | undefined {
  const status: VaultStatus = isRecord(raw) ? (raw as VaultStatus) : {};
  lastStatus = status;
  const setupView = qs<HTMLElement>("#setup-view");
  const lockedView = qs<HTMLElement>("#locked-view");
  const workspace = qs<HTMLElement>("#workspace");
  const needsSetup = status.needsSetup === true;
  // 失败关闭：空对象/畸形状态绝不当作已解锁（原生默认 false 会误判为 unlocked）。
  const known = typeof status.needsSetup === "boolean" || typeof status.locked === "boolean";
  const locked = !needsSetup && (status.locked !== false || !known);
  vaultReady = !needsSetup && !locked;

  if (setupView) setupView.hidden = !needsSetup;
  if (lockedView) lockedView.hidden = !locked;
  if (workspace) workspace.hidden = !vaultReady;

  const lockBtn = qs<HTMLButtonElement>("#btn-lock");
  const unlockBtn = qs<HTMLButtonElement>("#btn-unlock");
  if (lockBtn) lockBtn.hidden = !vaultReady;
  if (unlockBtn) unlockBtn.hidden = !locked;

  // 页签栏与新增入口只在已解锁工作区可用；状态徽标只在未初始化时单独展示，
  // 已解锁/已锁定由右侧锁定胶囊按钮本身表达（与旧版 headerBar 一致）。
  const tabsNav = qs<HTMLElement>("#tabs-nav");
  if (tabsNav) tabsNav.hidden = !vaultReady;
  const stateBadge = qs<HTMLSpanElement>("#vault-state");
  if (stateBadge) stateBadge.hidden = vaultReady || locked;
  const addToggleBtn = qs<HTMLButtonElement>("#btn-add-toggle");
  if (addToggleBtn) addToggleBtn.disabled = !vaultReady;
  if (!vaultReady) setSyncStateCaption(false, 0);

  if (needsSetup) setVaultBadge("setup");
  else if (locked) setVaultBadge("locked");
  else setVaultBadge("unlocked");

  if (!vaultReady) {
    viewSeq += 1; // 代次失效：在飞的列表/同步/审计响应回来后不再回写
    clearSensitiveDom();
  }
  return status;
}

async function refreshStatus(options: { probeIfSetup?: boolean } = {}): Promise<VaultStatus | undefined> {
  let raw: unknown;
  try {
    raw = await invoke<unknown>("status", {});
  } catch (error) {
    // 状态获取失败按失败关闭处理：切到锁定视图而不是保留过期的已解锁界面。
    applyStatus({ needsSetup: false, locked: true });
    throw error;
  }
  const status = applyStatus(raw);
  if (status?.needsSetup && options.probeIfSetup) {
    void probeLegacyAll();
  }
  if (vaultReady) {
    renderSettingsStatus();
    // 未解锁时收到的页签请求现在重放（解锁后落到正确页签）。
    if (pendingTabRequest) {
      const requested = pendingTabRequest;
      pendingTabRequest = undefined;
      switchTab(requested);
    }
    let firstError: unknown;
    try {
      if (activeTab === "vault") {
        await refreshItems(qs<HTMLInputElement>("#search-input")?.value ?? "");
      } else if (activeTab === "audit") {
        await refreshAudit();
      } else if (activeTab === "sync") {
        await refreshSync();
      }
    } catch (error) {
      firstError = error; // 单页签失败不连坐其余刷新，只提示一次
    }
    try {
      await refreshPending();
    } catch (error) {
      firstError ??= error;
    }
    if (firstError !== undefined) {
      setStatus(`部分数据刷新失败：${errorText(firstError)}`, "error");
    }
  }
  return status;
}

// ---------------------------------------------------------------------------
// 页签
// ---------------------------------------------------------------------------

const VALID_TABS: readonly TabName[] = ["vault", "audit", "sync", "settings"];

function isValidTab(value: unknown): value is TabName {
  return typeof value === "string" && (VALID_TABS as readonly string[]).includes(value);
}

function switchTab(tab: TabName): void {
  if (!isValidTab(tab)) return; // 未知页签值直接忽略，避免全部面板被隐藏
  activeTab = tab;
  for (const button of Array.from(document.querySelectorAll<HTMLButtonElement>("[data-tab]"))) {
    const isActive = button.dataset.tab === tab;
    button.classList.toggle("active", isActive);
    button.setAttribute("aria-selected", String(isActive));
    button.tabIndex = isActive ? 0 : -1;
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
  if (isValidTab(payload.tab)) return payload.tab;
  if (isRecord(payload.status) && isValidTab(payload.status.requestedTab)) {
    return payload.status.requestedTab;
  }
  return undefined;
}

// ---------------------------------------------------------------------------
// 旧版探测与一键迁移（页面与结果绝不显示口令/密钥）
// ---------------------------------------------------------------------------

/** 中继类型友好标签：概览与空态使用（与设计稿一致，不显示原始码）。 */
function relayKindLabel(kind: unknown): string {
  const k = asString(kind).toLowerCase();
  if (k === "s3") return "S3 对象存储";
  if (k === "fs") return "文件夹 (fs)";
  return displayValue(kind);
}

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
  // 从未探测过时先补一次探测，避免前置拦截被空状态绕过。
  if (!lastLegacyProbe) {
    await probeLegacyAll();
  }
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
  let raw: unknown;
  try {
    raw = await invoke<unknown>("migrate-legacy", {
      includeSyncRelays: includeSync,
      includeSecrets: true,
      conflictPolicy: conflict,
    });
  } catch (error) {
    if (resultBox) {
      resultBox.hidden = false;
      resultBox.textContent = `迁移失败：${errorText(error)}`;
    }
    throw error;
  } finally {
    button.disabled = false;
  }
  // 迁移本身已成功：后续刷新失败不得把结果改写成「迁移失败」诱导重复迁移。
  if (resultBox) renderMigrateResult(resultBox, raw);
  setStatus("旧版数据迁移完成。");
  try {
    await refreshStatus({ probeIfSetup: false });
    await probeLegacyAll();
  } catch {
    setStatus("迁移完成，但界面刷新失败，请点击顶部「刷新」。", "error");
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

// 条目头像色板与旧版原生一致（系统色按标题 Unicode 标量和取色，标题首字为字母）。
const AVATAR_COLORS = [
  "rgb(0, 122, 255)",
  "rgb(175, 82, 222)",
  "rgb(255, 45, 85)",
  "rgb(255, 149, 0)",
  "rgb(48, 176, 199)",
  "rgb(52, 199, 89)",
  "rgb(88, 86, 214)",
  "rgb(162, 132, 94)",
];

function avatarElement(title: string, large = false): HTMLSpanElement {
  let seed = 0;
  for (const ch of title) seed += ch.codePointAt(0) ?? 0;
  const avatar = document.createElement("span");
  avatar.className = large ? "avatar avatar-lg" : "avatar";
  avatar.setAttribute("aria-hidden", "true");
  avatar.style.backgroundColor = AVATAR_COLORS[seed % AVATAR_COLORS.length];
  avatar.textContent = ([...title][0] ?? "?").toUpperCase();
  return avatar;
}

const KEY_ICON_SVG =
  '<svg viewBox="0 0 24 24" aria-hidden="true"><circle cx="7.5" cy="15.5" r="4.5"/><path d="M11 12 21 2"/><path d="M16 7l3 3"/></svg>';

function renderItems(items: ItemMeta[]): void {
  const list = qs<HTMLUListElement>("#items");
  if (!list) return;
  const count = qs<HTMLElement>("#items-count");
  if (count) {
    count.hidden = items.length === 0;
    count.textContent = items.length > 0 ? `共 ${items.length} 个条目` : "";
  }
  if (items.length === 0) {
    const li = document.createElement("li");
    li.className = "no-click";
    li.textContent = vaultReady ? "没有匹配的条目。" : "（保险库未解锁或尚未初始化）";
    list.replaceChildren(li);
    return;
  }
  list.replaceChildren(
    ...items.map((item) => {
      const li = document.createElement("li");
      li.dataset.id = String(item.id);
      if (String(item.id) === selectedID) li.className = "selected";
      li.append(avatarElement(item.title));
      const body = document.createElement("div");
      body.className = "item-body";
      const title = document.createElement("div");
      title.className = "item-title";
      title.textContent = item.title;
      body.append(title);
      const subtitle = document.createElement("div");
      subtitle.className = "item-subtitle";
      subtitle.textContent = item.username || item.url || "—";
      body.append(subtitle);
      if (item.tags && item.tags.length > 0) {
        const tags = document.createElement("div");
        tags.className = "item-tags";
        for (const tag of item.tags.slice(0, 3)) {
          const span = document.createElement("span");
          span.className = "tag";
          span.textContent = tag;
          tags.append(span);
        }
        body.append(tags);
      }
      li.append(body);
      li.tabIndex = 0;
      li.setAttribute("role", "button");
      if (String(item.id) === selectedID) li.setAttribute("aria-current", "true");
      li.addEventListener("click", () => {
        void guard(() => selectItem(String(item.id)));
      });
      li.addEventListener("keydown", (event) => {
        if (event.key === "Enter" || event.key === " ") {
          event.preventDefault();
          void guard(() => selectItem(String(item.id)));
        }
      });
      return li;
    }),
  );
}

// 条目详情页签（备注/字段，与旧版 detailTab 同构）：切换条目时回到备注页。
let detailTab: "notes" | "fields" = "notes";

function applyDetailTab(fieldCount?: number): void {
  const isNotes = detailTab === "notes";
  const notesSection = qs<HTMLElement>("#detail-notes-section");
  const fieldsSection = qs<HTMLElement>("#detail-fields-section");
  if (notesSection) notesSection.hidden = !isNotes;
  if (fieldsSection) fieldsSection.hidden = isNotes;
  const notesBtn = qs<HTMLButtonElement>("#detail-tab-notes");
  const fieldsBtn = qs<HTMLButtonElement>("#detail-tab-fields");
  notesBtn?.classList.toggle("active", isNotes);
  notesBtn?.setAttribute("aria-selected", String(isNotes));
  fieldsBtn?.classList.toggle("active", !isNotes);
  fieldsBtn?.setAttribute("aria-selected", String(!isNotes));
  const editNotesBtn = qs<HTMLButtonElement>("#btn-edit-notes");
  if (editNotesBtn) editNotesBtn.hidden = !isNotes;
  const addFieldBtn = qs<HTMLButtonElement>("#btn-add-field");
  if (addFieldBtn) addFieldBtn.hidden = isNotes;
  const badge = qs<HTMLElement>("#detail-fields-count");
  if (badge) {
    const n = fieldCount ?? currentDetail?.fields?.length ?? 0;
    badge.hidden = n === 0;
    badge.textContent = String(n);
  }
}

function renderDetail(detail: ItemDetail): void {
  currentDetail = detail;
  const empty = qs<HTMLElement>("#detail-empty");
  const view = qs<HTMLElement>("#detail-view");
  if (empty) empty.hidden = true;
  if (view) view.hidden = false;
  const titleEl = qs<HTMLHeadingElement>("#detail-title");
  if (titleEl) titleEl.textContent = detail.title;

  const avatarBox = qs<HTMLElement>("#detail-avatar");
  if (avatarBox) avatarBox.replaceChildren(avatarElement(detail.title, true));
  const subtitleEl = qs<HTMLElement>("#detail-subtitle");
  if (subtitleEl) {
    subtitleEl.textContent = [detail.username ?? "", detail.url ?? ""]
      .filter((part) => part.length > 0)
      .join(" · ");
  }
  const tagsEl = qs<HTMLElement>("#detail-tags");
  if (tagsEl) {
    tagsEl.replaceChildren(
      ...(detail.tags ?? []).map((tag) => {
        const span = document.createElement("span");
        span.className = "tag";
        span.textContent = tag;
        return span;
      }),
    );
  }

  const meta = qs<HTMLElement>("#detail-meta");
  if (meta) {
    renderKeyValues(meta, [["ID", String(detail.id)]]);
  }

  const notesEl = qs<HTMLDivElement>("#detail-notes");
  const hasNotes = (detail.notes ?? "").trim().length > 0;
  if (notesEl) {
    notesEl.textContent = detail.notes ?? "";
    notesEl.hidden = !hasNotes;
  }
  const notesEmpty = qs<HTMLElement>("#detail-notes-empty");
  if (notesEmpty) notesEmpty.hidden = hasNotes;

  const fieldsEl = qs<HTMLUListElement>("#detail-fields");
  if (!fieldsEl) return;
  const fields = Array.isArray(detail.fields) ? detail.fields : [];
  detailTab = "notes";
  applyDetailTab(fields.length);
  if (fields.length === 0) {
    const li = document.createElement("li");
    li.className = "empty-fields";
    li.textContent = "尚未设置字段";
    fieldsEl.replaceChildren(li);
    return;
  }
  fieldsEl.replaceChildren(
    ...fields.map((field) => {
      const li = document.createElement("li");
      const keyIcon = document.createElement("span");
      keyIcon.className = "field-icon";
      keyIcon.setAttribute("aria-hidden", "true");
      keyIcon.innerHTML = KEY_ICON_SVG;
      li.append(keyIcon);
      const name = document.createElement("span");
      name.className = "field-name";
      name.textContent = field.name;
      li.append(name);
      if (field.sensitive === true) {
        const badge = document.createElement("span");
        badge.className = "sensitive-badge";
        badge.textContent = "敏感";
        li.append(badge);
      }
      const actions = document.createElement("span");
      actions.className = "field-actions";
      const setBtn = document.createElement("button");
      setBtn.type = "button";
      setBtn.className = "small";
      setBtn.textContent = "设值";
      setBtn.addEventListener("click", () => {
        const nameInput = qs<HTMLInputElement>("#set-field-name");
        if (nameInput) {
          nameInput.value = field.name;
          nameInput.readOnly = true; // 已有字段名只读，防改名写错
        }
        qs<HTMLInputElement>("#set-field-value")?.focus();
      });
      actions.append(setBtn);
      const copyBtn = document.createElement("button");
      copyBtn.type = "button";
      copyBtn.className = "primary small";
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
          if (delivered === false) {
            setStatus(`未投放：${reason || "已拒绝审批"}`, "error");
          } else if (delivered === true) {
            setStatus(`已复制字段 ${field.name} 到剪贴板，将按设置自动清除。`);
          } else {
            throw new Error("投放回执异常，未能确认是否已复制，请到目标处核对后再试");
          }
        });
      });
      actions.append(copyBtn);
      const removeBtn = document.createElement("button");
      removeBtn.type = "button";
      removeBtn.textContent = "删除";
      removeBtn.className = "danger small";
      removeBtn.setAttribute("aria-label", `删除字段 ${field.name}`);
      removeBtn.title = "删除字段（需二次确认）";
      removeBtn.addEventListener("click", () => {
        void guard(async () => {
          const detailID = String(detail.id);
          const removed = await confirmAction(
            removeBtn,
            `确定删除字段「${field.name}」吗？再次点击删除确认。`,
            "再次点击删除确认",
            async () => {
              await invoke("item-remove-field", {
                id_or_title: detailID,
                name: field.name,
              });
            },
          );
          if (!removed) return;
          setStatus(`已删除字段 ${field.name}。`);
          await quiet(() => selectItem(detailID));
        });
      });
      actions.append(removeBtn);
      li.append(actions);
      return li;
    }),
  );
}

/** 切条目/清详情时隐藏并重置编辑与设字段表单，杜绝跨条目残留值误提交。 */
function resetItemForms(): void {
  const edit = qs<HTMLFormElement>("#edit-form");
  if (edit) {
    edit.hidden = true;
    edit.reset();
  }
  qs<HTMLFormElement>("#set-field-form")?.reset();
  const fieldNameInput = qs<HTMLInputElement>("#set-field-name");
  if (fieldNameInput) fieldNameInput.readOnly = false;
}

function clearDetail(): void {
  selectSeq += 1; // 在飞的详情响应不再回写
  currentDetail = undefined;
  selectedID = undefined;
  resetItemForms();
  const empty = qs<HTMLElement>("#detail-empty");
  const view = qs<HTMLElement>("#detail-view");
  if (empty) empty.hidden = false;
  if (view) view.hidden = true;
}

async function selectItem(id: string): Promise<void> {
  const seq = ++selectSeq;
  const vseq = viewSeq;
  selectedID = id;
  resetItemForms();
  renderItems(currentItems);
  let raw: unknown;
  try {
    raw = await invoke<unknown>("item-get", { id_or_title: id });
  } catch (error) {
    if (seq === selectSeq) clearDetail();
    throw error;
  }
  // 慢返回的旧选择/锁定后到达的响应一律丢弃，避免详情与高亮错位。
  if (seq !== selectSeq || !isCurrentView(vseq)) return;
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
  const seq = viewSeq;
  const raw = query.trim()
    ? await invoke<unknown>("search", { query: query.trim() })
    : await invoke<unknown>("item-list", { query: "" });
  if (!isCurrentView(seq)) return; // 锁定后到达的响应不得回写
  currentItems = normalizeItems(raw);
  renderItems(currentItems);
  // 无查询全量刷新后若当前详情条目已不存在（被同步删改），详情一并失效。
  if (!query.trim() && currentDetail) {
    const stillThere = currentItems.some((item) => String(item.id) === String(currentDetail?.id));
    if (!stillThere) clearDetail();
  }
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
  const seq = viewSeq;
  let requests: PendingRequest[];
  try {
    requests = normalizePending(await invoke<unknown>("pending-list", {}));
  } catch {
    return; // 加载失败保留上一帧横幅内容，不与「无待批准请求」混淆
  }
  if (!isCurrentView(seq)) return;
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
      input.setAttribute("aria-label", "确认口令");
      input.autocomplete = "off";
      const button = document.createElement("button");
      button.type = "button";
      button.textContent = "批准";
      button.addEventListener("click", () => {
        void guard(async () => {
          const passphrase = input.value;
          if (!passphrase) throw new Error("请输入确认口令");
          input.value = "";
          await withBusy(button, async () => {
            await invoke("approve-headless", { request_id: request.id, passphrase });
          });
          setStatus("已批准待确认请求。");
          await quiet(() => refreshPending());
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
  const seq = viewSeq;
  try {
    const raw = await invoke<unknown>("audit-tail", { limit: 100 });
    if (!isCurrentView(seq)) return;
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
  const accessInput = qs<HTMLInputElement>(`#${prefix}-accesskey`);
  if (accessInput) accessInput.value = ""; // 两把凭据读完即清，不在 DOM 残留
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
  try {
    const url = new URL(asString(relay.endpoint).trim());
    if (url.protocol !== "http:" && url.protocol !== "https:") return "S3 Endpoint 必须是 http(s) URL";
  } catch {
    return "S3 Endpoint 不是有效的 URL";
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
    // 新增中继与启用表单保持同一默认（fs、空字段），避免预填 s3/prefix 误建错中继。
    kindSelect.value = "fs";
    set("path", "");
    set("endpoint", "");
    set("region", "");
    set("bucket", "");
    set("prefix", "");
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

function renderSyncDevices(peers: SyncPeer[], loadFailed = false): void {
  const list = qs<HTMLUListElement>("#sync-devices");
  if (!list) return;
  if (peers.length === 0) {
    const li = document.createElement("li");
    li.className = "no-click";
    li.textContent = loadFailed ? "设备信息加载失败，请点击「刷新同步状态」重试。" : "暂无设备信息。";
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
            const removed = await confirmAction(
              removeBtn,
              `确定撤销设备「${peer.name || peer.device_id}」吗？再次点击撤销确认。`,
              "再次点击撤销确认",
              async () => {
                await invoke("sync-device-remove", { device_id: peer.device_id });
              },
            );
            if (!removed) return;
            setStatus("已撤销设备。");
            await quiet(() => refreshSync());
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
    li.textContent = `中继类型：${relayKindLabel(status.relay_kind)}`;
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
            const removed = await confirmAction(
              removeBtn,
              "确定移除副中继吗？主中继不受影响。再次点击移除确认。",
              "再次点击移除确认",
              async () => {
                await invoke("sync-relay-update", { kind: "remove", index });
              },
            );
            if (!removed) return;
            setStatus("副中继已移除。");
            await quiet(() => refreshSync());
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
  const seq = viewSeq;
  const raw = await invoke<unknown>("sync-status", {});
  if (!isCurrentView(seq)) return; // 锁定后到达的响应不得回写
  const status: SyncStatus = isRecord(raw) ? (raw as SyncStatus) : {};
  lastSyncStatus = status;
  renderSyncNotice(status);

  const enabled = status.enabled === true;
  const enableForm = qs<HTMLElement>("#sync-enable-form");
  const enabledView = qs<HTMLElement>("#sync-enabled-view");
  if (enableForm) enableForm.hidden = enabled;
  if (enabledView) enabledView.hidden = !enabled;
  if (!enabled) {
    setSyncStateCaption(false, 0);
    return;
  }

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
      ["中继类型", relayKindLabel(status.relay_kind)],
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
  let devicesLoadFailed = false;
  if (peers.length === 0) {
    try {
      const devicesRaw = await invoke<unknown>("sync-devices", {});
      if (!isCurrentView(seq)) return;
      if (isRecord(devicesRaw)) peers = normalizePeers(devicesRaw.peers);
    } catch {
      devicesLoadFailed = true; // 与「暂无设备」区分显示，见 renderSyncDevices
    }
  }
  setSyncStateCaption(true, peers.filter((peer) => !peer.is_self).length);
  renderSyncDevices(peers, devicesLoadFailed);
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
    // 用户已改动过的字段不再被周期刷新覆盖（保存成功后在提交处理里清 touched）。
    if (typeof settings.autoLockMinutes === "number" && !prefsTouched.has("#pref-autolock")) {
      setInputValueIfNotFocused("#pref-autolock", String(settings.autoLockMinutes));
    }
    if (typeof settings.clipboardTtlSeconds === "number" && !prefsTouched.has("#pref-clipboard-ttl")) {
      setInputValueIfNotFocused("#pref-clipboard-ttl", String(settings.clipboardTtlSeconds));
    }
    const biometric = qs<HTMLInputElement>("#pref-biometric");
    if (biometric && document.activeElement !== biometric && !prefsTouched.has("#pref-biometric")) {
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
  if (!vaultReady) throw new Error("解锁未生效：状态仍为锁定或未初始化，请重试");
  setStatus("保险库已解锁。");
  if (currentItems.length > 0 && !currentDetail) {
    await quiet(() => selectItem(String(currentItems[0].id)));
  }
}

async function lockVault(): Promise<void> {
  await invoke("lock", { caller: "com.mactool.ts.passvault/web" });
  // 显式 locked:true 必须在展开之后，否则 lastStatus.locked=false 会把它覆盖回去。
  applyStatus({ ...lastStatus, needsSetup: false, locked: true });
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

  qs<HTMLButtonElement>("#detail-tab-notes")?.addEventListener("click", () => {
    detailTab = "notes";
    applyDetailTab();
  });
  qs<HTMLButtonElement>("#detail-tab-fields")?.addEventListener("click", () => {
    detailTab = "fields";
    applyDetailTab();
  });
  qs<HTMLButtonElement>("#btn-add-field")?.addEventListener("click", () => {
    const nameInput = qs<HTMLInputElement>("#set-field-name");
    if (nameInput) {
      nameInput.readOnly = false;
      nameInput.value = "";
      nameInput.focus();
    }
  });
  for (const button of Array.from(document.querySelectorAll<HTMLButtonElement>(".form-cancel"))) {
    button.addEventListener("click", () => {
      const form = button.closest("form");
      if (form) form.hidden = true;
    });
  }
  qs<HTMLParagraphElement>("#status")?.addEventListener("click", (event) => {
    (event.currentTarget as HTMLElement).textContent = "";
  });

  qs<HTMLButtonElement>("#btn-close")?.addEventListener("click", () => {
    void guard(() => mactool.close());
  });
  qs<HTMLButtonElement>("#btn-refresh")?.addEventListener("click", () => {
    void guard(async () => {
      await refreshStatus();
      setStatus("已刷新。");
    });
  });
  qs<HTMLButtonElement>("#btn-lock")?.addEventListener("click", (event) => {
    const button = event.currentTarget as HTMLButtonElement;
    void guard(() => withBusy(button, () => lockVault()));
  });
  qs<HTMLButtonElement>("#btn-unlock")?.addEventListener("click", (event) => {
    const button = event.currentTarget as HTMLButtonElement;
    void guard(() => withBusy(button, () => unlockVault()));
  });
  qs<HTMLButtonElement>("#btn-locked-unlock")?.addEventListener("click", (event) => {
    const button = event.currentTarget as HTMLButtonElement;
    void guard(() => withBusy(button, () => unlockVault()));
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
  qs<HTMLButtonElement>("#btn-vault-init")?.addEventListener("click", (event) => {
    const button = event.currentTarget as HTMLButtonElement;
    void guard(async () => {
      await withBusy(button, async () => {
        await invoke("vault-init", { caller: "com.mactool.ts.passvault/web" });
      });
      await refreshStatus();
      if (!vaultReady) throw new Error("密码库创建后状态未达已解锁，请点击「刷新」确认");
      setStatus("全新纯 TS 密码库已创建并解锁。");
    });
  });
  qs<HTMLButtonElement>("#btn-sync-join")?.addEventListener("click", (event) => {
    const button = event.currentTarget as HTMLButtonElement;
    void guard(async () => {
      if (button.disabled) return;
      const codeInput = qs<HTMLTextAreaElement>("#setup-join-code");
      const code = codeInput?.value ?? "";
      if (!code.trim()) throw new Error("请先粘贴配对码");
      if (codeInput) codeInput.value = ""; // 提交瞬间清空，DOM 不留配对码。
      const deviceName = qs<HTMLInputElement>("#setup-join-device")?.value.trim() ?? "";
      const resultBox = qs<HTMLElement>("#setup-join-result");
      button.disabled = true;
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
        setStatus("已通过配对码加入同步网格。");
        await quiet(() => refreshStatus());
      } catch (error) {
        if (resultBox) {
          resultBox.hidden = false;
          resultBox.textContent = `加入失败：${errorText(error)}（配对码输入已清空，请重新粘贴）。`;
        }
        throw error;
      } finally {
        button.disabled = false;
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
  qs<HTMLButtonElement>("#btn-empty-add")?.addEventListener("click", () => {
    const form = qs<HTMLFormElement>("#add-form");
    if (form) form.hidden = false;
  });
  qs<HTMLFormElement>("#add-form")?.addEventListener("submit", (event) => {
    event.preventDefault();
    const submitBtn = qs<HTMLButtonElement>("#add-form button[type='submit']");
    void guard(async () => {
      const passwordInput = qs<HTMLInputElement>("#add-password");
      const password = passwordInput?.value ?? "";
      if (passwordInput) passwordInput.value = ""; // 先清口令输入，再发请求。
      const created = await withBusy(submitBtn, async () =>
        invoke<unknown>("item-add", {
          title: qs<HTMLInputElement>("#add-title")?.value.trim() ?? "",
          username: optionalOrNull(qs<HTMLInputElement>("#add-username")?.value ?? ""),
          url: optionalOrNull(qs<HTMLInputElement>("#add-url")?.value ?? ""),
          notes: optionalOrNull(qs<HTMLTextAreaElement>("#add-notes")?.value ?? ""),
          tags: parseTags(qs<HTMLInputElement>("#add-tags")?.value ?? ""),
          fields: password ? [{ name: "password", value: password, sensitive: true }] : [],
        }),
      );
      const form = qs<HTMLFormElement>("#add-form");
      form?.reset();
      if (form) form.hidden = true;
      setStatus("已新增条目。");
      await quiet(async () => {
        await refreshStatus();
        await refreshItems(qs<HTMLInputElement>("#search-input")?.value ?? "");
        const newID = isRecord(created) ? created.id : undefined;
        if (typeof newID === "number" || typeof newID === "string") {
          await selectItem(String(newID));
        }
      });
    });
  });
  const toggleEditForm = (forceShow = false): void => {
    if (!currentDetail) {
      setStatus("请先选择左侧条目，再编辑元数据。", "error");
      return;
    }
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
    if (form) form.hidden = forceShow ? false : !form.hidden;
  };
  qs<HTMLButtonElement>("#btn-edit-toggle")?.addEventListener("click", () => toggleEditForm());
  qs<HTMLButtonElement>("#btn-edit-notes")?.addEventListener("click", () => toggleEditForm(true));
  qs<HTMLButtonElement>("#btn-add-notes")?.addEventListener("click", () => toggleEditForm(true));
  qs<HTMLFormElement>("#edit-form")?.addEventListener("submit", (event) => {
    event.preventDefault();
    const submitBtn = qs<HTMLButtonElement>("#edit-form button[type='submit']");
    void guard(async () => {
      if (!currentDetail) throw new Error("尚未选中条目");
      const detailID = String(currentDetail.id); // 提交瞬间锁定目标条目，防切换串扰
      await withBusy(submitBtn, async () => {
        await invoke("item-update", {
          id_or_title: detailID,
          title: qs<HTMLInputElement>("#edit-title")?.value.trim() ?? "",
          url: optionalOrNull(qs<HTMLInputElement>("#edit-url")?.value ?? ""),
          username: optionalOrNull(qs<HTMLInputElement>("#edit-username")?.value ?? ""),
          notes: optionalOrNull(qs<HTMLTextAreaElement>("#edit-notes")?.value ?? ""),
          tags: parseTags(qs<HTMLInputElement>("#edit-tags")?.value ?? ""),
        });
      });
      const form = qs<HTMLFormElement>("#edit-form");
      if (form) form.hidden = true;
      setStatus("已保存修改。");
      await quiet(async () => {
        await refreshItems(qs<HTMLInputElement>("#search-input")?.value ?? "");
        await selectItem(detailID);
      });
    });
  });
  qs<HTMLFormElement>("#set-field-form")?.addEventListener("submit", (event) => {
    event.preventDefault();
    const submitBtn = qs<HTMLButtonElement>("#set-field-form button[type='submit']");
    void guard(async () => {
      if (!currentDetail) throw new Error("尚未选中条目");
      const detailID = String(currentDetail.id);
      // 先校验后清输入：校验失败不得吞掉用户已填的字段值。
      const name = qs<HTMLInputElement>("#set-field-name")?.value.trim() ?? "";
      const valueInput = qs<HTMLInputElement>("#set-field-value");
      const value = valueInput?.value ?? "";
      if (!name) throw new Error("请填写字段名");
      if (/[#\n\r]/.test(name)) throw new Error("字段名不能包含 # 或换行（会影响 pv:// 引用解析）");
      if (!value) throw new Error("请填写字段值");
      const sensitive = qs<HTMLInputElement>("#set-field-sensitive")?.checked === true;
      if (valueInput) valueInput.value = ""; // 提交瞬间清空字段值。
      await withBusy(submitBtn, async () => {
        await invoke("item-set-field", {
          id_or_title: detailID,
          name,
          value,
          sensitive,
        });
      });
      setStatus(`已更新字段 ${name}。`);
      await quiet(() => selectItem(detailID));
    });
  });
  qs<HTMLButtonElement>("#btn-remove-item")?.addEventListener("click", (event) => {
    const button = event.currentTarget as HTMLButtonElement;
    void guard(async () => {
      if (!currentDetail) throw new Error("尚未选中条目");
      const detailID = String(currentDetail.id);
      const detailTitle = currentDetail.title;
      const removed = await confirmAction(
        button,
        `确定删除条目「${detailTitle}」吗？再次点击删除确认。`,
        "再次点击删除确认",
        async () => {
          await invoke("item-remove", { id_or_title: detailID });
        },
      );
      if (!removed) return;
      clearDetail();
      setStatus("已删除条目。");
      await quiet(() => refreshItems(qs<HTMLInputElement>("#search-input")?.value ?? ""));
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
    const submitBtn = qs<HTMLButtonElement>("#btn-sync-enable");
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
      const pollRaw = (qs<HTMLInputElement>("#sync-poll-secs")?.value ?? "").trim();
      const pollParsed = pollRaw === "" ? 300 : Number(pollRaw);
      if (!Number.isFinite(pollParsed) || pollParsed < 5) {
        throw new Error("轮询间隔必须是大于等于 5 的数字（秒）");
      }
      const pollSecs = Math.round(pollParsed);
      await withBusy(submitBtn, async () => {
        await invoke("sync-enable", {
          device_name: deviceName,
          relays,
          poll_secs: pollSecs,
        });
      });
      setStatus("同步已启用。");
      await quiet(() => refreshSync());
    });
  });

  // 同步：中继管理
  qs<HTMLButtonElement>("#btn-relay-add")?.addEventListener("click", () => {
    openRelayEditor({ type: "add" });
  });
  qs<HTMLButtonElement>("#btn-relay-editor-cancel")?.addEventListener("click", () => {
    closeRelayEditor();
    // 取消编辑时一并清掉可能已填的 Access/Secret Key。
    const secret = qs<HTMLInputElement>("#re-secretkey");
    if (secret) secret.value = "";
    const access = qs<HTMLInputElement>("#re-accesskey");
    if (access) access.value = "";
  });
  qs<HTMLButtonElement>("#btn-relay-editor-save")?.addEventListener("click", (event) => {
    const button = event.currentTarget as HTMLButtonElement;
    void guard(async () => {
      if (!relayEditorMode) throw new Error("尚未打开中继编辑器");
      const relay = captureRelay("re");
      const relayError = validateRelay(relay);
      if (relayError) throw new Error(relayError);
      const mode = relayEditorMode;
      await withBusy(button, async () => {
        if (mode.type === "add") {
          await invoke("sync-relay-update", { kind: "add", relay });
        } else {
          await invoke("sync-relay-update", {
            kind: "replace",
            index: mode.index,
            relay,
          });
        }
      });
      setStatus(mode.type === "add" ? "第二中继已添加并完成回填。" : "中继已替换。");
      closeRelayEditor();
      await quiet(() => refreshSync());
    });
  });

  // 同步：配对码
  qs<HTMLButtonElement>("#btn-pairing-generate")?.addEventListener("click", (event) => {
    const button = event.currentTarget as HTMLButtonElement;
    void guard(async () => {
      const raw = await withBusy(button, async () => invoke<unknown>("sync-code", {}));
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
  qs<HTMLButtonElement>("#btn-sync-now")?.addEventListener("click", (event) => {
    const button = event.currentTarget as HTMLButtonElement;
    void guard(async () => {
      const raw = await withBusy(button, async () => invoke<unknown>("sync-now", {}));
      const summary = isRecord(raw)
        ? `同步完成：拉取 ${displayValue(raw.pulled_ops)}，推送 ${displayValue(raw.pushed_ops)}，应用 ${displayValue(raw.applied)}，冲突重命名 ${displayValue(raw.renamed_conflicts)}`
        : "同步完成。";
      setStatus(summary);
      await quiet(() => refreshSync());
    });
  });
  qs<HTMLButtonElement>("#btn-sync-disable")?.addEventListener("click", (event) => {
    const button = event.currentTarget as HTMLButtonElement;
    void guard(async () => {
      const disabled = await confirmAction(
        button,
        "确定停用同步吗？本地数据不受影响，远端对象保留。再次点击停用确认。",
        "再次点击停用确认",
        async () => {
          await invoke("sync-disable", {});
        },
      );
      if (!disabled) return;
      // 配对码变量与 DOM 文本框/容器一并清掉，停用后不得残留可见。
      generatedPairingCode = undefined;
      const text = qs<HTMLTextAreaElement>("#pairing-code-text");
      if (text) text.value = "";
      qs<HTMLElement>("#pairing-code-box")?.toggleAttribute("hidden", true);
      qs<HTMLElement>("#pairing-generate-row")?.removeAttribute("hidden");
      setStatus("同步已停用。");
      await quiet(() => refreshSync());
    });
  });

  // 设置：安全偏好
  for (const selector of ["#pref-autolock", "#pref-clipboard-ttl", "#pref-biometric"]) {
    qs<HTMLInputElement>(selector)?.addEventListener("input", () => prefsTouched.add(selector));
    qs<HTMLInputElement>(selector)?.addEventListener("change", () => prefsTouched.add(selector));
  }
  qs<HTMLFormElement>("#prefs-form")?.addEventListener("submit", (event) => {
    event.preventDefault();
    const submitBtn = qs<HTMLButtonElement>("#prefs-form button[type='submit']");
    void guard(async () => {
      const prev = lastStatus?.settings;
      // 留空表示保持现值，绝不静默变成 0（不自动锁定）；非法输入明确报错。
      const autoRaw = (qs<HTMLInputElement>("#pref-autolock")?.value ?? "").trim();
      const autoParsed = autoRaw === "" ? (prev?.autoLockMinutes ?? 0) : Number(autoRaw);
      if (!Number.isFinite(autoParsed) || autoParsed < 0) {
        throw new Error("自动锁定分钟数必须是非负数字（0 表示不自动锁定）");
      }
      const ttlRaw = (qs<HTMLInputElement>("#pref-clipboard-ttl")?.value ?? "").trim();
      const ttlParsed = ttlRaw === "" ? (prev?.clipboardTtlSeconds ?? 30) : Number(ttlRaw);
      if (!Number.isFinite(ttlParsed) || ttlParsed < 1 || ttlParsed > 300) {
        throw new Error("剪贴板清除秒数必须是 1–300 的数字");
      }
      const headlessInput = qs<HTMLInputElement>("#pref-headless");
      const headlessValue = headlessInput?.value ?? "";
      const clearHeadless = qs<HTMLInputElement>("#pref-headless-clear")?.checked === true;
      const patch: Record<string, unknown> = {
        autoLockMinutes: Math.round(autoParsed),
        clipboardTtlSeconds: Math.round(ttlParsed),
        requireBiometricOnUnlock: qs<HTMLInputElement>("#pref-biometric")?.checked === true,
      };
      if (clearHeadless) {
        patch.headlessPassphrase = null;
      } else if (headlessValue.length > 0) {
        patch.headlessPassphrase = headlessValue;
      }
      if (headlessInput) headlessInput.value = ""; // 提交瞬间清空口令输入。
      await withBusy(submitBtn, async () => {
        await invoke("vault-settings", patch);
      });
      // 保存成功后才取消「清除」勾选并解除 touched，失败时重试仍可清除。
      if (clearHeadless) {
        const clearBox = qs<HTMLInputElement>("#pref-headless-clear");
        if (clearBox) clearBox.checked = false;
      }
      prefsTouched.clear();
      setStatus("安全偏好已保存。");
      await quiet(() => refreshStatus());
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
  qs<HTMLButtonElement>("#btn-backup-export")?.addEventListener("click", (event) => {
    const button = event.currentTarget as HTMLButtonElement;
    void guard(async () => {
      const passInput = qs<HTMLInputElement>("#backup-export-pass");
      const passphrase = passInput?.value ?? "";
      if (!passphrase) throw new Error("请填写备份加密口令");
      const resultBox = qs<HTMLElement>("#backup-result");
      // 口令输错则备份不可恢复：先页内二次确认，确认后再弹保存对话框。
      const confirmed = await confirmAction(
        button,
        "确定导出加密备份吗？此口令若输错将无法恢复，请确认已记牢。再次点击确认。",
        "再次点击确认导出",
        async () => {
          if (passInput) passInput.value = ""; // 提交瞬间清空备份口令。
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
        },
      );
      void confirmed;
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
  qs<HTMLButtonElement>("#btn-backup-import")?.addEventListener("click", (event) => {
    const button = event.currentTarget as HTMLButtonElement;
    void guard(async () => {
      const passInput = qs<HTMLInputElement>("#backup-import-pass");
      const passphrase = passInput?.value ?? "";
      if (!passphrase) throw new Error("请填写备份解密口令");
      if (!backupImportPath) throw new Error("请先选择备份文件");
      const conflictPolicy =
        qs<HTMLSelectElement>("#backup-import-policy")?.value === "overwrite" ? "overwrite" : "skip";
      const filePath = backupImportPath;
      const resultBox = qs<HTMLElement>("#backup-result");
      if (passInput) passInput.value = ""; // 提交瞬间清空备份口令。
      const raw = await withBusy(button, async () =>
        invoke<unknown>("vault-import", {
          passphrase,
          filePath,
          conflictPolicy,
        }),
      );
      if (resultBox) {
        resultBox.hidden = false;
        const info = isRecord(raw) ? raw : {};
        resultBox.textContent = `导入完成：新增 ${displayValue(info.imported)}，更新 ${displayValue(info.updated)}，跳过 ${displayValue(info.skipped)}。`;
      }
      setStatus("加密备份导入完成。");
      await quiet(async () => {
        await refreshStatus(); // 条目数等状态同步刷新，不只刷列表
        await refreshItems(qs<HTMLInputElement>("#search-input")?.value ?? "");
        if (currentDetail) await selectItem(String(currentDetail.id));
      });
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
    // 顶栏页签/新增入口直接展示（未走 applyStatus）：与降级工作区同步可见。
    const tabsNav = qs<HTMLElement>("#tabs-nav");
    if (tabsNav) tabsNav.hidden = false;
    const addToggleBtn = qs<HTMLButtonElement>("#btn-add-toggle");
    if (addToggleBtn) addToggleBtn.disabled = false;
    setStatus(
      "浏览器降级模式：未检测到 window.mactool，以下为静态示例条目。" +
        "请在 MacTool 密码库面板中打开以获得完整功能。",
    );
    currentItems = [...FALLBACK_ITEMS];
    renderItems(currentItems);
    return;
  }

  if (app) app.dataset.hostStatus = "mactool";
  const applyRequestedTab = (payload: unknown): void => {
    const tab = requestedTabFromPayload(payload);
    if (!tab) return;
    if (vaultReady) {
      switchTab(tab);
    } else {
      pendingTabRequest = tab; // 未解锁先存着，解锁后的 refreshStatus 会重放
    }
  };
  const offReady = on("vault:ready", (payload) => {
    if (isRecord(payload) && isRecord(payload.status)) {
      applyStatus(payload.status);
    }
    applyRequestedTab(payload);
  });
  const offTab = on("vault:tab", (payload) => {
    if (isRecord(payload) && isRecord(payload.status)) {
      applyStatus(payload.status);
    }
    applyRequestedTab(payload);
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
    const initialTab = status?.requestedTab;
    if (vaultReady && isValidTab(initialTab)) {
      switchTab(initialTab);
    }
    if (vaultReady) {
      await quiet(async () => {
        await refreshPending();
        if (currentItems.length > 0 && !currentDetail) {
          await selectItem(String(currentItems[0].id));
        }
      });
      setStatus("已连接纯 TS 独立密码库。");
    } else if (status?.needsSetup) {
      setStatus("密码库尚未初始化，请选择迁移、新建或配对码加入。");
    } else if (status?.locked) {
      setStatus("密码库已锁定，请通过 Touch ID 解锁。");
    }
  } catch (error) {
    // 启动状态获取失败时失败关闭到锁定视图，避免只剩顶栏的空白页。
    applyStatus({ needsSetup: false, locked: true });
    setVaultBadge("unknown");
    setStatus(`获取保险库状态失败：${errorText(error)}，请点击「刷新」重试。`, "error");
  }
}

void main();
