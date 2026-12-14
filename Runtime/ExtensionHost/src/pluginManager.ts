// Plugin lifecycle manager for the shared Extension Host.
//
// Implements every extHost.* method of the frozen wire protocol
// (ExtensionHostMessages.swift / docs/unified-ts-plugin-platform-design.md §3):
//   initialize, plugin.load / activate / deactivate / reload / health,
//   command.execute, service.invoke, ui.event, task.cancel.
//
// Each plugin runs in its own ESM module scope. load/reload import the
// entry with a cache-busting `?v=<generation>` query. Every plugin gets a
// scoped `mactool` API bound to its exclusive pluginToken and the current
// OperationWireContext; all capability/settings/UI traffic goes back to
// the host through extHost.inbound.* requests. A single plugin throwing
// (command, activate, or a stray unhandledRejection) never crashes the host.

import path from "node:path";
import { pathToFileURL } from "node:url";
import {
  RpcError,
  platformError,
  toRpcErrorObject,
  type PlatformErrorKind,
  type RpcChannel,
  type RpcRequestContext,
} from "./rpc.js";
import { buildHighLevelApiSurface } from "./scopedApi.js";

export type JsonValue = unknown;

export interface OperationWireContext {
  sessionID: string;
  generation: string;
  operationID: string;
  parentOperationID?: string;
  remainingBudgetMs: number;
  [key: string]: unknown;
}

type AnyRecord = Record<string, any>;
type HandlerFn = (input: any, ctx: AnyRecord, api: any) => Promise<unknown> | unknown;

type PluginState = "ready" | "activating" | "active" | "stopping";

interface OperationRecord {
  operationID: string;
  controller: AbortController;
  context: OperationWireContext;
  finished: boolean;
}

interface PluginRecord {
  pluginID: string;
  pluginVersion?: string;
  entryPath: string;
  packageDir: string;
  dataDir?: string;
  webviewRoot?: string;
  pluginToken: string;
  grantedCapabilities: string[];
  moduleNs: AnyRecord;
  pluginObject: AnyRecord;
  commands: Map<string, HandlerFn>;
  providers: Map<string, unknown>;
  dynamicCommands: Set<string>;
  dynamicProviders: Set<string>;
  uiHandler?: HandlerFn;
  activateHandler?: (...args: any[]) => unknown;
  deactivateHandler?: (...args: any[]) => unknown;
  disposables: Array<{ dispose(): unknown }>;
  state: PluginState;
  /** True once the plugin has been activated at least once (and since deactivated). */
  everActive: boolean;
  generation?: string;
  loadCounter: number;
  importedUrls: Set<string>;
  operations: Map<string, OperationRecord>;
  finishedOperations: Set<string>;
  activationController?: AbortController;
  lock: Promise<void>;
  mcpTools: string[];
}

const BACKGROUND_BUDGET_MS = 60000;

function asRecord(value: unknown): AnyRecord | null {
  return value !== null && typeof value === "object" && !Array.isArray(value)
    ? (value as AnyRecord)
    : null;
}

function requireString(params: AnyRecord, field: string): string {
  const value = params[field];
  if (typeof value !== "string" || value.length === 0) {
    throw platformError("invalidState", `missing or invalid required field: ${field}`);
  }
  return value;
}

function optionalString(params: AnyRecord, field: string): string | undefined {
  const value = params[field];
  return typeof value === "string" && value.length > 0 ? value : undefined;
}

function stringArray(params: AnyRecord, field: string): string[] {
  const value = params[field];
  if (!Array.isArray(value)) return [];
  return value.filter((item): item is string => typeof item === "string");
}

function operationContext(params: AnyRecord): OperationWireContext {
  const ctx = asRecord(params.context);
  if (!ctx) {
    throw platformError("invalidState", "missing operation context");
  }
  return ctx as OperationWireContext;
}

function resolveEntryPath(packageDir: string | undefined, entryPath: string): string {
  if (path.isAbsolute(entryPath)) return path.resolve(entryPath);
  return path.resolve(packageDir ?? process.cwd(), entryPath);
}

/** Normalize a command/service handler value into a callable. */
function toHandler(value: unknown): HandlerFn | null {
  if (typeof value === "function") return value as HandlerFn;
  const record = asRecord(value);
  if (!record) return null;
  const methodName = ["execute", "run", "handle", "invoke", "handler", "call"].find(
    (name) => typeof record[name] === "function",
  );
  if (!methodName) return null;
  return (input, ctx, api) => (record[methodName] as HandlerFn).call(record, input, ctx, api);
}

function collectCommandEntries(
  source: unknown,
  into: Map<string, HandlerFn>,
  dynamic: Set<string>,
): void {
  if (source instanceof Map) {
    for (const [id, handler] of source.entries()) {
      const fn = toHandler(handler);
      if (typeof id === "string" && fn) into.set(id, fn);
    }
    return;
  }
  if (Array.isArray(source)) {
    for (const entry of source) {
      const record = asRecord(entry);
      const id = record?.id ?? record?.commandID;
      const fn = toHandler(record?.handler ?? record?.execute ?? record?.run ?? entry);
      if (typeof id === "string" && fn) into.set(id, fn);
    }
    return;
  }
  const record = asRecord(source);
  if (!record) return;
  for (const [id, handler] of Object.entries(record)) {
    const fn = toHandler(handler);
    if (fn) into.set(id, fn);
  }
  void dynamic;
}

