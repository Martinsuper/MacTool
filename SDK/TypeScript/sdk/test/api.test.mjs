import assert from "node:assert/strict";
import test from "node:test";

import { createMacToolAPI, ui } from "../dist/index.mjs";

/** 记录每次能力调用的 mock bridge；未给出 responder 时回显 capabilityID。 */
function mockBridge(responder) {
  const calls = [];
  const settingsCalls = [];
  return {
    calls,
    settingsCalls,
    async invokeCapability(capabilityID, input, context) {
      calls.push({ capabilityID, input, context });
      if (responder) return responder(capabilityID, input);
      return { capabilityID };
    },
    async settingsSnapshot(route) {
      settingsCalls.push({ method: "settingsSnapshot", route });
      return { revision: 3, values: { theme: "dark" } };
    },
    async settingsUpdate(request) {
      settingsCalls.push({ method: "settingsUpdate", ...request });
      return { revision: request.expectedRevision + 1 };
    },
  };
}

function lastCall(bridge) {
  return bridge.calls[bridge.calls.length - 1];
}

test("clipboard / ui.* 发送正确 kebab-case 能力 ID 与输入", async () => {
  const bridge = mockBridge();
  const api = createMacToolAPI(bridge);

  await api.clipboard.read();
  assert.deepEqual(lastCall(bridge).capabilityID, "clipboard.read");
  assert.deepEqual(lastCall(bridge).input, {});

  await api.clipboard.write({ text: "hello" });
  assert.equal(lastCall(bridge).capabilityID, "clipboard.write");
  assert.deepEqual(lastCall(bridge).input, { text: "hello" });

  await api.clipboard.write("plain");
  assert.deepEqual(lastCall(bridge).input, { text: "plain" });

  await api.ui.hud({ message: "完成" });
  assert.equal(lastCall(bridge).capabilityID, "ui.hud");
  assert.deepEqual(lastCall(bridge).input, { message: "完成" });

  await api.ui.toast("标题");
  assert.equal(lastCall(bridge).capabilityID, "ui.toast");
  assert.deepEqual(lastCall(bridge).input, { title: "标题" });

  const view = ui.list({ id: "main", sections: [] });
  await api.ui.renderView({ view });
  assert.equal(lastCall(bridge).capabilityID, "ui.view.render");
  assert.deepEqual(lastCall(bridge).input, { view });

  await api.ui.updateView("sess-1", view);
  assert.equal(lastCall(bridge).capabilityID, "ui.view.update");
  assert.deepEqual(lastCall(bridge).input, { viewSessionID: "sess-1", view });

  await api.ui.openWebView({ viewID: "main", width: 800 });
  assert.equal(lastCall(bridge).capabilityID, "ui.webview.open");
  assert.deepEqual(lastCall(bridge).input, { viewID: "main", width: 800 });

  await api.ui.postWebViewMessage({ windowID: "w1", event: "ready", payload: { ok: true } });
  assert.equal(lastCall(bridge).capabilityID, "ui.webview.post-message");
  assert.deepEqual(lastCall(bridge).input, { windowID: "w1", event: "ready", payload: { ok: true } });

  await api.ui.closeWebView("w1");
  assert.equal(lastCall(bridge).capabilityID, "ui.webview.close");
  assert.deepEqual(lastCall(bridge).input, { windowID: "w1" });

  await api.ui.requestApproval({ title: "T", reason: "R" });
  assert.equal(lastCall(bridge).capabilityID, "ui.approval.request");

  await api.ui.openFileDialog({ allowsMultipleSelection: true });
  assert.equal(lastCall(bridge).capabilityID, "ui.dialog.open-file");
  assert.deepEqual(lastCall(bridge).input, { allowsMultipleSelection: true });

  await api.ui.saveFileDialog({ defaultName: "a.txt" });
  assert.equal(lastCall(bridge).capabilityID, "ui.dialog.save-file");
});

