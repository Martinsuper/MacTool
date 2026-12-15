// PassVault pv-ipc 客户端：零外部依赖的 Node.js Unix Domain Socket 客户端。
//
// 协议（与 Rust 内核 `pv-ipc` 一致）：同一条连接上每行一个 JSON 对象。
//   请求  {"id":N,"method":"item_list","params":{...}}\n
//   响应  {"id":N,"ok":true,"result":...}\n
//         {"id":N,"ok":false,"error":"..."}\n
//
// socket 路径按优先级探测（与 Swift 侧 PassVaultPaths.socketPath 同口径）：
//   1. 环境变量 MACTOOL_PASSVAULT_SOCKET（显式指定，始终最优先）；
//   2. ~/Library/Application Support/MacTool-Data/plugins/com.mactool.feature.passvault/pwbd.sock
//      —— 仅当完整路径字节数 ≤ 100 时可用（macOS sun_path 上限 104 字节含 NUL）；
//   3. ~/Library/Application Support/passvault/pwbd.sock（旧版短路径回退）。
//
// 连接策略：惰性建立一条持久连接并按顺序 ID 多路复用；连接失败（含路径变化、
// 对端关闭）时自动重连并重新按优先级探测候选路径；全部候选都不可达时抛
// PvIpcUnavailableError（带完整引导文案），绝不让 Extension Host 崩溃。

import net from "node:net";
import os from "node:os";
import path from "node:path";

/** 本插件 ID（命令 ID 前缀）。 */
export const PLUGIN_ID = "com.mactool.ts.passvault";

/** 存量 Swift 插件 ID（socket 默认路径与之对齐）。 */
export const LEGACY_PLUGIN_ID = "com.mactool.feature.passvault";

/** 显式 socket 路径环境变量。 */
export const SOCKET_ENV = "MACTOOL_PASSVAULT_SOCKET";

/** 默认单请求超时（毫秒）。解锁/披露等可能等待用户交互的调用方应显式放宽。 */
export const DEFAULT_TIMEOUT_MS = 30_000;

/** macOS UDS sun_path 安全上限（字节数 ≤100 时才使用插件数据目录路径）。 */
export const MAX_PREFERRED_SOCKET_BYTES = 100;

/** 清单命令后缀 → pv-ipc 方法名：连字符还原为下划线（如 item-list → item_list）。 */
export function ipcMethodName(suffix: string): string {
  return suffix.replace(/-/g, "_");
}

/**
 * 从命令 ID 或后缀中提取连字符后缀：
 * - 完整 ID `com.mactool.ts.passvault.item-list` → `item-list`；
 * - 存量插件 ID 前缀同理；
 * - 其余含 `.` 的字符串取最后一段；
 * - 裸后缀（含下划线形式）原样返回。
 */
export function commandSuffix(commandIDOrSuffix: string): string {
  const prefixes = [`${PLUGIN_ID}.`, `${LEGACY_PLUGIN_ID}.`];
  for (const prefix of prefixes) {
    if (commandIDOrSuffix.startsWith(prefix)) {
      return commandIDOrSuffix.slice(prefix.length);
    }
  }
  const lastDot = commandIDOrSuffix.lastIndexOf(".");
  return lastDot >= 0 ? commandIDOrSuffix.slice(lastDot + 1) : commandIDOrSuffix;
}

/** 任意形式的命令标识 → pv-ipc 方法名（下划线）。 */
export function toIpcMethod(commandIDOrSuffixOrMethod: string): string {
  return ipcMethodName(commandSuffix(commandIDOrSuffixOrMethod));
}

export interface SocketCandidatesOptions {
  /** 环境变量读取面（缺省 process.env）。 */
  env?: Record<string, string | undefined>;
  /** 家目录（缺省 os.homedir()）。 */
  homeDir?: string;
}

/**
 * 按优先级返回 socket 候选路径（环境变量 → 插件数据目录（≤100 字节）→ 旧版目录）。
 * 返回值不会为空：显式路径与旧版短路径始终在列（去重保序）。
 */
