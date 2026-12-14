// 交互式声明 UI DSL 构造器。
//
// 生成的数据严格符合 InteractiveUIModels.swift 的 JSON 契约：
// - 根视图以 `kind` 区分：list / detail / form；
// - 可选字段缺省时省略该键（不输出 null / undefined）；
// - 空数组（accessories / actions / metadata / options）省略该键；
// - `isLoading`、`required` 为 false 时省略该键；
// - 动作 kind 只能是 copy / paste / openURL / runCallback / submit
//   （注意：DSL 中的 `callback` 构造器生成 kind `runCallback`）。
//
// 所有构造器都接受「已成型」的原始对象并做归一化（去 undefined/null、
// 省略空数组），因此手写字面量与构造器产物可混用。

import type {
  InteractiveAccessory,
  InteractiveAction,
  InteractiveActionKind,
  InteractiveActionStyle,
  InteractiveDetailMetadata,
  InteractiveDetailView,
  InteractiveFormField,
  InteractiveFormFieldKind,
  InteractiveFormOption,
  InteractiveFormView,
  InteractiveListItem,
  InteractiveListSection,
  InteractiveListView,
  InteractiveUIView,
  JsonValue,
} from "./types.js";

// ---------------------------------------------------------------------------
// 内部归一化工具
// ---------------------------------------------------------------------------

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

/** 复制对象并去掉值为 undefined / null 的键（与 Swift 可选字段的省略语义对齐）。 */
function cleanObject(source: object): Record<string, unknown> {
  const out: Record<string, unknown> = {};
  for (const [key, value] of Object.entries(source as Record<string, unknown>)) {
    if (value !== undefined && value !== null) out[key] = value;
  }
  return out;
}

function requireString(value: unknown, field: string): string {
  if (typeof value !== "string") {
    throw new TypeError(`ui.${field} 必须为字符串：${String(value)}`);
  }
  return value;
}

const ACTION_KINDS: InteractiveActionKind[] = [
  "copy",
  "paste",
  "openURL",
  "runCallback",
  "submit",
];

const FORM_FIELD_KINDS: InteractiveFormFieldKind[] = [
  "text",
  "password",
  "textArea",
  "toggle",
  "dropdown",
  "filePicker",
];

export function normalizeAction(raw: InteractiveAction | Record<string, unknown>): InteractiveAction {
  if (!isRecord(raw)) throw new TypeError("ui.action 必须是对象");
  const id = requireString(raw.id, "action.id");
  const title = requireString(raw.title, "action.title");
  const kind = raw.kind as InteractiveActionKind;
  if (!ACTION_KINDS.includes(kind)) {
    throw new TypeError(
      `ui.action.kind 非法：${String(raw.kind)}（仅允许 ${ACTION_KINDS.join("/")}）`,
    );
  }
  const out: Record<string, unknown> = { id, title, kind };
  if (typeof raw.shortcut === "string") out.shortcut = raw.shortcut;
  if (raw.style !== undefined && raw.style !== null) out.style = raw.style;
  if (raw.payload !== undefined && raw.payload !== null) out.payload = raw.payload;
  return out as unknown as InteractiveAction;
}

export function normalizeActions(
  raw: readonly (InteractiveAction | Record<string, unknown>)[] | undefined | null,
): InteractiveAction[] {
  if (!raw || raw.length === 0) return [];
  return raw.map((entry) => normalizeAction(entry));
}

export function normalizeAccessory(
  raw: InteractiveAccessory | Record<string, unknown>,
): InteractiveAccessory {
  if (!isRecord(raw)) throw new TypeError("ui.accessory 必须是对象");
  return cleanObject(raw) as InteractiveAccessory;
}

export function normalizeAccessories(
  raw: readonly (InteractiveAccessory | Record<string, unknown>)[] | undefined | null,
): InteractiveAccessory[] {
  if (!raw || raw.length === 0) return [];
  return raw.map((entry) => normalizeAccessory(entry));
}

