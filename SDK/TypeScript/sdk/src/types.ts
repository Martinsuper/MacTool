// @mactool/sdk 核心类型与能力目录。
//
// 真源（W0 冻结契约，不得漂移）：
// - docs/unified-ts-plugin-platform-design.md 第 4、5 节
// - MacTool/PluginSDK/Public/StandardCapabilities.swift（StandardCapabilityID）
// - MacTool/PluginSDK/Public/InteractiveUIModels.swift（InteractiveUI*）
// - MacTool/PluginSDK/Protocol/{SettingsMessages,InvocationMessages}.swift
//
// 能力 ID 一律为小写 ASCII 点分 + 短横线命名（如 `ui.webview.post-message`），
// 与 Swift `CapabilityID` 的 `.namespaced` 规则一致：不允许大写字母与下划线。

/** 任意 JSON 值（与宿主 JSONValue 对齐）。 */
export type JsonValue =
  | string
  | number
  | boolean
  | null
  | JsonValue[]
  | { [key: string]: JsonValue };

/** JSON 对象。 */
export type JsonObject = { [key: string]: JsonValue };

/** 副作用类别（与 Swift EffectKind 一致）。 */
export type EffectKind = "pure" | "localMutation" | "remoteMutation";

/** 命令呈现模式（与 ManifestContributions.CommandDisplayMode 一致）。 */
export type CommandDisplayMode = "noView" | "view" | "menuBar";

/** 视图容器类型（与 ManifestContributions.ViewKind 一致）。 */
export type ViewKind = "declarative" | "webview";

/** 托管视图窗口形态（与 ManifestContributions.ViewWindowStyle 一致）。 */
export type ViewWindowStyle = "standard" | "floatingPanel";

/** 钉位槽位（设计文档 5.2：可选 8 槽位）。 */
export type PinSlot =
  | "top-right"
  | "top-left"
  | "bottom-right"
  | "bottom-left"
  | "middle-right"
  | "middle-left"
  | "top-center"
  | "bottom-center";

// ---------------------------------------------------------------------------
// 标准能力目录：逐字对齐 StandardCapabilities.swift 的 StandardCapabilityID
// ---------------------------------------------------------------------------

/** v1 标准能力 ID 常量（键名与 Swift `StandardCapabilityID` 静态成员一一对应）。 */
export const StandardCapabilityID = {
  clipboardRead: "clipboard.read",
  clipboardWrite: "clipboard.write",
  uiHud: "ui.hud",
  uiToast: "ui.toast",
  uiViewRender: "ui.view.render",
  uiViewUpdate: "ui.view.update",
  uiWebviewOpen: "ui.webview.open",
  uiWebviewPostMessage: "ui.webview.post-message",
  uiWebviewClose: "ui.webview.close",
  uiApprovalRequest: "ui.approval.request",
  uiDialogOpenFile: "ui.dialog.open-file",
  uiDialogSaveFile: "ui.dialog.save-file",
  networkEgress: "network.egress",
  fileRead: "file.read",
  fileWrite: "file.write",
  storageKVGet: "storage.kv.get",
  storageKVSet: "storage.kv.set",
  storageKVDelete: "storage.kv.delete",
  storageKVList: "storage.kv.list",
  secretsGet: "secrets.get",
  secretsSet: "secrets.set",
  secretsDelete: "secrets.delete",
  authBiometric: "auth.biometric",
  systemOpen: "system.open",
  systemFrontmostApp: "system.frontmost-app",
  systemSelectedText: "system.selected-text",
  statusBarUpdate: "status-bar.update",
  processExec: "process.exec",
} as const;

/** 标准能力 ID 字面量联合类型。 */
export type StandardCapabilityIDValue =
  (typeof StandardCapabilityID)[keyof typeof StandardCapabilityID];

/** `StandardCapabilityID` 别名（便于只读引用风格的调用方）。 */
export const CAPABILITY_IDS = StandardCapabilityID;