test("http.fetch 走 network.egress 且 body 被编码为 bodyBase64", async () => {
  const bridge = mockBridge(() => ({
    host: "example.com", scheme: "https", statusCode: 200, byteCount: 12, summary: "ok",
  }));
  const api = createMacToolAPI(bridge);

  const out = await api.http.fetch({
    account: "acct-1",
    url: "https://example.com/api",
    method: "POST",
    body: "héllo",
  });
  assert.equal(out.statusCode, 200);
  assert.equal(lastCall(bridge).capabilityID, "network.egress");
  // "héllo" 的 UTF-8 字节为 68 C3 A9 6C 6C 6F -> Base64 aMOpbGxv
  assert.deepEqual(lastCall(bridge).input, {
    account: "acct-1",
    url: "https://example.com/api",
    method: "POST",
    bodyBase64: "aMOpbGxv",
  });

  // network.egress 同一通道，bodyBase64 直传不二次编码。
  await api.network.egress({ account: "acct-1", url: "https://example.com", bodyBase64: "AAE=" });
  assert.equal(lastCall(bridge).capabilityID, "network.egress");
  assert.equal(lastCall(bridge).input.bodyBase64, "AAE=");
});

test("storage.kv.* / files* / secrets.* / auth.biometric", async () => {
  const bridge = mockBridge();
  const api = createMacToolAPI(bridge);

  await api.storage.kv.get("k1");
  assert.equal(lastCall(bridge).capabilityID, "storage.kv.get");
  assert.deepEqual(lastCall(bridge).input, { key: "k1" });

  await api.storage.kv.set("k1", { nested: [1, null, "x"] });
  assert.equal(lastCall(bridge).capabilityID, "storage.kv.set");
  assert.deepEqual(lastCall(bridge).input, { key: "k1", value: { nested: [1, null, "x"] } });

  await api.storage.kv.delete("k1");
  assert.equal(lastCall(bridge).capabilityID, "storage.kv.delete");

  await api.storage.kv.list({ prefix: "user." });
  assert.equal(lastCall(bridge).capabilityID, "storage.kv.list");
  assert.deepEqual(lastCall(bridge).input, { prefix: "user." });

  await api.storage.kv.list();
  assert.deepEqual(lastCall(bridge).input, {});

  await api.files.read({ account: "acct-1", path: "docs/a.txt" });
  assert.equal(lastCall(bridge).capabilityID, "file.read");
  assert.deepEqual(lastCall(bridge).input, { account: "acct-1", path: "docs/a.txt" });

  await api.files.write({ account: "acct-1", path: "docs/a.txt", data: "你好" });
  assert.equal(lastCall(bridge).capabilityID, "file.write");
  // "你好" UTF-8：E4 BD A0 E5 A5 BD -> Base64 你好所对：5L2g5aW9
  assert.equal(lastCall(bridge).input.dataBase64, "5L2g5aW9");

  await api.secrets.get("token");
  assert.equal(lastCall(bridge).capabilityID, "secrets.get");
  await api.secrets.set("token", "s3cr3t");
  assert.equal(lastCall(bridge).capabilityID, "secrets.set");
  assert.deepEqual(lastCall(bridge).input, { key: "token", value: "s3cr3t" });
  await api.secrets.delete("token");
  assert.equal(lastCall(bridge).capabilityID, "secrets.delete");

  await api.auth.biometric("解锁插件");
  assert.equal(lastCall(bridge).capabilityID, "auth.biometric");
  assert.deepEqual(lastCall(bridge).input, { reason: "解锁插件" });
});

