// 审阅会话状态表：活跃会话（label -> document/windowID）、挂起的 review
// Promise（requestId -> { resolve, reject }，支持超时与 AbortSignal 取消）、
// 8 槽位钉位表，并对外提供评审列表与状态快照（语义与存量 Swift
// ReviewWindowManager 对等）。
//
// 关键不变量：
// - 每个挂起请求至多兑现一次（resolve / reject / 超时 / 取消互斥）；
// - 兑现时必清理定时器与 abort 监听，不泄漏；
// - deactivate 时拒绝全部残留挂起请求并清空状态表。

import { PinSlotTable, type PinStateWire } from "./pinSlots.js";

/** 默认审阅等待上限（毫秒，与清单 review.timeoutMs 对齐）。 */
export const DEFAULT_REVIEW_TIMEOUT_MS = 1_800_000;

/** 同时打开的评审窗口上限（第 6 窗起标记 over_limit，与存量一致）。 */
export const MAX_REVIEW_WINDOWS = 6;

/** 内部文档记录（camelCase）。 */
export interface ReviewDocumentRecord {
  content: string;
  filePath: string | null;
  title: string | null;
  requestId: string | null;
}

/** 线缆文档形状：snake_case 为主并附 camelCase 别名（与旧前端逐字段对等）。 */
export interface ReviewDocumentWire {
  content: string;
  file_path: string | null;
  filePath: string | null;
  title: string | null;
  request_id: string | null;
  requestId: string | null;
}

export function toDocumentWire(document: ReviewDocumentRecord): ReviewDocumentWire {
  return {
    content: document.content,
    file_path: document.filePath,
    filePath: document.filePath,
    title: document.title,
    request_id: document.requestId,
    requestId: document.requestId,
  };
}

/** 一次审阅裁决结果（清单 review 命令输出形状，严格四键）。 */
export interface ReviewResultWire {
  status: string;
  content: string;
  comment: string | null;
  file_path: string | null;
}

/** 评审列表条目（与旧前端 ReviewListItem 对等，双键等待秒数）。 */
export interface ReviewListItemWire {
  label: string;
  title: string | null;
  pinned: boolean;
  slot: string | null;
  degraded: boolean;
  waiting_secs: number;
  waitingSecs: number;
  state: string;
}

/** 活跃审阅会话。 */
export interface ReviewSession {
  label: string;
  windowID: string | null;
  document: ReviewDocumentRecord;
  requestId: string | null;
  /** 创建时刻（毫秒时间戳，Unix 域）。 */
  createdAtMs: number;
  overLimit: boolean;
}

/** status 命令输出形状。 */
export interface ReviewStatusWire {
  running: boolean;
  windows: string[];
  pending: number;
}

export interface ReviewStoreOptions {
  reviewTimeoutMs?: number;
  /** 毫秒时间戳来源（测试可注入假时钟）。 */
  now?: () => number;
  maxReviewWindows?: number;
}

export interface SessionRef {
  label?: string | null;
  windowID?: string | null;
  requestId?: string | null;
}

interface PendingReview {
  requestId: string;
  label: string;
  resolve: (result: ReviewResultWire) => void;
  reject: (error: Error) => void;
  timer: ReturnType<typeof setTimeout> | undefined;
  signal: AbortSignal | undefined;
  onAbort: (() => void) | undefined;
}

function abortError(): Error {
  const error = new Error("操作已被取消");
  error.name = "AbortError";
  return error;
}

function timeoutError(timeoutMs: number): Error {
  const error = new Error(`审阅等待超时（${timeoutMs} ms）`);
  error.name = "TimeoutError";
  return error;
}

function newRequestId(): string {
  const random =
    typeof globalThis.crypto?.randomUUID === "function"
      ? globalThis.crypto.randomUUID()
      : `${Date.now().toString(36)}-${Math.random().toString(36).slice(2, 10)}`;
  return `rev-${random}`;
}

export class ReviewStore {
  /** 8 槽位钉位状态表。 */
  readonly pins: PinSlotTable;

  /** 插件是否处于激活状态（deactivate 后为 false，status 命令据此报告）。 */
  active = true;

  /** 评审列表（inbox）窗口的 windowID（未打开时为 null）。 */
  inboxWindowID: string | null = null;

  readonly defaultTimeoutMs: number;