/** 全部 v1 标准能力 ID 列表（顺序与 Swift `StandardCapabilityID.all` 一致）。 */
export const ALL_STANDARD_CAPABILITY_IDS: StandardCapabilityIDValue[] = [
  StandardCapabilityID.clipboardRead,
  StandardCapabilityID.clipboardWrite,
  StandardCapabilityID.uiHud,
  StandardCapabilityID.uiToast,
  StandardCapabilityID.uiViewRender,
  StandardCapabilityID.uiViewUpdate,
  StandardCapabilityID.uiWebviewOpen,
  StandardCapabilityID.uiWebviewPostMessage,
  StandardCapabilityID.uiWebviewClose,
  StandardCapabilityID.uiApprovalRequest,
  StandardCapabilityID.uiDialogOpenFile,
  StandardCapabilityID.uiDialogSaveFile,
  StandardCapabilityID.networkEgress,
  StandardCapabilityID.fileRead,
  StandardCapabilityID.fileWrite,
  StandardCapabilityID.storageKVGet,
  StandardCapabilityID.storageKVSet,
  StandardCapabilityID.storageKVDelete,
  StandardCapabilityID.storageKVList,
  StandardCapabilityID.secretsGet,
  StandardCapabilityID.secretsSet,
  StandardCapabilityID.secretsDelete,
  StandardCapabilityID.authBiometric,
  StandardCapabilityID.systemOpen,
  StandardCapabilityID.systemFrontmostApp,
  StandardCapabilityID.systemSelectedText,
  StandardCapabilityID.statusBarUpdate,
  StandardCapabilityID.processExec,
];

// ---------------------------------------------------------------------------
// 能力输入/输出 DTO（设计文档第 4 节表格逐行对应）
// ---------------------------------------------------------------------------

export interface ClipboardReadOutput {
  text?: string;
  imageBase64?: string;
  changeCount: number;
}

export interface ClipboardWriteInput {
  text?: string;
  imageBase64?: string;
  concealed?: boolean;
  ttlSeconds?: number;
  pasteToFrontmost?: boolean;
}

export interface ClipboardWriteOutput {
  written: true;
  changeCount: number;
}

export interface UiHudInput {
  message: string;
  icon?: string;
  durationMs?: number;
}

export interface UiHudOutput {
  shown: true;
}

export interface UiToastInput {
  title: string;
  message?: string;
  style?: "info" | "success" | "failure";
}

export interface UiToastOutput {
  shown: true;
}

export interface UiViewRenderInput {
  viewSessionID?: string;
  view: InteractiveUIView;
}

export interface UiViewRenderOutput {
  viewSessionID: string;
}

export interface UiViewUpdateInput {
  viewSessionID: string;
  view: InteractiveUIView;
}

export interface UiViewUpdateOutput {
  updated: true;
}

/** 托管 WebView 打开规格（对齐 InteractiveUIModels.ManagedWebViewOpenSpec）。 */
export interface WebViewOpenInput {
  viewID: string;
  title?: string;
  entry?: string;
  width?: number;
  height?: number;
  style?: ViewWindowStyle;
  pinnable?: boolean;
}

export interface WebViewOpenOutput {
  windowID: string;
}

export interface WebViewPostMessageInput {
  windowID: string;
  event: string;
  payload?: JsonValue;
}

export interface WebViewPostMessageOutput {
  delivered: boolean;
}

export interface WebViewCloseInput {
  windowID: string;
}

export interface WebViewCloseOutput {
  closed: boolean;
}

/** 审批卡片字段（对齐 InteractiveUIModels.ApprovalField）。 */
export interface ApprovalField {
  label: string;
  value: string;
}

export interface ApprovalRequestInput {
  title: string;
  reason: string;
  fields?: ApprovalField[];
  timeoutSeconds?: number;
  approveLabel?: string;
  rejectLabel?: string;
}

export interface ApprovalRequestOutput {
  approved: boolean;
  reason?: string;
}

export interface DialogOpenFileInput {
  title?: string;
  canChooseFiles?: boolean;
  canChooseDirectories?: boolean;
  allowsMultipleSelection?: boolean;
  allowedContentTypes?: string[];
}

export interface DialogOpenFileOutput {
  cancelled: boolean;
  paths: string[];
}

export interface DialogSaveFileInput {
  title?: string;
  defaultName?: string;
}

export interface DialogSaveFileOutput {
  cancelled: boolean;
  path?: string;
}

/**
 * `network.egress` 能力输入（对齐 FileNetworkCapabilityHandler 的解析字段）。
 * `account` 为必填的受管账户作用域，由宿主据此隔离凭据与目的地策略。
 */
export interface NetworkEgressInput {
  account: string;
  url: string;
  method?: string;
  headers?: Record<string, string>;
  bodyBase64?: string;
  credentialRef?: string;
}