export function normalizeListItem(
  raw: InteractiveListItem | Record<string, unknown>,
): InteractiveListItem {
  if (!isRecord(raw)) throw new TypeError("ui.item 必须是对象");
  const out = cleanObject(raw);
  const accessories = normalizeAccessories(raw.accessories as InteractiveAccessory[] | undefined);
  const actions = normalizeActions(raw.actions as InteractiveAction[] | undefined);
  delete out.accessories;
  delete out.actions;
  if (accessories.length > 0) out.accessories = accessories;
  if (actions.length > 0) out.actions = actions;
  return out as unknown as InteractiveListItem;
}

export function normalizeSection(
  raw: InteractiveListSection | Record<string, unknown>,
): InteractiveListSection {
  if (!isRecord(raw)) throw new TypeError("ui.section 必须是对象");
  const itemsRaw = Array.isArray(raw.items) ? raw.items : [];
  const out = cleanObject({ id: raw.id, title: raw.title });
  out.items = (itemsRaw as InteractiveListItem[]).map((item) => normalizeListItem(item));
  return out as unknown as InteractiveListSection;
}

export function normalizeMetadata(
  raw: InteractiveDetailMetadata | Record<string, unknown>,
): InteractiveDetailMetadata {
  if (!isRecord(raw)) throw new TypeError("ui.metadata 必须是对象");
  return cleanObject(raw) as unknown as InteractiveDetailMetadata;
}

export function normalizeFormOption(
  raw: InteractiveFormOption | Record<string, unknown>,
): InteractiveFormOption {
  if (!isRecord(raw)) throw new TypeError("ui.field option 必须是对象");
  return { label: requireString(raw.label, "option.label"), value: requireString(raw.value, "option.value") };
}

export function normalizeFormField(
  raw: InteractiveFormField | Record<string, unknown>,
): InteractiveFormField {
  if (!isRecord(raw)) throw new TypeError("ui.field 必须是对象");
  const kind = raw.kind as InteractiveFormFieldKind;
  if (!FORM_FIELD_KINDS.includes(kind)) {
    throw new TypeError(
      `ui.field.kind 非法：${String(raw.kind)}（仅允许 ${FORM_FIELD_KINDS.join("/")}）`,
    );
  }
  const out = cleanObject(raw);
  delete out.options;
  delete out.required;
  const options = Array.isArray(raw.options)
    ? (raw.options as InteractiveFormOption[]).map((o) => normalizeFormOption(o))
    : [];
  if (options.length > 0) out.options = options;
  if (raw.required === true) out.required = true;
  return out as unknown as InteractiveFormField;
}

// ---------------------------------------------------------------------------
// Action 构造器：ui.action.*
//
// 文本类动作（copy/paste/openURL）把便捷参数写入 payload：
// copy -> payload {"text": …}，paste -> {"text": …}（可选），
// openURL -> {"url": …}；callback/submit 透传显式 payload。
// 上述 payload 形状即 DSL 与宿主之间的约定，宿主按 kind 分发处理。
// ---------------------------------------------------------------------------

export interface ActionOptions {
  shortcut?: string;
  style?: InteractiveActionStyle;
  payload?: JsonValue;
}

export interface TextActionOptions extends ActionOptions {
  text?: string;
}

export interface OpenURLActionOptions extends ActionOptions {
  url?: string;
}

function buildAction(
  id: string,
  title: string,
  kind: InteractiveActionKind,
  opts: ActionOptions = {},
): InteractiveAction {
  const out: Record<string, unknown> = { id, title, kind };
  if (opts.shortcut !== undefined && opts.shortcut !== null) out.shortcut = opts.shortcut;
  if (opts.style !== undefined && opts.style !== null) out.style = opts.style;
  if (opts.payload !== undefined && opts.payload !== null) out.payload = opts.payload;
  return out as unknown as InteractiveAction;
}