  private readonly sessions = new Map<string, ReviewSession>();
  private readonly pendingReviews = new Map<string, PendingReview>();
  private readonly now: () => number;
  private readonly maxReviewWindows: number;
  private counter = 0;

  constructor(options: ReviewStoreOptions = {}) {
    this.now = options.now ?? (() => Date.now());
    this.maxReviewWindows = options.maxReviewWindows ?? MAX_REVIEW_WINDOWS;
    this.defaultTimeoutMs = options.reviewTimeoutMs ?? DEFAULT_REVIEW_TIMEOUT_MS;
    this.pins = new PinSlotTable({ now: this.now });
  }

  // ---------------------------------------------------------------------------
  // 生命周期
  // ---------------------------------------------------------------------------

  activate(): void {
    this.active = true;
  }

  /** 拒绝全部残留挂起请求、清空会话/钉位/列表窗并标记停用（不泄漏定时器）。 */
  deactivate(): void {
    this.active = false;
    this.rejectAllPending(new Error("插件已停用，审阅请求已取消"));
    this.sessions.clear();
    this.pins.clear();
    this.inboxWindowID = null;
  }

  // ---------------------------------------------------------------------------
  // 会话表
  // ---------------------------------------------------------------------------

  nextLabel(): string {
    this.counter += 1;
    return `review-${this.counter}`;
  }

  nextRequestId(): string {
    return newRequestId();
  }

  createSession(args: {
    label: string;
    document: ReviewDocumentRecord;
    requestId: string | null;
    windowID?: string | null;
  }): ReviewSession {
    // 与存量一致：上限内第 6 窗（含本窗）即置 over_limit。
    const overLimit = this.sessions.size + 1 >= this.maxReviewWindows;
    const session: ReviewSession = {
      label: args.label,
      windowID: args.windowID ?? null,
      document: { ...args.document },
      requestId: args.requestId,
      createdAtMs: this.now(),
      overLimit,
    };
    this.sessions.set(session.label, session);
    this.pins.ensure(session.label, {
      requestId: args.requestId,
      createdAt: Math.floor(session.createdAtMs / 1000),
      overLimit,
    });
    return session;
  }

  setSessionWindowID(label: string, windowID: string): void {
    const session = this.sessions.get(label);
    if (session) session.windowID = windowID;
  }

  updateSessionDocument(label: string, document: ReviewDocumentRecord): void {
    const session = this.sessions.get(label);
    if (session) session.document = { ...document };
  }

  getSession(label: string): ReviewSession | undefined {
    return this.sessions.get(label);
  }

  hasSession(label: string): boolean {
    return this.sessions.has(label);
  }

  /** 按标签 / windowID / requestId 查会话；三者皆缺时回退到最近创建的会话。 */
  findSession(ref: SessionRef): ReviewSession | undefined {
    if (ref.label) {
      const byLabel = this.sessions.get(ref.label);
      if (byLabel) return byLabel;
    }
    if (ref.windowID) {
      for (const session of this.sessions.values()) {
        if (session.windowID === ref.windowID) return session;
      }
    }
    if (ref.requestId) {
      for (const session of this.sessions.values()) {
        if (session.requestId === ref.requestId) return session;
      }
      if (this.pendingReviews.has(ref.requestId)) {
        const pending = this.pendingReviews.get(ref.requestId);
        if (pending) return this.sessions.get(pending.label);
      }
    }
    if (!ref.label && !ref.windowID && !ref.requestId && this.sessions.size > 0) {
      return [...this.sessions.values()].at(-1);
    }
    return undefined;
  }

  /** 删除会话并释放其钉位槽位（挂起请求须先由调用方兑现）。 */
  removeSession(label: string): void {
    this.sessions.delete(label);
    this.pins.remove(label);
  }

  listSessions(): ReviewSession[] {
    return [...this.sessions.values()];
  }

  // ---------------------------------------------------------------------------
  // 挂起中的 review Promise
  // ---------------------------------------------------------------------------

  get pendingCount(): number {
    return this.pendingReviews.size;
  }

  hasPending(requestId: string): boolean {
    return this.pendingReviews.has(requestId);
  }