export function resolveSocketCandidates(options: SocketCandidatesOptions = {}): string[] {
  const env = options.env ?? process.env;
  const home = options.homeDir ?? os.homedir();
  const appSupport = path.join(home, "Library", "Application Support");
  const candidates: string[] = [];

  const explicit = env[SOCKET_ENV]?.trim();
  if (explicit) candidates.push(explicit);

  const preferred = path.join(
    appSupport,
    "MacTool-Data",
    "plugins",
    LEGACY_PLUGIN_ID,
    "pwbd.sock",
  );
  if (Buffer.byteLength(preferred, "utf8") <= MAX_PREFERRED_SOCKET_BYTES) {
    candidates.push(preferred);
  }

  const legacy = path.join(appSupport, "passvault", "pwbd.sock");
  candidates.push(legacy);

  return [...new Set(candidates)];
}

/** 守护进程不可达：socket 文件缺失、连接被拒或全部候选探测失败。 */
export class PvIpcUnavailableError extends Error {
  readonly code = "PV_IPC_UNAVAILABLE";
  /** 实际尝试过的候选路径（按优先级）。 */
  readonly candidates: string[];
  /** 底层连接错误原文（最后一次失败）。 */
  readonly causeMessage: string;

  constructor(candidates: string[], causeMessage: string) {
    super(
      `无法连接 PassVault 守护进程 pwbd.sock（已尝试：${candidates.join("、") || "（无候选路径）"}）。` +
        `请先在 MacTool 中打开原密码库插件并解锁保险库（它同时兼任 pwbd 守护进程），` +
        `或设置环境变量 ${SOCKET_ENV} 指向正在监听的 pwbd.sock。` +
        `原始错误：${causeMessage}`,
    );
    this.name = "PvIpcUnavailableError";
    this.candidates = candidates;
    this.causeMessage = causeMessage;
  }
}

/** pv-ipc 远端业务错误（响应 ok=false）：error 原文透传。 */
export class PvIpcRemoteError extends Error {
  readonly code = "PV_IPC_REMOTE_ERROR";
  /** 对应的 pv-ipc 方法名（下划线）。 */
  readonly method: string;
  /** 远端 error 原始值（字符串或结构化对象）。 */
  readonly remoteError: unknown;

  constructor(method: string, remoteError: unknown) {
    super(
      typeof remoteError === "string"
        ? remoteError
        : `PassVault 远端错误（${method}）：${safeStringify(remoteError)}`,
    );
    this.name = "PvIpcRemoteError";
    this.method = method;
    this.remoteError = remoteError;
  }
}

/** 单次请求超时。 */
export class PvIpcTimeoutError extends Error {
  readonly code = "PV_IPC_TIMEOUT";
  readonly method: string;
  readonly timeoutMs: number;

  constructor(method: string, timeoutMs: number) {
    super(`PassVault 守护进程请求超时（${method}，${timeoutMs}ms 内未收到响应）`);
    this.name = "PvIpcTimeoutError";
    this.method = method;
    this.timeoutMs = timeoutMs;
  }
}

function safeStringify(value: unknown): string {
  try {
    return JSON.stringify(value) ?? String(value);
  } catch {
    return String(value);
  }
}

interface PendingRequest {
  id: number;
  method: string;
  resolve: (value: unknown) => void;
  reject: (error: Error) => void;
  timer: ReturnType<typeof setTimeout>;
}

export interface PvIpcClientOptions extends SocketCandidatesOptions {
  /** 显式 socket 路径（优先于环境变量与默认候选；主要用于测试）。 */
  socketPath?: string;
  /** 显式候选路径列表（按序探测；缺省时每次重连按 resolveSocketCandidates 实时计算）。 */
  socketCandidates?: string[];
  /** 默认单请求超时毫秒数（缺省 30000）。 */
  timeoutMs?: number;
}

export interface PvIpcRequestOptions {
  /** 本次请求超时毫秒数（覆盖客户端默认值）。 */
  timeoutMs?: number;
}

/**
 * pv-ipc 换行 JSON 客户端。同一实例可并发发多条请求，响应按顺序 ID 分发；
 * 也可串行 await。调用方须在插件停用时调用 close() 释放连接。
 */
