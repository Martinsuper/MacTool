#!/usr/bin/env bash
#
# verify-ts-plugin-platform.sh — TypeScript 插件平台全链路端到端验证（W2 T2.2）。
#
# 步骤：
#   1. 构建并测试 SDK/TypeScript/sdk 与 Runtime/ExtensionHost；
#   2. 构建并类型检查两个标杆插件（json-toolbox / mini-review），断言产物落位；
#   3. 确保 MacToolPluginTool 已构建，用真实二进制对两插件执行
#      validate -> package -> verify，并断言 integrity.json 含 "noarch"；
#   4. 拉起真实 Extension Host，同进程加载两插件并驱动 Content-Length
#      JSON-RPC 2.0 闭环（能力令牌隔离、List 视图、审批、reload 代次、EOF 退出）；
#   5. 起临时 Unix Domain Socket 模拟 MCP 网关，经真实
#      `MacToolPluginTool mcp --socket` 验证 initialize -> tools/list ->
#      tools/call 全链路往返且 stdout 纯净；
#   6. 构建并测试 TSPlugins/{markreview,passvault}（依赖经
#      ensure_node_deps 以 --no-package-lock 就绪），再运行
#      build-ts-plugins.sh --examples 并断言四份插件 ZIP 均非空产出。
#
# 环境变量：
#   MACTOOL_DERIVED_DATA  覆盖 Xcode DerivedData 路径（缺省 ./DerivedData）
#
# 依赖安装策略：仅当目标目录缺 node_modules 时安装；无已提交
# package-lock.json 的目录（SDK、Examples/TSPlugins/*）使用
# `npm install --no-package-lock`，避免产生未跟踪的 package-lock.json。

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