function collectProviderEntries(source: unknown, into: Map<string, unknown>): void {
  if (source instanceof Map) {
    for (const [id, entry] of source.entries()) {
      if (typeof id === "string") into.set(id, entry);
    }
    return;
  }
  if (Array.isArray(source)) {
    for (const entry of source) {
      const record = asRecord(entry);
      const id = record?.providerID ?? record?.id;
      if (typeof id === "string") into.set(id, record);
    }
    return;
  }
  const record = asRecord(source);
  if (!record) return;
  for (const [id, entry] of Object.entries(record)) {
    into.set(id, entry);
  }
}

function extractMcpToolNames(source: unknown): string[] {
  if (Array.isArray(source)) {
    const names: string[] = [];
    for (const entry of source) {
      if (typeof entry === "string") names.push(entry);
      else {
        const record = asRecord(entry);
        const name = record?.name ?? record?.id ?? record?.tool;
        if (typeof name === "string") names.push(name);
      }
    }
    return names;
  }
  const record = asRecord(source);
  return record ? Object.keys(record) : [];
}

function pickFunction(record: AnyRecord | null, names: string[]): ((...args: any[]) => unknown) | undefined {
  if (!record) return undefined;
  for (const name of names) {
    if (typeof record[name] === "function") return record[name] as (...args: any[]) => unknown;
  }
  return undefined;
}

// ---------------------------------------------------------------------------
// PluginManager
// ---------------------------------------------------------------------------

export class PluginManager {
  private readonly plugins = new Map<string, PluginRecord>();
  private hostSessionID: string | undefined;
  private backgroundCounter = 0;

  constructor(private readonly rpc: RpcChannel) {}

  /** Entry point used by the RPC dispatcher. */
  async handle(method: string, params: unknown, rpcCtx: RpcRequestContext): Promise<unknown> {
    const p = asRecord(params) ?? {};
    switch (method) {
      case "extHost.initialize":
        return this.initialize(p);
      case "extHost.plugin.load":
        return this.withPluginLockForNew(p, () => this.loadPlugin(p));
      case "extHost.plugin.activate":
        return this.lifecycle(requireString(p, "pluginID"), (record) => this.activatePlugin(record, p));
      case "extHost.plugin.deactivate":
        return this.lifecycle(requireString(p, "pluginID"), (record) => this.deactivatePlugin(record, p));
      case "extHost.plugin.reload":
        return this.withPluginLockForNew(p, () => this.reloadPlugin(p));
      case "extHost.plugin.health":
        return this.health(p);
      case "extHost.command.execute":
        return this.executeCommand(p, rpcCtx);
      case "extHost.service.invoke":
        return this.invokeService(p, rpcCtx);
      case "extHost.ui.event":
        return this.uiEvent(p, rpcCtx);
      case "extHost.task.cancel":
        return this.cancelTask(p);
      default:
        throw new RpcError(-32601, `method not found: ${method}`, {
          kind: "invalidState",
          outcome: "none",
          retry: "never",
        });
    }
  }

  // -- lifecycle -----------------------------------------------------------

  private initialize(params: AnyRecord): unknown {
    const protocolVersion = params.protocolVersion;
    if (protocolVersion !== undefined && protocolVersion !== 1) {
      throw platformError("invalidState", `unsupported protocolVersion: ${String(protocolVersion)}`, {
        details: { supportedProtocolVersion: 1 },
      });
    }
    this.hostSessionID = optionalString(params, "hostSessionID");
    return {
      runtime: "node",
      runtimeVersion: process.versions.node ?? "",
      protocolVersion: 1,
    };
  }

  private async loadPlugin(params: AnyRecord): Promise<unknown> {
    const pluginID = requireString(params, "pluginID");
    const entryPathRaw = requireString(params, "entryPath");
    const packageDirRaw = optionalString(params, "packageDir");
    const entryPath = resolveEntryPath(packageDirRaw, entryPathRaw);

    const existing = this.plugins.get(pluginID);
    if (existing) {
      await this.internalDeactivate(existing, "update").catch((err) => {
        console.error(`[extension-host] deactivating replaced plugin ${pluginID} failed: ${String(err)}`);
      });
      this.plugins.delete(pluginID);
    }

    const record: PluginRecord = {
      pluginID,
      pluginVersion: optionalString(params, "pluginVersion"),
      entryPath,
      packageDir: packageDirRaw ?? path.dirname(entryPath),
      dataDir: optionalString(params, "dataDir"),
      webviewRoot: optionalString(params, "webviewRoot"),
      pluginToken: requireString(params, "pluginToken"),
      grantedCapabilities: stringArray(params, "grantedCapabilities"),
      moduleNs: {},
      pluginObject: {},
      commands: new Map(),
      providers: new Map(),
      dynamicCommands: new Set(),
      dynamicProviders: new Set(),
      disposables: [],
      state: "ready",
      everActive: false,
      loadCounter: 0,
      importedUrls: new Set(),
      operations: new Map(),
      finishedOperations: new Set(),
      lock: Promise.resolve(),
      mcpTools: [],
    };

    const generation = `load-${++record.loadCounter}`;
    const ns = await this.importFresh(record, entryPath, generation);
    record.moduleNs = ns;
    const api = this.createScopedApi(record, undefined, undefined);
    record.pluginObject = await this.resolvePluginObject(ns, api);
    this.collectStatic(record, record.pluginObject, ns);
    this.plugins.set(pluginID, record);
    return {
      loaded: true,
      commandIDs: [...record.commands.keys()],
      mcpTools: [...record.mcpTools],
    };
  }

