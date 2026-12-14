// @mactool/sdk 主入口：`definePlugin`、`ui` DSL、`createMacToolAPI` 与全部类型。
//
// 插件唯一入口约定：
//   import { definePlugin } from "@mactool/sdk";
//   export default definePlugin({ commands: { "<commandID>": async (input, ctx) => … } });
//
// MacToolAPI 的每次能力调用都通过宿主注入的 MacToolBridge 转发，
// 能力 ID 严格使用 StandardCapabilityID 的 kebab-case 字面量。

import {
  StandardCapabilityID,
  ALL_STANDARD_CAPABILITY_IDS,
} from "./types.js";
import type {
  ApprovalRequestInput,
  AuthAPI,
  CapabilityInvokeRequest,
  ClipboardAPI,
  ClipboardWriteInput,
  CommandContext,
  CommandHandler,
  CreateMacToolAPIOptions,
  DialogSaveFileInput,
  FilesAPI,
  HttpAPI,
  HttpFetchInput,
  InteractiveUIEvent,
  InteractiveUIView,
  JsonObject,
  JsonValue,
  MacToolAPI,
  MacToolBridge,
  MacToolBridgeLike,
  MCPToolEntry,
  MCPToolHandler,
  NetworkAPI,
  NetworkEgressOutput,
  OperationWireContext,
  PluginCommands,
  PluginContext,
  PluginDefinition,
  PluginLogger,
  PluginMCPTools,
  PluginServices,
  ProcessAPI,
  ProcessExecInput,
  ProcessExecOutput,
  SecretGetOutput,
  SecretsAPI,
  ServiceHandler,
  SettingsAPI,
  SettingsSnapshot,
  SettingsUpdateRequest,
  SettingsUpdateResult,
  StatusBarAPI,
  StorageAPI,
  StorageKVAPI,
  SystemAPI,
  UiAPI,
  WebViewCloseInput,
} from "./types.js";
import { ui } from "./ui.js";

export { ui, action } from "./ui.js";
export {
  StandardCapabilityID,
  CAPABILITY_IDS,
  ALL_STANDARD_CAPABILITY_IDS,
} from "./types.js";
export type * from "./types.js";

// ---------------------------------------------------------------------------
// 小工具
// ---------------------------------------------------------------------------

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

/** 去掉值为 undefined 的键（保留 null —— `value: null` 是合法 JSON 值）。 */
function cleanDefined<T extends Record<string, unknown>>(source: T): Record<string, unknown> {
  const out: Record<string, unknown> = {};
  for (const [key, value] of Object.entries(source)) {
    if (value !== undefined) out[key] = value;
  }
  return out;
}

function requireNonEmptyString(value: unknown, field: string): string {
  if (typeof value !== "string" || value.length === 0) {
    throw new TypeError(`MacToolAPI.${field} 必须为非空字符串`);
  }
  return value;
}

const BASE64_ALPHABET =
  "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

/** UTF-8 编码任意 JS 字符串为字节数组（不依赖 TextEncoder/Buffer 全局）。 */
function utf8Bytes(text: string): number[] {
  const bytes: number[] = [];
  for (const char of text) {
    const cp = char.codePointAt(0) as number;
    if (cp < 0x80) {
      bytes.push(cp);
    } else if (cp < 0x800) {
      bytes.push(0xc0 | (cp >> 6), 0x80 | (cp & 0x3f));
    } else if (cp < 0x10000) {
      bytes.push(0xe0 | (cp >> 12), 0x80 | ((cp >> 6) & 0x3f), 0x80 | (cp & 0x3f));
    } else {
      bytes.push(
        0xf0 | (cp >> 18),
        0x80 | ((cp >> 12) & 0x3f),
        0x80 | ((cp >> 6) & 0x3f),
        0x80 | (cp & 0x3f),
      );
    }
  }
  return bytes;
}