SDK_DIR="$REPO_ROOT/SDK/TypeScript/sdk"
HOST_DIR="$REPO_ROOT/Runtime/ExtensionHost"
JSON_DIR="$REPO_ROOT/Examples/TSPlugins/json-toolbox"
MINI_DIR="$REPO_ROOT/Examples/TSPlugins/mini-review"
MARK_DIR="$REPO_ROOT/TSPlugins/markreview"
PASS_DIR="$REPO_ROOT/TSPlugins/passvault"
DERIVED_DATA_INPUT="${MACTOOL_DERIVED_DATA:-./DerivedData}"
case "$DERIVED_DATA_INPUT" in
  /*) DERIVED_DATA="$DERIVED_DATA_INPUT" ;;
  *) DERIVED_DATA="$REPO_ROOT/${DERIVED_DATA_INPUT#./}" ;;
esac

TMP_WORK="$(mktemp -d "${TMPDIR:-/tmp}/mactool-ts-verify.XXXXXX")"
TMP_SOCK="/tmp/mactool-mcp-verify-$$.sock"
CHILD_PIDS=()

cleanup() {
  local status=$?
  for pid in "${CHILD_PIDS[@]:-}"; do
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
      kill "$pid" 2>/dev/null || true
    fi
  done
  rm -rf "$TMP_WORK"
  rm -f "$TMP_SOCK"
  exit "$status"
}
trap cleanup EXIT INT TERM

fail() {
  echo "verify-ts-plugin-platform: FAIL: $*" >&2
  exit 1
}

ensure_node_deps() {
  local dir="$1"
  if [ -d "$dir/node_modules" ]; then
    echo "--- deps 已就绪（跳过安装）：$dir"
    return 0
  fi
  echo "--- deps 缺失，安装依赖：$dir"
  if git -C "$REPO_ROOT" ls-files --error-unmatch "${dir#$REPO_ROOT/}/package-lock.json" >/dev/null 2>&1; then
    (cd "$dir" && npm ci)
  else
    (cd "$dir" && npm install --no-package-lock)
  fi
}

run_step() {
  local title="$1"
  shift
  echo "==> $title"
  "$@"
  echo "    OK: $title"
}

# ---------------------------------------------------------------------------
# 步骤 1：SDK 与 Extension Host 构建并测试
# ---------------------------------------------------------------------------
step1() {
  ensure_node_deps "$SDK_DIR"
  (cd "$SDK_DIR" && npm run build && npm run typecheck && npm test)
  [ -f "$SDK_DIR/dist/index.mjs" ] || fail "SDK dist/index.mjs 缺失"
  [ -f "$SDK_DIR/dist/web.mjs" ] || fail "SDK dist/web.mjs 缺失"

  ensure_node_deps "$HOST_DIR"
  (cd "$HOST_DIR" && npm run build && npm run typecheck && npm test)
  [ -f "$HOST_DIR/dist/host.mjs" ] || fail "Extension Host dist/host.mjs 缺失"
}
run_step "[1/6] 构建并测试 SDK 与 Extension Host" step1

# ---------------------------------------------------------------------------
# 步骤 2：两标杆插件构建并类型检查
# ---------------------------------------------------------------------------
step2() {
  ensure_node_deps "$JSON_DIR"
  (cd "$JSON_DIR" && npm run typecheck && npm run build)
  [ -f "$JSON_DIR/dist/index.mjs" ] || fail "json-toolbox dist/index.mjs 缺失"

  ensure_node_deps "$MINI_DIR"
  (cd "$MINI_DIR" && npm run typecheck && npm run build)
  [ -f "$MINI_DIR/dist/index.mjs" ] || fail "mini-review dist/index.mjs 缺失"
  [ -f "$MINI_DIR/dist/web/index.html" ] || fail "mini-review dist/web/index.html 缺失"
  grep -q "assets/" "$MINI_DIR/dist/web/index.html" || fail "mini-review dist/web/index.html 未引用构建产物"
}
run_step "[2/6] 构建并类型检查 json-toolbox 与 mini-review" step2

# ---------------------------------------------------------------------------
# 步骤 3：MacToolPluginTool validate -> package -> verify（noarch）
# ---------------------------------------------------------------------------
TOOL_BIN=""
step3() {
  local project="MacTool.xcodeproj"
  if [ ! -f "$project/project.pbxproj" ] || [ "project.yml" -nt "$project/project.pbxproj" ]; then
    echo "--- xcodegen generate"
    xcodegen generate --spec project.yml
  fi
  resolve_tool_bin() {
    # Debug 产物为 .app bundle（command-line tool 形态），可执行文件在
    # Contents/MacOS/ 下；裸同名文件路径作兜底。
    local plain="$DERIVED_DATA/Build/Products/Debug/MacToolPluginTool"
    local bundled="$DERIVED_DATA/Build/Products/Debug/MacToolPluginTool.app/Contents/MacOS/MacToolPluginTool"
    if [ -x "$bundled" ]; then TOOL_BIN="$bundled";
    elif [ -x "$plain" ]; then TOOL_BIN="$plain";
    else TOOL_BIN=""; fi
  }
  resolve_tool_bin
  if [ -z "$TOOL_BIN" ]; then
    echo "--- xcodebuild 构建 MacToolPluginTool（DERIVED_DATA=${DERIVED_DATA}）"
    xcodebuild -project "$project" -scheme MacToolPluginTool \
      -configuration Debug -destination 'platform=macOS' \
      -derivedDataPath "$DERIVED_DATA" build
    resolve_tool_bin
  fi
  [ -n "$TOOL_BIN" ] && [ -x "$TOOL_BIN" ] || fail "MacToolPluginTool 二进制缺失（DERIVED_DATA=${DERIVED_DATA}）"
  echo "--- MacToolPluginTool: $TOOL_BIN"

  local name stage pkg_out log
  for name in json-toolbox mini-review; do
    echo "--- [$name] validate（原始插件目录）"
    log="$TMP_WORK/$name-validate.log"
    "$TOOL_BIN" validate "$REPO_ROOT/Examples/TSPlugins/$name" | tee "$log"
    grep -q "validate: ok" "$log" || fail "$name validate 输出异常"
    grep -q "execution=extensionHost" "$log" || fail "$name validate 未报告 extensionHost"

    # 打包暂存副本：排除 node_modules（构建期依赖，SDK 已由 esbuild 打进
    # dist/index.mjs）；其余源文件与 dist 产物原样打包。
    stage="$TMP_WORK/stage-$name"
    pkg_out="$TMP_WORK/pkg-$name"
    mkdir -p "$stage"
    rsync -a --exclude 'node_modules/' --exclude '.DS_Store' \
      "$REPO_ROOT/Examples/TSPlugins/$name/" "$stage/"

    echo "--- [$name] package"
    "$TOOL_BIN" package "$stage" "$pkg_out" | tee "$TMP_WORK/$name-package.log"
    [ -f "$pkg_out/integrity.json" ] || fail "$name integrity.json 缺失"
    [ -f "$pkg_out/dist/index.mjs" ] || fail "$name 包内 dist/index.mjs 缺失"
    grep -q '"noarch"' "$pkg_out/integrity.json" \
      || fail "$name integrity.json 未声明 noarch：$(cat "$pkg_out/integrity.json")"

    echo "--- [$name] verify"
    "$TOOL_BIN" verify "$pkg_out" | tee "$TMP_WORK/$name-verify.log"
    echo "    $name: validate/package/verify 通过，integrity.json 含 noarch"
  done

  [ -f "$TMP_WORK/pkg-mini-review/dist/web/index.html" ] \
    || fail "mini-review 包内 dist/web/index.html 缺失"
}
run_step "[3/6] MacToolPluginTool 校验/打包/验证（noarch）" step3

# ---------------------------------------------------------------------------
# 步骤 4：真实 Extension Host Content-Length JSON-RPC 闭环
# ---------------------------------------------------------------------------
step4() {
  EXT_HOST_BIN="$HOST_DIR/dist/host.mjs" \
  JSON_TOOLBOX_DIR="$JSON_DIR" \
  MINI_REVIEW_DIR="$MINI_DIR" \
  node --input-type=module -e "$(cat <<'STEP4_EOF'
import { spawn } from "node:child_process";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import path from "node:path";

const HOST_BIN = process.env.EXT_HOST_BIN;
const JSON_DIR = process.env.JSON_TOOLBOX_DIR;
const MINI_DIR = process.env.MINI_REVIEW_DIR;
const SESSION = "verify-session";
const JSON_TOKEN_1 = "token-json-1";
const JSON_TOKEN_2 = "token-json-2";
const MINI_TOKEN = "token-mini-1";

const jsonManifest = JSON.parse(readFileSync(path.join(JSON_DIR, "manifest.json"), "utf8"));
const miniManifest = JSON.parse(readFileSync(path.join(MINI_DIR, "manifest.json"), "utf8"));
const jsonCaps = jsonManifest.capabilities.map((c) => c.id);
const miniCaps = miniManifest.capabilities.map((c) => c.id);
assert.ok(jsonCaps.includes("ui.view.render") && jsonCaps.includes("storage.kv.set"));
assert.ok(miniCaps.includes("ui.approval.request") && miniCaps.includes("ui.webview.post-message"));

let clipboardText = '{"clip":true}';
const clipboardWritten = [];
const kvByToken = new Map();
function kvFor(token) {
  if (!kvByToken.has(token)) kvByToken.set(token, new Map());
  return kvByToken.get(token);
}
const seededItems = [
  { id: "item-1", title: "条目一", detail: "详情一", status: "pending" },
  { id: "item-2", title: "条目二", detail: "详情二", status: "pending" },
];
kvFor(MINI_TOKEN).set("review.items", seededItems.map((i) => ({ ...i })));

let capCounter = 0;
function capabilityOutput(token, capabilityID, input) {
  const kv = kvFor(token);
  switch (capabilityID) {
    case "clipboard.read":
      return { text: clipboardText, changeCount: 7 };
    case "clipboard.write":
      clipboardWritten.push(input.text);
      return { written: true, changeCount: 8 };
    case "ui.hud":
      return { shown: true };
    case "ui.view.render":
      return { viewSessionID: "view-json-1" };
    case "ui.view.update":
      return { updated: true };
    case "ui.webview.open":
      return { windowID: "win-mini-1" };
    case "ui.webview.post-message":
      return { delivered: true };
    case "ui.approval.request":
      return { approved: true, reason: "脚本模拟批准" };
    case "storage.kv.get":
      return kv.has(input.key)
        ? { found: true, value: kv.get(input.key) }
        : { found: false };
    case "storage.kv.set":
      kv.set(input.key, input.value);
      return { saved: true };
    default:
      throw new Error(`unexpected capability: ${capabilityID}`);
  }
}

const proc = spawn(process.execPath, [HOST_BIN], { stdio: ["pipe", "pipe", "pipe"] });
let stderrText = "";
proc.stderr.on("data", (chunk) => { stderrText += chunk.toString("utf8"); });
const exitPromise = new Promise((resolve) => {
  proc.on("exit", (code, signal) => resolve({ code, signal }));
});
const inbound = [];
const pending = new Map();
let nextId = 1;
let buffer = Buffer.alloc(0);

function encodeFrame(obj) {
  const payload = JSON.stringify(obj);
  return Buffer.concat([
    Buffer.from(`Content-Length: ${Buffer.byteLength(payload, "utf8")}\r\n\r\n`, "ascii"),
    Buffer.from(payload, "utf8"),
  ]);
}
function writeRaw(obj) { proc.stdin.write(encodeFrame(obj)); }

function handleInbound(message) {
  const params = message.params ?? {};
  inbound.push({
    method: message.method,
    token: params.pluginToken,
    capabilityID: params.request?.capabilityID,
    input: params.request?.input,
    context: params.request?.context,
    params,
  });
  let result = null;
  if (message.method === "extHost.inbound.capability") {
    result = {
      operationID: `cap-op-${++capCounter}`,
      output: capabilityOutput(params.pluginToken, params.request.capabilityID, params.request.input ?? {}),
    };
  } else if (message.method === "extHost.inbound.settingsSnapshot") {
    result = { revision: 1, values: {} };
  } else if (message.method === "extHost.inbound.settingsUpdate") {
    result = { revision: 2 };
  } else if (message.method === "extHost.inbound.uiUpdate") {
    result = { ok: true };
  }
  writeRaw({ jsonrpc: "2.0", id: message.id, result });
}

proc.stdout.on("data", (chunk) => {
  buffer = Buffer.concat([buffer, chunk]);
  for (;;) {
    const headerEnd = buffer.indexOf("\r\n\r\n", 0, "ascii");
    if (headerEnd === -1) return;
    const header = buffer.subarray(0, headerEnd).toString("ascii");
    const match = /Content-Length:\s*(\d+)/i.exec(header);
    assert.ok(match, `bad frame header: ${header}`);
    const length = Number(match[1]);
    const bodyStart = headerEnd + 4;
    if (buffer.length < bodyStart + length) return;
    const payload = buffer.subarray(bodyStart, bodyStart + length).toString("utf8");
    buffer = buffer.subarray(bodyStart, bodyStart + length);
    const message = JSON.parse(payload);
    if (typeof message.method === "string" && message.id !== undefined && message.id !== null) {
      handleInbound(message);
      continue;
    }
    const entry = pending.get(message.id);
    if (!entry) continue;
    pending.delete(message.id);
    clearTimeout(entry.timer);
    if (message.error) {
      const err = new Error(message.error.message ?? "rpc error");
      err.rpcError = message.error;
      entry.reject(err);
    } else {
      entry.resolve(message.result);
    }
  }
});

function request(method, params, timeoutMs = 15000) {
  const id = `verify-req-${nextId++}`;
  return new Promise((resolve, reject) => {
    const timer = setTimeout(() => {
      pending.delete(id);
      reject(new Error(`timeout waiting for ${method}; stderr=${stderrText}`));
    }, timeoutMs);
    pending.set(id, { resolve, reject, timer });
    writeRaw({ jsonrpc: "2.0", id, method, params });
  });
}

const opCtx = (operationID, generation = "gen-1") => ({
  sessionID: SESSION, generation, operationID, remainingBudgetMs: 60000,
});
const mark = () => inbound.length;
function capsSince(m) {
  return inbound.slice(m)
    .filter((c) => c.method === "extHost.inbound.capability")
    .map((c) => c.capabilityID);
}
function assertInbound(m, token, expectedCaps, operationID) {
  const calls = inbound.slice(m).filter((c) => c.method === "extHost.inbound.capability");
  assert.deepEqual(calls.map((c) => c.capabilityID), expectedCaps);
  for (const call of calls) {
    assert.equal(call.token, token, `capability ${call.capabilityID} token 不符`);
    if (operationID !== undefined) {
      assert.equal(call.context.operationID, operationID);
    }
  }
  return calls;
}

async function main() {
  const init = await request("extHost.initialize", { hostSessionID: SESSION, protocolVersion: 1 });
  assert.equal(init.runtime, "node");
  assert.equal(init.protocolVersion, 1);
  console.log("step4: extHost.initialize ok");

  const jsonLoad = await request("extHost.plugin.load", {
    pluginID: "com.mactool.example.json-toolbox", pluginVersion: "1.0.0",
    entryPath: path.join(JSON_DIR, "dist/index.mjs"), packageDir: JSON_DIR,
    dataDir: JSON_DIR, pluginToken: JSON_TOKEN_1, grantedCapabilities: jsonCaps,
  });
  assert.deepEqual([...jsonLoad.commandIDs].sort(), [
    "com.mactool.example.json-toolbox.format",
    "com.mactool.example.json-toolbox.inspect",
    "com.mactool.example.json-toolbox.minify",
  ]);
  assert.ok(jsonLoad.mcpTools.includes("json_format"));

  const miniLoad = await request("extHost.plugin.load", {
    pluginID: "com.mactool.example.mini-review", pluginVersion: "1.0.0",
    entryPath: path.join(MINI_DIR, "dist/index.mjs"), packageDir: MINI_DIR,
    dataDir: MINI_DIR, pluginToken: MINI_TOKEN, grantedCapabilities: miniCaps,
    webviewRoot: path.join(MINI_DIR, "dist/web"),
  });
  assert.deepEqual([...miniLoad.commandIDs].sort(), [
    "com.mactool.example.mini-review.decide",
    "com.mactool.example.mini-review.list-items",
    "com.mactool.example.mini-review.open",
  ]);
  assert.ok(miniLoad.mcpTools.includes("mini_review_list"));
  assert.ok(miniLoad.mcpTools.includes("mini_review_submit"));

  const jsonAct = await request("extHost.plugin.activate", {
    pluginID: "com.mactool.example.json-toolbox", generation: "gen-1",
    pluginToken: JSON_TOKEN_1, grantedCapabilities: jsonCaps,
  });
  assert.equal(jsonAct.generation, "gen-1");
  const miniAct = await request("extHost.plugin.activate", {
    pluginID: "com.mactool.example.mini-review", generation: "gen-1",
    pluginToken: MINI_TOKEN, grantedCapabilities: miniCaps,
  });
  assert.equal(miniAct.generation, "gen-1");
  console.log("step4: 两插件 load/activate ok（独占 token 隔离）");

  // format：input.text 优先，不读剪贴板；写剪贴板 + KV 缓存 + HUD。
  let m = mark();
  const fmt = await request("extHost.command.execute", {
    pluginID: "com.mactool.example.json-toolbox",
    context: opCtx("op-format-1"),
    commandID: "com.mactool.example.json-toolbox.format",
    input: { text: '{"b":1,"a":"你好"}' },
  });
  assert.equal(fmt.output.formatted, JSON.stringify({ b: 1, a: "你好" }, null, 2));
  assert.equal(fmt.output.keysCount, 2);
  assertInbound(m, JSON_TOKEN_1, ["clipboard.write", "storage.kv.set", "ui.hud"], "op-format-1");
  assert.equal(clipboardWritten.at(-1), fmt.output.formatted);
  console.log("step4: json-toolbox.format ok", JSON.stringify(fmt.output));

  // minify
  m = mark();
  const min = await request("extHost.command.execute", {
    pluginID: "com.mactool.example.json-toolbox",
    context: opCtx("op-minify-1"),
    commandID: "com.mactool.example.json-toolbox.minify",
    input: { text: '{"x": [1, 2]}' },
  });
  assert.equal(min.output.minified, '{"x":[1,2]}');
  assert.equal(min.output.bytes, Buffer.byteLength('{"x":[1,2]}', "utf8"));
  assertInbound(m, JSON_TOKEN_1, ["clipboard.write", "storage.kv.set", "ui.hud"], "op-minify-1");
  console.log("step4: json-toolbox.minify ok", JSON.stringify(min.output));

  // inspect：List 视图结构合规。
  m = mark();
  const insp = await request("extHost.command.execute", {
    pluginID: "com.mactool.example.json-toolbox",
    context: opCtx("op-inspect-1"),
    commandID: "com.mactool.example.json-toolbox.inspect",
    input: { text: '{"name":"MacTool","count":3,"nested":{"ok":true}}' },
  });
  assert.equal(insp.output.keysCount, 3);
  assert.deepEqual(insp.output.fields, ["name", "count", "nested"]);
  assert.equal(insp.output.viewSessionID, "view-json-1");
  const inspCalls = assertInbound(m, JSON_TOKEN_1, ["storage.kv.set", "ui.view.render"], "op-inspect-1");
  const view = inspCalls[1].input.view;
  assert.equal(view.kind, "list");
  assert.equal(view.id, "json-inspect");
  assert.equal(view.sections.length, 1);
  assert.deepEqual(view.sections[0].items.map((i) => i.title), ["name", "count", "nested"]);
  assert.ok(view.sections[0].items[0].detailMarkdown.includes("MacTool"));
  assert.ok(view.sections[0].items[2].detailMarkdown.includes('"ok": true'));
  assert.deepEqual(
    view.sections[0].items[0].actions.map((a) => a.kind).sort(),
    ["copy", "runCallback"],
  );
  console.log("step4: json-toolbox.inspect InteractiveUIView ok");

  // ui.event：搜索过滤 -> ui.view.update（携带新搜索文本与过滤结果）。
  m = mark();
  const searchResult = await request("extHost.ui.event", {
    pluginID: "com.mactool.example.json-toolbox", viewSessionID: "view-json-1",
    event: { kind: "searchChanged", query: "nested" },
  });
  assert.equal(searchResult.handled, true);
  const searchCalls = assertInbound(m, JSON_TOKEN_1, ["ui.view.update"]);
  assert.equal(searchCalls[0].input.view.searchText, "nested");
  assert.equal(searchCalls[0].input.view.sections[0].items.length, 1);
  assert.equal(searchCalls[0].input.view.sections[0].items[0].title, "nested");
  console.log("step4: ui.event searchChanged -> ui.view.update ok");

  // ui.event：copy-field 回调复制字段值。
  m = mark();
  const copyResult = await request("extHost.ui.event", {
    pluginID: "com.mactool.example.json-toolbox", viewSessionID: "view-json-1",
    event: { kind: "actionTriggered", actionID: "copy-field", itemID: "f2" },
  });
  assert.equal(copyResult.handled, true);
  assertInbound(m, JSON_TOKEN_1, ["clipboard.write", "ui.hud"]);
  assert.ok(clipboardWritten.at(-1).includes('"ok": true'));
  console.log("step4: ui.event copy-field ok");

  // mini-review.list-items：KV 读取。
  m = mark();
  const list = await request("extHost.command.execute", {
    pluginID: "com.mactool.example.mini-review",
    context: opCtx("op-mini-list-1"),
    commandID: "com.mactool.example.mini-review.list-items",
    input: {},
  });
  assert.equal(list.output.items.length, 2);
  assert.equal(list.output.items[0].id, "item-1");
  assertInbound(m, MINI_TOKEN, ["storage.kv.get"], "op-mini-list-1");
  console.log("step4: mini-review.list-items ok");

  // mini-review.decide：审批 -> KV 回写 -> HUD。
  m = mark();
  const decided = await request("extHost.command.execute", {
    pluginID: "com.mactool.example.mini-review",
    context: opCtx("op-mini-decide-1"),
    commandID: "com.mactool.example.mini-review.decide",
    input: { id: "item-1" },
  });
  assert.deepEqual(decided.output, { id: "item-1", approved: true, status: "approved", reason: "脚本模拟批准" });
  assertInbound(m, MINI_TOKEN,
    ["storage.kv.get", "ui.approval.request", "storage.kv.set", "ui.hud"], "op-mini-decide-1");
  const stored = kvFor(MINI_TOKEN).get("review.items");
  assert.equal(stored.find((i) => i.id === "item-1").status, "approved");
  assert.equal(stored.find((i) => i.id === "item-2").status, "pending");
  console.log("step4: mini-review.decide ok");

  // mini-review.open：WebView 打开 + post-message 推送（含已审批状态）。
  m = mark();
  const opened = await request("extHost.command.execute", {
    pluginID: "com.mactool.example.mini-review",
    context: opCtx("op-mini-open-1"),
    commandID: "com.mactool.example.mini-review.open",
    input: {},
  });
  assert.equal(opened.output.windowID, "win-mini-1");
  const openCalls = assertInbound(m, MINI_TOKEN,
    ["storage.kv.get", "ui.webview.open", "ui.webview.post-message"], "op-mini-open-1");
  assert.equal(openCalls[1].input.viewID, "review-panel");
  assert.equal(openCalls[1].input.style, "floatingPanel");
  assert.equal(openCalls[1].input.pinnable, true);
  assert.equal(openCalls[2].input.windowID, "win-mini-1");
  assert.equal(openCalls[2].input.event, "items:updated");
  assert.equal(openCalls[2].input.payload.items[0].status, "approved");
  console.log("step4: mini-review.open ok");

  // reload：代次推进到 gen-2 且新 token 生效；旧代次被拒绝（1009）。
  const reloaded = await request("extHost.plugin.reload", {
    pluginID: "com.mactool.example.json-toolbox", generation: "gen-2",
    entryPath: path.join(JSON_DIR, "dist/index.mjs"),
    pluginToken: JSON_TOKEN_2, grantedCapabilities: jsonCaps,
  });
  assert.equal(reloaded.generation, "gen-2");
  assert.ok(reloaded.commandIDs.includes("com.mactool.example.json-toolbox.format"));
  await assert.rejects(
    request("extHost.command.execute", {
      pluginID: "com.mactool.example.json-toolbox",
      context: opCtx("op-stale-1", "gen-1"),
      commandID: "com.mactool.example.json-toolbox.format",
      input: { text: "{}" },
    }),
    (err) => {
      assert.equal(err.rpcError.code, 1009);
      assert.equal(err.rpcError.data.kind, "staleGeneration");
      return true;
    },
  );
  m = mark();
  const fmt2 = await request("extHost.command.execute", {
    pluginID: "com.mactool.example.json-toolbox",
    context: opCtx("op-format-2", "gen-2"),
    commandID: "com.mactool.example.json-toolbox.format",
    input: { text: '{"after":"reload"}' },
  });
  assert.equal(fmt2.output.keysCount, 1);
  assertInbound(m, JSON_TOKEN_2, ["clipboard.write", "storage.kv.set", "ui.hud"], "op-format-2");
  console.log("step4: reload gen-2 ok，旧代次 1009 拒绝 ok");

  // EOF 优雅退出码 0。
  proc.stdin.end();
  const exited = await Promise.race([
    exitPromise,
    new Promise((_, reject) => setTimeout(() => reject(new Error(`host 未在 10s 内退出; stderr=${stderrText}`)), 10000)),
  ]);
  assert.equal(exited.code, 0, `host exit code=${exited.code} signal=${exited.signal} stderr=${stderrText}`);
  console.log("step4: stdin EOF 优雅退出码 0 ok");
}

main().then(
  () => process.exit(0),
  (err) => {
    console.error("step4 FAILED:", err);
    console.error("stderr tail:", stderrText.slice(-3000));
    try { proc.kill("SIGKILL"); } catch { /* ignore */ }
    process.exit(1);
  },
);
STEP4_EOF
)" || fail "Extension Host 闭环验证失败"
}
run_step "[4/6] 真实 Extension Host 端到端闭环" step4

