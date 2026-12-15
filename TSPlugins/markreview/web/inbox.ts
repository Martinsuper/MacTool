// 待审列表页（托管 WebView）：轮询插件 get-review-list，点击条目经
// focus-window 把对应审阅窗口带到前台。

import { isMacToolHosted, invoke } from "@mactool/sdk/web";

import "./style.css";

interface ReviewListItem {
  label: string;
  title: string | null;
  pinned: boolean;
  slot: string | null;
  degraded: boolean;
  waiting_secs: number;
  waitingSecs?: number;
  state: string;
}

const SLOT_LABELS: Record<string, string> = {
  "top-left": "左上",
  "top-center": "顶部居中",
  "top-right": "右上",
  "middle-left": "左中",
  "middle-right": "右中",
  "bottom-left": "左下",
  "bottom-center": "底部居中",
  "bottom-right": "右下",
};

function el<T extends HTMLElement>(selector: string): T {
  const node = document.querySelector<T>(selector);
  if (!node) throw new Error(`页面缺少元素：${selector}`);
  return node;
}

const listEl = el<HTMLUListElement>("#review-list");
const emptyEl = el<HTMLElement>("#review-list-empty");
const countEl = el<HTMLElement>("#inbox-count");
const statusEl = el<HTMLElement>("#inbox-status");

function formatWaiting(secs: number): string {
  if (secs < 60) return `${secs}s`;
  const m = Math.floor(secs / 60);
  const s = secs % 60;
  return `${m}m${String(s).padStart(2, "0")}s`;
}

function setStatus(text: string): void {
  statusEl.textContent = text;
}

async function invokeCmd<T>(command: string, args?: unknown): Promise<T> {
  const result = await invoke<unknown>(command, args);
  if (result !== null && typeof result === "object" && !Array.isArray(result) && "error" in result) {
    throw new Error(String((result as Record<string, unknown>).error));
  }
  return result as T;
}

async function focusItem(label: string): Promise<void> {
  if (!isMacToolHosted()) return;
  try {
    await invokeCmd("focus-window", { label });
  } catch (error) {
    setStatus(`聚焦窗口失败：${error instanceof Error ? error.message : String(error)}`);
  }
}

function renderList(items: ReviewListItem[]): void {
  listEl.replaceChildren(
    ...items.map((item) => {
      const li = document.createElement("li");
      const btn = document.createElement("button");
      btn.type = "button";
      btn.className = "mr-review-item";
      btn.dataset.label = item.label;

      const title = document.createElement("span");
      title.className = "mr-item-title";
      title.textContent = item.title || item.label;

      const state = document.createElement("span");
      state.className = `mr-item-state${item.state === "预览中" ? " is-preview" : ""}`;
      state.textContent = item.state;

      btn.append(title, state);
      if (item.pinned && item.slot) {
        const slot = document.createElement("span");
        slot.className = "mr-item-slot";
        slot.textContent = SLOT_LABELS[item.slot] ?? item.slot;
        btn.append(slot);
      }
      const wait = document.createElement("span");
      wait.className = "mr-item-wait";
      wait.textContent = formatWaiting(item.waiting_secs ?? item.waitingSecs ?? 0);
      btn.append(wait);

      btn.addEventListener("click", () => void focusItem(item.label));
      li.append(btn);
      return li;
    }),
  );
  emptyEl.hidden = items.length > 0;
  countEl.textContent = items.length > 0 ? `${items.length} 个窗口` : "";
}

let loading = false;

async function loadReviewList(): Promise<void> {
  if (loading || document.hidden) return;
  loading = true;
  try {
    const result = await invokeCmd<ReviewListItem[] | { items: ReviewListItem[] }>("get-review-list", {});
    const items = Array.isArray(result) ? result : (result.items ?? []);
    renderList(items);
  } catch {
    // 窗口正在创建/关闭时忽略本次刷新，下个周期重试。
  } finally {
    loading = false;
  }
}

if (!isMacToolHosted()) {
  setStatus("浏览器降级模式：未检测到 MacTool 宿主桥。");
  emptyEl.hidden = false;
} else {
  void loadReviewList();
  window.setInterval(() => void loadReviewList(), 2000);
  document.addEventListener("visibilitychange", () => {
    if (!document.hidden) void loadReviewList();
  });
}