function textAction(
  id: string,
  title: string,
  kind: InteractiveActionKind,
  textOrOpts?: string | TextActionOptions,
  extra?: ActionOptions,
): InteractiveAction {
  let opts: TextActionOptions = {};
  let text: string | undefined;
  if (typeof textOrOpts === "string") {
    text = textOrOpts;
    opts = extra ?? {};
  } else if (textOrOpts !== undefined && typeof textOrOpts === "object") {
    opts = textOrOpts;
    text = textOrOpts.text;
  } else if (extra) {
    opts = extra;
  }
  const payload =
    opts.payload !== undefined && opts.payload !== null
      ? opts.payload
      : text !== undefined
        ? ({ text } as JsonValue)
        : undefined;
  return buildAction(id, title, kind, { ...opts, payload });
}

function copyAction(
  id: string,
  title: string,
  textOrOpts?: string | TextActionOptions,
  extra?: ActionOptions,
): InteractiveAction {
  return textAction(id, title, "copy", textOrOpts, extra);
}

function pasteAction(
  id: string,
  title: string,
  textOrOpts?: string | TextActionOptions,
  extra?: ActionOptions,
): InteractiveAction {
  return textAction(id, title, "paste", textOrOpts, extra);
}

function openURLAction(
  id: string,
  title: string,
  urlOrOpts?: string | OpenURLActionOptions,
  extra?: ActionOptions,
): InteractiveAction {
  let opts: OpenURLActionOptions = {};
  let url: string | undefined;
  if (typeof urlOrOpts === "string") {
    url = urlOrOpts;
    opts = extra ?? {};
  } else if (urlOrOpts !== undefined && typeof urlOrOpts === "object") {
    opts = urlOrOpts;
    url = urlOrOpts.url;
  } else if (extra) {
    opts = extra;
  }
  const payload =
    opts.payload !== undefined && opts.payload !== null
      ? opts.payload
      : url !== undefined
        ? ({ url } as JsonValue)
        : undefined;
  return buildAction(id, title, "openURL", { ...opts, payload });
}

function callbackAction(
  id: string,
  title: string,
  opts: ActionOptions = {},
): InteractiveAction {
  // DSL 名称为 callback，线缆 kind 为 runCallback（Swift InteractiveActionKind.runCallback）。
  return buildAction(id, title, "runCallback", opts);
}

function submitAction(
  id: string,
  title: string,
  opts: ActionOptions = {},
): InteractiveAction {
  return buildAction(id, title, "submit", opts);
}

function makeAction(raw: InteractiveAction | Record<string, unknown>): InteractiveAction {
  return normalizeAction(raw);
}

export const action = {
  copy: copyAction,
  paste: pasteAction,
  openURL: openURLAction,
  /** 生成 kind 为 `runCallback` 的动作（DSL 便捷名）。 */
  callback: callbackAction,
  /** `callback` 的显式别名（与线缆 kind 同名）。 */
  runCallback: callbackAction,
  submit: submitAction,
  make: makeAction,
} as const;

// ---------------------------------------------------------------------------
// List / Detail / Form 构造器
// ---------------------------------------------------------------------------

export interface ListItemOptions extends Omit<InteractiveListItem, "id" | "title"> {
  accessory?: InteractiveAccessory;
}

export function item(input: {
  id: string;
  title: string;
  subtitle?: string;
  icon?: string;
  accessories?: InteractiveAccessory[];
  accessory?: InteractiveAccessory;
  detailMarkdown?: string;
  actions?: InteractiveAction[];
}): InteractiveListItem;
export function item(
  id: string,
  title: string,
  opts?: ListItemOptions,
): InteractiveListItem;
export function item(
  idOrInput: string | { id: string; title: string; accessories?: InteractiveAccessory[]; accessory?: InteractiveAccessory },
  title?: string,
  opts: ListItemOptions = {},
): InteractiveListItem {
  if (typeof idOrInput === "string") {
    const merged: Record<string, unknown> = { ...opts, id: idOrInput, title };
    if (opts.accessory) {
      merged.accessories = [...(opts.accessories ?? []), opts.accessory];
      delete merged.accessory;
    }
    return normalizeListItem(merged);
  }
  const merged: Record<string, unknown> = { ...idOrInput };
  if (idOrInput.accessory) {
    merged.accessories = [...(idOrInput.accessories ?? []), idOrInput.accessory];
    delete merged.accessory;
  }
  return normalizeListItem(merged);
}