  private async reloadPlugin(params: AnyRecord): Promise<unknown> {
    const pluginID = requireString(params, "pluginID");
    const generation = requireString(params, "generation");
    const entryPathRaw = requireString(params, "entryPath");

    let record = this.plugins.get(pluginID);
    if (!record) {
      // Tolerate reload-before-load flows by treating it as load+activate.
      await this.loadPlugin({
        pluginID,
        entryPath: entryPathRaw,
        packageDir: path.dirname(resolveEntryPath(undefined, entryPathRaw)),
        pluginVersion: "0.0.0",
        pluginToken: requireString(params, "pluginToken"),
        grantedCapabilities: stringArray(params, "grantedCapabilities"),
      });
      record = this.requirePlugin(pluginID);
    } else {
      await this.internalDeactivate(record, "update");
    }

    const entryPath = resolveEntryPath(record.packageDir, entryPathRaw);
    record.entryPath = entryPath;
    record.pluginToken = requireString(params, "pluginToken");
    record.grantedCapabilities = stringArray(params, "grantedCapabilities");
    record.commands.clear();
    record.providers.clear();
    record.dynamicCommands.clear();
    record.dynamicProviders.clear();
    record.disposables = [];
    record.uiHandler = undefined;
    record.activateHandler = undefined;
    record.deactivateHandler = undefined;
    record.mcpTools = [];
    record.finishedOperations.clear();

    const ns = await this.importFresh(record, entryPath, generation);
    record.moduleNs = ns;
    const api = this.createScopedApi(record, undefined, undefined);
    record.pluginObject = await this.resolvePluginObject(ns, api);
    this.collectStatic(record, record.pluginObject, ns);
    this.plugins.set(pluginID, record);

    return this.internalActivate(record, generation, record.pluginToken, record.grantedCapabilities);
  }

  private async activatePlugin(record: PluginRecord, params: AnyRecord): Promise<unknown> {
    const generation = requireString(params, "generation");
    const pluginToken = requireString(params, "pluginToken");
    return this.internalActivate(record, generation, pluginToken, stringArray(params, "grantedCapabilities"));
  }

  private async internalActivate(
    record: PluginRecord,
    generation: string,
    pluginToken: string,
    grantedCapabilities: string[],
  ): Promise<unknown> {
    if (record.state === "active" && record.generation === generation) {
      return {
        generation,
        commandIDs: [...record.commands.keys()],
        providerIDs: [...record.providers.keys()],
      };
    }
    if (record.state === "active") {
      await this.internalDeactivate(record, "update");
    }
    record.generation = generation;
    record.pluginToken = pluginToken;
    if (grantedCapabilities.length > 0 || record.grantedCapabilities.length === 0) {
      record.grantedCapabilities = grantedCapabilities;
    }
    record.state = "activating";
    const controller = new AbortController();
    record.activationController = controller;
    const api = this.createScopedApi(record, undefined, controller.signal);
    const ctx: AnyRecord = {
      api,
      mactool: api,
      settings: api.settings,
      log: api.log,
      checkCancellation: api.checkCancellation,
      pluginID: record.pluginID,
      generation,
      pluginToken,
      grantedCapabilities: record.grantedCapabilities,
      signal: controller.signal,
    };
    try {
      if (record.activateHandler) {
        const returned = await record.activateHandler(api, ctx);
        this.collectActivationResult(record, returned);
      }
    } catch (err) {
      record.state = "ready";
      record.activationController = undefined;
      const mapped = toRpcErrorObject(err);
      const kind = (ReservedKinds.has(mapped.data.kind) ? mapped.data.kind : "businessFailure") as PlatformErrorKind;
      throw platformError(kind, mapped.message, {
        outcome: mapped.data.outcome,
        retry: mapped.data.retry,
        details: mapped.data.details,
      });
    }
    record.activationController = undefined;
    record.state = "active";
    record.everActive = true;
    return {
      generation,
      commandIDs: [...record.commands.keys()],
      providerIDs: [...record.providers.keys()],
    };
  }

  private async deactivatePlugin(record: PluginRecord, params: AnyRecord): Promise<unknown> {
    const generation = requireString(params, "generation");
    const reason = optionalString(params, "reason") ?? "disabled";
    if (record.generation !== undefined && record.generation !== generation) {
      throw platformError("staleGeneration", `generation ${generation} does not match active generation ${record.generation}`, {
        details: { expectedGeneration: record.generation },
      });
    }
    await this.internalDeactivate(record, reason);
    return { generation, released: true, residuals: [] };
  }

  private async internalDeactivate(record: PluginRecord, reason: string): Promise<void> {
    const wasActive = record.state === "active" || record.state === "activating";
    record.state = "stopping";
    // Cooperatively cancel in-flight operations first.
    for (const op of record.operations.values()) {
      try {
        op.controller.abort(reason);
      } catch {
        /* ignore */
      }
    }
    try {
      if (wasActive && record.deactivateHandler) {
        const api = this.createScopedApi(record, undefined, record.activationController?.signal);
        await record.deactivateHandler(reason, {
          api,
          mactool: api,
          pluginID: record.pluginID,
          generation: record.generation,
          pluginToken: record.pluginToken,
          reason,
          signal: record.activationController?.signal,
        });
      }
    } catch (err) {
      console.error(
        `[extension-host] plugin ${record.pluginID} deactivate handler failed: ${err instanceof Error ? err.message : String(err)}`,
      );
    }
    for (const disposable of [...record.disposables].reverse()) {
      try {
        disposable.dispose();
      } catch {
        /* ignore */
      }
    }
    record.disposables = [];
    record.activationController?.abort(reason);
    record.activationController = undefined;
    for (const id of record.dynamicCommands) record.commands.delete(id);
    for (const id of record.dynamicProviders) record.providers.delete(id);
    record.dynamicCommands.clear();
    record.dynamicProviders.clear();
    record.operations.clear();
    record.state = "ready";
  }