/**
 * `network.egress` 能力输出（FileNetworkCapabilityHandler.networkOutput）。
 * 注意：当前后端只返回目标与规模摘要，不返回响应正文。
 */
export interface NetworkEgressOutput {
  host: string;
  scheme: string;
  statusCode: number;
  byteCount: number;
  summary: string;
}

/** `http.fetch` 便捷输入：`body` 会在发送前编码为 `bodyBase64`。 */
export interface HttpFetchInput {
  account: string;
  url: string;
  method?: string;
  headers?: Record<string, string>;
  body?: string | Uint8Array;
  bodyBase64?: string;
  credentialRef?: string;
}

export interface StorageKVGetOutput<Value = JsonValue> {
  found: boolean;
  value?: Value;
}

export interface StorageKVSetOutput {
  saved: true;
}

export interface StorageKVDeleteOutput {
  deleted: boolean;
}

export interface StorageKVListOutput {
  keys: string[];
}

/** `file.read` 输入（`account` 必填，见 FileNetworkCapabilityHandler）。 */
export interface FileReadInput {
  account: string;
  path: string;
  maximumBytes?: number;
}

/** `file.write` 输入。 */
export interface FileWriteInput {
  account: string;
  path: string;
  dataBase64: string;
}

/** `files.write` 便捷输入：`data` 会编码为 `dataBase64`。 */
export interface FileWriteConvenienceInput {
  account: string;
  path: string;
  data?: string | Uint8Array;
  dataBase64?: string;
}

/**
 * 文件能力输出（FileNetworkCapabilityHandler.fileOutput）。
 * 当前后端不回传文件正文，只回规范化相对路径、字节数与脱敏摘要。
 */
export interface FileCapabilityOutput {
  path: string;
  byteCount: number;
  summary: string;
}

export interface SecretGetOutput {
  found: boolean;
  value?: string;
}

export interface SecretSetOutput {
  saved: true;
}

export interface SecretDeleteOutput {
  deleted: boolean;
}

export interface BiometricInput {
  reason: string;
}

export interface BiometricOutput {
  authenticated: boolean;
  error?: string;
}

export interface SystemOpenOutput {
  opened: boolean;
}

export interface FrontmostAppOutput {
  bundleID?: string;
  name?: string;
  pid?: number;
}

export interface SelectedTextOutput {
  text?: string;
}

export interface StatusBarUpdateInput {
  title?: string;
  fraction?: number;
  rings?: number[][];
  tooltip?: string;
}

export interface StatusBarUpdateOutput {
  updated: true;
}

export interface ProcessExecInput {
  executable: string;
  args?: string[];
  stdin?: string;
  timeoutMs?: number;
}

export interface ProcessExecOutput {
  exitCode: number;
  stdout: string;
  stderr: string;
  timedOut: boolean;
}

// ---------------------------------------------------------------------------
// 交互式声明 UI DTO（对齐 InteractiveUIModels.swift 的 JSON 契约）
// ---------------------------------------------------------------------------
// 序列化规则与 Swift `jsonRepresentation` 一致：可选字段缺省时省略该键，
// 空数组（accessories/actions/metadata/options）同样省略，`isLoading`/`required`
// 为 false 时省略。`ui.ts` 的构造器保证生成的数据严格符合此规则。

export type InteractiveActionKind =
  | "copy"
  | "paste"
  | "openURL"
  | "runCallback"
  | "submit";

export type InteractiveActionStyle = "default" | "destructive";

export interface InteractiveAction {
  id: string;
  title: string;
  kind: InteractiveActionKind;
  shortcut?: string;
  style?: InteractiveActionStyle;
  payload?: JsonValue;
}

export interface InteractiveAccessory {
  text?: string;
  tag?: string;
  color?: string;
  icon?: string;
}

export interface InteractiveListItem {
  id: string;
  title: string;
  subtitle?: string;
  icon?: string;
  accessories?: InteractiveAccessory[];
  detailMarkdown?: string;
  actions?: InteractiveAction[];
}

export interface InteractiveListSection {
  id: string;
  title?: string;
  items: InteractiveListItem[];
}

export interface InteractiveListView {
  kind: "list";
  id: string;
  navigationTitle?: string;
  searchPlaceholder?: string;
  searchText?: string;
  isLoading?: boolean;
  throttleSearchMs?: number;
  sections: InteractiveListSection[];
}

