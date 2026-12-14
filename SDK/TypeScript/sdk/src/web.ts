// @mactool/sdk/web —— 托管 WebView 前端桥接库。
//
// 宿主（Track E 的 PluginSchemeHandler）在 DocumentStart 向页面注入
// `window.mactool`（设计文档 5.2）：
//   mactool.invoke(commandSuffixOrFullID, args?) -> Promise<any>
//   mactool.on(event, handler) -> () => void   // 返回退订函数
//   window 控件：pin(slot?) / unpin() / expand() / close()
//   dialog：{ open(opts), save(opts) }
//
// 注入位置在不同宿主版本之间存在两种布局，本库两种都兼容，查找顺序为：
//   窗口控件：window.mactool.window.{pin,…} -> window.mactool.{pin,…} -> window.{pin,…}
//   对话框：  window.mactool.dialog.{open,save} -> window.dialog.{open,save}
//
// 在普通浏览器（非 MacTool 宿主）中，本库的每个调用都会抛出
// MacToolWebBridgeUnavailableError 并给出明确中文提示；
// `isMacToolHosted()` 可先做能力探测以便渲染降级 UI。

import type { PinSlot } from "./types.js";

export type { PinSlot };

/** 非宿主环境错误：所有桥接调用在无 `window.mactool` 时以此错误拒绝。 */
export class MacToolWebBridgeUnavailableError extends Error {
  readonly code = "MACTOOL_HOST_BRIDGE_UNAVAILABLE";
  constructor(message?: string) {
    super(
      message ??
        "当前页面未运行在 MacTool 托管 WebView 中（window.mactool 不可用）。" +
          "请在 MacTool 插件的 WebView 面板中打开此页面；浏览器调试时请注入 mock 的 window.mactool 或使用普通 Web API 替代桥接调用。",
    );
    this.name = "MacToolWebBridgeUnavailableError";
  }
}

/** 钉位槽位字符串（亦可传宿主自定义字符串）。 */
export type WebPinSlot = PinSlot | (string & {});

/** 文件对话框选项（与能力 ui.dialog.open-file 输入对齐）。 */
export interface WebOpenFileDialogOptions {
  title?: string;
  canChooseFiles?: boolean;
  canChooseDirectories?: boolean;
  allowsMultipleSelection?: boolean;
  allowedContentTypes?: string[];
}

export interface WebOpenFileDialogResult {
  cancelled: boolean;
  paths: string[];
}

export interface WebSaveFileDialogOptions {
  title?: string;
  defaultName?: string;
}

export interface WebSaveFileDialogResult {
  cancelled: boolean;
  path?: string;
}

/** 宿主注入的窗口控件函数集合。 */
export interface MacToolInjectedWindowControls {
  pin?: (slot?: WebPinSlot) => unknown;
  unpin?: () => unknown;
  expand?: () => unknown;
  close?: () => unknown;
}

/** 宿主注入的对话框函数集合。 */
export interface MacToolInjectedDialog {
  open?: (options?: WebOpenFileDialogOptions) => unknown;
  save?: (options?: WebSaveFileDialogOptions) => unknown;
}

/** `window.mactool` 的注入形状（各成员均可选，以兼容宿主渐进实现）。 */
export interface MacToolInjectedBridge extends MacToolInjectedWindowControls {
  invoke?: (command: string, args?: unknown) => Promise<unknown> | unknown;
  on?: (
    event: string,
    handler: (payload: unknown) => void,
  ) => unknown;
  window?: MacToolInjectedWindowControls;
  dialog?: MacToolInjectedDialog;
}

/** 类 window 对象：浏览器真实 `window` 或测试注入的伪造对象。 */
export interface MacToolHostWindowLike extends MacToolInjectedWindowControls {
  mactool?: MacToolInjectedBridge;
  window?: MacToolInjectedWindowControls | MacToolHostWindowLike;
  dialog?: MacToolInjectedDialog;
  // 某些测试夹具会把桥本身直接传进来（对象带 invoke 即视为桥）。
  invoke?: (command: string, args?: unknown) => Promise<unknown> | unknown;
  on?: (event: string, handler: (payload: unknown) => void) => unknown;
  [key: string]: unknown;
}

type AnyRecord = Record<string, unknown>;

function asRecord(value: unknown): AnyRecord | undefined {
  return typeof value === "object" && value !== null
    ? (value as AnyRecord)
    : undefined;
}

function fnOf(obj: unknown, key: string): ((...args: never[]) => unknown) | undefined {
  const rec = asRecord(obj);
  const value = rec?.[key];
  return typeof value === "function"
    ? (value as (...args: never[]) => unknown)
    : undefined;
}