  private health(params: AnyRecord): unknown {
    const pluginID = requireString(params, "pluginID");
    const record = this.plugins.get(pluginID);
    if (!record) {
      throw platformError("invalidState", `plugin not loaded: ${pluginID}`);
    }
    let activeOperations = 0;
    for (const op of record.operations.values()) {
      if (!op.finished) activeOperations += 1;
    }
    const result: AnyRecord = {
      state: record.state,
      activeOperations,
      resourceCount: record.commands.size + record.providers.size + record.disposables.length,
      memoryRSSBytes: process.memoryUsage().rss,
    };
    if (record.generation !== undefined) result.generation = record.generation;
    return result;
  }

  /** Deactivate every active plugin (SIGINT/SIGTERM/stdin EOF). */
  async shutdownAll(reason = "shutdown"): Promise<void> {
    for (const record of [...this.plugins.values()]) {
      if (record.state === "active" || record.state === "activating") {
        await this.lifecycle(record.pluginID, (r) => this.internalDeactivate(r, reason)).catch((err) => {
          console.error(`[extension-host] shutdown deactivate of ${record.pluginID} failed: ${String(err)}`);
        });
      }
    }
  }

  // -- command / service execution -----------------------------------------

  private async executeCommand(params: AnyRecord, rpcCtx: RpcRequestContext): Promise<unknown> {
    const pluginID = requireString(params, "pluginID");
    const commandID = requireString(params, "commandID");
    const context = operationContext(params);
    const record = this.requireActivePlugin(pluginID, context);
    const handler = record.commands.get(commandID);
    const fallback = handler
      ? null
      : pickFunction(record.pluginObject, ["executeCommand", "onCommand", "handleCommand"]) ??
        pickFunction(record.moduleNs, ["executeCommand", "onCommand", "handleCommand"]);

    const controller = new AbortController();
    this.linkRpcCancellation(controller, rpcCtx);
    const operation = this.beginOperation(record, context, controller);
    const api = this.createScopedApi(record, context, controller.signal);
    const opCtx: AnyRecord = {
      api,
      mactool: api,
      settings: api.settings,
      log: api.log,
      checkCancellation: api.checkCancellation,
      signal: controller.signal,
      context,
      operationContext: context,
      operationID: context.operationID,
      pluginID,
      commandID,
      input: params.input,
      streams: params.streams ?? [],
    };
    try {
      let raw: unknown;
      if (handler) {
        raw = await handler(params.input, opCtx, api);
      } else if (fallback) {
        raw = await fallback(commandID, params.input, opCtx, api);
      } else {
        throw platformError("invalidState", `command not found: ${commandID}`, {
          operationID: context.operationID,
        });
      }
      return this.normalizeInvocationResult(raw, context.operationID);
    } catch (err) {
      throw this.wrapExecutionError(err, context.operationID, controller);
    } finally {
      this.endOperation(record, operation);
    }
  }

  private async invokeService(params: AnyRecord, rpcCtx: RpcRequestContext): Promise<unknown> {
    const pluginID = requireString(params, "pluginID");
    const providerID = requireString(params, "providerID");
    const methodID = requireString(params, "methodID");
    const context = operationContext(params);
    const record = this.requireActivePlugin(pluginID, context);
    if (!record.providers.has(providerID)) {
      throw platformError("invalidState", `service provider not found: ${providerID}`, {
        operationID: context.operationID,
      });
    }
    const resolved = this.resolveServiceHandler(record.providers.get(providerID), methodID);
    if (!resolved) {
      throw platformError("invalidState", `service method not found: ${providerID}.${methodID}`, {
        operationID: context.operationID,
      });
    }

    const controller = new AbortController();
    this.linkRpcCancellation(controller, rpcCtx);
    const operation = this.beginOperation(record, context, controller);
    const api = this.createScopedApi(record, context, controller.signal);
    const opCtx: AnyRecord = {
      api,
      mactool: api,
      settings: api.settings,
      log: api.log,
      checkCancellation: api.checkCancellation,
      signal: controller.signal,
      context,
      operationContext: context,
      operationID: context.operationID,
      pluginID,
      providerID,
      methodID,
      contractID: params.contractID,
      contractVersion: params.contractVersion,
      configurationID: params.configurationID,
      input: params.input,
      streams: params.streams ?? [],
    };
    try {
      const raw = await resolved(params.input, opCtx, api);
      return this.normalizeInvocationResult(raw, context.operationID);
    } catch (err) {
      throw this.wrapExecutionError(err, context.operationID, controller);
    } finally {
      this.endOperation(record, operation);
    }
  }

  private resolveServiceHandler(entry: unknown, methodID: string): HandlerFn | null {
    if (typeof entry === "function") return entry as HandlerFn;
    const record = asRecord(entry);
    if (!record) return null;
    const methods = asRecord(record.methods);
    if (methods && typeof methods[methodID] === "function") {
      const fn = methods[methodID] as HandlerFn;
      return (input, ctx, api) => fn.call(record.methods, input, ctx, api);
    }
    if (typeof record[methodID] === "function") {
      const fn = record[methodID] as HandlerFn;
      return (input, ctx, api) => fn.call(record, input, ctx, api);
    }
    const generic = ["invoke", "execute", "handle", "handler", "call"].find(
      (name) => typeof record[name] === "function",
    );
    if (generic) {
      const fn = record[generic] as HandlerFn;
      return (input, ctx, api) => fn.call(record, input, ctx, api);
    }
    return toHandler(entry);
  }