export interface InteractiveDetailMetadata {
  label: string;
  value: string;
  color?: string;
}

export interface InteractiveDetailView {
  kind: "detail";
  id: string;
  navigationTitle?: string;
  markdown: string;
  metadata?: InteractiveDetailMetadata[];
  actions?: InteractiveAction[];
}

export type InteractiveFormFieldKind =
  | "text"
  | "password"
  | "textArea"
  | "toggle"
  | "dropdown"
  | "filePicker";

export interface InteractiveFormOption {
  label: string;
  value: string;
}

export interface InteractiveFormField {
  id: string;
  kind: InteractiveFormFieldKind;
  title: string;
  placeholder?: string;
  value?: JsonValue;
  required?: boolean;
  options?: InteractiveFormOption[];
}

export interface InteractiveFormView {
  kind: "form";
  id: string;
  navigationTitle?: string;
  submitTitle?: string;
  fields: InteractiveFormField[];
  actions?: InteractiveAction[];
}

/** 三种根交互视图的联合（以 `kind` 区分，与 Swift InteractiveUIView 一致）。 */
export type InteractiveUIView =
  | InteractiveListView
  | InteractiveDetailView
  | InteractiveFormView;

/** 宿主回送插件的交互事件（对齐 InteractiveUIModels.InteractiveUIEvent）。 */
export type InteractiveUIEvent =
  | { kind: "searchChanged"; query: string }
  | {
      kind: "actionTriggered";
      actionID: string;
      itemID?: string;
      values?: Record<string, JsonValue>;
    }
  | { kind: "formSubmitted"; values: Record<string, JsonValue> }
  | { kind: "viewClosed" };

// ---------------------------------------------------------------------------
// 操作线缆上下文、设置与桥接
// ---------------------------------------------------------------------------

/** 操作线缆上下文（对齐 OperationContextDTOs.OperationWireContext）。 */
export interface OperationWireContext {
  sessionID: string;
  generation: string;
  operationID: string;
  parentOperationID?: string;
  remainingBudgetMs: number;
}

/** 设置快照（对齐 SettingsMessages.SettingsSnapshotResult + 路由）。 */
export interface SettingsSnapshot<Values = Record<string, JsonValue>> {
  route: string;
  revision: number;
  values: Values;
}

/** 设置快照线缆结果（桥接层可返回不带 route 的原始结果，由 API 补齐）。 */
export interface SettingsSnapshotResult<Values = Record<string, JsonValue>> {
  revision: number;
  values: Values;
  route?: string;
}

export interface SettingsUpdateRequest {
  route: string;
  expectedRevision: number;
  values: Record<string, JsonValue>;
}

export interface SettingsUpdateResult {
  revision: number;
}

/** 一次能力调用请求（桥接层入参）。 */
export interface CapabilityInvokeRequest {
  capabilityID: StandardCapabilityIDValue | string;
  input: JsonValue;
  context?: OperationWireContext;
}

/**
 * 宿主桥接层：由共享 Node Extension Host 运行时（Track A）实现，
 * 把插件的能力/设置/UI 更新转发给 Swift 宿主。本 SDK 不直接接触
 * `pluginToken` 与线缆信封——那是运行时适配层的职责。
 *
 * `invokeCapability` 的返回值可以是能力原始输出，也可以是线缆的
 * `CapabilityRequestResult`（`{ operationID, output }`）；SDK 会在后者
 * 情形下自动解包 `output`。
 */
export interface MacToolBridge {
  invokeCapability(
    capabilityID: StandardCapabilityIDValue | string,
    input: JsonValue,
    context?: OperationWireContext,
  ): Promise<unknown>;
  /** 读取设置快照（线缆为 extHost.inbound.settingsSnapshot）。 */
  settingsSnapshot(route: string): Promise<SettingsSnapshotResult>;
  /** 整份替换设置（线缆为 extHost.inbound.settingsUpdate）。 */
  settingsUpdate(request: SettingsUpdateRequest): Promise<SettingsUpdateResult>;
  /**
   * 后台更新已渲染视图（线缆为 extHost.inbound.uiUpdate）。
   * 仅当桥未实现 `invokeCapability` 时，`ui.updateView` 才走此通道；
   * 正常情况下视图更新走 `ui.view.update` 能力。
   */
  uiUpdate?(request: {
    viewSessionID: string;
    view: InteractiveUIView;
  }): Promise<unknown>;
}