function bytesToBase64(bytes: Iterable<number>): string {
  let out = "";
  let acc = 0;
  let bits = 0;
  for (const byte of bytes) {
    acc = (acc << 8) | (byte & 0xff);
    bits += 8;
    while (bits >= 6) {
      bits -= 6;
      out += BASE64_ALPHABET[(acc >> bits) & 0x3f];
    }
  }
  if (bits > 0) {
    out += BASE64_ALPHABET[(acc << (6 - bits)) & 0x3f];
    while (out.length % 4 !== 0) out += "=";
  }
  return out;
}

export function encodeBase64(data: string | Uint8Array): string {
  if (typeof data === "string") return bytesToBase64(utf8Bytes(data));
  return bytesToBase64(data as Iterable<number>);
}

function unwrapCapabilityResult(raw: unknown): unknown {
  // 桥可能返回线缆 CapabilityRequestResult { operationID, output }，也可能返回原始输出。
  if (
    isRecord(raw) &&
    "output" in raw &&
    "operationID" in raw &&
    Object.keys(raw).length === 2
  ) {
    return raw.output;
  }
  return raw;
}

// ---------------------------------------------------------------------------
// createMacToolAPI：桥接适配 + 能力门面实现
// ---------------------------------------------------------------------------

interface ResolvedBridge {
  invokeCapability: (
    capabilityID: string,
    input: JsonValue,
    context?: OperationWireContext,
  ) => Promise<unknown>;
  settingsSnapshot: (route: string) => Promise<{ revision: number; values: Record<string, JsonValue>; route?: string }>;
  settingsUpdate: (request: SettingsUpdateRequest) => Promise<SettingsUpdateResult>;
  uiUpdate?: MacToolBridge["uiUpdate"];
}

function resolveBridge(bridge: MacToolBridgeLike): ResolvedBridge {
  if (!isRecord(bridge)) {
    throw new TypeError("createMacToolAPI 需要宿主桥接对象（MacToolBridge）");
  }
  const anyBridge = bridge as MacToolBridgeLike & Record<string, unknown>;
  const callFn: ((method: string, params: unknown) => Promise<unknown>) | undefined =
    typeof anyBridge.call === "function"
      ? (anyBridge.call as (method: string, params: unknown) => Promise<unknown>)
      : undefined;

  const invokeCapability: ResolvedBridge["invokeCapability"] = async (capabilityID, input, context) => {
    const primary =
      (typeof anyBridge.invokeCapability === "function" ? anyBridge.invokeCapability : undefined) ??
      (typeof anyBridge.capability === "function" ? anyBridge.capability : undefined) ??
      (typeof anyBridge.requestCapability === "function" ? anyBridge.requestCapability : undefined);
    if (primary) return primary(capabilityID, input, context);
    if (callFn) {
      return callFn("extHost.inbound.capability", { capabilityID, input });
    }
    throw new Error(
      "MacTool bridge 未提供 invokeCapability（或 capability/call），无法调用能力 " + capabilityID,
    );
  };

  const settingsSnapshot: ResolvedBridge["settingsSnapshot"] = async (route) => {
    if (typeof anyBridge.settingsSnapshot === "function") {
      return anyBridge.settingsSnapshot(route);
    }
    if (callFn) {
      const raw = await callFn("extHost.inbound.settingsSnapshot", { route });
      return raw as { revision: number; values: Record<string, JsonValue> };
    }
    throw new Error("MacTool bridge 未提供 settingsSnapshot，无法读取设置");
  };

  const settingsUpdate: ResolvedBridge["settingsUpdate"] = async (request) => {
    if (typeof anyBridge.settingsUpdate === "function") {
      return anyBridge.settingsUpdate(request);
    }
    if (callFn) {
      const raw = await callFn("extHost.inbound.settingsUpdate", request);
      return raw as SettingsUpdateResult;
    }
    throw new Error("MacTool bridge 未提供 settingsUpdate，无法写入设置");
  };

  return {
    invokeCapability,
    settingsSnapshot,
    settingsUpdate,
    uiUpdate: typeof anyBridge.uiUpdate === "function" ? (anyBridge.uiUpdate as MacToolBridge["uiUpdate"]) : undefined,
  };
}

