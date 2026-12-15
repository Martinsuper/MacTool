// MarkReview 审阅页（托管 WebView）：双栏实时 Markdown 编辑与渲染、
// 打开/保存本地文件、8 槽位钉位与展开/收起、审阅意见与「确认通过 / 提出修改」裁决。
//
// 身份来源：宿主打开窗口时 entry 带 ?label=review-N&request_id=rev-... 查询参数，
// 本页据此向插件拉取属于本窗口的文档；同时订阅插件推送的 document:opened 事件兜底。

import { isMacToolHosted, invoke, mactool, on } from "@mactool/sdk/web";
import { marked } from "marked";

import "./style.css";

// ---------------------------------------------------------------------------
// 类型与宿主桥（宿主 invoke 失败时回送 { error } 对象而非拒绝，须在此拆包）
// ---------------------------------------------------------------------------

interface DocumentPayload {
  content: string;
  file_path?: string | null;
  filePath?: string | null;
  title?: string | null;
  request_id?: string | null;
  requestId?: string | null;
  label?: string | null;
  windowID?: string | null;
}

interface PinStateWire {
  request_id: string | null;
  pinned: boolean;
  slot: string | null;
  expanded: boolean;
  degraded: boolean;
  created_at: number;
  over_limit: boolean;
}

interface SlotOccupancy {
  slot: string;
  label: string;
  title: string | null;
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}

async function invokeCmd<T>(command: string, args?: unknown): Promise<T> {
  const result = await invoke<unknown>(command, args);
  if (isRecord(result) && "error" in result) {
    throw new Error(String(result.error));
  }
  return result as T;
}

const query = new URLSearchParams(window.location.search);
const WINDOW_LABEL = query.get("label");
const WINDOW_REQUEST_ID = query.get("request_id");
const WINDOW_ID = query.get("window_id") ?? query.get("windowID");

function sessionRefs(): Record<string, string> {
  const refs: Record<string, string> = {};
  if (WINDOW_LABEL) refs.label = WINDOW_LABEL;
  if (WINDOW_ID) refs.windowID = WINDOW_ID;
  if (WINDOW_REQUEST_ID) refs.request_id = WINDOW_REQUEST_ID;
  return refs;
}

// ---------------------------------------------------------------------------
// Markdown 渲染：marked + 轻量代码高亮 + 数学块占位（GFM 表格/任务列表内置）
// ---------------------------------------------------------------------------

function escapeHtml(text: string): string {
  return text.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;");
}

const KEYWORDS = [
  "const", "let", "var", "function", "return", "if", "else", "for", "while", "await", "async",
  "new", "class", "extends", "import", "from", "export", "default", "typeof", "instanceof",
  "try", "catch", "throw", "switch", "case", "break", "continue", "in", "of", "do", "yield",
  "def", "print", "lambda", "with", "as", "pass", "None", "True", "False", "nil", "null",
  "true", "false", "this", "self", "int", "string", "bool", "void", "public", "private",
  "static", "final", "func", "guard", "defer", "go", "package", "type", "range", "map",
  "echo", "then", "fi", "done", "select", "enum", "interface", "implements", "super",
];

function highlightCode(code: string, lang: string): string {
  const escaped = escapeHtml(code);
  const hashComment = /^(python|py|bash|sh|shell|ruby|rb|perl|pl|yaml|yml)$/.test(lang);
  const keywords = new RegExp(`\\b(${KEYWORDS.join("|")})\\b`, "g");
  const pattern = new RegExp(
    [
      hashComment ? "(\\/\\/[^\\n]*|\\/\\*[\\s\\S]*?\\*\\/|#[^\\n]*)" : "(\\/\\/[^\\n]*|\\/\\*[\\s\\S]*?\\*\\/|<!--[^>]*-->)",
      "(\"(?:\\\\.|[^\"\\\\])*\"|'(?:\\\\.|[^'\\\\])*'|`(?:\\\\.|[^`\\\\])*`)",
      "(\\b\\d+(?:\\.\\d+)?\\b)",
      `(${keywords.source})`,
    ].join("|"),
    "g",
  );
  return escaped.replace(
    pattern,
    (match: string, comment?: string, str?: string, num?: string, kw?: string) => {
      if (comment !== undefined) return `<span class="hl-comment">${comment}</span>`;
      if (str !== undefined) return `<span class="hl-string">${str}</span>`;
      if (num !== undefined) return `<span class="hl-number">${num}</span>`;
      if (kw !== undefined) return `<span class="hl-keyword">${kw}</span>`;
      return match;
    },
  );
}

