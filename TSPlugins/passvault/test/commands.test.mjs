import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import test from "node:test";

import { createCommandContext, createMacToolAPI } from "@mactool/sdk";

import plugin from "../dist/index.mjs";
import { startMockPvDaemon } from "./mockPv.mjs";

const PLUGIN_ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const PREFIX = "com.mactool.ts.passvault.";
const SECRET_SENTINEL = "ROGUE-SECRET-SENTINEL";

const RAW_METAS = [
  {
    id: 7,
    title: "GitHub",
    username: "alice@example.com",
    url: "https://github.com",
    tags: ["dev", "code"],
    password: SECRET_SENTINEL, // 守护进程不应返回此字段；插件必须剥离。
  },
  { id: 8, title: "Bank", username: "alice", tags: [] },
];

const CLEAN_METAS = [
  { id: 7, title: "GitHub", username: "alice@example.com", url: "https://github.com", tags: ["dev", "code"] },
  { id: 8, title: "Bank", username: "alice", tags: [] },
];

function defaultPvResponder(method, params) {
  switch (method) {
    case "status":
      return { locked: false, entries: 2 };
    case "search": {
      const query = String(params.query ?? "").toLowerCase();
      return RAW_METAS.filter((meta) => meta.title.toLowerCase().includes(query));
    }
    case "item_list":
      return RAW_METAS;
    case "item_get":
      return {
        id: 7,
        title: "GitHub",
        username: "alice@example.com",
        url: "https://github.com",
        notes: "工作账号",
        tags: ["dev"],
        fields: [{ id: 1, name: "password", sensitive: true, value: SECRET_SENTINEL }],
      };
    case "item_add":
      return { id: 9, title: params.title };
    case "item_update":
      return { id: 7, title: params.title };
    case "item_remove":
      return { removed: true };
    case "item_set_field":
    case "item_remove_field":
      return { ok: true };
    case "audit_tail":
      return [{ ts: 1, actor: "ui", action: "item.add", subject: "GitHub", detail: "" }];
    case "lock":
      return { locked: true };
    case "unlock":
      return { locked: false };
    case "pending_list":
      return { requests: [] };
    case "approve_headless":
      return { approved: true };
    case "sync_status":
      return { enabled: true, vault_id: "v1" };
    case "sync_now":
      return { pulled_ops: 1, pushed_ops: 2, applied: 3 };
    case "sync_devices":
      return { peers: [{ device_id: "d1", name: "Mac", is_self: true }] };
    case "sync_enable":
    case "sync_relay_update":
    case "sync_device_remove":
    case "sync_disable":
      return { ok: true };
    case "resolve":
      return { delivered: true, destination: "clipboard" };
    default:
      throw new Error(`unexpected pv method: ${method}`);
  }
}

async function startHarness(pvOverrides = {}) {
  const state = {
    approvalApproved: true,
    biometricOk: true,
    capabilities: [],
    clipboardWrites: [],
    kv: new Map(),
    events: [],
  };
  const daemon = await startMockPvDaemon((method, params) => {
    state.events.push(`pv:${method}`);
    const responder = pvOverrides[method] ?? defaultPvResponder;
    return responder(method, params);
  });
  process.env.MACTOOL_PASSVAULT_SOCKET = daemon.socketPath;
  // 强制插件单例按新 socket 重连。
  await plugin.deactivate?.();

  const bridge = {
    async invokeCapability(capabilityID, input) {
      state.capabilities.push({ capabilityID, input });
      state.events.push(`cap:${capabilityID}`);
      switch (capabilityID) {
        case "ui.approval.request":
          return { approved: state.approvalApproved };
        case "ui.view.render":
          return { viewSessionID: "test-view-session" };
        case "ui.view.update":
          return { updated: true };
        case "ui.hud":
        case "ui.toast":
          return { shown: true };
        case "clipboard.write":
          state.clipboardWrites.push(input);
          return { written: true, changeCount: 1 };
        case "ui.webview.open":
          return { windowID: "test-win-1" };
        case "ui.webview.post-message":
          return { delivered: true };
        case "ui.webview.close":
          return { closed: true };
        case "storage.kv.get":
          return state.kv.has(input.key)
            ? { found: true, value: state.kv.get(input.key) }
            : { found: false };
        case "storage.kv.set":
          state.kv.set(input.key, input.value);
          return { saved: true };
        case "process.exec":
          return { exitCode: 0, stdout: "pwb help", stderr: "", timedOut: false };
        case "auth.biometric":
          return { authenticated: state.biometricOk };
        default:
          return {};
      }
    },
    async settingsSnapshot(route) {
      return { revision: 1, values: {}, route };
    },
    async settingsUpdate(request) {
      return { revision: request.expectedRevision + 1 };
    },
  };
  const api = createMacToolAPI(bridge);

  return {
    state,
    daemon,
    ctxFor(commandID) {
      return createCommandContext(api, { commandID, viewSessionID: "test-view-session" });
    },
    handler(suffix) {
      const fn = plugin.commands[`${PREFIX}${suffix}`];
      assert.equal(typeof fn, "function", `缺少命令 handler: ${suffix}`);
      return fn;
    },
    capsSince(index = 0) {
      return state.capabilities.slice(index).map((c) => c.capabilityID);
    },
    async close() {
      await plugin.deactivate?.();
      delete process.env.MACTOOL_PASSVAULT_SOCKET;
      await daemon.close();
    },
  };
}