/** 默认宿主窗口：浏览器的 `window`，Node 下为 `globalThis`（通常无桥）。 */
export function defaultHostWindow(): MacToolHostWindowLike {
  const g = globalThis as unknown as AnyRecord;
  const win = asRecord(g.window) ?? (g as unknown as MacToolHostWindowLike);
  return win as MacToolHostWindowLike;
}

/**
 * 解析注入的桥对象：优先取 `target.mactool`；若 target 本身带有
 * invoke/on（测试夹具直传桥对象），直接用 target 自身。
 */
export function resolveInjectedBridge(
  target?: MacToolHostWindowLike | null,
): MacToolInjectedBridge | undefined {
  const t = target ?? defaultHostWindow();
  const mactool = asRecord((t as AnyRecord).mactool);
  if (mactool && (typeof mactool.invoke === "function" || typeof mactool.on === "function")) {
    return mactool as MacToolInjectedBridge;
  }
  if (typeof (t as AnyRecord).invoke === "function" || typeof (t as AnyRecord).on === "function") {
    return t as unknown as MacToolInjectedBridge;
  }
  if (mactool) return mactool as MacToolInjectedBridge;
  return undefined;
}

/** 当前目标是否运行在 MacTool 托管 WebView 中。 */
export function isMacToolHosted(target?: MacToolHostWindowLike | null): boolean {
  const bridge = resolveInjectedBridge(target);
  return typeof bridge?.invoke === "function" || typeof bridge?.on === "function";
}

/** 取注入桥；不存在时抛 MacToolWebBridgeUnavailableError。 */
export function getMacToolHostBridge(
  target?: MacToolHostWindowLike | null,
): MacToolInjectedBridge {
  const bridge = resolveInjectedBridge(target);
  if (!bridge) throw new MacToolWebBridgeUnavailableError();
  return bridge;
}

/** 可选版 `getMacToolHostBridge`：不存在时返回 undefined 而不抛错。 */
export function getMacToolHostBridgeOptional(
  target?: MacToolHostWindowLike | null,
): MacToolInjectedBridge | undefined {
  return resolveInjectedBridge(target);
}

function findWindowControl(
  target: MacToolHostWindowLike,
  bridge: MacToolInjectedBridge | undefined,
  name: "pin" | "unpin" | "expand" | "close",
): ((...args: never[]) => unknown) | undefined {
  // 1) window.mactool.window.pin  2) window.mactool.pin  3) window.pin
  return (
    fnOf(bridge?.window, name) ??
    fnOf(bridge, name) ??
    fnOf(target, name) ??
    fnOf((target as AnyRecord).window, name)
  );
}

function findDialogFn(
  target: MacToolHostWindowLike,
  bridge: MacToolInjectedBridge | undefined,
  name: "open" | "save",
): ((...args: never[]) => unknown) | undefined {
  // 1) window.mactool.dialog.open  2) window.dialog.open
  return fnOf(bridge?.dialog, name) ?? fnOf(target.dialog, name);
}

function unavailable(name: string): MacToolWebBridgeUnavailableError {
  return new MacToolWebBridgeUnavailableError(
    `MacTool 托管桥缺少 ${name}：当前页面未运行在 MacTool 托管 WebView 中` +
      `（window.mactool.${name} 不可用）。请在 MacTool 插件的 WebView 面板中打开此页面；` +
      "浏览器调试时请注入 mock 的 window.mactool。",
  );
}

/** 归一化过的 WebView 桥接门面（前端插件实际使用的 API）。 */
export interface MacToolWebBridge {
  /** 是否检测到宿主注入。 */
  readonly isHosted: boolean;
  /** 调用后端命令（命令后缀或完整命令 ID）。 */
  invoke<Result = unknown>(command: string, args?: unknown): Promise<Result>;
  /** 订阅后端推送事件，返回退订函数。 */
  on(event: string, handler: (payload: unknown) => void): () => void;
  pin(slot?: WebPinSlot): Promise<void>;
  unpin(): Promise<void>;
  expand(): Promise<void>;
  close(): Promise<void>;
  openDialog(options?: WebOpenFileDialogOptions): Promise<WebOpenFileDialogResult>;
  saveDialog(options?: WebSaveFileDialogOptions): Promise<WebSaveFileDialogResult>;
  readonly window: {
    pin(slot?: WebPinSlot): Promise<void>;
    unpin(): Promise<void>;
    expand(): Promise<void>;
    close(): Promise<void>;
  };
  readonly dialog: {
    open(options?: WebOpenFileDialogOptions): Promise<WebOpenFileDialogResult>;
    save(options?: WebSaveFileDialogOptions): Promise<WebSaveFileDialogResult>;
  };
}