/**
 * 由宿主桥接层构造 MacToolAPI。Extension Host 运行时在激活/每操作时调用；
 * 测试可用 mock bridge 验证能力 ID 与输入。
 */
export function createMacToolAPI(
  bridge: MacToolBridge | MacToolBridgeLike,
  options: CreateMacToolAPIOptions = {},
): MacToolAPI {
  const resolved = resolveBridge(bridge);
  const boundContext = options.context ?? options.operationContext;

  async function invoke<Output>(
    capabilityID: string,
    input: JsonValue,
    context?: OperationWireContext,
  ): Promise<Output> {
    const raw = await resolved.invokeCapability(capabilityID, input, context ?? boundContext);
    return unwrapCapabilityResult(raw) as Output;
  }

  const clipboard: ClipboardAPI = {
    read: () => invoke(StandardCapabilityID.clipboardRead, {}),
    write: (input) => {
      const wire = typeof input === "string" ? { text: input } : cleanDefined({ ...input });
      return invoke(StandardCapabilityID.clipboardWrite, wire as JsonValue);
    },
  };

  const uiApi: UiAPI = {
    hud: (input) =>
      invoke(
        StandardCapabilityID.uiHud,
        (typeof input === "string" ? { message: input } : cleanDefined({ ...input })) as JsonValue,
      ),
    toast: (input) =>
      invoke(
        StandardCapabilityID.uiToast,
        (typeof input === "string" ? { title: input } : cleanDefined({ ...input })) as JsonValue,
      ),
    renderView: (input) => {
      const wire = isInteractiveView(input)
        ? { view: input }
        : cleanDefined({ ...(input as unknown as Record<string, unknown>) });
      return invoke(StandardCapabilityID.uiViewRender, wire as JsonValue);
    },
    updateView: (async (a: unknown, b?: unknown) => {
      if (typeof a === "string") {
        const viewSessionID = requireNonEmptyString(a, "ui.updateView.viewSessionID");
        return invoke(StandardCapabilityID.uiViewUpdate, {
          viewSessionID,
          view: b as InteractiveUIView,
        } as unknown as JsonValue);
      }
      const input = a as { viewSessionID: string; view: InteractiveUIView };
      return invoke(StandardCapabilityID.uiViewUpdate, cleanDefined({ ...input }) as JsonValue);
    }) as UiAPI["updateView"],
    openWebView: (input) =>
      invoke(StandardCapabilityID.uiWebviewOpen, cleanDefined({ ...input }) as JsonValue),
    postWebViewMessage: (async (a: unknown, b?: unknown, c?: unknown) => {
      if (typeof a === "string") {
        const wire: Record<string, unknown> = {
          windowID: requireNonEmptyString(a, "ui.postWebViewMessage.windowID"),
          event: requireNonEmptyString(b, "ui.postWebViewMessage.event"),
        };
        if (c !== undefined) wire.payload = c;
        return invoke(StandardCapabilityID.uiWebviewPostMessage, wire as JsonValue);
      }
      return invoke(
        StandardCapabilityID.uiWebviewPostMessage,
        cleanDefined({ ...(a as Record<string, unknown>) }) as JsonValue,
      );
    }) as UiAPI["postWebViewMessage"],
    closeWebView: async (input) => {
      const wire =
        typeof input === "string"
          ? { windowID: requireNonEmptyString(input, "ui.closeWebView.windowID") }
          : { windowID: requireNonEmptyString((input as WebViewCloseInput).windowID, "ui.closeWebView.windowID") };
      return invoke(StandardCapabilityID.uiWebviewClose, wire as JsonValue);
    },
    requestApproval: (input) =>
      invoke(StandardCapabilityID.uiApprovalRequest, cleanDefined({ ...input }) as JsonValue),
    openFileDialog: (input) =>
      invoke(StandardCapabilityID.uiDialogOpenFile, cleanDefined({ ...(input ?? {}) }) as JsonValue),
    saveFileDialog: (input) => {
      const wire: Record<string, unknown> =
        typeof input === "string" ? { title: input } : cleanDefined({ ...((input as DialogSaveFileInput) ?? {}) });
      return invoke(StandardCapabilityID.uiDialogSaveFile, wire as JsonValue);
    },
  };

  const httpFetch = async (input: HttpFetchInput) => {
    requireNonEmptyString(input?.account, "http.fetch.account");
    requireNonEmptyString(input?.url, "http.fetch.url");
    const wire: Record<string, unknown> = {
      account: input.account,
      url: input.url,
    };
    if (input.method !== undefined) wire.method = input.method;
    if (input.headers !== undefined) wire.headers = input.headers;
    if (input.bodyBase64 !== undefined) {
      wire.bodyBase64 = input.bodyBase64;
    } else if (input.body !== undefined) {
      wire.bodyBase64 = encodeBase64(input.body);
    }
    if (input.credentialRef !== undefined) wire.credentialRef = input.credentialRef;
    return invoke<NetworkEgressOutput>(
      StandardCapabilityID.networkEgress,
      wire as JsonValue,
    );
  };

  const http: HttpAPI = { fetch: httpFetch };
  const network: NetworkAPI = { fetch: httpFetch, egress: httpFetch };

  const kv: StorageKVAPI = {
    get: async (key) =>
      invoke(StandardCapabilityID.storageKVGet, {
        key: requireNonEmptyString(key, "storage.kv.get.key"),
      }),
    set: async (key, value) =>
      invoke(StandardCapabilityID.storageKVSet, {
        key: requireNonEmptyString(key, "storage.kv.set.key"),
        value: value as JsonValue,
      }),
    delete: async (key) =>
      invoke(StandardCapabilityID.storageKVDelete, {
        key: requireNonEmptyString(key, "storage.kv.delete.key"),
      }),
    list: (prefix) => {
      const value = typeof prefix === "string" ? prefix : prefix?.prefix;
      const wire: Record<string, unknown> = {};
      if (value !== undefined) wire.prefix = value;
      return invoke(StandardCapabilityID.storageKVList, wire as JsonValue);
    },
  };

  const storage: StorageAPI = {
    kv,
    get: kv.get,
    set: kv.set,
    delete: kv.delete,
    list: kv.list,
  };

  const files: FilesAPI = {
    read: async (input) => {
      requireNonEmptyString(input?.account, "files.read.account");
      requireNonEmptyString(input?.path, "files.read.path");
      return invoke(StandardCapabilityID.fileRead, cleanDefined({ ...input }) as JsonValue);
    },
    write: async (input) => {
      requireNonEmptyString(input?.account, "files.write.account");
      requireNonEmptyString(input?.path, "files.write.path");
      const wire: Record<string, unknown> = { account: input.account, path: input.path };
      if (input.dataBase64 !== undefined) {
        wire.dataBase64 = input.dataBase64;
      } else if (input.data !== undefined) {
        wire.dataBase64 = encodeBase64(input.data);
      } else {
        throw new TypeError("MacToolAPI.files.write 需要 data 或 dataBase64");
      }
      return invoke(StandardCapabilityID.fileWrite, wire as JsonValue);
    },
  };

  const secrets: SecretsAPI = {
    get: async (key: string): Promise<SecretGetOutput> =>
      invoke(StandardCapabilityID.secretsGet, {
        key: requireNonEmptyString(key, "secrets.get.key"),
      }),
    set: async (key, value) =>
      invoke(StandardCapabilityID.secretsSet, {
        key: requireNonEmptyString(key, "secrets.set.key"),
        value: requireNonEmptyString(value, "secrets.set.value"),
      }),
    delete: async (key) =>
      invoke(StandardCapabilityID.secretsDelete, {
        key: requireNonEmptyString(key, "secrets.delete.key"),
      }),
  };

  const auth: AuthAPI = {
    biometric: async (reason) => {
      const wire =
        typeof reason === "string"
          ? { reason: requireNonEmptyString(reason, "auth.biometric.reason") }
          : { reason: requireNonEmptyString(reason?.reason, "auth.biometric.reason") };
      return invoke(StandardCapabilityID.authBiometric, wire);
    },
  };

  const system: SystemAPI = {
    open: async (target) => {
      const value = typeof target === "string" ? target : target?.target;
      return invoke(StandardCapabilityID.systemOpen, {
        target: requireNonEmptyString(value, "system.open.target"),
      });
    },
    frontmostApp: () => invoke(StandardCapabilityID.systemFrontmostApp, {}),
    selectedText: () => invoke(StandardCapabilityID.systemSelectedText, {}),
  };

  const statusBar: StatusBarAPI = {
    update: (input) =>
      invoke(StandardCapabilityID.statusBarUpdate, cleanDefined({ ...input }) as JsonValue),
  };

  const processExec = async (input: ProcessExecInput) => {
    requireNonEmptyString(input?.executable, "process.exec.executable");
    return invoke<ProcessExecOutput>(
      StandardCapabilityID.processExec,
      cleanDefined({ ...input }) as JsonValue,
    );
  };
  const processApi: ProcessAPI = { exec: processExec, run: processExec };

  const settingsGet = async (route: string): Promise<SettingsSnapshot> => {
    requireNonEmptyString(route, "settings.get.route");
    const raw = await resolved.settingsSnapshot(route);
    return {
      route: raw.route ?? route,
      revision: raw.revision,
      values: raw.values,
    };
  };
  const settings: SettingsAPI = {
    get: settingsGet as SettingsAPI["get"],
    snapshot: settingsGet as SettingsAPI["snapshot"],
    update: (async (a: unknown, b?: unknown, c?: unknown) => {
      let request: SettingsUpdateRequest;
      if (typeof a === "string") {
        request = {
          route: requireNonEmptyString(a, "settings.update.route"),
          values: b as Record<string, JsonValue>,
          expectedRevision: c as number,
        };
      } else {
        request = a as SettingsUpdateRequest;
        requireNonEmptyString(request.route, "settings.update.route");
      }
      if (!isRecord(request.values)) {
        throw new TypeError("MacToolAPI.settings.update.values 必须为对象");
      }
      if (typeof request.expectedRevision !== "number" || !Number.isFinite(request.expectedRevision)) {
        throw new TypeError("MacToolAPI.settings.update.expectedRevision 必须为数字");
      }
      return resolved.settingsUpdate(request);
    }) as SettingsAPI["update"],
  };

  return {
    clipboard,
    ui: uiApi,
    http,
    network,
    storage,
    files,
    file: files,
    secrets,
    auth,
    system,
    statusBar,
    statusbar: statusBar,
    process: processApi,
    settings,
  };
}