const delay = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

test("manifest 与插件定义对齐：命令、MCP 工具、能力 ID 命名", () => {
  const manifest = JSON.parse(readFileSync(path.join(PLUGIN_ROOT, "manifest.json"), "utf8"));
  assert.equal(manifest.id, "com.mactool.ts.passvault");
  assert.equal(manifest.execution.mode, "extensionHost");
  assert.equal(manifest.execution.entry, "dist/index.mjs");
  assert.equal(manifest.execution.webviewRoot, "dist/web");

  const manifestCommands = manifest.contributions.commands.map((c) => c.id).sort();
  assert.deepEqual(Object.keys(plugin.commands).sort(), manifestCommands);
  assert.equal(manifestCommands.length, 25);
  assert.ok(manifestCommands.includes(`${PREFIX}quick-search`));

  const modes = new Map(manifest.contributions.commands.map((c) => [c.id, c.mode]));
  assert.equal(modes.get(`${PREFIX}open`), "view");
  assert.equal(modes.get(`${PREFIX}quick-search`), "view");

  const view = manifest.contributions.views[0];
  assert.equal(view.id, "vault");
  assert.equal(view.kind, "webview");
  assert.equal(view.entry, "index.html");
  assert.deepEqual(view.window, { style: "standard", width: 980, height: 680, pinnable: false });

  assert.deepEqual(
    manifest.contributions.mcpTools.map((t) => [t.name, t.command]),
    [
      ["passvault_status", `${PREFIX}status`],
      ["passvault_search", `${PREFIX}search`],
      ["passvault_resolve", `${PREFIX}resolve`],
      ["passvault_item_list", `${PREFIX}item-list`],
      ["passvault_audit_tail", `${PREFIX}audit-tail`],
    ],
  );
  assert.deepEqual(Object.keys(plugin.mcpTools).sort(), [
    "passvault_audit_tail",
    "passvault_item_list",
    "passvault_resolve",
    "passvault_search",
    "passvault_status",
  ]);

  for (const capability of manifest.capabilities) {
    assert.match(capability.id, /^[a-z0-9][a-z0-9.-]*$/, `能力 ID 非 kebab-case: ${capability.id}`);
    assert.ok(!capability.id.includes("_"), `能力 ID 不得含下划线: ${capability.id}`);
  }
  const processExec = manifest.capabilities.find((c) => c.id === "process.exec");
  assert.deepEqual(processExec.destinations, ["pwb", "pwb-rust"]);
});

