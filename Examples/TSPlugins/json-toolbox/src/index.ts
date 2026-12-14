// JSON 工具箱（标杆插件 1：纯 TS 无 WebView）。
//
// - `format`（noView）：可选 `input.text`，缺省读取剪贴板 JSON；美化缩进后
//   写回剪贴板、弹 `ui.hud`，返回 `{ formatted, keysCount }`；
// - `minify`（noView）：压缩 JSON 写回剪贴板，返回 `{ minified, bytes }`；
// - `inspect`（view）：解析 JSON 并经 `ui.view.render` 渲染 `ui.list`，展示
//   顶层字段与 `detailMarkdown` 预览；`onUIEvent` 支持搜索过滤
//   （`searchChanged` -> `ui.view.update`）与复制动作
//   （`actionTriggered`: `copy` 原生复制、`copy-field` 回调复制）。
//
// 最近一次处理的文本缓存在 KV（`lastText`）：剪贴板为空时回退到缓存。
// 命令 ID、能力 ID 均与 manifest.json 严格对齐（kebab-case 标准能力）。

import { definePlugin, ui } from "@mactool/sdk";
import type { CommandContext, InteractiveListView } from "@mactool/sdk";

const FORMAT_ID = "com.mactool.example.json-toolbox.format";
const MINIFY_ID = "com.mactool.example.json-toolbox.minify";
const INSPECT_ID = "com.mactool.example.json-toolbox.inspect";
const LAST_TEXT_KEY = "lastText";
const MAX_PREVIEW_CHARS = 4000;

interface FieldInfo {
  /** 列表项稳定 ID（字段序号，避免超长键名违反 InteractiveUI 的长度上限）。 */
  id: string;
  key: string;
  value: unknown;
}

interface InspectState {
  parsed: unknown;
  fields: FieldInfo[];
}

let lastInspect: InspectState | undefined;

function asInputRecord(input: unknown): Record<string, unknown> {
  if (input !== null && typeof input === "object" && !Array.isArray(input)) {
    return input as Record<string, unknown>;
  }
  return {};
}

function inputText(input: unknown): string | undefined {
  const text = asInputRecord(input).text;
  return typeof text === "string" && text.length > 0 ? text : undefined;
}

function inputIndent(input: unknown): number {
  const indent = asInputRecord(input).indent;
  if (typeof indent !== "number" || !Number.isFinite(indent)) return 2;
  return Math.min(8, Math.max(0, Math.floor(indent)));
}

function parseJson(text: string): unknown {
  try {
    return JSON.parse(text) as unknown;
  } catch (error) {
    const message = error instanceof Error ? error.message : String(error);
    throw new Error(`JSON 解析失败：${message}`);
  }
}

/** 顶层计数：对象取键数、数组取长度、标量取 0。 */
function topLevelCount(parsed: unknown): number {
  if (Array.isArray(parsed)) return parsed.length;
  if (parsed !== null && typeof parsed === "object") return Object.keys(parsed).length;
  return 0;
}

function typeName(value: unknown): string {
  if (value === null) return "null";
  if (Array.isArray(value)) return `array[${value.length}]`;
  if (typeof value === "object") return `object{${Object.keys(value).length}}`;
  return typeof value;
}

function truncate(text: string, maxChars: number): string {
  return text.length <= maxChars ? text : `${text.slice(0, maxChars)}…（已截断）`;
}

function stringifyPreview(value: unknown): string {
  const text = typeof value === "string" ? value : JSON.stringify(value, null, 2);
  return truncate(text ?? String(value), MAX_PREVIEW_CHARS);
}

function collectFields(parsed: unknown): FieldInfo[] {
  if (Array.isArray(parsed)) {
    return parsed.map((value, index) => ({ id: `f${index}`, key: `[${index}]`, value }));
  }
  if (parsed !== null && typeof parsed === "object") {
    return Object.entries(parsed).map(([key, value], index) => ({
      id: `f${index}`,
      key,
      value,
    }));
  }
  return [{ id: "f0", key: "(root)", value: parsed }];
}

/** 文本来源：input.text -> 剪贴板 -> KV 缓存；三者皆空时抛错。 */
async function resolveText(input: unknown, ctx: CommandContext): Promise<string> {
  const fromInput = inputText(input);
  if (fromInput !== undefined) return fromInput;
  const clipboard = await ctx.api.clipboard.read();
  if (typeof clipboard.text === "string" && clipboard.text.length > 0) {
    return clipboard.text;
  }
  const cached = await ctx.api.storage.kv.get<string>(LAST_TEXT_KEY);
  if (cached.found && typeof cached.value === "string" && cached.value.length > 0) {
    return cached.value;
  }
  throw new Error("剪贴板中没有可解析的 JSON 文本（input.text、剪贴板与 KV 缓存均为空）");
}

async function rememberText(text: string, ctx: CommandContext): Promise<void> {
  await ctx.api.storage.kv.set(LAST_TEXT_KEY, text);
}