function isInteractiveView(value: unknown): value is InteractiveUIView {
  return (
    isRecord(value) &&
    (value.kind === "list" || value.kind === "detail" || value.kind === "form")
  );
}

/** 便捷工厂：直接以桥构造 API（createMacToolAPI 的别名）。 */
export const createAPI = createMacToolAPI;

// ---------------------------------------------------------------------------
// PluginContext / CommandContext 构造助手（供 Extension Host 运行时与测试使用）
// ---------------------------------------------------------------------------

const consoleLogger: PluginLogger = {
  debug: (...args: unknown[]) => console.debug(...args),
  info: (...args: unknown[]) => console.info(...args),
  warn: (...args: unknown[]) => console.warn(...args),
  error: (...args: unknown[]) => console.error(...args),
};

function isMacToolAPI(value: unknown): value is MacToolAPI {
  return isRecord(value) && isRecord((value as Record<string, unknown>).clipboard);
}

export interface CreatePluginContextOptions {
  pluginID?: string;
  pluginVersion?: string;
  sessionID?: string;
  generation?: string;
  identity?: { pluginID: string; pluginVersion?: string };
  runtime?: { sessionID?: string; generation?: string };
  log?: PluginLogger;
  signal?: AbortSignal;
  context?: OperationWireContext;
  operationContext?: OperationWireContext;
}