export function section(input: {
  id: string;
  items: InteractiveListItem[];
  title?: string;
}): InteractiveListSection;
export function section(
  id: string,
  items: InteractiveListItem[],
  title?: string,
): InteractiveListSection;
export function section(
  idOrInput: string | { id: string; items: InteractiveListItem[]; title?: string },
  items?: InteractiveListItem[],
  title?: string,
): InteractiveListSection {
  if (typeof idOrInput === "string") {
    return normalizeSection({ id: idOrInput, items: items ?? [], title });
  }
  return normalizeSection(idOrInput);
}

export interface ListViewInput {
  id: string;
  sections: InteractiveListSection[];
  navigationTitle?: string;
  searchPlaceholder?: string;
  searchText?: string;
  isLoading?: boolean;
  throttleSearchMs?: number;
}

export function list(input: ListViewInput): InteractiveListView;
export function list(
  id: string,
  sections: InteractiveListSection[],
  opts?: Omit<ListViewInput, "id" | "sections">,
): InteractiveListView;
export function list(
  inputOrID: string | ListViewInput,
  sectionsInput?: InteractiveListSection[],
  opts: Omit<ListViewInput, "id" | "sections"> = {},
): InteractiveListView {
  const input: ListViewInput =
    typeof inputOrID === "string"
      ? { ...opts, id: inputOrID, sections: sectionsInput ?? [] }
      : inputOrID;
  const out = cleanObject(input);
  delete out.isLoading;
  if (input.isLoading === true) out.isLoading = true;
  out.kind = "list";
  out.sections = (input.sections ?? []).map((s) => normalizeSection(s));
  return out as unknown as InteractiveListView;
}

export function metadata(
  label: string,
  value: string,
  color?: string,
): InteractiveDetailMetadata;
export function metadata(input: InteractiveDetailMetadata): InteractiveDetailMetadata;
export function metadata(
  labelOrInput: string | InteractiveDetailMetadata,
  value?: string,
  color?: string,
): InteractiveDetailMetadata {
  if (typeof labelOrInput === "string") {
    return normalizeMetadata(cleanObject({ label: labelOrInput, value, color }));
  }
  return normalizeMetadata(labelOrInput);
}

export interface DetailViewInput {
  id: string;
  markdown: string;
  navigationTitle?: string;
  metadata?: InteractiveDetailMetadata[];
  actions?: InteractiveAction[];
}

export function detail(input: DetailViewInput): InteractiveDetailView;
export function detail(
  id: string,
  markdown: string,
  opts?: Omit<DetailViewInput, "id" | "markdown">,
): InteractiveDetailView;
export function detail(
  inputOrID: string | DetailViewInput,
  markdownInput?: string,
  opts: Omit<DetailViewInput, "id" | "markdown"> = {},
): InteractiveDetailView {
  const input: DetailViewInput =
    typeof inputOrID === "string"
      ? { ...opts, id: inputOrID, markdown: markdownInput ?? "" }
      : inputOrID;
  const out = cleanObject(input);
  delete out.metadata;
  delete out.actions;
  const md = Array.isArray(input.metadata)
    ? input.metadata.map((m) => normalizeMetadata(m))
    : [];
  const acts = normalizeActions(input.actions);
  if (md.length > 0) out.metadata = md;
  if (acts.length > 0) out.actions = acts;
  out.kind = "detail";
  return out as unknown as InteractiveDetailView;
}

export interface FormFieldInput extends Omit<InteractiveFormField, "id" | "options"> {
  id: string;
  options?: InteractiveFormOption[];
}

export function field(input: FormFieldInput): InteractiveFormField;
export function field(
  id: string,
  kind: InteractiveFormFieldKind,
  title: string,
  opts?: Omit<FormFieldInput, "id" | "kind" | "title">,
): InteractiveFormField;
export function field(
  inputOrID: string | FormFieldInput,
  kind?: InteractiveFormFieldKind,
  title?: string,
  opts: Omit<FormFieldInput, "id" | "kind" | "title"> = {},
): InteractiveFormField {
  if (typeof inputOrID === "string") {
    return normalizeFormField({ ...opts, id: inputOrID, kind, title });
  }
  return normalizeFormField(inputOrID);
}