export class PvIpcClient {
  readonly #options: PvIpcClientOptions;
  readonly #defaultTimeoutMs: number;
  #socket: net.Socket | null = null;
  /** 当前连接实际命中的 socket 路径（null 表示尚未连接）。 */
  #connectedPath: string | null = null;
  /** 正在建立的连接（去重并发 ensureConnection）。 */
  #connecting: Promise<net.Socket> | null = null;
  #buffer = Buffer.alloc(0);
  #nextId = 1;
  #pending = new Map<number, PendingRequest>();

  constructor(options: PvIpcClientOptions = {}) {
    this.#options = options;
    this.#defaultTimeoutMs = options.timeoutMs ?? DEFAULT_TIMEOUT_MS;
  }

  /** 当前按优先级计算出的候选路径（每次实时计算，反映最新环境变量）。 */
  get candidates(): string[] {
    return this.#currentCandidates();
  }

  /** 已连接路径；未连接时为当前第一候选。 */
  get socketPath(): string {
    return this.#connectedPath ?? this.#currentCandidates()[0] ?? "";
  }

  #currentCandidates(): string[] {
    if (this.#options.socketPath) return [this.#options.socketPath];
    if (this.#options.socketCandidates && this.#options.socketCandidates.length > 0) {
      return [...this.#options.socketCandidates];
    }
    return resolveSocketCandidates({ env: this.#options.env, homeDir: this.#options.homeDir });
  }

  /**
   * 发一条 pv-ipc 请求并等待结果。
   * @param methodOrSuffix pv-ipc 方法名（item_list）、连字符后缀（item-list）
   *        或完整命令 ID（com.mactool.ts.passvault.item-list），均会被归一化。
   * @param params 请求参数对象（缺省空对象）。
   */
  async request(
    methodOrSuffix: string,
    params: Record<string, unknown> = {},
    options: PvIpcRequestOptions = {},
  ): Promise<unknown> {
    const method = toIpcMethod(methodOrSuffix);
    const timeoutMs = options.timeoutMs ?? this.#defaultTimeoutMs;
    const socket = await this.#ensureConnected();
    const id = this.#nextId++;

    return new Promise<unknown>((resolve, reject) => {
      const timer = setTimeout(() => {
        this.#pending.delete(id);
        reject(new PvIpcTimeoutError(method, timeoutMs));
      }, timeoutMs);
      // 长等待（Touch ID 弹窗）时不要让定时器单独把进程吊住由 socket 决定即可；
      // 但保持引用以便超时必达（不 unref，避免测试进程提前退出掩盖超时）。
      this.#pending.set(id, { id, method, resolve, reject, timer });

      const line = `${JSON.stringify({ id, method, params: params ?? {} })}\n`;
      socket.write(line, (err) => {
        if (err) {
          this.#pending.delete(id);
          clearTimeout(timer);
          reject(
            new PvIpcUnavailableError(
              this.#currentCandidates(),
              err instanceof Error ? err.message : String(err),
            ),
          );
        }
      });
    });
  }

  /** 以命令后缀/完整命令 ID 发送（request 的别名，语义更贴近插件命令层）。 */
  async callCommand(
    commandIDOrSuffix: string,
    params: Record<string, unknown> = {},
    options: PvIpcRequestOptions = {},
  ): Promise<unknown> {
    return this.request(commandIDOrSuffix, params, options);
  }

  /** 关闭连接并拒绝全部在途请求（插件停用时调用）。此后仍可再次请求并重连。 */
  close(): void {
    this.#teardown(new PvIpcUnavailableError(this.#currentCandidates(), "客户端已关闭"));
    const socket = this.#socket;
    this.#socket = null;
    this.#connectedPath = null;
    this.#buffer = Buffer.alloc(0);
    try {
      socket?.destroy();
    } catch {
      /* 已关闭 */
    }
  }

  #teardown(error: Error): void {
    for (const pending of this.#pending.values()) {
      clearTimeout(pending.timer);
      pending.reject(error);
    }
    this.#pending.clear();
  }

  async #ensureConnected(): Promise<net.Socket> {
    const candidates = this.#currentCandidates();
    const desiredFirst = candidates[0];
    // 已连接且命中的正是当前第一候选：直接复用；路径环境变了则重连到新路径。
    if (this.#socket && !this.#socket.destroyed && this.#connectedPath === desiredFirst) {
      return this.#socket;
    }
    if (this.#socket) {
      this.#socket.destroy();
      this.#socket = null;
      this.#connectedPath = null;
      this.#buffer = Buffer.alloc(0);
    }
    if (this.#connecting) return this.#connecting;

    const attempt = this.#connectCandidates(candidates);
    this.#connecting = attempt;
    try {
      return await attempt;
    } finally {
      if (this.#connecting === attempt) this.#connecting = null;
    }
  }

  async #connectCandidates(candidates: string[]): Promise<net.Socket> {
    let lastError = "未知连接错误";
    for (const socketPath of candidates) {
      try {
        return await this.#connectOne(socketPath);
      } catch (err) {
        lastError = err instanceof Error ? err.message : String(err);
      }
    }
    throw new PvIpcUnavailableError(candidates, lastError);
  }

  #connectOne(socketPath: string): Promise<net.Socket> {
    return new Promise<net.Socket>((resolve, reject) => {
      const socket = net.createConnection({ path: socketPath });
      const onError = (err: Error): void => {
        cleanup();
        reject(err);
      };
      const onConnect = (): void => {
        cleanup();
        this.#socket = socket;
        this.#connectedPath = socketPath;
        this.#buffer = Buffer.alloc(0);
        socket.on("data", (chunk: Buffer) => this.#onData(chunk));
        socket.on("close", () => this.#onSocketClosed());
        socket.on("error", (err: Error) => this.#onSocketError(err));
        resolve(socket);
      };
      const cleanup = (): void => {
        socket.removeListener("error", onError);
        socket.removeListener("connect", onConnect);
      };
      socket.once("error", onError);
      socket.once("connect", onConnect);
    });
  }

  #onSocketClosed(): void {
    if (this.#socket) {
      this.#socket = null;
      this.#connectedPath = null;
      this.#buffer = Buffer.alloc(0);
    }
    this.#teardown(
      new PvIpcUnavailableError(this.#currentCandidates(), "守护进程连接已关闭"),
    );
  }

  #onSocketError(err: Error): void {
    // 'error' 后必跟 'close'，由 close 统一拒绝在途请求；此处仅保留连接清理。
    if (this.#socket) {
      this.#socket = null;
      this.#connectedPath = null;
    }
    void err;
  }

  #onData(chunk: Buffer): void {
    this.#buffer = Buffer.concat([this.#buffer, chunk]);
    for (;;) {
      const nl = this.#buffer.indexOf(0x0a);
      if (nl < 0) return;
      const lineBytes = this.#buffer.subarray(0, nl);
      this.#buffer = this.#buffer.subarray(nl + 1);
      if (lineBytes.length === 0) continue;
      let message: unknown;
      try {
        message = JSON.parse(lineBytes.toString("utf8")) as unknown;
      } catch {
        // 无 ID 可匹配的坏行直接丢弃，不毒化后续响应。
        continue;
      }
      this.#onLine(message);
    }
  }

  #onLine(message: unknown): void {
    if (typeof message !== "object" || message === null || Array.isArray(message)) return;
    const record = message as Record<string, unknown>;
    const id = record.id;
    if (typeof id !== "number" && typeof id !== "string") return;
    const pending = this.#pending.get(Number(id));
    if (!pending) return; // 迟到/重复响应：忽略。
    this.#pending.delete(pending.id);
    clearTimeout(pending.timer);
    if (record.ok === true) {
      pending.resolve(record.result ?? null);
    } else {
      pending.reject(new PvIpcRemoteError(pending.method, record.error ?? "未知远程错误"));
    }
  }
}

/** 工厂便捷函数。 */
export function createPvIpcClient(options: PvIpcClientOptions = {}): PvIpcClient {
  return new PvIpcClient(options);
}
