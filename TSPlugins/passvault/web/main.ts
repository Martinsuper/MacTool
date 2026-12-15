// 密码库托管 WebView 前端（经 @mactool/sdk/web 使用宿主桥）。
//
// - 四个页签：保险库（搜索/列表/详情/复制/新增/编辑/字段/锁定）、审计、同步、设置；
// - 顶部待批准横幅轮询 pending-list，就地用确认口令 approve-headless；
// - 字段复制只调 resolve 拿投放回执（approval=popup 先经宿主审批），
//   本页面永远不会收到或渲染口令明文；
// - 非宿主环境（普通浏览器）渲染静态降级示例并提示去 MacTool 面板中打开。

import {
  MacToolWebBridgeUnavailableError,
  invoke,
  isMacToolHosted,
  mactool,
  on,
} from "@mactool/sdk/web";
import "./style.css";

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

interface SyncPeer {
  device_id: string;
  name?: string;
  fingerprint?: string;
  is_self?: boolean;
}

type TabName = "vault" | "audit" | "sync" | "settings";

const FALLBACK_ITEMS: ItemMeta[] = [
  { id: "fallback-1", title: "（浏览器降级模式示例条目）", tags: [] },
];

let selectedID: string | undefined;
let currentDetail: ItemDetail | undefined;
let currentItems: ItemMeta[] = [];
let pendingTimer: number | undefined;

function el<T extends HTMLElement>(selector: string): T {
  const node = document.querySelector<T>(selector);
  if (!node) throw new Error(`页面缺少元素：${selector}`);
  return node;
}

function setStatus(text: string): void {
  el<HTMLParagraphElement>("#status").textContent = text;
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

function asString(value: unknown): string {
  return typeof value === "string" ? value : "";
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
    setStatus("当前不在 MacTool 托管 WebView 中，宿主桥不可用（浏览器降级模式）。");
  } else {
    setStatus(`操作失败：${errorText(error)}`);
  }
}

async function guard(action: () => Promise<unknown>): Promise<void> {
  try {
    await action();
  } catch (error) {
    guardError(error);
  }
}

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

function setVaultState(locked: boolean | undefined): void {
  const badge = el<HTMLSpanElement>("#vault-state");
  if (locked === undefined) {
    badge.textContent = "状态未知";
    badge.className = "state-badge";
  } else if (locked) {
    badge.textContent = "已锁定";
    badge.className = "state-badge locked";
  } else {
    badge.textContent = "已解锁";
    badge.className = "state-badge unlocked";
  }
}

/** 拉取守护进程状态并更新徽标；返回状态对象（不可达时抛错由调用方处理）。 */
async function refreshStatus(): Promise<Record<string, unknown> | undefined> {
  const raw = await invoke<unknown>("status", {});
  if (isRecord(raw)) {
    setVaultState(raw.locked === true ? true : raw.locked === false ? false : undefined);
    return raw;
  }
  setVaultState(undefined);
  return undefined;
}

// ---------------------------------------------------------------------------
// 页签
// ---------------------------------------------------------------------------

function switchTab(tab: TabName): void {
  for (const button of Array.from(document.querySelectorAll<HTMLButtonElement>("[data-tab]"))) {
    button.classList.toggle("active", button.dataset.tab === tab);
  }
  for (const panel of Array.from(document.querySelectorAll<HTMLElement>(".tab-panel"))) {
    panel.hidden = panel.id !== `tab-${tab}`;
  }
  if (tab === "audit") void guard(() => refreshAudit());
  if (tab === "sync") void guard(() => refreshSync());
}

// ---------------------------------------------------------------------------
// 条目列表与详情
// ---------------------------------------------------------------------------