/**
 * 宽松桥接形状：`createMacToolAPI` 的运行时适配会依次尝试
 * `invokeCapability` / `capability` / `requestCapability` / `call("extHost.inbound.capability", …)`，
 * 设置方法同理。插件代码应以严格的 {@link MacToolBridge} 为准。
 */
export interface MacToolBridgeLike {
  invokeCapability?: MacToolBridge["invokeCapability"];
  capability?: MacToolBridge["invokeCapability"];
  requestCapability?: MacToolBridge["invokeCapability"];
  settingsSnapshot?: MacToolBridge["settingsSnapshot"];
  settingsUpdate?: MacToolBridge["settingsUpdate"];
  uiUpdate?: MacToolBridge["uiUpdate"];
  call?: (method: string, params: unknown) => Promise<unknown>;
}

export interface CreateMacToolAPIOptions {
  /** 本次操作绑定的线缆上下文，透传给桥接层的每次能力调用。 */
  context?: OperationWireContext;
  operationContext?: OperationWireContext;
}

// ---------------------------------------------------------------------------
// MacToolAPI：面向插件的强类型能力门面
// ---------------------------------------------------------------------------

export interface ClipboardAPI {
  read(): Promise<ClipboardReadOutput>;
  write(input: ClipboardWriteInput | string): Promise<ClipboardWriteOutput>;
}

export interface UiAPI {
  hud(input: UiHudInput | string): Promise<UiHudOutput>;
  toast(input: UiToastInput | string): Promise<UiToastOutput>;
  renderView(input: UiViewRenderInput | InteractiveUIView): Promise<UiViewRenderOutput>;
  updateView(
    viewSessionID: string,
    view: InteractiveUIView,
  ): Promise<UiViewUpdateOutput>;
  updateView(input: UiViewUpdateInput): Promise<UiViewUpdateOutput>;
  openWebView(input: WebViewOpenInput): Promise<WebViewOpenOutput>;
  postWebViewMessage(input: WebViewPostMessageInput): Promise<WebViewPostMessageOutput>;
  postWebViewMessage(
    windowID: string,
    event: string,
    payload?: JsonValue,
  ): Promise<WebViewPostMessageOutput>;
  closeWebView(windowID: string | WebViewCloseInput): Promise<WebViewCloseOutput>;
  requestApproval(input: ApprovalRequestInput): Promise<ApprovalRequestOutput>;
  openFileDialog(input?: DialogOpenFileInput): Promise<DialogOpenFileOutput>;
  saveFileDialog(input?: DialogSaveFileInput | string): Promise<DialogSaveFileOutput>;
}

export interface HttpAPI {
  /** 经 `network.egress` 能力发出受控请求，返回目标摘要（不含响应正文）。 */
  fetch(input: HttpFetchInput): Promise<NetworkEgressOutput>;
}

export interface NetworkAPI extends HttpAPI {
  egress(input: HttpFetchInput): Promise<NetworkEgressOutput>;
}

export interface StorageKVAPI {
  get<Value = JsonValue>(key: string): Promise<StorageKVGetOutput<Value>>;
  set(key: string, value: JsonValue): Promise<StorageKVSetOutput>;
  delete(key: string): Promise<StorageKVDeleteOutput>;
  list(prefix?: string | { prefix?: string }): Promise<StorageKVListOutput>;
}

export interface StorageAPI {
  kv: StorageKVAPI;
  // `storage.kv` 的快捷别名（与 kv.* 同对象语义）。
  get<Value = JsonValue>(key: string): Promise<StorageKVGetOutput<Value>>;
  set(key: string, value: JsonValue): Promise<StorageKVSetOutput>;
  delete(key: string): Promise<StorageKVDeleteOutput>;
  list(prefix?: string | { prefix?: string }): Promise<StorageKVListOutput>;
}

export interface FilesAPI {
  read(input: FileReadInput): Promise<FileCapabilityOutput>;
  write(input: FileWriteConvenienceInput): Promise<FileCapabilityOutput>;
}

export interface SecretsAPI {
  get(key: string): Promise<SecretGetOutput>;
  set(key: string, value: string): Promise<SecretSetOutput>;
  delete(key: string): Promise<SecretDeleteOutput>;
}