# ---------------------------------------------------------------------------
# 步骤 5：临时 Unix Socket MCP 网关 + 真实 mcp 代理往返
# ---------------------------------------------------------------------------
step5() {
  rm -f "$TMP_SOCK"
  MCP_SOCK="$TMP_SOCK" \
  MACTOOL_PLUGIN_TOOL="$TOOL_BIN" \
  JSON_TOOLBOX_DIR="$JSON_DIR" \
  MINI_REVIEW_DIR="$MINI_DIR" \
  node --input-type=module -e "$(cat <<'STEP5_EOF'
import { spawn } from "node:child_process";
import assert from "node:assert/strict";
import { readFileSync, rmSync } from "node:fs";
import net from "node:net";
import path from "node:path";
import readline from "node:readline";

const SOCKET = process.env.MCP_SOCK;
const TOOL = process.env.MACTOOL_PLUGIN_TOOL;

const jsonManifest = JSON.parse(readFileSync(path.join(process.env.JSON_TOOLBOX_DIR, "manifest.json"), "utf8"));
const miniManifest = JSON.parse(readFileSync(path.join(process.env.MINI_REVIEW_DIR, "manifest.json"), "utf8"));
const tools = [
  ...(jsonManifest.contributions.mcpTools ?? []),
  ...(miniManifest.contributions.mcpTools ?? []),
];
assert.ok(tools.some((t) => t.name === "json_format"));
assert.ok(tools.some((t) => t.name === "mini_review_list"));

function cannedCall(name, args) {
  if (name === "json_format") {
    return { formatted: '{\n  "ok": true\n}', keysCount: 1 };
  }
  if (name === "mini_review_list") {
    return { items: [{ id: "item-1", title: "条目一", detail: "详情一", status: "pending" }] };
  }
  if (name === "mini_review_submit") {
    return { id: args?.id ?? "item-1", approved: true, status: "approved" };
  }
  return null;
}

rmSync(SOCKET, { force: true });
const server = net.createServer((socket) => {
  let buf = "";
  socket.setEncoding("utf8");
  socket.on("data", (chunk) => {
    buf += chunk;
    let idx;
    while ((idx = buf.indexOf("\n")) >= 0) {
      const line = buf.slice(0, idx).trim();
      buf = buf.slice(idx + 1);
      if (!line) continue;
      let msg;
      try { msg = JSON.parse(line); } catch { continue; }
      if (msg.id === undefined || msg.id === null) continue; // 通知不回复
      let result;
      if (msg.method === "initialize") {
        result = {
          protocolVersion: msg.params?.protocolVersion ?? "2024-11-05",
          capabilities: { tools: {} },
          serverInfo: { name: "verify-mock-gateway", version: "1.0.0" },
        };
      } else if (msg.method === "ping") {
        result = {};
      } else if (msg.method === "tools/list") {
        result = { tools: tools.map((t) => ({ name: t.name, description: t.description, inputSchema: t.inputSchema })) };
      } else if (msg.method === "tools/call") {
        const output = cannedCall(msg.params?.name, msg.params?.arguments ?? {});
        result = output === null
          ? { content: [{ type: "text", text: `unknown tool ${msg.params?.name}` }], isError: true }
          : { content: [{ type: "text", text: JSON.stringify(output) }], isError: false };
      } else {
        socket.write(JSON.stringify({ jsonrpc: "2.0", id: msg.id, error: { code: -32601, message: `method not found: ${msg.method}` } }) + "\n");
        continue;
      }
      socket.write(JSON.stringify({ jsonrpc: "2.0", id: msg.id, result }) + "\n");
    }
  });
  socket.on("error", () => {});
});
await new Promise((resolve, reject) => {
  server.once("error", reject);
  server.listen(SOCKET, resolve);
});
console.log(`step5: mock MCP gateway listening on ${SOCKET}`);

const proc = spawn(TOOL, ["mcp", "--socket", SOCKET], { stdio: ["pipe", "pipe", "pipe"] });
let stderrText = "";
proc.stderr.on("data", (chunk) => { stderrText += chunk.toString("utf8"); });
const exitPromise = new Promise((resolve) => {
  proc.on("exit", (code, signal) => resolve({ code, signal }));
});
const rawLines = [];
const lineQueue = [];
const lineWaiters = [];
const rl = readline.createInterface({ input: proc.stdout });
rl.on("line", (line) => {
  rawLines.push(line);
  if (lineWaiters.length > 0) lineWaiters.shift()(line);
  else lineQueue.push(line);
});
function nextLine(timeoutMs = 15000) {
  if (lineQueue.length > 0) return Promise.resolve(lineQueue.shift());
  return Promise.race([
    new Promise((resolve) => lineWaiters.push(resolve)),
    new Promise((_, reject) => setTimeout(() => reject(new Error(`timeout waiting for proxy stdout; stderr=${stderrText}`)), timeoutMs)),
  ]);
}
async function rpc(obj) {
  proc.stdin.write(JSON.stringify(obj) + "\n");
  if (obj.id === undefined) return undefined;
  const line = await nextLine();
  const parsed = JSON.parse(line); // stdout 纯净性：每行必须是 JSON
  assert.equal(parsed.jsonrpc, "2.0");
  assert.equal(parsed.id, obj.id);
  return parsed;
}

try {
  const init = await rpc({
    jsonrpc: "2.0", id: 1, method: "initialize",
    params: { protocolVersion: "2024-11-05", capabilities: {}, clientInfo: { name: "verify-ts-plugin-platform", version: "1.0.0" } },
  });
  assert.equal(init.result.protocolVersion, "2024-11-05");
  assert.equal(init.result.serverInfo.name, "verify-mock-gateway");
  console.log("step5: initialize ok");

  await rpc({ jsonrpc: "2.0", method: "notifications/initialized" });

  const list = await rpc({ jsonrpc: "2.0", id: 2, method: "tools/list", params: {} });
  const names = list.result.tools.map((t) => t.name);
  assert.ok(names.includes("json_format"), `tools/list 缺 json_format: ${names}`);
  assert.ok(names.includes("mini_review_list"), `tools/list 缺 mini_review_list: ${names}`);
  assert.ok(names.includes("mini_review_submit"), `tools/list 缺 mini_review_submit: ${names}`);
  console.log("step5: tools/list ok:", names.join(","));

  const callFmt = await rpc({
    jsonrpc: "2.0", id: 3, method: "tools/call",
    params: { name: "json_format", arguments: { text: '{"ok":true}' } },
  });
  assert.equal(callFmt.result.isError, false);
  assert.equal(callFmt.result.content[0].type, "text");
  const fmtOut = JSON.parse(callFmt.result.content[0].text);
  assert.ok(fmtOut.formatted.includes('"ok": true'));
  assert.equal(fmtOut.keysCount, 1);
  console.log("step5: tools/call json_format ok");

  const callList = await rpc({
    jsonrpc: "2.0", id: 4, method: "tools/call",
    params: { name: "mini_review_list", arguments: {} },
  });
  assert.equal(callList.result.isError, false);
  const listOut = JSON.parse(callList.result.content[0].text);
  assert.ok(Array.isArray(listOut.items) && listOut.items.length >= 1);
  console.log("step5: tools/call mini_review_list ok");

  const callSubmit = await rpc({
    jsonrpc: "2.0", id: 5, method: "tools/call",
    params: { name: "mini_review_submit", arguments: { id: "item-1" } },
  });
  assert.equal(callSubmit.result.isError, false);
  const submitOut = JSON.parse(callSubmit.result.content[0].text);
  assert.equal(submitOut.approved, true);
  assert.equal(submitOut.status, "approved");
  console.log("step5: tools/call mini_review_submit ok");

  proc.stdin.end();
  const exited = await Promise.race([
    exitPromise,
    new Promise((_, reject) => setTimeout(() => reject(new Error(`proxy 未在 15s 内退出; stderr=${stderrText}`)), 15000)),
  ]);
  assert.equal(exited.code, 0, `proxy exit code=${exited.code} signal=${exited.signal} stderr=${stderrText}`);
  assert.equal(rawLines.length, 5, `proxy stdout 应为恰 5 行 JSON-RPC，实际 ${rawLines.length} 行`);
  for (const line of rawLines) JSON.parse(line);
  console.log("step5: proxy stdout 纯净（5 行 JSON-RPC）且退出码 0 ok");
} finally {
  try { proc.kill("SIGKILL"); } catch { /* ignore */ }
  server.close();
  rmSync(SOCKET, { force: true });
}
STEP5_EOF
)" || fail "MCP 网关全链路验证失败"
}
run_step "[5/6] Unix Socket MCP 网关 + 真实 mcp 代理往返" step5

