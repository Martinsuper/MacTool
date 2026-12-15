// 端到端测试：拉起真实 Runtime/ExtensionHost/dist/host.mjs，
// 验证 extHost.plugin.load / activate / command.execute 完整闭环
// （open、review 挂起 + submit-review 批准写回、status、deactivate）。
// 前置：SDK 与 Extension Host 已构建、本插件已 npm run build。

import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";

const TEST_DIR = path.dirname(fileURLToPath(import.meta.url));
const PLUGIN_ROOT = path.resolve(TEST_DIR, "..");
const REPO_ROOT = path.resolve(PLUGIN_ROOT, "../..");
const HOST_BIN = path.join(REPO_ROOT, "Runtime", "ExtensionHost", "dist", "host.mjs");
const PLUGIN_ID = "com.mactool.ts.markreview";

function encodeFrame(payload) {
  const byteLength = Buffer.byteLength(payload, "utf8");
  return Buffer.concat([
    Buffer.from(`Content-Length: ${byteLength}\r\n\r\n`, "ascii"),
    Buffer.from(payload, "utf8"),
  ]);
}

/** 与宿主同一线缆协议的最小客户端（Content-Length JSON-RPC 2.0）。 */
class HostClient {
  constructor() {
    this.proc = spawn(process.execPath, [HOST_BIN], { stdio: ["pipe", "pipe", "pipe"] });
    this.buffer = Buffer.alloc(0);
    this.pending = new Map();
    this.nextId = 1;
    this.inbound = [];
    this.stderrText = "";
    this.exited = null;
    this.inboundHandlers = {
      "extHost.inbound.capability": (params) => {
        const { capabilityID, input } = params.request;
        let output;
        if (capabilityID === "ui.webview.open") output = { windowID: "e2e-win-1" };
        else if (capabilityID === "ui.webview.post-message") output = { delivered: true };
        else if (capabilityID === "ui.webview.close") output = { closed: true };
        else if (capabilityID === "ui.hud") output = { shown: true };
        else output = { capabilityEcho: input, capabilityID };
        return { operationID: "cap-e2e-1", output };
      },
      "extHost.inbound.settingsSnapshot": () => ({ revision: 1, values: {} }),
      "extHost.inbound.settingsUpdate": () => ({ revision: 2 }),
      "extHost.inbound.uiUpdate": () => ({ ok: true }),
    };
    this.proc.stdout.on("data", (chunk) => this.onData(chunk));
    this.proc.stderr.on("data", (chunk) => {
      this.stderrText += chunk.toString("utf8");
    });
    this.proc.on("exit", (code, signal) => {
      this.exited = { code, signal };
      for (const [id, entry] of this.pending) {
        clearTimeout(entry.timer);
        entry.reject(new Error(`host exited (code=${code}) while request ${id} pending; stderr=${this.stderrText}`));
        this.pending.delete(id);
      }
    });
  }

  onData(chunk) {
    this.buffer = Buffer.concat([this.buffer, chunk]);
    for (;;) {
      const headerEnd = this.buffer.indexOf("\r\n\r\n", 0, "ascii");
      if (headerEnd === -1) return;
      const header = this.buffer.subarray(0, headerEnd).toString("ascii");
      const match = /Content-Length:\s*(\d+)/i.exec(header);
      if (!match) throw new Error(`bad frame header from host: ${header}`);
      const length = Number(match[1]);
      const bodyStart = headerEnd + 4;
      if (this.buffer.length < bodyStart + length) return;
      const payload = this.buffer.subarray(bodyStart, bodyStart + length).toString("utf8");
      this.buffer = this.buffer.subarray(bodyStart + length);
      this.onMessage(JSON.parse(payload));
    }
  }

  onMessage(message) {
    if (typeof message.method === "string" && message.id !== undefined && message.id !== null) {
      this.inbound.push({ method: message.method, params: message.params });
      const handler = this.inboundHandlers[message.method];
      Promise.resolve()
        .then(() => (handler ? handler(message.params) : null))
        .then(
          (result) => this.writeRaw({ jsonrpc: "2.0", id: message.id, result }),
          (err) =>
            this.writeRaw({
              jsonrpc: "2.0",
              id: message.id,
              error: { code: 1100, message: String(err?.message ?? err), data: { kind: "businessFailure", outcome: "none", retry: "never" } },
            }),
        );
      return;
    }
    const entry = this.pending.get(message.id);
    if (!entry) return;
    this.pending.delete(message.id);
    clearTimeout(entry.timer);
    if (message.error) {
      const err = new Error(message.error.message ?? "rpc error");
      err.rpcError = message.error;
      entry.reject(err);
    } else {
      entry.resolve(message.result);
    }
  }

  writeRaw(message) {
    this.proc.stdin.write(encodeFrame(JSON.stringify(message)));
  }

  request(method, params, timeoutMs = 10000) {
    const id = `e2e-req-${this.nextId++}`;
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        this.pending.delete(id);
        reject(new Error(`timeout waiting for ${method}; stderr=${this.stderrText}`));
      }, timeoutMs);
      this.pending.set(id, { resolve, reject, timer });
      this.writeRaw({ jsonrpc: "2.0", id, method, params });
    });
  }

  async waitExit(timeoutMs = 8000) {
    const start = Date.now();
    while (this.exited === null && Date.now() - start < timeoutMs) {
      await new Promise((resolve) => setTimeout(resolve, 25));
    }
    if (this.exited === null) throw new Error(`host did not exit; stderr=${this.stderrText}`);
    return this.exited;
  }

  endStdin() {
    this.proc.stdin.end();
  }

  kill(signal = "SIGKILL") {
    try {
      this.proc.kill(signal);
    } catch {
      /* already dead */
    }
  }
}