test("system.* / statusBar.update / process.exec", async () => {
  const bridge = mockBridge();
  const api = createMacToolAPI(bridge);

  await api.system.open("https://example.com");
  assert.equal(lastCall(bridge).capabilityID, "system.open");
  assert.deepEqual(lastCall(bridge).input, { target: "https://example.com" });

  await api.system.frontmostApp();
  assert.equal(lastCall(bridge).capabilityID, "system.frontmost-app");
  assert.deepEqual(lastCall(bridge).input, {});

  await api.system.selectedText();
  assert.equal(lastCall(bridge).capabilityID, "system.selected-text");

  await api.statusBar.update({ title: "50%", fraction: 0.5 });
  assert.equal(lastCall(bridge).capabilityID, "status-bar.update");
  assert.deepEqual(lastCall(bridge).input, { title: "50%", fraction: 0.5 });

  await api.process.exec({ executable: "git", args: ["status"] });
  assert.equal(lastCall(bridge).capabilityID, "process.exec");
  assert.deepEqual(lastCall(bridge).input, { executable: "git", args: ["status"] });
});

test("settings.get/update 走设置通道（不占用能力通道）并补齐 route", async () => {
  const bridge = mockBridge();
  const api = createMacToolAPI(bridge);

  const snapshot = await api.settings.get("com.example.demo.general");
  assert.deepEqual(snapshot, {
    route: "com.example.demo.general",
    revision: 3,
    values: { theme: "dark" },
  });
  assert.deepEqual(bridge.settingsCalls[0], {
    method: "settingsSnapshot",
    route: "com.example.demo.general",
  });

  const result = await api.settings.update(
    "com.example.demo.general",
    { theme: "light" },
    3,
  );
  assert.deepEqual(result, { revision: 4 });
  assert.deepEqual(bridge.settingsCalls[1], {
    method: "settingsUpdate",
    route: "com.example.demo.general",
    values: { theme: "light" },
    expectedRevision: 3,
  });

  // 设置通道不发送任何能力请求。
  assert.equal(bridge.calls.length, 0);

  // 对象参数形式同样可用。
  await api.settings.update({
    route: "com.example.demo.general",
    values: { theme: "light" },
    expectedRevision: 4,
  });
  assert.equal(bridge.settingsCalls.length, 3);
});

test("线缆 CapabilityRequestResult 信封会被解包为输出", async () => {
  const bridge = mockBridge(() => ({
    operationID: "op-1",
    output: { text: "剪贴板内容", changeCount: 7 },
  }));
  const api = createMacToolAPI(bridge);
  assert.deepEqual(await api.clipboard.read(), { text: "剪贴板内容", changeCount: 7 });
});

test("绑定 operation context 时每次调用都透传该上下文", async () => {
  const bridge = mockBridge();
  const context = {
    sessionID: "sess",
    generation: "gen-1",
    operationID: "op-1",
    remainingBudgetMs: 5000,
  };
  const api = createMacToolAPI(bridge, { context });
  await api.clipboard.read();
  assert.deepEqual(lastCall(bridge).context, context);
});

test("缺少必填字段时在调用桥之前抛错", async () => {
  const bridge = mockBridge();
  const api = createMacToolAPI(bridge);
  await assert.rejects(() => api.storage.kv.get(""), /storage\.kv\.get\.key/);
  await assert.rejects(() => api.http.fetch({ url: "https://example.com" }), /http\.fetch\.account/);
  await assert.rejects(() => api.files.write({ account: "a", path: "p" }), /需要 data 或 dataBase64/);
  assert.equal(bridge.calls.length, 0);
});

test("仅实现 call(method, params) 的通用桥也能驱动能力与设置", async () => {
  const seen = [];
  const bridge = {
    async call(method, params) {
      seen.push({ method, params });
      if (method === "extHost.inbound.settingsUpdate") return { revision: 9 };
      if (method === "extHost.inbound.settingsSnapshot") return { revision: 8, values: {} };
      return { via: method };
    },
  };
  const api = createMacToolAPI(bridge);
  await api.clipboard.read();
  assert.equal(seen[0].method, "extHost.inbound.capability");
  assert.equal(seen[0].params.capabilityID, "clipboard.read");
  assert.equal((await api.settings.get("com.example.demo.general")).revision, 8);
  assert.deepEqual(await api.settings.update("com.example.demo.general", {}, 8), { revision: 9 });
});