test("核心命令：连字符后缀还原为 pv-ipc 方法并透传响应", async () => {
  const harness = await startHarness();
  try {
    const cases = [
      ["status", {}, "status", { locked: false, entries: 2 }],
      ["search", { query: "git" }, "search", [CLEAN_METAS[0]]],
      ["item-add", { title: "New", fields: [] }, "item_add", { id: 9, title: "New" }],
      ["item-update", { id_or_title: "7", title: "Renamed" }, "item_update", { id: 7, title: "Renamed" }],
      ["item-remove", { id_or_title: "7" }, "item_remove", { removed: true }],
      ["item-list", { query: "" }, "item_list", CLEAN_METAS],
      ["item-set-field", { id_or_title: "7", name: "password", value: "x" }, "item_set_field", { ok: true }],
      ["item-remove-field", { id_or_title: "7", name: "password" }, "item_remove_field", { ok: true }],
      ["audit-tail", { limit: 5 }, "audit_tail", [{ ts: 1, actor: "ui", action: "item.add", subject: "GitHub", detail: "" }]],
      ["lock", {}, "lock", { locked: true }],
      ["unlock", {}, "unlock", { locked: false }],
      ["pending-list", {}, "pending_list", { requests: [] }],
      ["approve-headless", { request_id: "r1", passphrase: "p" }, "approve_headless", { approved: true }],
      ["sync-status", {}, "sync_status", { enabled: true, vault_id: "v1" }],
      ["sync-now", {}, "sync_now", { pulled_ops: 1, pushed_ops: 2, applied: 3 }],
      ["sync-devices", {}, "sync_devices", { peers: [{ device_id: "d1", name: "Mac", is_self: true }] }],
      ["sync-enable", { device_name: "Mac", relays: [] }, "sync_enable", { ok: true }],
      ["sync-relay-update", { action: "add" }, "sync_relay_update", { ok: true }],
      ["sync-device-remove", { device_id: "d1" }, "sync_device_remove", { ok: true }],
      ["sync-disable", {}, "sync_disable", { ok: true }],
    ];
    for (const [suffix, params, pvMethod, expected] of cases) {
      harness.daemon.clear();
      const out = await harness.handler(suffix)(params, harness.ctxFor(`${PREFIX}${suffix}`));
      assert.equal(harness.daemon.requests.length, 1, `${suffix} 应恰发一次 pv 请求`);
      assert.equal(harness.daemon.requests[0].method, pvMethod, `${suffix} 方法名映射错误`);
      assert.deepEqual(harness.daemon.requests[0].params, params, `${suffix} 参数应原样透传`);
      assert.deepEqual(out, expected, `${suffix} 响应应透传`);
      assert.ok(!JSON.stringify(out).includes(SECRET_SENTINEL), `${suffix} 不得泄漏秘密哨兵`);
    }
  } finally {
    await harness.close();
  }
});

test("item-get 消毒：fields[] 只保留字段名与敏感标记", async () => {
  const harness = await startHarness();
  try {
    const out = await harness.handler("item-get")({ id_or_title: "7" }, harness.ctxFor(`${PREFIX}item-get`));
    assert.equal(harness.daemon.requests[0].method, "item_get");
    assert.deepEqual(out.fields, [{ id: 1, name: "password", sensitive: true }]);
    assert.ok(!JSON.stringify(out).includes(SECRET_SENTINEL));
  } finally {
    await harness.close();
  }
});

test("open/settings 打开托管 WebView 并推送初始状态", async () => {
  const harness = await startHarness();
  try {
    const opened = await harness.handler("open")({}, harness.ctxFor(`${PREFIX}open`));
    assert.equal(opened.windowID, "test-win-1");
    const openCall = harness.state.capabilities.find((c) => c.capabilityID === "ui.webview.open");
    assert.equal(openCall.input.viewID, "vault");
    assert.equal(openCall.input.width, 980);
    assert.equal(openCall.input.height, 680);
    assert.equal(openCall.input.pinnable, false);
    const post = harness.state.capabilities.find((c) => c.capabilityID === "ui.webview.post-message");
    assert.equal(post.input.event, "vault:ready");
    assert.deepEqual(post.input.payload.status, { locked: false, entries: 2 });

    harness.state.capabilities.length = 0;
    const settings = await harness.handler("settings")({}, harness.ctxFor(`${PREFIX}settings`));
    assert.equal(settings.tab, "settings");
    const settingsPost = harness.state.capabilities.find((c) => c.capabilityID === "ui.webview.post-message");
    assert.equal(settingsPost.input.event, "vault:tab");
    assert.equal(settingsPost.input.payload.tab, "settings");
  } finally {
    await harness.close();
  }
});

test("status 的 probePwb 经 process.exec 调用 pwb 且主结果不受影响", async () => {
  const harness = await startHarness();
  try {
    const out = await harness.handler("status")({ probePwb: true }, harness.ctxFor(`${PREFIX}status`));
    assert.deepEqual(harness.daemon.requests[0].params, {}, "probePwb 是 TS 侧旗标，不应发给守护进程");
    assert.equal(out.locked, false);
    assert.equal(out.pwbProbe.exitCode, 0);
    const execCall = harness.state.capabilities.find((c) => c.capabilityID === "process.exec");
    assert.equal(execCall.input.executable, "pwb");
  } finally {
    await harness.close();
  }
});