marked.use({
  renderer: {
    code(token: { text: string; lang?: string }) {
      const lang = (token.lang ?? "").split(/\s+/)[0]?.toLowerCase() ?? "";
      const text = token.text ?? "";
      if (lang === "mermaid" || lang === "plantuml") {
        return `<div class="mr-diagram-placeholder" data-lang="${escapeHtml(lang)}"><pre>${escapeHtml(text)}</pre></div>\n`;
      }
      return `<pre class="mr-codeblock" data-lang="${escapeHtml(lang)}"><code>${highlightCode(text, lang)}</code></pre>\n`;
    },
  },
});

function renderMarkdown(markdown: string): string {
  const mathBlocks: string[] = [];
  const mathInlines: string[] = [];
  const withMath = markdown
    .replace(/\$\$([\s\S]+?)\$\$/g, (_m, expr: string) => {
      mathBlocks.push(expr.trim());
      return `\n\nMRMATHBLOCK${mathBlocks.length - 1}E\n\n`;
    })
    .replace(/\$([^$\n]+?)\$/g, (_m, expr: string) => {
      mathInlines.push(expr.trim());
      return `MRMATHINLINE${mathInlines.length - 1}E`;
    });
  let html = marked.parse(withMath, { gfm: true, breaks: true }) as unknown as string;
  html = html.replace(
    /MRMATHBLOCK(\d+)E/g,
    (_m, index: string) =>
      `<div class="mr-math-block">$$${escapeHtml(mathBlocks[Number(index)] ?? "")}$$</div>`,
  );
  html = html.replace(
    /MRMATHINLINE(\d+)E/g,
    (_m, index: string) =>
      `<span class="mr-math-inline">$${escapeHtml(mathInlines[Number(index)] ?? "")}$</span>`,
  );
  return html;
}

// ---------------------------------------------------------------------------
// DOM 与页面状态
// ---------------------------------------------------------------------------

function el<T extends HTMLElement>(selector: string): T {
  const node = document.querySelector<T>(selector);
  if (!node) throw new Error(`页面缺少元素：${selector}`);
  return node;
}

const docTitleEl = el<HTMLElement>("#doc-title");
const docDirtyEl = el<HTMLElement>("#doc-dirty");
const reviewBadgeEl = el<HTMLElement>("#review-badge");
const reviewBadgeTextEl = el<HTMLElement>("#review-badge-text");
const reviewDockEl = el<HTMLElement>("#review-dock");
const reviewDockTitleEl = el<HTMLElement>("#review-dock-title");
const reviewCommentEl = el<HTMLTextAreaElement>("#review-comment");
const reviewHintTextEl = el<HTMLElement>("#review-hint-text");
const toastEl = el<HTMLElement>("#review-toast");
const toastTextEl = el<HTMLElement>("#review-toast-text");
const statusBarEl = el<HTMLElement>("#status-bar-text");
const editorEl = el<HTMLTextAreaElement>("#editor-input");
const previewEl = el<HTMLElement>("#preview");
const btnApprove = el<HTMLButtonElement>("#btn-approve");
const btnReject = el<HTMLButtonElement>("#btn-reject");
const btnPin = el<HTMLButtonElement>("#btn-pin");
const pinPopoverEl = el<HTMLElement>("#pin-popover");
const pinSlotGridEl = el<HTMLElement>("#pin-slot-grid");
const btnUnpin = el<HTMLButtonElement>("#btn-unpin");
const pinSlotChipEl = el<HTMLElement>("#pin-slot-chip");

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
const SLOT_GRID: (string | null)[] = [
  "top-left", "top-center", "top-right",
  "middle-left", null, "middle-right",
  "bottom-left", "bottom-center", "bottom-right",
];

let currentFilePath: string | null = null;
let currentRequestId: string | null = WINDOW_REQUEST_ID;
let isDirty = false;
let isSubmitting = false;
let pinMeta: PinStateWire = {
  request_id: WINDOW_REQUEST_ID,
  pinned: false,
  slot: null,
  expanded: false,
  degraded: false,
  created_at: 0,
  over_limit: false,
};
let toastTimer: number | undefined;
let scrollSyncing = false;

function showToast(text: string, duration = 5000): void {
  toastTextEl.textContent = text;
  toastEl.hidden = false;
  window.clearTimeout(toastTimer);
  toastTimer = window.setTimeout(() => {
    toastEl.hidden = true;
  }, duration);
}

function setStatus(text: string): void {
  statusBarEl.textContent = text;
}

function baseName(path: string): string {
  return path.split(/[\\/]/).filter(Boolean).at(-1) ?? path;
}

function renderPreview(): void {
  previewEl.innerHTML = renderMarkdown(editorEl.value);
}