function simpleField(
  kind: InteractiveFormFieldKind,
  id: string,
  title: string,
  opts: Omit<FormFieldInput, "id" | "kind" | "title"> = {},
): InteractiveFormField {
  return normalizeFormField({ ...opts, id, kind, title });
}

export const textField = (
  id: string,
  title: string,
  opts?: Omit<FormFieldInput, "id" | "kind" | "title">,
): InteractiveFormField => simpleField("text", id, title, opts);

export const passwordField = (
  id: string,
  title: string,
  opts?: Omit<FormFieldInput, "id" | "kind" | "title">,
): InteractiveFormField => simpleField("password", id, title, opts);

export const textAreaField = (
  id: string,
  title: string,
  opts?: Omit<FormFieldInput, "id" | "kind" | "title">,
): InteractiveFormField => simpleField("textArea", id, title, opts);

export const toggleField = (
  id: string,
  title: string,
  opts?: Omit<FormFieldInput, "id" | "kind" | "title">,
): InteractiveFormField => simpleField("toggle", id, title, opts);

export const filePickerField = (
  id: string,
  title: string,
  opts?: Omit<FormFieldInput, "id" | "kind" | "title">,
): InteractiveFormField => simpleField("filePicker", id, title, opts);

export function dropdownField(
  id: string,
  title: string,
  options: readonly (InteractiveFormOption | readonly [string, string])[] | InteractiveFormOption[],
  opts?: Omit<FormFieldInput, "id" | "kind" | "title" | "options">,
): InteractiveFormField {
  const normalizedOptions: InteractiveFormOption[] = (
    options as readonly InteractiveFormOption[]
  ).map((entry) =>
    Array.isArray(entry)
      ? { label: entry[0] as string, value: entry[1] as string }
      : normalizeFormOption(entry),
  );
  return normalizeFormField({ ...opts, id, kind: "dropdown", title, options: normalizedOptions });
}

/** 字段构造器命名空间（`ui.field.text(id, title, opts)` 等）。 */
export const formField = Object.assign(field, {
  text: textField,
  password: passwordField,
  textArea: textAreaField,
  toggle: toggleField,
  dropdown: dropdownField,
  filePicker: filePickerField,
});

export interface FormViewInput {
  id: string;
  fields: InteractiveFormField[];
  navigationTitle?: string;
  submitTitle?: string;
  actions?: InteractiveAction[];
}

export function form(input: FormViewInput): InteractiveFormView;
export function form(
  id: string,
  fields: InteractiveFormField[],
  opts?: Omit<FormViewInput, "id" | "fields">,
): InteractiveFormView;
export function form(
  inputOrID: string | FormViewInput,
  fieldsInput?: InteractiveFormField[],
  opts: Omit<FormViewInput, "id" | "fields"> = {},
): InteractiveFormView {
  const input: FormViewInput =
    typeof inputOrID === "string"
      ? { ...opts, id: inputOrID, fields: fieldsInput ?? [] }
      : inputOrID;
  const out = cleanObject(input);
  delete out.actions;
  const acts = normalizeActions(input.actions);
  if (acts.length > 0) out.actions = acts;
  out.kind = "form";
  out.fields = (input.fields ?? []).map((f) => normalizeFormField(f));
  return out as unknown as InteractiveFormView;
}

/** 附件构造器（列表项右侧小标签）。 */
export function accessory(input: InteractiveAccessory): InteractiveAccessory {
  return normalizeAccessory(input);
}

/** 命名空间入口：`ui.list` / `ui.detail` / `ui.form` / `ui.action.*` 等。 */
export const ui = {
  list,
  detail,
  form,
  action,
  item,
  section,
  field: formField,
  fields: formField,
  metadata,
  meta: metadata,
  accessory,
} as const;

export type { InteractiveUIView };