test("unlock 的 biometric 旗标先经 auth.biometric，失败则不转发守护进程", async () => {
  const harness = await startHarness();
  try {
    harness.state.biometricOk = true;
    await harness.handler("unlock")({ biometric: true }, harness.ctxFor(`${PREFIX}unlock`));
    assert.deepEqual(harness.daemon.requests.at(-1).params, {});
    assert.ok(harness.state.capabilities.some((c) => c.capabilityID === "auth.biometric"));

    harness.daemon.clear();
    harness.state.biometricOk = false;
    await assert.rejects(
      harness.handler("unlock")({ biometric: true }, harness.ctxFor(`${PREFIX}unlock`)),
      /生物识别/,
    );
    assert.equal(harness.daemon.requests.length, 0);
  } finally {
    await harness.close();
  }
});

test("quick-search：ui.list 只含元数据，tags 徽标与 Markdown 预览无任何秘密值", async () => {
  const harness = await startHarness();
  try {
    const out = await harness.handler("quick-search")({}, harness.ctxFor(`${PREFIX}quick-search`));
    assert.equal(out.viewSessionID, "test-view-session");
    assert.equal(out.count, 2);
    assert.deepEqual(out.items, CLEAN_METAS);
    assert.ok(!JSON.stringify(out).includes(SECRET_SENTINEL));

    const render = harness.state.capabilities.find((c) => c.capabilityID === "ui.view.render");
    const view = render.input.view;
    assert.equal(view.kind, "list");
    assert.equal(view.id, "passvault-quick-search");
    const first = view.sections[0].items[0];
    assert.equal(first.title, "GitHub");
    assert.match(first.subtitle, /alice@example\.com/);
    assert.deepEqual(first.accessories.map((a) => a.text), ["dev", "code"]);
    assert.match(first.detailMarkdown, /alice@example\.com/);
    assert.deepEqual(
      first.actions.map((a) => a.id).sort(),
      ["copy-password", "copy-username", "open-url"],
    );
    assert.ok(!JSON.stringify(view).includes(SECRET_SENTINEL), "视图 JSON 不得含秘密哨兵");
    await delay(10);
    assert.equal(harness.state.kv.get("quickSearch.lastQuery"), "");
  } finally {
    await harness.close();
  }
});

test("quick-search：守护进程不可达时渲染错误视图并返回引导信息（不抛错）", async () => {
  const missingDir = path.join("/tmp", `pv-missing-${Date.now()}`);
  process.env.MACTOOL_PASSVAULT_SOCKET = `${missingDir}/pwbd.sock`;
  // 隔离家目录：避免候选路径回退命中本机真实守护进程的旧版 socket。
  const savedHome = process.env.HOME;
  process.env.HOME = path.join("/tmp", `pv-no-home-${Date.now()}`);
  await plugin.deactivate?.();
  const state = { capabilities: [] };
  const bridge = {
    async invokeCapability(capabilityID, input) {
      state.capabilities.push({ capabilityID, input });
      if (capabilityID === "ui.view.render") return { viewSessionID: "err-view" };
      if (capabilityID === "storage.kv.get") return { found: false };
      return {};
    },
    async settingsSnapshot() {
      return { revision: 1, values: {} };
    },
    async settingsUpdate(request) {
      return { revision: request.expectedRevision + 1 };
    },
  };
  const ctx = createCommandContext(createMacToolAPI(bridge), {
    commandID: `${PREFIX}quick-search`,
    viewSessionID: "err-view",
  });
  try {
    const out = await plugin.commands[`${PREFIX}quick-search`]({}, ctx);
    assert.equal(out.count, 0);
    assert.match(out.error, /pwbd\.sock/);
    assert.match(out.error, /MACTOOL_PASSVAULT_SOCKET/);
    const render = state.capabilities.find((c) => c.capabilityID === "ui.view.render");
    assert.equal(render.input.view.kind, "list");
    assert.equal(render.input.view.sections[0].items[0].title, "无法连接密码库守护进程");
  } finally {
    await plugin.deactivate?.();
    delete process.env.MACTOOL_PASSVAULT_SOCKET;
    if (savedHome === undefined) delete process.env.HOME;
    else process.env.HOME = savedHome;
  }
});