export interface AuthAPI {
  biometric(reason: string | BiometricInput): Promise<BiometricOutput>;
}

export interface SystemAPI {
  open(target: string | { target: string }): Promise<SystemOpenOutput>;
  frontmostApp(): Promise<FrontmostAppOutput>;
  selectedText(): Promise<SelectedTextOutput>;
}

export interface StatusBarAPI {
  update(input: StatusBarUpdateInput): Promise<StatusBarUpdateOutput>;
}

export interface ProcessAPI {
  exec(input: ProcessExecInput): Promise<ProcessExecOutput>;
  /** `exec` 的别名。 */
  run(input: ProcessExecInput): Promise<ProcessExecOutput>;
}

export interface SettingsAPI {
  /** 读取快照：返回 `{ route, revision, values }`。 */
  get<Values = Record<string, JsonValue>>(
    route: string,
  ): Promise<SettingsSnapshot<Values>>;
  /** `get` 的别名（对齐 Swift SettingsAccess.snapshot）。 */
  snapshot<Values = Record<string, JsonValue>>(
    route: string,
  ): Promise<SettingsSnapshot<Values>>;
  /** 整份替换；版本号不匹配时宿主返回 revisionConflict，绝不静默覆盖。 */
  update(
    route: string,
    values: Record<string, JsonValue>,
    expectedRevision: number,
  ): Promise<SettingsUpdateResult>;
  update(request: SettingsUpdateRequest): Promise<SettingsUpdateResult>;
}

/**
 * MacToolAPI：插件通过上下文拿到的能力门面。每个方法的线缆能力 ID 严格
 * 对齐 `StandardCapabilityID`（见 `StandardCapabilityID` 常量与
 * ALL_STANDARD_CAPABILITY_IDS）；`settings` 走设置快照/更新通道而非能力通道。
 */
export interface MacToolAPI {
  clipboard: ClipboardAPI;
  ui: UiAPI;
  http: HttpAPI;
  /** `http` 的别名（同一组网络出口方法，另含 `egress`）。 */
  network: NetworkAPI;
  storage: StorageAPI;
  /** `storage` 的别名命名（单数形式与能力命名空间 `storage.kv.*` 对齐）。 */
  files: FilesAPI;
  /** `files` 的别名（同一对象）。 */
  file: FilesAPI;
  secrets: SecretsAPI;
  auth: AuthAPI;
  system: SystemAPI;
  statusBar: StatusBarAPI;
  /** `statusBar` 的全小写别名（同一对象）。 */
  statusbar: StatusBarAPI;
  process: ProcessAPI;
  settings: SettingsAPI;
}

// ---------------------------------------------------------------------------
// 插件定义与上下文
// ---------------------------------------------------------------------------

export interface PluginLogger {
  debug: (...args: unknown[]) => void;
  info: (...args: unknown[]) => void;
  warn: (...args: unknown[]) => void;
  error: (...args: unknown[]) => void;
}

/** 类型化服务调用请求（供 `PluginContext.services.invoke` 与服务处理器参数）。 */
export interface ServiceInvokeRequest<Input = JsonValue> {
  providerID: string;
  configurationID: string;
  contractID: string;
  contractVersion: string;
  methodID: string;
  input: Input;
}

/** 激活时由 Extension Host 注入的插件级上下文（不绑定某次操作）。 */
export interface PluginContext {
  /** 清单插件 ID（宿主权威身份）。 */
  pluginID?: string;
  pluginVersion?: string;
  sessionID?: string;
  generation?: string;
  identity?: { pluginID: string; pluginVersion?: string };
  runtime?: { sessionID?: string; generation?: string };
  /** 能力门面（插件级通道；操作内请使用 CommandContext.api）。 */
  api: MacToolAPI;
  /** `api` 的别名（同一对象）。 */
  mactool: MacToolAPI;
  settings: SettingsAPI;
  services?: {
    invoke<Input = JsonValue>(request: ServiceInvokeRequest<Input>): Promise<unknown>;
  };
  log?: PluginLogger;
  signal?: AbortSignal;
  checkCancellation?: () => void;
}