function renderItems(items: ItemMeta[]): void {
  const list = el<HTMLUListElement>("#items");
  if (items.length === 0) {
    const li = document.createElement("li");
    li.textContent = "没有匹配的条目（或保险库已锁定，请先解锁）。";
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

      const subtitleParts = [item.username ?? "", item.url ?? ""].filter((part) => part.length > 0);
      li.append(title);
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
  el<HTMLElement>("#detail-empty").hidden = true;
  el<HTMLElement>("#detail-view").hidden = false;
  el<HTMLHeadingElement>("#detail-title").textContent = detail.title;

  const meta = el<HTMLElement>("#detail-meta");
  const rows: Array<[string, string]> = [
    ["ID", String(detail.id)],
    ["标题", detail.title],
  ];
  if (detail.username) rows.push(["用户名", detail.username]);
  if (detail.url) rows.push(["URL", detail.url]);
  if (detail.tags && detail.tags.length > 0) rows.push(["标签", detail.tags.join("、")]);
  meta.replaceChildren(
    ...rows.flatMap(([label, value]) => {
      const dt = document.createElement("dt");
      dt.textContent = label;
      const dd = document.createElement("dd");
      dd.textContent = value;
      return [dt, dd];
    }),
  );

  const notesEl = el<HTMLDivElement>("#detail-notes");
  notesEl.textContent = detail.notes ?? "";

  const fieldsEl = el<HTMLUListElement>("#detail-fields");
  const fields = Array.isArray(detail.fields) ? detail.fields : [];
  if (fields.length === 0) {
    const li = document.createElement("li");
    li.textContent = "（无字段）";
    fieldsEl.replaceChildren(li);
  } else {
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
            const receipt = await invoke<unknown>("resolve", {
              ref: `pv://${String(detail.id)}#${field.name}`,
              destination: "clipboard",
              ttl: 30,
              approval: "popup",
              caller: "com.mactool.ts.passvault/web",
            });
            // 只看回执字段，绝不渲染任何可能的明文值。
            const delivered = isRecord(receipt) ? receipt.delivered : undefined;
            const reason = isRecord(receipt) ? asString(receipt.reason) : "";
            setStatus(
              delivered === false
                ? `未投放：${reason || "已拒绝审批"}`
                : `已复制字段 ${field.name}，30 秒后自动清除。`,
            );
          });
        });
        const removeBtn = document.createElement("button");
        removeBtn.type = "button";
        removeBtn.textContent = "删除字段";
        removeBtn.className = "danger";
        removeBtn.addEventListener("click", () => {
          void guard(async () => {
            if (!window.confirm(`确定删除字段「${field.name}」吗？`)) return;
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
}

function clearDetail(): void {
  currentDetail = undefined;
  selectedID = undefined;
  el<HTMLElement>("#detail-empty").hidden = false;
  el<HTMLElement>("#detail-view").hidden = true;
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
      age_secs: typeof entry.age_secs === "number" ? entry.age_secs : undefined,
      expires_secs: typeof entry.expires_secs === "number" ? entry.expires_secs : undefined,
      attempts: typeof entry.attempts === "number" ? entry.attempts : undefined,
    });
  }
  return out;
}