/**
 * 构造桥接门面。`target` 缺省时在**每次调用时**重新读取当前全局窗口
 * （因此单例 `mactool` 在页面加载后注入完成也能生效）。
 */
export function createMacToolWebBridge(
  target?: MacToolHostWindowLike,
): MacToolWebBridge {
  const currentTarget = (): MacToolHostWindowLike => target ?? defaultHostWindow();

  async function callControl(
    name: "pin" | "unpin" | "expand" | "close",
    arg?: unknown,
  ): Promise<void> {
    const t = currentTarget();
    const bridge = resolveInjectedBridge(t);
    const fn = findWindowControl(t, bridge, name);
    if (!fn) throw unavailable(`window.mactool.window.${name}`);
    if (arg !== undefined) await fn(arg as never);
    else await fn();
  }

  const windowControls: MacToolWebBridge["window"] = {
    pin: (slot?: WebPinSlot) => callControl("pin", slot),
    unpin: () => callControl("unpin"),
    expand: () => callControl("expand"),
    close: () => callControl("close"),
  };

  async function callDialog(
    name: "open" | "save",
    options?: WebOpenFileDialogOptions | WebSaveFileDialogOptions,
  ): Promise<unknown> {
    const t = currentTarget();
    const bridge = resolveInjectedBridge(t);
    const fn = findDialogFn(t, bridge, name);
    if (!fn) throw unavailable(`dialog.${name}`);
    return options !== undefined ? await fn(options as never) : await fn();
  }

  const dialogImpl: MacToolWebBridge["dialog"] = {
    open: async (options?: WebOpenFileDialogOptions) =>
      (await callDialog("open", options)) as WebOpenFileDialogResult,
    save: async (options?: WebSaveFileDialogOptions) =>
      (await callDialog("save", options)) as WebSaveFileDialogResult,
  };

  const bridge: MacToolWebBridge = {
    get isHosted() {
      return isMacToolHosted(currentTarget());
    },
    async invoke<Result = unknown>(command: string, args?: unknown): Promise<Result> {
      const injected = resolveInjectedBridge(currentTarget());
      const fn = fnOf(injected, "invoke");
      if (!fn) throw unavailable("invoke");
      return (await fn(command as never, args as never)) as Result;
    },
    on(event: string, handler: (payload: unknown) => void): () => void {
      const injected = resolveInjectedBridge(currentTarget());
      const fn = fnOf(injected, "on");
      if (!fn) throw unavailable("on");
      const off = fn(event as never, handler as never);
      return typeof off === "function" ? (off as () => void) : () => undefined;
    },
    pin: windowControls.pin,
    unpin: windowControls.unpin,
    expand: windowControls.expand,
    close: windowControls.close,
    openDialog: dialogImpl.open,
    saveDialog: dialogImpl.save,
    window: windowControls,
    dialog: dialogImpl,
  };
  return bridge;
}

/** `createMacToolWebBridge` 的别名。 */
export const createWebBridge = createMacToolWebBridge;

/**
 * 默认单例门面：每次调用时惰性解析 `window.mactool`，
 * 因此模块在注入完成前被 import 也无妨。
 */
export const mactool: MacToolWebBridge = createMacToolWebBridge();

/** `mactool` 的别名导出。 */
export const macToolWeb = mactool;

/** 便捷单例方法：`invoke(command, args?)`。 */
export async function invoke<Result = unknown>(
  command: string,
  args?: unknown,
): Promise<Result> {
  return mactool.invoke<Result>(command, args);
}

/** 便捷单例方法：`on(event, handler)`，返回退订函数。 */
export function on(
  event: string,
  handler: (payload: unknown) => void,
): () => void {
  return mactool.on(event, handler);
}

export function pin(slot?: WebPinSlot): Promise<void> {
  return mactool.pin(slot);
}

export function unpin(): Promise<void> {
  return mactool.unpin();
}

export function expand(): Promise<void> {
  return mactool.expand();
}

/** 关闭当前托管窗口（命名避免与全局 `close` 混淆）。 */
export function closeMacToolWindow(): Promise<void> {
  return mactool.close();
}

export function openDialog(
  options?: WebOpenFileDialogOptions,
): Promise<WebOpenFileDialogResult> {
  return mactool.openDialog(options);
}

export function saveDialog(
  options?: WebSaveFileDialogOptions,
): Promise<WebSaveFileDialogResult> {
  return mactool.saveDialog(options);
}

export default mactool;