export function createPluginContext(
  bridgeOrApi: MacToolBridge | MacToolBridgeLike | MacToolAPI,
  options: CreatePluginContextOptions = {},
): PluginContext {
  const wireContext = options.context ?? options.operationContext;
  const api = isMacToolAPI(bridgeOrApi)
    ? bridgeOrApi
    : createMacToolAPI(bridgeOrApi as MacToolBridgeLike, { context: wireContext });
  const pluginID = options.pluginID ?? options.identity?.pluginID;
  const pluginVersion = options.pluginVersion ?? options.identity?.pluginVersion;
  const sessionID = options.sessionID ?? options.runtime?.sessionID ?? wireContext?.sessionID;
  const generation = options.generation ?? options.runtime?.generation ?? wireContext?.generation;
  return {
    pluginID,
    pluginVersion,
    sessionID,
    generation,
    identity:
      pluginID !== undefined
        ? { pluginID, ...(pluginVersion !== undefined ? { pluginVersion } : {}) }
        : options.identity,
    runtime:
      sessionID !== undefined || generation !== undefined
        ? {
            ...(sessionID !== undefined ? { sessionID } : {}),
            ...(generation !== undefined ? { generation } : {}),
          }
        : options.runtime,
    api,
    mactool: api,
    settings: api.settings,
    log: options.log ?? consoleLogger,
    signal: options.signal,
    checkCancellation: () => assertNotAborted(options.signal),
  };
}

