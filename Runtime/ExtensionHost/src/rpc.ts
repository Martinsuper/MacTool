// Bidirectional JSON-RPC 2.0 channel over the Content-Length framing layer.
//
// - Inbound (host -> ext host) requests are dispatched to the handler
//   registered via setDispatcher/register; each request gets an
//   AbortController so `rpc.cancel` / `$/cancelRequest` can cancel it.
// - Outbound (ext host -> host) requests (extHost.inbound.*) are tracked
//   as pending promises and can likewise be cancelled by rpc.cancel.
// - Errors preserve the reserved RPC codes and structured `data` shape of
//   PlatformErrorKind (docs/unified-ts-plugin-platform-design.md §3.3).

export const ReservedRPCCode = {
  invalidState: 1001,
  permissionDenied: 1002,
  dependencyUnavailable: 1003,
  cancelled: 1004,
  deadlineExceeded: 1005,
  resourceExpired: 1006,
  quotaExceeded: 1007,
  outcomeUnknown: 1008,
  staleGeneration: 1009,
  businessFailure: 1100,
  revisionConflict: 1101,
} as const;

export type PlatformErrorKind = keyof typeof ReservedRPCCode;

const KIND_BY_CODE = new Map<number, PlatformErrorKind>(
  (Object.entries(ReservedRPCCode) as Array<[PlatformErrorKind, number]>).map(([kind, code]) => [code, kind]),
);

const KNOWN_KINDS = new Set<string>(Object.keys(ReservedRPCCode));

export type SideEffectOutcome = "none" | "committed" | "unknown";
export type RetryAdvice = "never" | "safe" | "afterUserAction";

export interface RpcErrorData {
  kind: string;
  operationID?: string;
  outcome: SideEffectOutcome;
  retry: RetryAdvice;
  details?: Record<string, unknown>;
}

export interface RpcErrorObject {
  code: number;
  message: string;
  data: RpcErrorData;
}

export class RpcError extends Error {
  readonly code: number;
  readonly data?: RpcErrorData;
  constructor(code: number, message: string, data?: RpcErrorData) {
    super(message);
    this.name = "RpcError";
    this.code = code;
    this.data = data;
  }
}

export interface PlatformErrorOptions {
  operationID?: string;
  outcome?: SideEffectOutcome;
  retry?: RetryAdvice;
  details?: Record<string, unknown>;
}

/** Build an RpcError carrying one of the reserved platform codes. */
export function platformError(
  kind: PlatformErrorKind,
  message: string,
  options: PlatformErrorOptions = {},
): RpcError {
  const data: RpcErrorData = {
    kind,
    outcome: options.outcome ?? "none",
    retry: options.retry ?? "never",
  };
  if (options.operationID !== undefined) data.operationID = options.operationID;
  if (options.details !== undefined) data.details = options.details;
  return new RpcError(ReservedRPCCode[kind], message, data);
}

export function isAbortError(err: unknown): boolean {
  if (err instanceof Error) {
    if (err.name === "AbortError") return true;
    const code = (err as { code?: unknown }).code;
    // DOMException AbortError numeric code 20 (as seen on some runtimes).
    if (code === 20) return true;
  }
  return false;
}

function asRecord(value: unknown): Record<string, unknown> | null {
  return value !== null && typeof value === "object" && !Array.isArray(value)
    ? (value as Record<string, unknown>)
    : null;
}

function kindForCode(code: number, fallback: PlatformErrorKind): PlatformErrorKind {
  return KIND_BY_CODE.get(code) ?? fallback;
}

/**
 * Map any thrown value to a wire error object, preserving reserved codes
 * and structured data when the value already carries them. Stack traces
 * and private paths are never forwarded.
 */