function operationContext(operationID) {
  return { sessionID: "session-e2e-1", generation: "gen-1", operationID, remainingBudgetMs: 60000 };
}

async function waitFor(check) {
  const deadline = Date.now() + 5000;
  while (Date.now() < deadline) {
    if (await check()) return;
    await new Promise((resolve) => setTimeout(resolve, 10));
  }
  throw new Error("条件未在期限内成立");
}

test("真实 Extension Host：load/activate/command.execute 完整闭环", async () => {
  assert.ok(existsSync(HOST_BIN), `Extension Host 未构建：${HOST_BIN}（先在 Runtime/ExtensionHost 执行 npm run build）`);
  assert.ok(existsSync(path.join(PLUGIN_ROOT, "dist", "index.mjs")), "插件未构建（先 npm run build）");

  const dir = mkdtempSync(path.join(tmpdir(), "markreview-e2e-"));
  const file = path.join(dir, "e2e.md");
  writeFileSync(file, "# E2E 原始\n", "utf8");
  const dataDir = mkdtempSync(path.join(tmpdir(), "markreview-e2e-data-"));

  const client = new HostClient();
  const execute = (commandID, input, operationID) =>
    client.request("extHost.command.execute", {
      pluginID: PLUGIN_ID,
      context: operationContext(operationID),
      commandID,
      input,
    });

  try {
    const init = await client.request("extHost.initialize", {
      hostSessionID: "session-e2e-1",
      protocolVersion: 1,
    });
    assert.equal(init.runtime, "node");
    assert.equal(init.protocolVersion, 1);

    const loaded = await client.request("extHost.plugin.load", {
      pluginID: PLUGIN_ID,
      pluginVersion: "1.0.0",
      entryPath: path.join(PLUGIN_ROOT, "dist", "index.mjs"),
      packageDir: PLUGIN_ROOT,
      dataDir,
      pluginToken: "token-e2e",
      grantedCapabilities: [
        "ui.webview.open", "ui.webview.post-message", "ui.webview.close",
        "ui.dialog.open-file", "ui.dialog.save-file", "ui.hud",
        "storage.kv.get", "storage.kv.set",
      ],
      webviewRoot: path.join(PLUGIN_ROOT, "dist", "web"),
    });
    assert.equal(loaded.loaded, true);
    for (const suffix of ["open", "review", "inbox", "status", "get-document", "submit-review"]) {
      assert.ok(loaded.commandIDs.includes(`${PLUGIN_ID}.${suffix}`), `load 应含命令 ${suffix}`);
    }
    assert.deepEqual([...loaded.mcpTools].sort(), ["open_markdown_file", "review_markdown"]);

    const activated = await client.request("extHost.plugin.activate", {
      pluginID: PLUGIN_ID,
      generation: "gen-1",
      pluginToken: "token-e2e",
      grantedCapabilities: ["ui.webview.open", "ui.webview.post-message", "ui.webview.close", "ui.hud"],
    });
    assert.equal(activated.generation, "gen-1");
    assert.ok(activated.commandIDs.includes(`${PLUGIN_ID}.open`));

    // open 命令闭环
    const opened = await execute(`${PLUGIN_ID}.open`, { content: "# E2E 打开\n", title: "端到端" }, "op-open");
    assert.equal(opened.operationID, "op-open");
    assert.deepEqual(opened.output, { windowID: "e2e-win-1", label: "review-1", opened: true });

    const openCapability = client.inbound.find(
      (c) => c.method === "extHost.inbound.capability" && c.params.request.capabilityID === "ui.webview.open",
    );
    assert.ok(openCapability, "open 应经能力通道打开 WebView");
    assert.equal(openCapability.params.pluginToken, "token-e2e");

    // review 挂起 + submit-review 批准写回（异步并行执行）
    const reviewPromise = execute(`${PLUGIN_ID}.review`, { file_path: file }, "op-review");
    await waitFor(async () => {
      const status = await execute(`${PLUGIN_ID}.status`, {}, "op-status-poll");
      return status.output.pending === 1;
    });

    const docResult = await execute(`${PLUGIN_ID}.get-document`, { label: "review-2" }, "op-doc");
    const requestId = docResult.output.request_id ?? docResult.output.requestId;
    assert.ok(requestId, `应取得 request_id，实际：${JSON.stringify(docResult.output)}`);
    assert.equal(docResult.output.content, "# E2E 原始\n");

    const submitted = await execute(
      `${PLUGIN_ID}.submit-review`,
      { request_id: requestId, status: "approved", content: "# E2E 已批准\n", comment: null, file_path: file },
      "op-submit",
    );
    assert.equal(submitted.output.resolved, true);

    const reviewResult = await reviewPromise;
    assert.equal(reviewResult.operationID, "op-review");
    assert.deepEqual(reviewResult.output, {
      status: "approved",
      content: "# E2E 已批准\n",
      comment: null,
      file_path: file,
    });
    assert.equal(readFileSync(file, "utf8"), "# E2E 已批准\n");

    const deactivated = await client.request("extHost.plugin.deactivate", {
      pluginID: PLUGIN_ID,
      generation: "gen-1",
      reason: "disabled",
    });
    assert.deepEqual(deactivated, { generation: "gen-1", released: true, residuals: [] });
  } finally {
    client.kill();
    rmSync(dir, { recursive: true, force: true });
    rmSync(dataDir, { recursive: true, force: true });
  }
});