export interface CreateCommandContextOptions extends CreatePluginContextOptions {
  commandID: string;
  operationID?: string;
  viewSessionID?: string;
}

export function createCommandContext(
  bridgeOrApi: MacToolBridge | MacToolBridgeLike | MacToolAPI,
  options: CreateCommandContextOptions,
): CommandContext {
  const wireContext = options.context ?? options.operationContext;
  const base = createPluginContext(bridgeOrApi, options);
  return {
    ...base,
    commandID: options.commandID,
    operationID: options.operationID ?? wireContext?.operationID,
    context: wireContext,
    operationContext: wireContext,
    viewSessionID: options.viewSessionID,
    checkCancellation: () => assertNotAborted(options.signal),
  };
}

function assertNotAborted(signal?: AbortSignal): void {
  if (signal?.aborted) {
    const err = new Error("操作已被取消（AbortSignal 已触发）");
    err.name = "AbortError";
    throw err;
  }
}

// ---------------------------------------------------------------------------
// definePlugin 与定义归一化
// ---------------------------------------------------------------------------

type AnyHandler = ((input: never, context: never) => unknown) | { handler: unknown };

function extractHandler(entry: unknown, label: string): (...args: never[]) => unknown {
  if (typeof entry === "function") return entry as (...args: never[]) => unknown;
  if (isRecord(entry)) {
    const candidate =
      entry.handler ?? entry.run ?? entry.execute ?? entry.handle ?? entry.fn;
    if (typeof candidate === "function") return candidate as (...args: never[]) => unknown;
  }
  throw new TypeError(`${label} 必须是函数或带 handler 函数的对象`);
}

function handlersFromRecordOrArray(
  collection: unknown,
  label: string,
  idOf: (entry: unknown, fallbackKey: string | undefined) => string,
): Record<string, (...args: never[]) => unknown> {
  const out: Record<string, (...args: never[]) => unknown> = {};
  if (collection === undefined || collection === null) return out;
  if (Array.isArray(collection)) {
    for (const entry of collection) {
      if (Array.isArray(entry) && entry.length === 2 && typeof entry[0] === "string") {
        out[entry[0]] = extractHandler(entry[1], `${label}[${entry[0]}]`);
        continue;
      }
      const id = idOf(entry, undefined);
      out[id] = extractHandler(entry, `${label}[${id}]`);
    }
    return out;
  }
  if (isRecord(collection)) {
    for (const [key, entry] of Object.entries(collection)) {
      out[idOf(entry, key)] = extractHandler(entry, `${label}[${key}]`);
    }
    return out;
  }
  throw new TypeError(`${label} 必须是记录对象或条目数组`);
}