  /**
   * 登记一次挂起审阅：超时（timeoutMs）或 signal 取消时自动摘除并拒绝，
   * 正常兑现走 resolvePending。拒绝在外部 await 前先内部兜底，避免
   * 未处理拒绝告警（等待方仍会收到原始拒绝）。
   */
  registerPending(
    requestId: string,
    label: string,
    options: { timeoutMs?: number; signal?: AbortSignal } = {},
  ): Promise<ReviewResultWire> {
    const timeoutMs = options.timeoutMs ?? this.defaultTimeoutMs;
    const signal = options.signal;
    const promise = new Promise<ReviewResultWire>((resolve, reject) => {
      if (signal?.aborted) {
        reject(abortError());
        return;
      }
      const entry: PendingReview = {
        requestId,
        label,
        resolve,
        reject,
        timer: undefined,
        signal,
        onAbort: undefined,
      };
      if (timeoutMs > 0) {
        entry.timer = setTimeout(() => {
          this.rejectPending(requestId, timeoutError(timeoutMs));
        }, timeoutMs);
        const timer = entry.timer as unknown as { unref?: () => void };
        timer.unref?.();
      }
      if (signal) {
        entry.onAbort = () => {
          this.rejectPending(requestId, abortError());
        };
        signal.addEventListener("abort", entry.onAbort, { once: true });
      }
      this.pendingReviews.set(requestId, entry);
    });
    // 内部兜底：真实等待方稍后 await 同一 Promise 仍收到拒绝，仅抑制竞态告警。
    void promise.catch(() => undefined);
    return promise;
  }

  private detachPending(entry: PendingReview): void {
    if (entry.timer !== undefined) clearTimeout(entry.timer);
    if (entry.signal && entry.onAbort) {
      entry.signal.removeEventListener("abort", entry.onAbort);
    }
  }

  /** 兑现挂起请求（重复或未知 ID 返回 false）；同时解除会话与钉位状态的请求关联。 */
  resolvePending(requestId: string, result: ReviewResultWire): boolean {
    const entry = this.pendingReviews.get(requestId);
    if (!entry) return false;
    this.pendingReviews.delete(requestId);
    this.detachPending(entry);
    const session = this.sessions.get(entry.label);
    if (session && session.requestId === requestId) {
      session.requestId = null;
      session.document.requestId = null;
    }
    this.pins.syncRequestId(entry.label, null);
    entry.resolve(result);
    return true;
  }

  /** 以错误拒绝挂起请求并清理（超时、取消、停用共用）。 */
  rejectPending(requestId: string, error: Error): boolean {
    const entry = this.pendingReviews.get(requestId);
    if (!entry) return false;
    this.pendingReviews.delete(requestId);
    this.detachPending(entry);
    const session = this.sessions.get(entry.label);
    if (session && session.requestId === requestId) {
      session.requestId = null;
      session.document.requestId = null;
    }
    this.pins.syncRequestId(entry.label, null);
    entry.reject(error);
    return true;
  }

  /** 拒绝全部挂起请求（停用路径）。 */
  rejectAllPending(error: Error): void {
    for (const requestId of [...this.pendingReviews.keys()]) {
      this.rejectPending(requestId, error);
    }
  }

  // ---------------------------------------------------------------------------
  // 列表、状态与钉位委托
  // ---------------------------------------------------------------------------

  reviewList(): ReviewListItemWire[] {
    const nowMs = this.now();
    return this.listSessions()
      .sort((a, b) => a.createdAtMs - b.createdAtMs)
      .map((session) => {
        const pin = this.pins.ensure(session.label, {
          requestId: session.requestId,
          createdAt: Math.floor(session.createdAtMs / 1000),
          overLimit: session.overLimit,
        });
        const waitingSecs = Math.max(0, Math.floor((nowMs - session.createdAtMs) / 1000));
        return {
          label: session.label,
          title: session.document.title,
          pinned: pin.pinned,
          slot: pin.slot,
          degraded: pin.degraded,
          waiting_secs: waitingSecs,
          waitingSecs,
          state: session.requestId ? "待审阅" : "预览中",
        };
      });
  }

  status(): ReviewStatusWire {
    const windows = [...this.sessions.keys()];
    if (this.inboxWindowID) windows.push("inbox");
    windows.sort();
    return { running: this.active, windows, pending: this.pendingReviews.size };
  }

  /** 确保钉位表中有该会话的状态记录并返回线缆状态。 */
  pinStateWire(session: ReviewSession): PinStateWire {
    return this.pins.getWire(session.label, {
      requestId: session.requestId,
      createdAt: Math.floor(session.createdAtMs / 1000),
      overLimit: session.overLimit,
    });
  }
}