# ---------------------------------------------------------------------------
# 步骤 6：markreview / passvault 构建测试 + 四插件 ZIP 产出断言
# ---------------------------------------------------------------------------
step6() {
  ensure_node_deps "$MARK_DIR"
  (cd "$MARK_DIR" && npm run typecheck && npm run build && npm test)
  [ -f "$MARK_DIR/dist/index.mjs" ] || fail "markreview dist/index.mjs 缺失"
  [ -f "$MARK_DIR/dist/web/index.html" ] || fail "markreview dist/web/index.html 缺失"

  ensure_node_deps "$PASS_DIR"
  (cd "$PASS_DIR" && npm run typecheck && npm run build && npm test)
  [ -f "$PASS_DIR/dist/index.mjs" ] || fail "passvault dist/index.mjs 缺失"
  [ -f "$PASS_DIR/dist/web/index.html" ] || fail "passvault dist/web/index.html 缺失"

  ./Scripts/build-ts-plugins.sh --examples
  local name zip_path
  for name in json-toolbox mini-review markreview passvault; do
    zip_path="$REPO_ROOT/dist/ts-plugins/$name.mactool-plugin.zip"
    [ -s "$zip_path" ] || fail "$name 插件 ZIP 缺失或为空：$zip_path"
    echo "    $name: $zip_path 非空产出"
  done
}
run_step "[6/6] 构建测试 markreview/passvault 并断言四插件 ZIP 产出" step6

echo "==> verify-ts-plugin-platform: ALL OK"
