// 真实 Runtime/ExtensionHost 端到端测试：spawn 真实 dist/host.mjs，
// 经 Content-Length JSON-RPC 加载本插件 dist/index.mjs，驱动命令、
// ui.event 与 resolve 审批闭环（守护进程仍为本测试内的模拟 pwbd.sock）。
//
// 前置：Runtime/ExtensionHost/dist/host.mjs 已构建（见仓库 Scripts/
// verify-ts-plugin-platform.sh 步骤 1）；未构建时整组跳过（不伪造通过）。

import assert from "node:assert/strict";
import { existsSync, mkdtempSync, readFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";

import { HOST_BIN, HostClient, operationContext } from "../../../Runtime/ExtensionHost/test/harness.mjs";
import { startMockPvDaemon } from "./mockPv.mjs";

const PLUGIN_ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const PLUGIN_ID = "com.mactool.ts.passvault";
const PREFIX = `${PLUGIN_ID}.`;
const SECRET_SENTINEL = "E2E-ROGUE-SENTINEL";

const METAS = [
  {
    id: 7,
    title: "GitHub",
    username: "alice@example.com",
    url: "https://github.com",
    tags: ["dev"],
    password: SECRET_SENTINEL,
  },
  { id: 8, title: "Bank", username: "alice", tags: [] },
];

test("真实 Extension Host 加载并驱动 passvault 命令与审批", async (t) => {
  if (!existsSync(HOST_BIN)) {
    t.skip(`Extension Host 未构建（${HOST_BIN}），先在 Runtime/ExtensionHost 执行 npm run build`);
    return;
  }

  const daemon = await startMockPvDaemon((method, params) => {
    switch (method) {
      case "status":
        return { locked: false, entries: 2 };
      case "item_list":
        return METAS;
      case "search": {
        const query = String(params.query ?? "").toLowerCase();
        return METAS.filter((meta) => meta.title.toLowerCase().includes(query));
      }
      case "resolve":
        return { delivered: true, destination: "clipboard" };
      case "item_add":
        return { id: 9, title: params.title };
      default:
        throw new Error(`unexpected pv method: ${method}`);
    }
  });
  process.env.MACTOOL_PASSVAULT_SOCKET = daemon.socketPath;

  const manifest = JSON.parse(readFileSync(path.join(PLUGIN_ROOT, "manifest.json"), "utf8"));
  const granted = manifest.capabilities.map((c) => c.id);
  const dataDir = mkdtempSync(path.join(tmpdir(), "passvault-e2e-"));
  const state = { approvalApproved: true, clipboardWrites: [], kv: new Map() };
  const client = new HostClient();
  const TOKEN = "token-passvault-e2e";

  client.inboundHandlers["extHost.inbound.capability"] = (params) => {
    const { capabilityID, input } = params.request;
    let output;
    switch (capabilityID) {
      case "ui.view.render":
        output = { viewSessionID: "e2e-view-1" };
        break;
      case "ui.view.update":
        output = { updated: true };
        break;
      case "ui.approval.request":
        output = { approved: state.approvalApproved };
        break;
      case "ui.webview.open":
        output = { windowID: "e2e-win-1" };
        break;
      case "ui.webview.post-message":
        output = { delivered: true };
        break;
      case "ui.hud":
      case "ui.toast":
        output = { shown: true };
        break;
      case "clipboard.write":
        state.clipboardWrites.push(input);
        output = { written: true, changeCount: 1 };
        break;
      case "storage.kv.get":
        output = state.kv.has(input.key) ? { found: true, value: state.kv.get(input.key) } : { found: false };
        break;
      case "storage.kv.set":
        state.kv.set(input.key, input.value);
        output = { saved: true };
        break;
      default:
        throw new Error(`unexpected capability: ${capabilityID}`);
    }
    return { operationID: "e2e-cap-op", output };
  };

  const capsSince = (mark) =>
    client.inbound
      .slice(mark)
      .filter((c) => c.method === "extHost.inbound.capability")
      .map((c) => c.params.request.capabilityID);
  const execCommand = (suffix, input, operationID) =>
    client.request("extHost.command.execute", {
      pluginID: PLUGIN_ID,
      context: operationContext({ operationID, generation: "gen-1" }),
      commandID: `${PREFIX}${suffix}`,
      input,
    });

  try {
    const init = await client.request("extHost.initialize", {
      hostSessionID: "session-passvault-e2e",
      protocolVersion: 1,
    });
    assert.equal(init.runtime, "node");

    const loaded = await client.request("extHost.plugin.load", {
      pluginID: PLUGIN_ID,
      pluginVersion: "1.0.0",
      entryPath: path.join(PLUGIN_ROOT, "dist", "index.mjs"),
      packageDir: PLUGIN_ROOT,
      dataDir,
      pluginToken: TOKEN,
      grantedCapabilities: granted,
      webviewRoot: path.join(PLUGIN_ROOT, "dist", "web"),
    });
    assert.deepEqual(
      [...loaded.commandIDs].sort(),
      manifest.contributions.commands.map((c) => c.id).sort(),
    );
    assert.deepEqual(
      [...loaded.mcpTools].sort(),
      ["passvault_audit_tail", "passvault_item_list", "passvault_resolve", "passvault_search", "passvault_status"],
    );

    const activated = await client.request("extHost.plugin.activate", {
      pluginID: PLUGIN_ID,
      generation: "gen-1",
      pluginToken: TOKEN,
      grantedCapabilities: granted,
    });
    assert.equal(activated.generation, "gen-1");

    // status：纯转发到模拟 pwbd.sock。
    let mark = client.inbound.length;
    const status = await execCommand("status", {}, "op-e2e-status");
    assert.deepEqual(status.output, { locked: false, entries: 2 });
    assert.deepEqual(daemon.requests.at(-1), { id: daemon.requests.at(-1).id, method: "status", params: {} });
    assert.deepEqual(capsSince(mark), []);

    // quick-search：ui.view.render 出 list，秘密哨兵被剥离。
    daemon.clear();
    mark = client.inbound.length;
    const quick = await execCommand("quick-search", {}, "op-e2e-quick");
    assert.equal(quick.output.count, 2);
    assert.equal(quick.output.viewSessionID, "e2e-view-1");
    assert.ok(!JSON.stringify(quick.output).includes(SECRET_SENTINEL));
    const renderCalls = client.inbound
      .slice(mark)
      .filter((c) => c.params?.request?.capabilityID === "ui.view.render");
    assert.equal(renderCalls.length, 1);
    assert.equal(renderCalls[0].params.pluginToken, TOKEN);
    const view = renderCalls[0].params.request.input.view;
    assert.equal(view.kind, "list");
    assert.ok(!JSON.stringify(view).includes(SECRET_SENTINEL));

    // ui.event searchChanged：过滤为 Bank 并 ui.view.update。
    mark = client.inbound.length;
    const uiResult = await client.request("extHost.ui.event", {
      pluginID: PLUGIN_ID,
      viewSessionID: "e2e-view-1",
      event: { kind: "searchChanged", query: "bank" },
    });
    assert.equal(uiResult.handled, true);
    const updateCalls = client.inbound
      .slice(mark)
      .filter((c) => c.params?.request?.capabilityID === "ui.view.update");
    assert.equal(updateCalls.length, 1);
    assert.equal(updateCalls[0].params.request.input.view.sections[0].items[0].title, "Bank");

    // resolve 批准路径：审批 -> pv resolve。
    daemon.clear();
    mark = client.inbound.length;
    state.approvalApproved = true;
    const approved = await execCommand(
      "resolve",
      { ref: "pv://7#password", approval: "popup" },
      "op-e2e-resolve-ok",
    );
    assert.deepEqual(approved.output, { delivered: true, destination: "clipboard" });
    assert.deepEqual(capsSince(mark), ["ui.approval.request"]);
    assert.deepEqual(daemon.requests.map((r) => r.method), ["resolve"]);

    // resolve 拒绝路径：不转发守护进程。
    daemon.clear();
    mark = client.inbound.length;
    state.approvalApproved = false;
    const rejected = await execCommand(
      "resolve",
      { ref: "pv://7#password", approval: "popup" },
      "op-e2e-resolve-no",
    );
    assert.deepEqual(rejected.output, { delivered: false, reason: "rejected" });
    assert.deepEqual(capsSince(mark), ["ui.approval.request"]);
    assert.equal(daemon.requests.length, 0);

    // open：WebView 打开 + 状态推送。
    mark = client.inbound.length;
    const opened = await execCommand("open", {}, "op-e2e-open");
    assert.equal(opened.output.windowID, "e2e-win-1");
    assert.deepEqual(capsSince(mark), ["ui.webview.open", "ui.webview.post-message"]);

    // item-add 透传。
    daemon.clear();
    const added = await execCommand("item-add", { title: "E2E Item" }, "op-e2e-add");
    assert.deepEqual(added.output, { id: 9, title: "E2E Item" });
    assert.equal(daemon.requests[0].method, "item_add");

    // 干净停用：EOF 后宿主以 0 退出。
    const deactivated = await client.request("extHost.plugin.deactivate", {
      pluginID: PLUGIN_ID,
      generation: "gen-1",
      reason: "disabled",
    });
    assert.deepEqual(deactivated, { generation: "gen-1", released: true, residuals: [] });
    client.endStdin();
    const exited = await client.waitExit(10_000);
    assert.equal(exited.code, 0, `host stderr=${client.stderrText}`);
  } finally {
    client.kill();
    delete process.env.MACTOOL_PASSVAULT_SOCKET;
    await daemon.close();
  }
});