/** 从 PluginDefinition 归一化命令处理器表（键为命令 ID）。 */
export function getCommandHandlers(
  definition: PluginDefinition,
): Record<string, CommandHandler> {
  return handlersFromRecordOrArray(definition.commands, "commands", (entry, fallback) => {
    if (fallback !== undefined) return fallback;
    if (isRecord(entry) && typeof entry.id === "string") return entry.id;
    throw new TypeError("commands 条目缺少 id 字符串");
  }) as Record<string, CommandHandler>;
}

/** 从 PluginDefinition 归一化服务处理器表（键优先取条目 id，其次回退记录键）。 */
export function getServiceHandlers(
  definition: PluginDefinition,
): Record<string, ServiceHandler> {
  return handlersFromRecordOrArray(definition.services, "services", (entry, fallback) => {
    if (isRecord(entry) && typeof entry.id === "string") return entry.id;
    if (fallback !== undefined) return fallback;
    if (isRecord(entry)) {
      const { providerID, contractID, contractVersion, methodID } = entry as Record<string, unknown>;
      const parts = [providerID, contractID, contractVersion, methodID].filter(
        (p): p is string => typeof p === "string" && p.length > 0,
      );
      if (parts.length > 0) return parts.join("/");
    }
    throw new TypeError("services 条目缺少 id（或 providerID/contractID/methodID）");
  }) as Record<string, ServiceHandler>;
}

/** 从 PluginDefinition 归一化 MCP 工具处理器表（键为工具名）。 */
export function getMCPToolHandlers(
  definition: PluginDefinition,
): Record<string, MCPToolHandler> {
  return handlersFromRecordOrArray(definition.mcpTools, "mcpTools", (entry, fallback) => {
    if (fallback !== undefined) return fallback;
    if (isRecord(entry)) {
      const name = entry.name ?? entry.id ?? entry.tool;
      if (typeof name === "string") return name;
    }
    throw new TypeError("mcpTools 条目缺少 name 字符串");
  }) as Record<string, MCPToolHandler>;
}

export function getCommandIDs(definition: PluginDefinition): string[] {
  return Object.keys(getCommandHandlers(definition));
}

export function getMCPToolNames(definition: PluginDefinition): string[] {
  return Object.keys(getMCPToolHandlers(definition));
}

const LIFECYCLE_FIELDS = ["activate", "deactivate", "onUIEvent"] as const;

/**
 * 定义插件（身份函数 + 轻量校验）：校验失败抛 TypeError 并指明字段；
 * 校验通过后原样返回定义对象，Extension Host 运行时据此分发命令/服务/MCP。
 */
export function definePlugin<Definition extends PluginDefinition>(
  definition: Definition,
): Definition;
export function definePlugin(definition: PluginDefinition): PluginDefinition;
export function definePlugin(definition: PluginDefinition): PluginDefinition {
  if (!isRecord(definition)) {
    throw new TypeError("definePlugin 需要一个对象作为插件定义");
  }
  // 触发各集合的归一化校验（非法条目在此抛错）。
  getCommandHandlers(definition);
  getServiceHandlers(definition);
  getMCPToolHandlers(definition);
  for (const field of LIFECYCLE_FIELDS) {
    const value = (definition as Record<string, unknown>)[field];
    if (value !== undefined && typeof value !== "function") {
      throw new TypeError(`definePlugin.${field} 必须是函数`);
    }
  }
  return definition;
}

/** UI 事件类型守卫（宿主回送插件的 InteractiveUIEvent 联合）。 */
export function isInteractiveUIEvent(value: unknown): value is InteractiveUIEvent {
  if (!isRecord(value) || typeof value.kind !== "string") return false;
  switch (value.kind) {
    case "searchChanged":
      return typeof value.query === "string";
    case "actionTriggered":
      return typeof value.actionID === "string";
    case "formSubmitted":
      return isRecord(value.values);
    case "viewClosed":
      return true;
    default:
      return false;
  }
}

export { StandardCapabilityID as StandardCapabilityIDs };
export type { JsonObject };

export default {
  definePlugin,
  ui,
  createMacToolAPI,
  createPluginContext,
  createCommandContext,
  StandardCapabilityID,
  ALL_STANDARD_CAPABILITY_IDS,
};