/** 手工 UTF-8 字节计数（不依赖 Buffer/TextEncoder 全局，类型面保持 ES2022）。 */
function utf8ByteLength(text: string): number {
  let bytes = 0;
  for (const char of text) {
    const cp = char.codePointAt(0) as number;
    bytes += cp < 0x80 ? 1 : cp < 0x800 ? 2 : cp < 0x10000 ? 3 : 4;
  }
  return bytes;
}

function buildInspectView(state: InspectState, query = ""): InteractiveListView {
  const needle = query.trim().toLowerCase();
  const visible = needle
    ? state.fields.filter((field) =>
        `${field.key} ${typeName(field.value)} ${stringifyPreview(field.value)}`
          .toLowerCase()
          .includes(needle),
      )
    : state.fields;
  return ui.list({
    id: "json-inspect",
    navigationTitle: "JSON 检查",
    searchPlaceholder: "搜索字段",
    ...(needle ? { searchText: query } : {}),
    throttleSearchMs: 150,
    sections: [
      ui.section(
        "fields",
        visible.map((field) => {
          const pretty = stringifyPreview(field.value);
          return ui.item({
            id: field.id,
            title: truncate(field.key, 200),
            subtitle: `${typeName(field.value)} · ${truncate(pretty.replace(/\s+/g, " "), 120)}`,
            accessories: [{ text: typeName(field.value) }],
            detailMarkdown: `字段 ${field.key}\n\n\`\`\`json\n${pretty}\n\`\`\``,
            actions: [
              ui.action.copy("copy", "复制值", pretty),
              ui.action.callback("copy-field", "复制字段值", {
                payload: { key: field.key },
              }),
            ],
          });
        }),
        "顶层字段",
      ),
    ],
  });
}

async function formatCommand(input: unknown, ctx: CommandContext): Promise<object> {
  const text = await resolveText(input, ctx);
  const parsed = parseJson(text);
  const formatted = JSON.stringify(parsed, null, inputIndent(input));
  await ctx.api.clipboard.write({ text: formatted });
  await rememberText(text, ctx);
  const keysCount = topLevelCount(parsed);
  await ctx.api.ui.hud({ message: `已格式化 JSON（${keysCount} 个顶层键）` });
  return { formatted, keysCount };
}

async function minifyCommand(input: unknown, ctx: CommandContext): Promise<object> {
  const text = await resolveText(input, ctx);
  const parsed = parseJson(text);
  const minified = JSON.stringify(parsed);
  await ctx.api.clipboard.write({ text: minified });
  await rememberText(text, ctx);
  const bytes = utf8ByteLength(minified);
  await ctx.api.ui.hud({ message: `已压缩 JSON（${bytes} 字节）` });
  return { minified, bytes };
}

async function inspectCommand(input: unknown, ctx: CommandContext): Promise<object> {
  const text = await resolveText(input, ctx);
  const parsed = parseJson(text);
  const state: InspectState = { parsed, fields: collectFields(parsed) };
  lastInspect = state;
  await rememberText(text, ctx);
  const { viewSessionID } = await ctx.api.ui.renderView({ view: buildInspectView(state) });
  return {
    viewSessionID,
    keysCount: topLevelCount(parsed),
    fields: state.fields.map((field) => field.key),
  };
}

export default definePlugin({
  commands: {
    [FORMAT_ID]: formatCommand,
    [MINIFY_ID]: minifyCommand,
    [INSPECT_ID]: inspectCommand,
  },
  mcpTools: {
    json_format: formatCommand,
  },
  async onUIEvent(event, ctx) {
    if (!lastInspect) return { handled: false };
    if (event.kind === "searchChanged") {
      const view = buildInspectView(lastInspect, event.query);
      const viewSessionID = ctx.viewSessionID;
      if (viewSessionID) {
        try {
          await ctx.api.ui.updateView(viewSessionID, view);
          return { handled: true };
        } catch {
          // 更新通道失败时回退到事件响应携带新视图（宿主择一生效）。
          return { handled: true, view };
        }
      }
      return { handled: true, view };
    }
    if (event.kind === "actionTriggered") {
      if (event.actionID === "copy") {
        // `copy` 动作由宿主原生处理（payload.text 已随动作下发），不重复写入。
        return { handled: false };
      }
      if (event.actionID === "copy-field") {
        const keyFromValues =
          typeof event.values?.key === "string" ? (event.values.key as string) : undefined;
        const field =
          lastInspect.fields.find((entry) => entry.id === event.itemID) ??
          lastInspect.fields.find((entry) => entry.key === keyFromValues);
        if (!field) return { handled: false };
        await ctx.api.clipboard.write({ text: stringifyPreview(field.value) });
        await ctx.api.ui.hud({ message: `已复制字段 ${field.key}` });
        return { handled: true };
      }
      return { handled: false };
    }
    if (event.kind === "viewClosed") return { handled: true };
    return { handled: false };
  },
});