function updateHint(): void {
  const hasComment = reviewCommentEl.value.trim().length > 0;
  reviewHintTextEl.textContent = isSubmitting
    ? "正在提交审阅结果，请稍候…"
    : hasComment
      ? "提交 · 结果：提出修改（已填写批注）"
      : "提交 · 结果：确认通过（批注为空）";
}

function updateToolbar(): void {
  docDirtyEl.hidden = !isDirty;
  const inReview = Boolean(currentRequestId);
  reviewDockEl.hidden = !inReview;
  reviewBadgeEl.hidden = !inReview;
  reviewBadgeTextEl.textContent = isSubmitting ? "正在提交…" : "待你审阅";
  if (inReview) {
    reviewDockTitleEl.textContent = currentFilePath
      ? `AI 审阅请求 · ${baseName(currentFilePath)}`
      : "AI 审阅请求";
  }
  btnApprove.disabled = isSubmitting;
  btnReject.disabled = isSubmitting;
  reviewCommentEl.disabled = isSubmitting;
  updateHint();
}

function loadDocument(doc: DocumentPayload): void {
  currentFilePath = doc.file_path ?? doc.filePath ?? null;
  currentRequestId = doc.request_id ?? doc.requestId ?? currentRequestId;
  editorEl.value = doc.content ?? "";
  isDirty = false;
  isSubmitting = false;
  reviewCommentEl.value = "";
  const displayTitle = doc.title || (currentFilePath ? baseName(currentFilePath) : null) || "未命名.md";
  docTitleEl.textContent = displayTitle;
  docTitleEl.title = currentFilePath ?? displayTitle;
  document.title = `${displayTitle} - Mark Review`;
  renderPreview();
  updateToolbar();
  setStatus(currentFilePath ?? docTitleEl.textContent);
}

// ---------------------------------------------------------------------------
// 钉位与展开（插件状态经 invoke，宿主窗口几何经 window.pin/unpin/expand）
// ---------------------------------------------------------------------------

function updatePinUI(): void {
  btnPin.classList.toggle("is-pinned", pinMeta.pinned);
  btnPin.setAttribute("aria-pressed", String(pinMeta.pinned));
  btnUnpin.hidden = !pinMeta.pinned;
  if (pinMeta.pinned && pinMeta.slot) {
    pinSlotChipEl.hidden = false;
    pinSlotChipEl.textContent = `${SLOT_LABELS[pinMeta.slot] ?? pinMeta.slot}${pinMeta.expanded ? " · 展开中" : ""}`;
  } else {
    pinSlotChipEl.hidden = true;
  }
}

async function hostWindow(action: () => Promise<void>): Promise<void> {
  if (!isMacToolHosted()) return;
  try {
    await action();
  } catch {
    // 宿主窗口桥缺失/失败时仅插件状态生效，不打断页面。
  }
}

async function refreshPinUI(): Promise<void> {
  if (!isMacToolHosted()) return;
  try {
    pinMeta = await invokeCmd<PinStateWire>("get-pin-state", sessionRefs());
    updatePinUI();
  } catch {
    // 会话尚未建立时忽略。
  }
}

async function renderSlotGrid(): Promise<void> {
  pinSlotGridEl.replaceChildren();
  let occupancy: SlotOccupancy[] = [];
  if (isMacToolHosted()) {
    try {
      occupancy = await invokeCmd<SlotOccupancy[]>("get-slot-occupancy", {});
    } catch {
      occupancy = [];
    }
  }
  const occupiedBy = new Map(occupancy.map((entry) => [entry.slot, entry.title || "已被占用"]));
  for (const slotId of SLOT_GRID) {
    if (slotId === null) {
      const cell = document.createElement("div");
      cell.className = "mr-slot is-center";
      cell.textContent = "当前窗口";
      pinSlotGridEl.appendChild(cell);
      continue;
    }
    const isCurrent = pinMeta.pinned && pinMeta.slot === slotId;
    const occupant = occupiedBy.get(slotId);
    const occupiedByOther = Boolean(occupant) && !isCurrent;
    const btn = document.createElement("button");
    btn.type = "button";
    btn.className = `mr-slot${isCurrent ? " is-current" : ""}`;
    btn.disabled = occupiedByOther;
    const name = document.createElement("span");
    name.textContent = SLOT_LABELS[slotId] ?? slotId;
    const sub = document.createElement("small");
    sub.textContent = isCurrent ? "当前槽位" : occupiedByOther ? (occupant as string) : "空闲";
    btn.append(name, sub);
    btn.addEventListener("click", () => {
      void (async () => {
        try {
          pinMeta = await invokeCmd<PinStateWire>("set-pin", { ...sessionRefs(), slot: slotId });
          updatePinUI();
          await hostWindow(() => mactool.window.pin(slotId));
          setPinPopoverOpen(false);
        } catch (error) {
          showToast(`钉住失败：${error instanceof Error ? error.message : String(error)}`, 6000);
        }
      })();
    });
    pinSlotGridEl.appendChild(btn);
  }
}