test("onUIEvent searchChanged：实时拉取过滤并 ui.view.update", async () => {
  const harness = await startHarness();
  try {
    await harness.handler("quick-search")({}, harness.ctxFor(`${PREFIX}quick-search`));
    harness.state.capabilities.length = 0;
    harness.daemon.clear();

    const result = await plugin.onUIEvent(
      { kind: "searchChanged", query: "bank" },
      harness.ctxFor(`${PREFIX}quick-search`),
    );
    assert.equal(result.handled, true);
    assert.equal(harness.daemon.requests[0].method, "search");
    assert.deepEqual(harness.daemon.requests[0].params, { query: "bank" });
    const update = harness.state.capabilities.find((c) => c.capabilityID === "ui.view.update");
    assert.ok(update, "应调用 ui.view.update");
    assert.equal(update.input.viewSessionID, "test-view-session");
    assert.equal(update.input.view.searchText, "bank");
    assert.equal(update.input.view.sections[0].items.length, 1);
    assert.equal(update.input.view.sections[0].items[0].title, "Bank");
  } finally {
    await harness.close();
  }
});

test("onUIEvent 复制口令：审批批准后 resolve 投放剪贴板（先审批后转发）", async () => {
  const harness = await startHarness();
  try {
    await harness.handler("quick-search")({}, harness.ctxFor(`${PREFIX}quick-search`));
    harness.state.events.length = 0;
    harness.daemon.clear();
    harness.state.approvalApproved = true;

    const result = await plugin.onUIEvent(
      { kind: "actionTriggered", actionID: "copy-password", itemID: "7", values: { field: "password" } },
      harness.ctxFor(`${PREFIX}quick-search`),
    );
    assert.equal(result.handled, true);
    assert.deepEqual(harness.daemon.requests.map((r) => r.method), ["resolve"]);
    assert.deepEqual(harness.daemon.requests[0].params, {
      ref: "pv://7#password",
      destination: "clipboard",
      ttl: 30,
      caller: "com.mactool.ts.passvault/quick-search",
    });
    const approvalIndex = harness.state.events.indexOf("cap:ui.approval.request");
    const resolveIndex = harness.state.events.indexOf("pv:resolve");
    assert.ok(approvalIndex >= 0 && resolveIndex > approvalIndex, "必须先审批后 resolve");
    const approval = harness.state.capabilities.find((c) => c.capabilityID === "ui.approval.request");
    assert.ok(!JSON.stringify(approval.input).includes(SECRET_SENTINEL));
    assert.ok(harness.state.capabilities.some((c) => c.capabilityID === "ui.hud"));
    // 守护进程已直接投放剪贴板，TS 侧不应再经手明文写剪贴板。
    assert.equal(harness.state.clipboardWrites.length, 0);
  } finally {
    await harness.close();
  }
});

test("onUIEvent 复制口令：审批拒绝则不调 resolve", async () => {
  const harness = await startHarness();
  try {
    await harness.handler("quick-search")({}, harness.ctxFor(`${PREFIX}quick-search`));
    harness.daemon.clear();
    harness.state.capabilities.length = 0;
    harness.state.approvalApproved = false;

    const result = await plugin.onUIEvent(
      { kind: "actionTriggered", actionID: "copy-password", itemID: "7", values: {} },
      harness.ctxFor(`${PREFIX}quick-search`),
    );
    assert.equal(result.handled, true);
    assert.equal(harness.daemon.requests.filter((r) => r.method === "resolve").length, 0);
    const hud = harness.state.capabilities.find((c) => c.capabilityID === "ui.hud");
    assert.match(hud.input.message, /已取消/);
  } finally {
    await harness.close();
  }
});

test("onUIEvent 复制用户名：元数据直写剪贴板，不需审批也不调 resolve", async () => {
  const harness = await startHarness();
  try {
    await harness.handler("quick-search")({}, harness.ctxFor(`${PREFIX}quick-search`));
    harness.daemon.clear();
    harness.state.capabilities.length = 0;

    const result = await plugin.onUIEvent(
      { kind: "actionTriggered", actionID: "copy-username", itemID: "7", values: {} },
      harness.ctxFor(`${PREFIX}quick-search`),
    );
    assert.equal(result.handled, true);
    assert.deepEqual(harness.state.clipboardWrites, [{ text: "alice@example.com" }]);
    assert.ok(!harness.state.capabilities.some((c) => c.capabilityID === "ui.approval.request"));
    assert.equal(harness.daemon.requests.length, 0);
  } finally {
    await harness.close();
  }
});

