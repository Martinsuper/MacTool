import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { fileURLToPath } from "node:url";
import { dirname, join } from "node:path";
import test from "node:test";

import {
  ALL_STANDARD_CAPABILITY_IDS,
  StandardCapabilityID,
  definePlugin,
  getCommandHandlers,
  getCommandIDs,
  getMCPToolHandlers,
  getMCPToolNames,
  getServiceHandlers,
} from "../dist/index.mjs";

const here = dirname(fileURLToPath(import.meta.url));

test("StandardCapabilityID 逐字对齐 Swift StandardCapabilityID", () => {
  assert.deepEqual(StandardCapabilityID, {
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
  });
  assert.equal(ALL_STANDARD_CAPABILITY_IDS.length, 28);
  assert.equal(new Set(ALL_STANDARD_CAPABILITY_IDS).size, 28);
  for (const id of ALL_STANDARD_CAPABILITY_IDS) {
    assert.match(id, /^[a-z0-9]+(?:[-.][a-z0-9]+)*$/, `capability ID 应为小写点分短横线：${id}`);
  }
});

test("definePlugin 记录式定义：原样返回且可执行处理器", async () => {
  const definition = {
    commands: {
      "com.example.demo.echo": async (input) => ({ echoed: input }),
    },
    activate: async () => {},
  };
  const plugin = definePlugin(definition);
  assert.equal(plugin, definition);
  assert.deepEqual(getCommandIDs(plugin), ["com.example.demo.echo"]);
  const handler = getCommandHandlers(plugin)["com.example.demo.echo"];
  assert.deepEqual(await handler({ a: 1 }, {}), { echoed: { a: 1 } });
});

test("definePlugin 条目数组式定义可归一化（commands/services/mcpTools）", async () => {
  const plugin = definePlugin({
    commands: [{ id: "com.example.demo.run", handler: () => "ok" }],
    services: [
      {
        id: "svc-1",
        handler: async (input) => input,
      },
    ],
    mcpTools: [
      { name: "demo_tool", command: "com.example.demo.run", handler: async (input) => input },
    ],
  });
  assert.deepEqual(getCommandIDs(plugin), ["com.example.demo.run"]);
  assert.deepEqual(Object.keys(getServiceHandlers(plugin)), ["svc-1"]);
  assert.deepEqual(getMCPToolNames(plugin), ["demo_tool"]);
  assert.equal(typeof getMCPToolHandlers(plugin).demo_tool, "function");
});

test("definePlugin 拒绝非法定义", () => {
  assert.throws(() => definePlugin(null), /对象/);
  assert.throws(() => definePlugin("nope"), /对象/);
  assert.throws(() => definePlugin({ commands: { "com.example.x": "nope" } }), /函数/);
  assert.throws(() => definePlugin({ activate: 1 }), /activate 必须是函数/);
  assert.throws(() => definePlugin({ commands: [{ handler: () => {} }] }), /缺少 id/);
  assert.throws(() => definePlugin({ mcpTools: [{ handler: () => {} }] }), /缺少 name/);
});

test("官方模板 manifest 为合法 JSON 且与源码命令 ID 对齐", async () => {
  const tsManifest = JSON.parse(
    await readFile(join(here, "../../templates/ts/manifest.json"), "utf8"),
  );
  const tsSource = await readFile(join(here, "../../templates/ts/src/index.ts"), "utf8");
  assert.equal(tsManifest.execution.mode, "extensionHost");
  assert.equal(tsManifest.execution.entry, "dist/index.mjs");
  for (const command of tsManifest.contributions.commands) {
    assert.ok(tsSource.includes(command.id), `模板源码应包含命令 ${command.id}`);
  }
  const capabilityIDs = new Set(tsManifest.capabilities.map((c) => c.id));
  for (const id of capabilityIDs) {
    assert.ok(ALL_STANDARD_CAPABILITY_IDS.includes(id), `模板能力 ${id} 应为标准能力`);
  }

  const webManifest = JSON.parse(
    await readFile(join(here, "../../templates/ts-webview/manifest.json"), "utf8"),
  );
  const webSource = await readFile(join(here, "../../templates/ts-webview/src/index.ts"), "utf8");
  assert.equal(webManifest.execution.mode, "extensionHost");
  assert.equal(webManifest.execution.webviewRoot, "dist/web");
  for (const command of webManifest.contributions.commands) {
    assert.ok(webSource.includes(command.id), `WebView 模板源码应包含命令 ${command.id}`);
  }
  const views = webManifest.contributions.views;
  assert.equal(views.length, 1);
  assert.equal(views[0].kind, "webview");
  assert.equal(views[0].entry, "index.html");
  const declared = new Set(webManifest.contributions.commands.map((c) => c.id));
  assert.ok(declared.has(views[0].command), "视图 command 必须已声明");
});