function setPinPopoverOpen(open: boolean): void {
  pinPopoverEl.hidden = !open;
  btnPin.setAttribute("aria-expanded", String(open));
}

async function handlePinNext(): Promise<void> {
  if (!isMacToolHosted()) return;
  try {
    pinMeta = await invokeCmd<PinStateWire>("pin-next", sessionRefs());
    updatePinUI();
    await hostWindow(async () => {
      if (pinMeta.pinned && pinMeta.slot) await mactool.window.pin(pinMeta.slot);
      else await mactool.window.unpin();
    });
    if (!pinPopoverEl.hidden) await renderSlotGrid();
  } catch (error) {
    showToast(`钉住失败：${error instanceof Error ? error.message : String(error)}`, 6000);
  }
}

async function handleToggleExpanded(): Promise<void> {
  if (!isMacToolHosted()) return;
  try {
    pinMeta = await invokeCmd<PinStateWire>("set-expanded", {
      ...sessionRefs(),
      expanded: !pinMeta.expanded,
    });
    updatePinUI();
    await hostWindow(() => mactool.window.expand());
  } catch (error) {
    showToast(`展开/收起失败：${error instanceof Error ? error.message : String(error)}`, 6000);
  }
}

// ---------------------------------------------------------------------------
// 文件打开/保存（宿主 dialog.* -> 插件 open-file/save-file 直读直写）
// ---------------------------------------------------------------------------

async function handleOpenFile(): Promise<void> {
  if (!isMacToolHosted()) {
    showToast("当前不在 MacTool 托管窗口中，无法打开本地文件。");
    return;
  }
  try {
    const picked = await mactool.dialog.open({
      title: "打开 Markdown 文件",
      canChooseFiles: true,
      canChooseDirectories: false,
      allowsMultipleSelection: false,
    });
    const path = picked.paths?.[0];
    if (!path || picked.cancelled) return;
    const doc = await invokeCmd<DocumentPayload>("open-file", { ...sessionRefs(), path });
    loadDocument(doc);
  } catch (error) {
    showToast(`打开文件失败：${error instanceof Error ? error.message : String(error)}`, 6000);
  }
}

async function handleSaveFile(): Promise<void> {
  if (!isMacToolHosted()) {
    showToast("当前不在 MacTool 托管窗口中，无法保存本地文件。");
    return;
  }
  try {
    let targetPath = currentFilePath;
    if (!targetPath) {
      const picked = await mactool.dialog.save({
        title: "保存 Markdown 文件",
        defaultName: docTitleEl.textContent || "未命名.md",
      });
      if (picked.cancelled || !picked.path) return;
      targetPath = picked.path;
    }
    await invokeCmd("save-file", { ...sessionRefs(), path: targetPath, content: editorEl.value });
    currentFilePath = targetPath;
    const name = baseName(targetPath);
    docTitleEl.textContent = name;
    docTitleEl.title = targetPath;
    isDirty = false;
    updateToolbar();
    setStatus(targetPath);
  } catch (error) {
    showToast(`保存失败：${error instanceof Error ? error.message : String(error)}`, 6000);
  }
}

// ---------------------------------------------------------------------------
// 审阅裁决
// ---------------------------------------------------------------------------

async function handleReviewSubmit(status: "approved" | "changes_requested"): Promise<void> {
  if (!isMacToolHosted() || !currentRequestId || isSubmitting) return;
  const requestId = currentRequestId;
  const comment = reviewCommentEl.value.trim() || null;
  isSubmitting = true;
  updateToolbar();
  try {
    await invokeCmd("submit-review", {
      ...sessionRefs(),
      request_id: requestId,
      requestId,
      status,
      content: editorEl.value,
      comment,
      file_path: currentFilePath,
      filePath: currentFilePath,
    });
    currentRequestId = null;
    if (status === "approved") isDirty = false;
    showToast(
      status === "approved"
        ? currentFilePath
          ? "已确认通过，修改已保存到原文件"
          : "已确认通过，审阅结果已回传"
        : "批注与最新内容已回传，正在等待 AI 修改",
    );
  } catch (error) {
    showToast(`提交失败：${error instanceof Error ? error.message : String(error)}`, 6000);
  } finally {
    isSubmitting = false;
    updateToolbar();
  }
}