export function toRpcErrorObject(err: unknown, operationID?: string): RpcErrorObject {
  let code: number = ReservedRPCCode.businessFailure;
  let kind: string = "businessFailure";
  let outcome: SideEffectOutcome = "none";
  let retry: RetryAdvice = "never";
  let details: Record<string, unknown> | undefined;
  let message: string;

  if (err instanceof RpcError) {
    code = err.code;
    kind = err.data?.kind ?? kindForCode(code, "businessFailure");
    outcome = err.data?.outcome ?? "none";
    retry = err.data?.retry ?? "never";
    details = err.data?.details;
    message = err.message;
  } else if (isAbortError(err)) {
    code = ReservedRPCCode.cancelled;
    kind = "cancelled";
    message = err instanceof Error && err.message ? err.message : "operation cancelled";
  } else {
    const record = asRecord(err);
    const rawCode = record?.code;
    const rawKind = record?.kind;
    if (typeof rawKind === "string" && KNOWN_KINDS.has(rawKind)) {
      kind = rawKind;
      code = ReservedRPCCode[rawKind as PlatformErrorKind];
    } else if (typeof rawCode === "number" && Number.isFinite(rawCode)) {
      code = rawCode;
      kind = kindForCode(rawCode, "businessFailure");
    }
    const rawData = asRecord(record?.data);
    if (rawData) {
      if (typeof rawData.kind === "string") kind = rawData.kind;
      if (rawData.outcome === "committed" || rawData.outcome === "unknown" || rawData.outcome === "none") {
        outcome = rawData.outcome;
      }
      if (
        rawData.retry === "never" ||
        rawData.retry === "safe" ||
        rawData.retry === "afterUserAction"
      ) {
        retry = rawData.retry;
      }
      const rawDetails = asRecord(rawData.details);
      if (rawDetails) details = rawDetails;
    }
    if (err instanceof Error) {
      message = err.message || err.name || "plugin error";
    } else if (typeof err === "string" && err.length > 0) {
      message = err;
    } else if (typeof record?.message === "string" && record.message.length > 0) {
      message = record.message;
    } else {
      message = "plugin error";
    }
  }

  const data: RpcErrorData = { kind, outcome, retry };
  const opID = operationID ?? (err instanceof RpcError ? err.data?.operationID : undefined);
  if (opID !== undefined) data.operationID = opID;
  if (details !== undefined) data.details = details;
  return { code, message: message.slice(0, 1024), data };
}

export type JsonRpcId = string | number;

export interface RpcRequestContext {
  signal: AbortSignal;
  requestID: JsonRpcId | null;
  method: string;
  isNotification: boolean;
}

export type RpcHandler = (params: unknown, ctx: RpcRequestContext) => Promise<unknown> | unknown;

interface PendingOutbound {
  method: string;
  resolve: (value: unknown) => void;
  reject: (err: unknown) => void;
}

export class RpcChannel {
  private readonly handlers = new Map<string, RpcHandler>();
  private dispatcher: RpcHandler | undefined;
  private readonly pending = new Map<string, PendingOutbound>();
  private readonly inboundControllers = new Map<string, AbortController>();
  private nextId = 1;
  private closed = false;

  constructor(
    private readonly write: (payload: string) => Promise<void>,
    private readonly log: (message: string) => void = (message) => console.error(message),
  ) {}

  /** Register a handler for one method. */
  register(method: string, handler: RpcHandler): void {
    this.handlers.set(method, handler);
  }

  /** Fallback handler receiving (method via ctx, params, ctx) for all methods. */
  setDispatcher(handler: (method: string, params: unknown, ctx: RpcRequestContext) => Promise<unknown> | unknown): void {
    this.dispatcher = (params, ctx) => handler(ctx.method, params, ctx);
  }

  get isClosed(): boolean {
    return this.closed;
  }

  /** Send a request to the host and await its response. */
  async request(method: string, params?: unknown): Promise<unknown> {
    if (this.closed) {
      throw platformError("cancelled", "extension host channel is closed");
    }
    const id = `ext-host-${this.nextId++}`;
    const promise = new Promise<unknown>((resolve, reject) => {
      this.pending.set(id, { method, resolve, reject });
    });
    try {
      await this.write(JSON.stringify({ jsonrpc: "2.0", id, method, params: params ?? null }));
    } catch (err) {
      this.pending.delete(id);
      throw err;
    }
    return promise;
  }

  /** Send a request but return its full result envelope ({operationID, output} etc.) untouched. */
  async requestRaw(method: string, params?: unknown): Promise<unknown> {
    return this.request(method, params);
  }

  async notify(method: string, params?: unknown): Promise<void> {
    if (this.closed) return;
    await this.write(JSON.stringify({ jsonrpc: "2.0", method, params: params ?? null }));
  }

  /**
   * Cancel a request by id: aborts an inbound handler controller and/or
   * rejects a pending outbound request. Returns true if anything matched.
   */
  cancelRequest(id: JsonRpcId | string, reason?: string): boolean {
    const key = String(id);
    let matched = false;
    const controller = this.inboundControllers.get(key);
    if (controller) {
      controller.abort(reason ?? "cancelled by rpc.cancel");
      matched = true;
    }
    const pending = this.pending.get(key);
    if (pending) {
      this.pending.delete(key);
      pending.reject(platformError("cancelled", reason ?? "request cancelled by rpc.cancel"));
      matched = true;
    }
    return matched;
  }