  private async uiEvent(params: AnyRecord, rpcCtx: RpcRequestContext): Promise<unknown> {
    const pluginID = requireString(params, "pluginID");
    const viewSessionID = requireString(params, "viewSessionID");
    const record = this.plugins.get(pluginID);
    if (!record) {
      throw platformError("invalidState", `plugin not loaded: ${pluginID}`);
    }
    if (record.state !== "active" && (record.state !== "ready" || record.everActive)) {
      return { handled: false };
    }
    const handler =
      record.uiHandler ??
      (pickFunction(record.pluginObject, ["onUIEvent", "uiEvent", "handleUIEvent", "onEvent"]) as HandlerFn | undefined) ??
      (pickFunction(record.moduleNs, ["onUIEvent", "uiEvent", "handleUIEvent", "onEvent"]) as HandlerFn | undefined);
    if (!handler) return { handled: false };

    const controller = new AbortController();
    this.linkRpcCancellation(controller, rpcCtx);
    const api = this.createScopedApi(record, undefined, controller.signal);
    const ctx: AnyRecord = {
      api,
      mactool: api,
      settings: api.settings,
      log: api.log,
      checkCancellation: api.checkCancellation,
      signal: controller.signal,
      pluginID,
      viewSessionID,
      event: params.event,
    };
    try {
      const raw = await handler(params.event, ctx, api);
      return this.normalizeUIEventResult(raw);
    } catch (err) {
      if (controller.signal.aborted) {
        throw platformError("cancelled", "ui event handling cancelled");
      }
      throw err;
    }
  }

  private cancelTask(params: AnyRecord): unknown {
    const pluginID = requireString(params, "pluginID");
    const context = operationContext(params);
    const reason = optionalString(params, "reason") ?? "cancelled by host";
    const operationID = context.operationID;
    const record = this.plugins.get(pluginID);
    if (!record) return { operationID, ack: "notFound" };
    const op = record.operations.get(operationID);
    if (op && !op.finished) {
      op.controller.abort(reason);
      return { operationID, ack: "accepted" };
    }
    if (record.finishedOperations.has(operationID)) {
      return { operationID, ack: "alreadyFinished" };
    }
    return { operationID, ack: "notFound" };
  }

  // -- module loading / shape normalization ---------------------------------

  /**
   * Import a plugin entry with cache busting. The URL is
   * pathToFileURL(entryPath).href + '?v=' + generation; if that exact URL
   * was already imported for this plugin a counter suffix is appended so
   * a re-import always yields fresh module state.
   */
  private async importFresh(record: PluginRecord, entryPath: string, generation: string): Promise<AnyRecord> {
    let url = pathToFileURL(entryPath).href + "?v=" + generation;
    if (record.importedUrls.has(url)) {
      let suffix = 1;
      while (record.importedUrls.has(`${url}-${suffix}`)) suffix += 1;
      url = `${url}-${suffix}`;
    }
    record.importedUrls.add(url);
    try {
      return (await import(url)) as AnyRecord;
    } catch (err) {
      const code = asRecord(err)?.code;
      if (code === "ERR_MODULE_NOT_FOUND" || code === "ENOENT") {
        throw platformError("dependencyUnavailable", `plugin entry not found: ${entryPath}`, {
          details: { entryPath },
        });
      }
      const message = err instanceof Error ? err.message : String(err);
      throw platformError("businessFailure", `failed to load plugin module ${record.pluginID}: ${message}`);
    }
  }