async function refreshPending(): Promise<void> {
  let requests: PendingRequest[];
  try {
    requests = normalizePending(await invoke<unknown>("pending-list", {}));
  } catch {
    el<HTMLElement>("#pending-banner").hidden = true;
    return;
  }
  const banner = el<HTMLElement>("#pending-banner");
  const list = el<HTMLUListElement>("#pending-list");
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
// 审计 / 同步 / 设置
// ---------------------------------------------------------------------------

function formatTimestamp(ts: number): string {
  const ms = ts < 10_000_000_000 ? ts * 1000 : ts;
  const date = new Date(ms);
  return Number.isNaN(date.getTime()) ? String(ts) : date.toLocaleString();
}

async function refreshAudit(): Promise<void> {
  const raw = await invoke<unknown>("audit-tail", { limit: 100 });
  const rows = (Array.isArray(raw) ? raw : []).flatMap((entry): AuditRow[] => {
    if (!isRecord(entry)) return [];
    return [
      {
        ts: typeof entry.ts === "number" ? entry.ts : 0,
        actor: asString(entry.actor),
        action: asString(entry.action),
        subject: asString(entry.subject),
        detail: asString(entry.detail),
      },
    ];
  });
  const tbody = el<HTMLTableSectionElement>("#audit-rows");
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

async function refreshSync(): Promise<void> {
  const raw = await invoke<unknown>("sync-status", {});
  const status: Record<string, unknown> = isRecord(raw) ? raw : {};
  const keys = [
    "enabled",
    "configured",
    "error_kind",
    "error_friendly",
    "relay_kind",
    "vault_id",
    "device_id",
    "device_name",
  ];
  renderKeyValues(
    el<HTMLElement>("#sync-status"),
    keys
      .filter((key) => key in status)
      .map((key): [string, string] => [key, displayValue(status[key])]),
  );

  const list = el<HTMLUListElement>("#sync-devices");
  let peers: SyncPeer[] = [];
  if (isRecord(raw) && Array.isArray(raw.peers)) {
    peers = raw.peers.flatMap((entry) => {
      if (!isRecord(entry) || typeof entry.device_id !== "string") return [];
      return [
        {
          device_id: entry.device_id,
          name: asString(entry.name) || undefined,
          fingerprint: asString(entry.fingerprint) || undefined,
          is_self: entry.is_self === true,
        },
      ];
    });
  } else if (status.enabled !== false) {
    try {
      const devicesRaw = await invoke<unknown>("sync-devices", {});
      if (isRecord(devicesRaw) && Array.isArray(devicesRaw.peers)) {
        peers = devicesRaw.peers.flatMap((entry) => {
          if (!isRecord(entry) || typeof entry.device_id !== "string") return [];
          return [
            {
              device_id: entry.device_id,
              name: asString(entry.name) || undefined,
              fingerprint: asString(entry.fingerprint) || undefined,
              is_self: entry.is_self === true,
            },
          ];
        });
      }
    } catch {
      peers = [];
    }
  }

  if (peers.length === 0) {
    const li = document.createElement("li");
    li.textContent = "暂无同步设备（同步未启用或设备列表不可用）。";
    list.replaceChildren(li);
    return;
  }
  list.replaceChildren(
    ...peers.map((peer) => {
      const li = document.createElement("li");
      const title = document.createElement("div");
      title.className = "item-title";
      title.textContent = peer.name || peer.device_id;
      const subtitle = document.createElement("div");
      subtitle.className = "item-subtitle";
      subtitle.textContent = [
        peer.device_id,
        peer.fingerprint ? `指纹 ${peer.fingerprint}` : "",
        peer.is_self ? "（本机）" : "",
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
            if (!window.confirm(`确定撤销设备「${peer.name || peer.device_id}」吗？`)) return;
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

async function probeDaemon(): Promise<void> {
  const out = el<HTMLPreElement>("#probe-result");
  const daemonState = el<HTMLElement>("#settings-daemon-state");
  try {
    const raw = await invoke<unknown>("status", { probePwb: true });
    daemonState.textContent = "守护进程可达";
    out.hidden = false;
    out.textContent = JSON.stringify(raw, null, 2);
    setStatus("守护进程探测完成。");
  } catch (error) {
    daemonState.textContent = `不可达：${errorText(error)}`;
    out.hidden = false;
    out.textContent = errorText(error);
    setStatus(`守护进程不可达：${errorText(error)}`);
  }
}

// ---------------------------------------------------------------------------
// 事件接线与启动
// ---------------------------------------------------------------------------

function wireEvents(): void {
  for (const button of Array.from(document.querySelectorAll<HTMLButtonElement>("[data-tab]"))) {
    button.addEventListener("click", () => switchTab(button.dataset.tab as TabName));
  }

  el<HTMLButtonElement>("#btn-close").addEventListener("click", () => {
    void guard(() => mactool.close());
  });
  el<HTMLButtonElement>("#btn-refresh").addEventListener("click", () => {
    void guard(async () => {
      await refreshStatus();
      await refreshItems(el<HTMLInputElement>("#search-input").value);
      await refreshPending();
      setStatus("已刷新。");
    });
  });
  el<HTMLButtonElement>("#btn-lock").addEventListener("click", () => {
    void guard(async () => {
      await invoke("lock", { caller: "com.mactool.ts.passvault/web" });
      clearDetail();
      currentItems = [];
      renderItems([]);
      await refreshStatus();
      setStatus("保险库已锁定。");
    });
  });
  el<HTMLButtonElement>("#btn-unlock").addEventListener("click", () => {
    void guard(async () => {
      await invoke("unlock", { caller: "com.mactool.ts.passvault/web" });
      await refreshStatus();
      await refreshItems(el<HTMLInputElement>("#search-input").value);
      if (selectedID) await selectItem(selectedID);
      setStatus("保险库已解锁。");
    });
  });

  el<HTMLFormElement>("#search-form").addEventListener("submit", (event) => {
    event.preventDefault();
    void guard(async () => {
      clearDetail();
      await refreshItems(el<HTMLInputElement>("#search-input").value);
      setStatus(`已加载 ${currentItems.length} 个条目。`);
    });
  });

  el<HTMLButtonElement>("#btn-add-toggle").addEventListener("click", () => {
    const form = el<HTMLFormElement>("#add-form");
    form.hidden = !form.hidden;
  });

  el<HTMLFormElement>("#add-form").addEventListener("submit", (event) => {
    event.preventDefault();
    void guard(async () => {
      const passwordInput = el<HTMLInputElement>("#add-password");
      const password = passwordInput.value;
      passwordInput.value = ""; // 先清口令输入，再发请求。
      const created = await invoke<unknown>("item-add", {
        title: el<HTMLInputElement>("#add-title").value.trim(),
        username: optionalOrNull(el<HTMLInputElement>("#add-username").value),
        url: optionalOrNull(el<HTMLInputElement>("#add-url").value),
        notes: optionalOrNull(el<HTMLTextAreaElement>("#add-notes").value),
        tags: parseTags(el<HTMLInputElement>("#add-tags").value),
        fields: password ? [{ name: "password", value: password }] : [],
      });
      el<HTMLFormElement>("#add-form").hidden = true;
      setStatus("已新增条目。");
      await refreshItems(el<HTMLInputElement>("#search-input").value);
      const newID = isRecord(created) ? created.id : undefined;
      if (typeof newID === "number" || typeof newID === "string") {
        await selectItem(String(newID));
      }
    });
  });

  el<HTMLButtonElement>("#btn-edit-toggle").addEventListener("click", () => {
    if (!currentDetail) return;
    el<HTMLInputElement>("#edit-title").value = currentDetail.title;
    el<HTMLInputElement>("#edit-username").value = currentDetail.username ?? "";
    el<HTMLInputElement>("#edit-url").value = currentDetail.url ?? "";
    el<HTMLInputElement>("#edit-tags").value = (currentDetail.tags ?? []).join(", ");
    el<HTMLTextAreaElement>("#edit-notes").value = currentDetail.notes ?? "";
    const form = el<HTMLFormElement>("#edit-form");
    form.hidden = !form.hidden;
  });

  el<HTMLFormElement>("#edit-form").addEventListener("submit", (event) => {
    event.preventDefault();
    void guard(async () => {
      if (!currentDetail) throw new Error("尚未选中条目");
      await invoke("item-update", {
        id_or_title: String(currentDetail.id),
        title: el<HTMLInputElement>("#edit-title").value.trim(),
        url: optionalOrNull(el<HTMLInputElement>("#edit-url").value),
        username: optionalOrNull(el<HTMLInputElement>("#edit-username").value),
        notes: optionalOrNull(el<HTMLTextAreaElement>("#edit-notes").value),
        tags: parseTags(el<HTMLInputElement>("#edit-tags").value),
      });
      el<HTMLFormElement>("#edit-form").hidden = true;
      setStatus("已保存修改。");
      await refreshItems(el<HTMLInputElement>("#search-input").value);
      await selectItem(String(currentDetail.id));
    });
  });

  el<HTMLFormElement>("#set-field-form").addEventListener("submit", (event) => {
    event.preventDefault();
    void guard(async () => {
      if (!currentDetail) throw new Error("尚未选中条目");
      const valueInput = el<HTMLInputElement>("#set-field-value");
      const value = valueInput.value;
      valueInput.value = "";
      const name = el<HTMLInputElement>("#set-field-name").value.trim();
      if (!name) throw new Error("请填写字段名");
      await invoke("item-set-field", {
        id_or_title: String(currentDetail.id),
        name,
        value,
      });
      setStatus(`已更新字段 ${name}。`);
      await selectItem(String(currentDetail.id));
    });
  });

  el<HTMLButtonElement>("#btn-remove-item").addEventListener("click", () => {
    void guard(async () => {
      if (!currentDetail) throw new Error("尚未选中条目");
      if (!window.confirm(`确定删除条目「${currentDetail.title}」吗？`)) return;
      await invoke("item-remove", { id_or_title: String(currentDetail.id) });
      clearDetail();
      await refreshItems(el<HTMLInputElement>("#search-input").value);
      setStatus("已删除条目。");
    });
  });

  el<HTMLButtonElement>("#btn-audit-refresh").addEventListener("click", () => {
    void guard(() => refreshAudit());
  });
  el<HTMLButtonElement>("#btn-sync-refresh").addEventListener("click", () => {
    void guard(() => refreshSync());
  });
  el<HTMLButtonElement>("#btn-sync-now").addEventListener("click", () => {
    void guard(async () => {
      const raw = await invoke<unknown>("sync-now", {});
      const summary = isRecord(raw)
        ? `同步完成：拉取 ${displayValue(raw.pulled_ops)}，推送 ${displayValue(raw.pushed_ops)}，应用 ${displayValue(raw.applied)}`
        : "同步完成。";
      setStatus(summary);
      await refreshSync();
    });
  });
  el<HTMLButtonElement>("#btn-sync-disable").addEventListener("click", () => {
    void guard(async () => {
      if (!window.confirm("确定停用同步吗？本地数据不受影响。")) return;
      await invoke("sync-disable", {});
      setStatus("同步已停用。");
      await refreshSync();
    });
  });
  el<HTMLButtonElement>("#btn-probe").addEventListener("click", () => {
    void guard(() => probeDaemon());
  });
}

async function main(): Promise<void> {
  const app = el<HTMLDivElement>("#app");
  wireEvents();
  switchTab("vault");

  if (!isMacToolHosted()) {
    app.dataset.hostStatus = "browser";
    setStatus(
      "浏览器降级模式：未检测到 window.mactool，以下为静态示例条目。" +
        "请在 MacTool 密码库面板中打开以获得完整功能。",
    );
    currentItems = [...FALLBACK_ITEMS];
    renderItems(currentItems);
    return;
  }

  app.dataset.hostStatus = "mactool";
  const offReady = on("vault:ready", (payload) => {
    if (isRecord(payload) && typeof payload.tab === "string") {
      switchTab(payload.tab as TabName);
    }
    if (isRecord(payload) && isRecord(payload.status)) {
      setVaultState(payload.status.locked === true ? true : payload.status.locked === false ? false : undefined);
    }
  });
  const offTab = on("vault:tab", (payload) => {
    if (isRecord(payload) && typeof payload.tab === "string") {
      switchTab(payload.tab as TabName);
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
    await refreshStatus();
    await refreshItems("");
    await refreshPending();
    if (currentItems.length > 0) {
      await selectItem(String(currentItems[0].id));
    }
    setStatus("已连接密码库守护进程。");
  } catch (error) {
    setVaultState(undefined);
    setStatus(`获取保险库数据失败：${errorText(error)}`);
    const li = document.createElement("li");
    li.textContent = `守护进程不可达：${errorText(error)}`;
    el<HTMLUListElement>("#items").replaceChildren(li);
  }
}

void main();