  /** Reject every pending outbound request (used on stdin EOF / shutdown). */
  rejectAllPending(err: unknown): void {
    for (const [id, pending] of this.pending) {
      pending.reject(err);
      this.pending.delete(id);
    }
  }

  close(): void {
    this.closed = true;
    for (const controller of this.inboundControllers.values()) {
      controller.abort("extension host channel closed");
    }
    this.inboundControllers.clear();
    this.rejectAllPending(platformError("cancelled", "extension host channel closed"));
  }

  /**
   * Handle one decoded payload. Requests are dispatched without blocking
   * the caller so pipelined messages (e.g. task.cancel while a long
   * command runs) are processed concurrently.
   */
  async handleMessage(payload: string): Promise<void> {
    let message: unknown;
    try {
      message = JSON.parse(payload);
    } catch {
      this.log("[extension-host] dropping frame with invalid JSON payload");
      await this.safeWrite({ jsonrpc: "2.0", id: null, error: { code: -32700, message: "parse error" } }).catch(() => undefined);
      return;
    }
    const msg = asRecord(message);
    if (!msg) {
      this.log("[extension-host] dropping non-object JSON-RPC message");
      return;
    }
    const id = msg.id as JsonRpcId | undefined;
    const hasId = id !== undefined && id !== null;

    if (typeof msg.method === "string") {
      const method = msg.method;
      if (method === "rpc.cancel" || method === "$/cancelRequest") {
        this.handleCancelMessage(msg.params);
        if (hasId) {
          await this.safeWrite({ jsonrpc: "2.0", id, result: { ok: true } });
        }
        return;
      }
      void this.dispatch(method, msg.params, hasId ? (id as JsonRpcId) : null, !hasId);
      return;
    }

    // Response to one of our outbound requests.
    if (hasId) {
      const key = String(id);
      const pending = this.pending.get(key);
      if (!pending) return;
      this.pending.delete(key);
      const error = asRecord(msg.error);
      if (error) {
        const code = typeof error.code === "number" ? error.code : -32000;
        const text = typeof error.message === "string" ? error.message : "host request failed";
        const data = asRecord(error.data) as unknown as RpcErrorData | undefined;
        pending.reject(new RpcError(code, text, data));
      } else {
        pending.resolve(msg.result ?? null);
      }
    }
  }

  private handleCancelMessage(params: unknown): void {
    const record = asRecord(params);
    const target =
      record?.requestID ?? record?.requestId ?? record?.id ?? record?.targetID ?? record?.targetId;
    if (typeof target === "string" || typeof target === "number") {
      const reason = typeof record?.reason === "string" ? record.reason : undefined;
      this.cancelRequest(target, reason);
    } else {
      this.log("[extension-host] rpc.cancel without a target request id was ignored");
    }
  }

  private async dispatch(
    method: string,
    params: unknown,
    requestID: JsonRpcId | null,
    isNotification: boolean,
  ): Promise<void> {
    const handler = this.handlers.get(method) ?? this.dispatcher;
    if (!handler) {
      if (!isNotification) {
        await this.safeWrite({
          jsonrpc: "2.0",
          id: requestID,
          error: {
            code: -32601,
            message: `method not found: ${method}`,
            data: { kind: "invalidState", outcome: "none", retry: "never" } satisfies RpcErrorData,
          },
        });
      } else {
        this.log(`[extension-host] ignoring unknown notification ${method}`);
      }
      return;
    }

    const controller = new AbortController();
    const key = requestID === null ? null : String(requestID);
    if (key !== null) this.inboundControllers.set(key, controller);
    const ctx: RpcRequestContext = { signal: controller.signal, requestID, method, isNotification };
    try {
      const result = await handler(params, ctx);
      if (!isNotification && requestID !== null) {
        await this.safeWrite({ jsonrpc: "2.0", id: requestID, result: result ?? null });
      }
    } catch (err) {
      if (!isNotification && requestID !== null) {
        await this.safeWrite({
          jsonrpc: "2.0",
          id: requestID,
          error: toRpcErrorObject(err),
        });
      } else {
        this.log(`[extension-host] notification ${method} failed: ${err instanceof Error ? err.message : String(err)}`);
      }
    } finally {
      if (key !== null && this.inboundControllers.get(key) === controller) {
        this.inboundControllers.delete(key);
      }
    }
  }

  private async safeWrite(message: unknown): Promise<void> {
    if (this.closed && asRecord(message)?.method !== undefined) return;
    await this.write(JSON.stringify(message));
  }
}