  /**
   * Resolve the plugin object from a module namespace. Supports:
   *  - default/named export object with commands/activate/deactivate
   *  - factory functions (default export or createPlugin/factory/...),
   *    invoked once with the scoped api
   *  - a bare activate function as default export
   *  - the module namespace itself (named activate/deactivate/commands)
   */
  private async resolvePluginObject(ns: AnyRecord, api: unknown): Promise<AnyRecord> {
    const candidates: Array<[string, unknown]> = [
      ["default", ns.default],
      ["plugin", ns.plugin],
      ["mactoolPlugin", ns.mactoolPlugin],
      ["mactool", ns.mactool],
      ["createPlugin", ns.createPlugin],
      ["factory", ns.factory],
      ["makePlugin", ns.makePlugin],
      ["create", ns.create],
    ];
    for (const [name, candidate] of candidates) {
      if (candidate === undefined || candidate === null) continue;
      if (typeof candidate === "function") {
        const fnText = Function.prototype.toString.call(candidate);
        if (/^class[\s{]/.test(fnText)) continue;
        const produced = await (candidate as (a: unknown) => unknown)(api);
        const producedRecord = asRecord(produced);
        if (producedRecord) return producedRecord;
        // Factory returned nothing: treat the function itself as `activate`.
        if (name === "default" || name === "plugin") return { activate: candidate };
        continue;
      }
      const record = asRecord(candidate);
      if (record) return record;
    }
    return ns;
  }

  private collectStatic(record: PluginRecord, pluginObject: AnyRecord, ns: AnyRecord): void {
    for (const source of [pluginObject, ns]) {
      if (!source) continue;
      collectCommandEntries(source.commands, record.commands, record.dynamicCommands);
      collectCommandEntries(source.commandHandlers, record.commands, record.dynamicCommands);
      collectProviderEntries(source.services, record.providers);
      collectProviderEntries(source.providers, record.providers);
      collectProviderEntries(source.serviceProviders, record.providers);
      if (record.mcpTools.length === 0) {
        record.mcpTools = extractMcpToolNames(source.mcpTools);
      }
    }
    record.uiHandler =
      (pickFunction(pluginObject, ["onUIEvent", "uiEvent", "handleUIEvent", "onEvent"]) as HandlerFn | undefined) ??
      (pickFunction(ns, ["onUIEvent", "uiEvent", "handleUIEvent", "onEvent"]) as HandlerFn | undefined);
    record.activateHandler =
      pickFunction(pluginObject, ["activate", "onActivate", "register"]) ??
      pickFunction(ns, ["activate", "onActivate"]);
    record.deactivateHandler =
      pickFunction(pluginObject, ["deactivate", "onDeactivate"]) ??
      pickFunction(ns, ["deactivate", "onDeactivate"]);
  }

  private collectActivationResult(record: PluginRecord, returned: unknown): void {
    if (Array.isArray(returned)) {
      for (const item of returned) {
        const itemRecord = asRecord(item);
        if (itemRecord && typeof itemRecord.dispose === "function") {
          record.disposables.push({ dispose: () => (itemRecord.dispose as () => unknown).call(itemRecord) });
        }
      }
      return;
    }
    const result = asRecord(returned);
    if (!result) return;
    collectCommandEntries(result.commands, record.commands, record.dynamicCommands);
    collectCommandEntries(result.commandHandlers, record.commands, record.dynamicCommands);
    collectProviderEntries(result.services, record.providers);
    collectProviderEntries(result.providers, record.providers);
    const ui = pickFunction(result, ["onUIEvent", "uiEvent", "handleUIEvent", "onEvent"]) as HandlerFn | undefined;
    if (ui) record.uiHandler = ui;
    const deactivate = pickFunction(result, ["deactivate", "onDeactivate"]);
    if (deactivate) record.deactivateHandler = deactivate;
    if (typeof result.dispose === "function") {
      record.disposables.push({ dispose: () => (result.dispose as () => unknown).call(result) });
    }
  }

  // -- scoped mactool API ----------------------------------------------------

  /**
   * Build the per-plugin API object. `pluginToken` and the operation
   * context are bound at creation time: capability requests are sent as
   * extHost.inbound.capability {pluginToken, request: CapabilityRequestParams},
   * settings via extHost.inbound.settingsSnapshot/settingsUpdate and UI
   * pushes via extHost.inbound.uiUpdate.
   */
  private createScopedApi(
    record: PluginRecord,
    opContext: OperationWireContext | undefined,
    signal: AbortSignal | undefined,
  ): AnyRecord {
    const manager = this;
    const pluginToken = record.pluginToken;
    const generation = opContext?.generation ?? record.generation;

    const contextForCall = (): OperationWireContext => {
      if (opContext) return opContext;
      return {
        sessionID: manager.hostSessionID ?? "ext-host-session",
        generation: generation ?? "background",
        operationID: `ext-bg-op-${++manager.backgroundCounter}`,
        remainingBudgetMs: BACKGROUND_BUDGET_MS,
      };
    };
    const throwIfAborted = (): void => {
      if (signal?.aborted) {
        throw platformError("cancelled", "operation cancelled", {
          operationID: opContext?.operationID,
        });
      }
    };

    const capabilityRaw = async (args: unknown[]): Promise<unknown> => {
      throwIfAborted();
      let capabilityID: string | undefined;
      let input: unknown = {};
      let contextOverride: OperationWireContext | undefined;
      const first = args[0];
      if (first !== null && typeof first === "object" && !Array.isArray(first)) {
        const recordArg = first as AnyRecord;
        capabilityID = (recordArg.capabilityID ?? recordArg.capability ?? recordArg.id) as string | undefined;
        input = recordArg.input ?? {};
        contextOverride = recordArg.context as OperationWireContext | undefined;
      } else {
        capabilityID = first as string | undefined;
        input = args[1] ?? {};
      }
      if (typeof capabilityID !== "string" || capabilityID.length === 0) {
        throw platformError("invalidState", "capabilityID is required");
      }
      const params = {
        pluginToken,
        request: {
          context: contextOverride ?? contextForCall(),
          capabilityID,
          input: input ?? {},
        },
      };
      return manager.rpc.request("extHost.inbound.capability", params);
    };
    const capability = Object.assign(
      async (...args: unknown[]) => {
        const result = (await capabilityRaw(args)) as AnyRecord | null;
        return result !== null && typeof result === "object" && "output" in result ? result.output : result;
      },
      {
        request: async (...args: unknown[]) => {
          const result = (await capabilityRaw(args)) as AnyRecord | null;
          return result !== null && typeof result === "object" && "output" in result ? result.output : result;
        },
        invoke: async (...args: unknown[]) => {
          const result = (await capabilityRaw(args)) as AnyRecord | null;
          return result !== null && typeof result === "object" && "output" in result ? result.output : result;
        },
        call: async (...args: unknown[]) => {
          const result = (await capabilityRaw(args)) as AnyRecord | null;
          return result !== null && typeof result === "object" && "output" in result ? result.output : result;
        },
        requestResult: (...args: unknown[]) => capabilityRaw(args),
      },
    );

    const settingsSnapshot = async (...args: unknown[]): Promise<unknown> => {
      throwIfAborted();
      let route = record.pluginID;
      let contextOverride: OperationWireContext | undefined;
      const first = args[0];
      if (typeof first === "string") route = first;
      else if (first !== null && typeof first === "object") {
        const recordArg = first as AnyRecord;
        if (typeof recordArg.route === "string") route = recordArg.route;
        contextOverride = recordArg.context as OperationWireContext | undefined;
      }
      return manager.rpc.request("extHost.inbound.settingsSnapshot", {
        pluginToken,
        request: { context: contextOverride ?? contextForCall(), route },
      });
    };

    const settingsUpdate = async (...args: unknown[]): Promise<unknown> => {
      throwIfAborted();
      let route = record.pluginID;
      let values: unknown = {};
      let expectedRevision = 0;
      let contextOverride: OperationWireContext | undefined;
      const first = args[0];
      if (typeof first === "string") {
        route = first;
        values = args[1] ?? {};
        if (typeof args[2] === "number") expectedRevision = args[2];
      } else if (first !== null && typeof first === "object") {
        const recordArg = first as AnyRecord;
        if ("values" in recordArg || "route" in recordArg || "expectedRevision" in recordArg) {
          if (typeof recordArg.route === "string") route = recordArg.route;
          values = recordArg.values ?? {};
          if (typeof recordArg.expectedRevision === "number") expectedRevision = recordArg.expectedRevision;
          contextOverride = recordArg.context as OperationWireContext | undefined;
        } else {
          values = first;
          if (typeof args[1] === "number") expectedRevision = args[1];
        }
      }
      return manager.rpc.request("extHost.inbound.settingsUpdate", {
        pluginToken,
        request: { context: contextOverride ?? contextForCall(), route, expectedRevision, values },
      });
    };

    const uiUpdate = async (...args: unknown[]): Promise<unknown> => {
      throwIfAborted();
      let viewSessionID: string;
      let view: unknown;
      if (args.length >= 2) {
        viewSessionID = String(args[0]);
        view = args[1];
      } else {
        view = args[0];
        viewSessionID = (asRecord(view)?.id as string | undefined) ?? "main";
      }
      return manager.rpc.request("extHost.inbound.uiUpdate", { pluginToken, viewSessionID, view });
    };

    const registerCommand = (commandID: string, handler: unknown): { dispose(): void } => {
      const fn = toHandler(handler);
      if (!fn) throw platformError("invalidState", `invalid command handler for ${commandID}`);
      record.commands.set(commandID, fn);
      record.dynamicCommands.add(commandID);
      return {
        dispose: () => {
          if (record.commands.get(commandID) === fn) record.commands.delete(commandID);
          record.dynamicCommands.delete(commandID);
        },
      };
    };

    const registerService = (
      providerID: string,
      handlerOrMethods: unknown,
      options?: unknown,
    ): { dispose(): void } => {
      const entry: unknown =
        options !== null && typeof options === "object" && !Array.isArray(options)
          ? { ...(handlerOrMethods as AnyRecord), ...(options as AnyRecord) }
          : handlerOrMethods;
      record.providers.set(providerID, entry);
      record.dynamicProviders.add(providerID);
      return {
        dispose: () => {
          if (record.providers.get(providerID) === entry) record.providers.delete(providerID);
          record.dynamicProviders.delete(providerID);
        },
      };
    };

    const onUIEvent = (handler: unknown): { dispose(): void } => {
      const fn = toHandler(handler) ?? (typeof handler === "function" ? (handler as HandlerFn) : null);
      if (!fn) throw platformError("invalidState", "invalid UI event handler");
      record.uiHandler = fn;
      return {
        dispose: () => {
          if (record.uiHandler === fn) record.uiHandler = undefined;
        },
      };
    };

    const logFn = Object.assign(
      (...args: unknown[]) => {
        console.error(`[${record.pluginID}]`, ...args.map((a) => (typeof a === "string" ? a : JSON.stringify(a))));
      },
      {
        debug: (...args: unknown[]) => console.error(`[${record.pluginID}][debug]`, ...args),
        info: (...args: unknown[]) => console.error(`[${record.pluginID}][info]`, ...args),
        warn: (...args: unknown[]) => console.error(`[${record.pluginID}][warn]`, ...args),
        error: (...args: unknown[]) => console.error(`[${record.pluginID}][error]`, ...args),
      },
    );

    const highLevel = buildHighLevelApiSurface({
      defaultRoute: record.pluginID,
      invokeCapability: (capabilityID, input) => capability.request(capabilityID, input),
      settingsSnapshot,
      settingsUpdate,
      uiUpdate,
    });

    const api: AnyRecord = {
      ...highLevel,
      pluginID: record.pluginID,
      pluginVersion: record.pluginVersion,
      pluginToken,
      generation,
      identity: {
        pluginID: record.pluginID,
        ...(record.pluginVersion !== undefined ? { pluginVersion: record.pluginVersion } : {}),
      },
      runtime: {
        ...(manager.hostSessionID !== undefined ? { sessionID: manager.hostSessionID } : {}),
        ...(generation !== undefined ? { generation } : {}),
      },
      grantedCapabilities: [...record.grantedCapabilities],
      packageDir: record.packageDir,
      dataDir: record.dataDir,
      webviewRoot: record.webviewRoot,
      entryPath: record.entryPath,
      context: opContext,
      operationContext: opContext,
      signal,
      checkCancellation: throwIfAborted,
      capability,
      capabilities: capability,
      callCapability: capability.request,
      invokeCapability: capability.request,
      settingsSnapshot,
      settingsUpdate,
      uiUpdate,
      updateUI: uiUpdate,
      commands: {
        register: registerCommand,
        registerCommand,
        get: (id: string) => record.commands.get(id),
        list: () => [...record.commands.keys()],
      },
      registerCommand,
      services: {
        register: registerService,
        registerService,
        get: (id: string) => record.providers.get(id),
        list: () => [...record.providers.keys()],
      },
      registerService,
      registerProvider: registerService,
      onUIEvent,
      registerUIEventHandler: onUIEvent,
      onEvent: onUIEvent,
      log: logFn,
    };
    api.api = api;
    api.mactool = api;
    return api;
  }

  // -- helpers ---------------------------------------------------------------

  private requirePlugin(pluginID: string): PluginRecord {
    const record = this.plugins.get(pluginID);
    if (!record) {
      throw platformError("invalidState", `plugin not loaded: ${pluginID}`);
    }
    return record;
  }

  private requireActivePlugin(pluginID: string, context: OperationWireContext): PluginRecord {
    const record = this.requirePlugin(pluginID);
    // Loaded-but-never-activated plugins may still serve statically declared
    // handlers (tolerant interop); a deactivated plugin may not.
    const implicitlyUsable = record.state === "ready" && !record.everActive;
    if (record.state !== "active" && !implicitlyUsable) {
      throw platformError("invalidState", `plugin is not active (state: ${record.state}): ${pluginID}`, {
        operationID: context.operationID,
      });
    }
    if (record.generation !== undefined && context.generation !== record.generation) {
      throw platformError(
        "staleGeneration",
        `stale generation ${context.generation}; active generation is ${record.generation}`,
        { operationID: context.operationID, details: { expectedGeneration: record.generation } },
      );
    }
    return record;
  }

  private beginOperation(
    record: PluginRecord,
    context: OperationWireContext,
    controller: AbortController,
  ): OperationRecord {
    const operation: OperationRecord = {
      operationID: context.operationID,
      controller,
      context,
      finished: false,
    };
    record.operations.set(context.operationID, operation);
    return operation;
  }

  private endOperation(record: PluginRecord, operation: OperationRecord): void {
    operation.finished = true;
    if (record.operations.get(operation.operationID) === operation) {
      record.operations.delete(operation.operationID);
    }
    record.finishedOperations.add(operation.operationID);
  }

  private linkRpcCancellation(controller: AbortController, rpcCtx: RpcRequestContext): void {
    if (rpcCtx.signal.aborted) {
      controller.abort(rpcCtx.signal.reason);
      return;
    }
    rpcCtx.signal.addEventListener("abort", () => controller.abort(rpcCtx.signal.reason), { once: true });
  }

  private wrapExecutionError(err: unknown, operationID: string, controller: AbortController): unknown {
    if (controller.signal.aborted) {
      return platformError("cancelled", "operation cancelled", { operationID, outcome: "none", retry: "safe" });
    }
    if (err instanceof RpcError) {
      if (err.data?.operationID === undefined) {
        return new RpcError(err.code, err.message, {
          ...(err.data ?? { kind: "businessFailure", outcome: "none", retry: "never" }),
          operationID,
        });
      }
      return err;
    }
    const mapped = toRpcErrorObject(err, operationID);
    return new RpcError(mapped.code, mapped.message, mapped.data);
  }

  private normalizeInvocationResult(raw: unknown, operationID: string): unknown {
    const record = asRecord(raw);
    if (record && "output" in record && (record.operationID === operationID || Array.isArray(record.streams))) {
      const result: AnyRecord = {
        operationID,
        output: record.output ?? null,
        streams: Array.isArray(record.streams) ? record.streams : [],
      };
      if (Array.isArray(record.warnings)) result.warnings = record.warnings;
      return result;
    }
    return {
      operationID,
      output: raw === undefined ? null : raw,
      streams: [],
    };
  }

  private normalizeUIEventResult(raw: unknown): unknown {
    if (raw === undefined || raw === true) return { handled: true };
    if (raw === false) return { handled: false };
    const record = asRecord(raw);
    if (record) {
      if ("handled" in record) {
        const result: AnyRecord = { handled: record.handled === true };
        if (record.view !== undefined && record.view !== null) result.view = record.view;
        return result;
      }
      if (typeof record.kind === "string" && "id" in record) {
        return { handled: true, view: record };
      }
    }
    return { handled: true };
  }

  private async lifecycle<T>(pluginID: string, fn: (record: PluginRecord) => Promise<T>): Promise<T> {
    const record = this.requirePlugin(pluginID);
    return this.withLock(record, () => fn(record));
  }

  private async withPluginLockForNew<T>(params: AnyRecord, fn: () => Promise<T>): Promise<T> {
    const pluginID = typeof params.pluginID === "string" ? params.pluginID : undefined;
    const existing = pluginID ? this.plugins.get(pluginID) : undefined;
    if (!existing) return fn();
    return this.withLock(existing, fn);
  }

  private async withLock<T>(record: PluginRecord, fn: () => Promise<T>): Promise<T> {
    let release!: () => void;
    const next = new Promise<void>((resolve) => {
      release = resolve;
    });
    const previous = record.lock;
    record.lock = previous.then(() => next);
    await previous;
    try {
      return await fn();
    } finally {
      release();
    }
  }

}

// Kinds accepted when re-wrapping activation errors.
const ReservedKinds = new Set([
  "invalidState",
  "permissionDenied",
  "dependencyUnavailable",
  "cancelled",
  "deadlineExceeded",
  "resourceExpired",
  "quotaExceeded",
  "outcomeUnknown",
  "staleGeneration",
  "businessFailure",
  "revisionConflict",
]);