test("resolve 交互审批批准：经宿主审批后转发守护进程", async () => {
  const harness = await startHarness();
  try {
    harness.state.approvalApproved = true;
    const out = await harness.handler("resolve")(
      { ref: "pv://7#password", destination: "clipboard", ttl: 30, approval: "popup" },
      harness.ctxFor(`${PREFIX}resolve`),
    );
    assert.deepEqual(out, { delivered: true, destination: "clipboard" });
    const approvalIndex = harness.state.events.indexOf("cap:ui.approval.request");
    const resolveIndex = harness.state.events.indexOf("pv:resolve");
    assert.ok(approvalIndex >= 0 && resolveIndex > approvalIndex);
    assert.deepEqual(harness.daemon.requests[0].params, {
      ref: "pv://7#password",
      destination: "clipboard",
      ttl: 30,
      approval: "popup",
    });
  } finally {
    await harness.close();
  }
});

test("resolve 交互审批拒绝：立即返回 {delivered:false,reason:rejected} 且不转发", async () => {
  const harness = await startHarness();
  try {
    harness.state.approvalApproved = false;
    const out = await harness.handler("resolve")(
      { ref: "pv://7#password", interactive: true },
      harness.ctxFor(`${PREFIX}resolve`),
    );
    assert.deepEqual(out, { delivered: false, reason: "rejected" });
    assert.equal(harness.daemon.requests.filter((r) => r.method === "resolve").length, 0);
  } finally {
    await harness.close();
  }
});

test("resolve 无头/无旗标模式：不弹宿主审批直接转发，TS 旗标不泄漏给守护进程", async () => {
  const harness = await startHarness();
  try {
    const headlessOut = await harness.handler("resolve")(
      { ref: "pv://7#password", headless: true },
      harness.ctxFor(`${PREFIX}resolve`),
    );
    assert.equal(headlessOut.delivered, true);
    assert.ok(!harness.state.capabilities.some((c) => c.capabilityID === "ui.approval.request"));
    assert.deepEqual(harness.daemon.requests.at(-1).params, { ref: "pv://7#password" });

    harness.daemon.clear();
    const plainOut = await harness.handler("resolve")(
      { ref: "pv://8#password", approval: "headless" },
      harness.ctxFor(`${PREFIX}resolve`),
    );
    assert.equal(plainOut.delivered, true);
    assert.deepEqual(harness.daemon.requests.at(-1).params, {
      ref: "pv://8#password",
      approval: "headless",
    });
  } finally {
    await harness.close();
  }
});

test("resolve 兜底：守护进程若回传明文，立即 concealed 写入剪贴板并从回执剥离", async () => {
  const harness = await startHarness({
    resolve: () => ({ delivered: true, value: "PLAINTEXT-SENTINEL" }),
  });
  try {
    const out = await harness.handler("resolve")(
      { ref: "pv://7#password" },
      harness.ctxFor(`${PREFIX}resolve`),
    );
    assert.equal(out.delivered, true);
    assert.ok(!JSON.stringify(out).includes("PLAINTEXT-SENTINEL"));
    assert.deepEqual(harness.state.clipboardWrites, [
      { text: "PLAINTEXT-SENTINEL", concealed: true, ttlSeconds: 30 },
    ]);
  } finally {
    await harness.close();
  }
});

test("MCP 工具处理器与命令同路：search 只回元数据，resolve 拒绝路径不转发", async () => {
  const harness = await startHarness();
  try {
    const searched = await plugin.mcpTools.passvault_search({ query: "" }, harness.ctxFor(`${PREFIX}search`));
    assert.deepEqual(searched, CLEAN_METAS);

    harness.state.approvalApproved = false;
    harness.daemon.clear();
    const receipt = await plugin.mcpTools.passvault_resolve(
      { ref: "pv://7#password", approval: "popup" },
      harness.ctxFor(`${PREFIX}resolve`),
    );
    assert.deepEqual(receipt, { delivered: false, reason: "rejected" });
    assert.equal(harness.daemon.requests.length, 0);
  } finally {
    await harness.close();
  }
});