/** 命令执行上下文：`CommandContext.api` 的每次调用绑定本操作上下文。 */
export interface CommandContext extends PluginContext {
  commandID: string;
  operationID?: string;
  /** 线缆操作上下文（宿主签发；插件只读透传给桥接层）。 */
  context?: OperationWireContext;
  operationContext?: OperationWireContext;
  viewSessionID?: string;
  /** 已取消时抛错；长循环/分块工作应主动检查。 */
  checkCancellation(): void;
}

/** 服务调用上下文。 */
export interface ServiceContext extends CommandContext {
  providerID?: string;
  configurationID?: string;
  contractID?: string;
  contractVersion?: string;
  methodID?: string;
}

/** MCP 网关转发调用上下文（路由已在宿主侧解析到目标命令）。 */
export interface MCPToolContext extends CommandContext {
  toolName: string;
  mcpToolName?: string;
}

/** 命令处理器：输入经清单 inputSchema 校验，输出在提交前校验。 */
export type CommandHandler<Input = unknown, Output = unknown> =
  | ((
      input: Input,
      context: CommandContext,
    ) => Output | Promise<Output>)
  | {
      handler: (
        input: Input,
        context: CommandContext,
      ) => Output | Promise<Output>;
    };

/** 服务提供者处理器（provider / contract / method 由宿主路由）。 */
export type ServiceHandler<Input = unknown, Output = unknown> =
  | ((
      input: Input,
      context: ServiceContext,
    ) => Output | Promise<Output>)
  | {
      handler: (
        input: Input,
        context: ServiceContext,
      ) => Output | Promise<Output>;
    };

/** MCP 工具处理器；`MCPToolContext` 可得工具名与目标命令信息。 */
export type MCPToolHandler<Input = unknown, Output = unknown> =
  | ((
      input: Input,
      context: MCPToolContext,
    ) => Output | Promise<Output>)
  | {
      handler: (
        input: Input,
        context: MCPToolContext,
      ) => Output | Promise<Output>;
    };

export interface CommandEntry<Input = unknown, Output = unknown> {
  id: string;
  handler: CommandHandler<Input, Output>;
  title?: string;
  subtitle?: string;
  keywords?: string[];
  mode?: CommandDisplayMode;
}

export interface ServiceEntry<Input = unknown, Output = unknown> {
  id?: string;
  providerID?: string;
  contractID?: string;
  contractVersion?: string;
  methodID?: string;
  handler: ServiceHandler<Input, Output>;
}

export interface MCPToolEntry<Input = unknown, Output = unknown> {
  name: string;
  description?: string;
  /** 路由到的命令 ID（必须已在清单与本定义中声明）。 */
  command?: string;
  handler?: MCPToolHandler<Input, Output>;
}

export type PluginCommands =
  | Record<string, CommandHandler>
  | CommandEntry[]
  | readonly CommandEntry[];

export type PluginServices =
  | Record<string, ServiceHandler>
  | ServiceEntry[]
  | readonly ServiceEntry[];

export type PluginMCPTools =
  | Record<string, MCPToolHandler>
  | MCPToolEntry[]
  | readonly MCPToolEntry[];

/** UI 事件处理结果：返回新视图表示更新视图；返回信封表示显式控制。 */
export type UIEventResult =
  | InteractiveUIView
  | { handled?: boolean; view?: InteractiveUIView }
  | void
  | undefined
  | null;

/**
 * 插件定义（`definePlugin` 的入参，也是默认导出应满足的形状）。
 *
 * `commands` / `services` / `mcpTools` 既可用记录（键即 ID/名称），
 * 也可用条目数组（条目自带 `id`/`name` 与 `handler`）；Extension Host
 * 运行时用 `getCommandHandlers` / `getServiceHandlers` / `getMCPToolHandlers`
 * 归一化，不依赖调用方选哪种写法。
 */
export interface PluginDefinition {
  commands?: PluginCommands;
  services?: PluginServices;
  mcpTools?: PluginMCPTools;
  activate?: (context: PluginContext) => void | Promise<void>;
  deactivate?: (context: PluginContext) => void | Promise<void>;
  /**
   * 宿主持有交互视图时的事件回调（`extHost.ui.event`）。
   * 返回新的 InteractiveUIView 即更新该视图；返回 `{ handled, view }` 亦可。
   */
  onUIEvent?: (
    event: InteractiveUIEvent,
    context: PluginContext & { viewSessionID?: string },
  ) => UIEventResult | Promise<UIEventResult>;
}