// ---------------------------------------------------------------------------
// 事件接线与初始化
// ---------------------------------------------------------------------------

editorEl.addEventListener("input", () => {
  isDirty = true;
  docDirtyEl.hidden = false;
  renderPreview();
});
editorEl.addEventListener("scroll", () => {
  if (scrollSyncing) return;
  scrollSyncing = true;
  const ratio = editorEl.scrollTop / Math.max(1, editorEl.scrollHeight - editorEl.clientHeight);
  previewEl.scrollTop = ratio * Math.max(0, previewEl.scrollHeight - previewEl.clientHeight);
  scrollSyncing = false;
});
reviewCommentEl.addEventListener("input", updateHint);
reviewCommentEl.addEventListener("keydown", (event) => {
  if ((event.metaKey || event.ctrlKey) && event.key === "Enter") {
    event.preventDefault();
    void handleReviewSubmit(reviewCommentEl.value.trim() ? "changes_requested" : "approved");
  }
});

el<HTMLButtonElement>("#btn-open").addEventListener("click", () => void handleOpenFile());
el<HTMLButtonElement>("#btn-save").addEventListener("click", () => void handleSaveFile());
el<HTMLButtonElement>("#btn-expand-window").addEventListener("click", () => void handleToggleExpanded());
el<HTMLButtonElement>("#btn-close-window").addEventListener("click", () => {
  void hostWindow(() => mactool.window.close());
});
btnApprove.addEventListener("click", () => void handleReviewSubmit("approved"));
btnReject.addEventListener("click", () => void handleReviewSubmit("changes_requested"));

btnPin.addEventListener("click", async (event) => {
  event.stopPropagation();
  if (pinPopoverEl.hidden) {
    await renderSlotGrid();
    setPinPopoverOpen(true);
  } else {
    setPinPopoverOpen(false);
  }
});
pinPopoverEl.addEventListener("click", (event) => event.stopPropagation());
window.addEventListener("click", () => setPinPopoverOpen(false));
el<HTMLButtonElement>("#btn-pin-next").addEventListener("click", () => void handlePinNext());
btnUnpin.addEventListener("click", () => {
  void (async () => {
    try {
      pinMeta = await invokeCmd<PinStateWire>("set-pin", { ...sessionRefs(), slot: null });
      updatePinUI();
      await hostWindow(() => mactool.window.unpin());
      await renderSlotGrid();
    } catch (error) {
      showToast(`取消钉住失败：${error instanceof Error ? error.message : String(error)}`, 6000);
    }
  })();
});

window.addEventListener("keydown", (event) => {
  const mod = event.metaKey || event.ctrlKey;
  if (event.key === "Escape" && !pinPopoverEl.hidden) {
    setPinPopoverOpen(false);
    btnPin.focus();
    return;
  }
  if (mod && event.shiftKey && event.key.toLowerCase() === "p") {
    event.preventDefault();
    void handlePinNext();
  } else if (mod && event.shiftKey && event.key.toLowerCase() === "e") {
    event.preventDefault();
    void handleToggleExpanded();
  } else if (mod && event.key.toLowerCase() === "s") {
    event.preventDefault();
    void handleSaveFile();
  } else if (mod && event.key.toLowerCase() === "o") {
    event.preventDefault();
    void handleOpenFile();
  }
});

async function init(): Promise<void> {
  if (!isMacToolHosted()) {
    loadDocument({
      content:
        "# 你好，Markdown 审阅\n\n当前未运行在 MacTool 托管窗口中，以下为本地预览示例。\n\n- [x] 支持任务列表\n- 支持 **表格** 与代码高亮\n\n```ts\nconst ready = true;\n```\n",
      title: "未命名.md",
      request_id: null,
    });
    setStatus("浏览器降级模式：未检测到 MacTool 宿主桥，仅可本地预览。");
    return;
  }

  setStatus("已连接 MacTool 宿主。");
  on("document:opened", (payload) => {
    if (!isRecord(payload)) return;
    const payloadLabel = typeof payload.label === "string" ? payload.label : null;
    if (!payloadLabel || !WINDOW_LABEL || payloadLabel === WINDOW_LABEL) {
      loadDocument(payload as unknown as DocumentPayload);
    }
  });

  try {
    const doc = await invokeCmd<DocumentPayload | null>("get-document", sessionRefs());
    if (doc) loadDocument(doc);
  } catch (error) {
    setStatus(`获取文档失败：${error instanceof Error ? error.message : String(error)}`);
  }
  await refreshPinUI();
  window.addEventListener("focus", () => void refreshPinUI());
}

void init();
