import assert from "node:assert/strict";
import { mkdtempSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import test from "node:test";

import {
  PvIpcClient,
  PvIpcRemoteError,
  PvIpcTimeoutError,
  PvIpcUnavailableError,
  commandSuffix,
  ipcMethodName,
  resolveSocketCandidates,
  toIpcMethod,
} from "../dist/index.mjs";
import { startMockPvDaemon } from "./mockPv.mjs";

test("方法名归一化：连字符后缀 / 下划线方法 / 完整命令 ID 都还原为 pv-ipc 方法名", () => {
  assert.equal(ipcMethodName("item-list"), "item_list");
  assert.equal(ipcMethodName("sync-device-remove"), "sync_device_remove");
  assert.equal(commandSuffix("com.mactool.ts.passvault.item-set-field"), "item-set-field");
  assert.equal(commandSuffix("com.mactool.feature.passvault.open"), "open");
  assert.equal(commandSuffix("audit-tail"), "audit-tail");
  assert.equal(toIpcMethod("com.mactool.ts.passvault.item-list"), "item_list");
  assert.equal(toIpcMethod("pending_list"), "pending_list");
});

test("socket 候选优先级：环境变量 > 插件目录（≤100 字节）> 旧版目录", () => {
  const explicit = "/tmp/custom-pwbd.sock";
  const withEnv = resolveSocketCandidates({
    env: { MACTOOL_PASSVAULT_SOCKET: explicit },
    homeDir: "/tmp/h",
  });
  assert.equal(withEnv[0], explicit);

  const shortHome = resolveSocketCandidates({ env: {}, homeDir: "/tmp/h" });
  assert.equal(shortHome.length, 2);
  assert.match(shortHome[0], /MacTool-Data\/plugins\/com\.mactool\.feature\.passvault\/pwbd\.sock$/);
  assert.ok(Buffer.byteLength(shortHome[0], "utf8") <= 100);
  assert.match(shortHome[1], /Application Support\/passvault\/pwbd\.sock$/);

  // 长家目录下首选路径超 100 字节时回退到旧版短路径（与 Swift PassVaultPaths 同口径）。
  const longHome = `/Users/${"a".repeat(40)}-very-long-home-directory-name`;
  const longCandidates = resolveSocketCandidates({ env: {}, homeDir: longHome });
  assert.equal(longCandidates.length, 1);
  assert.match(longCandidates[0], /Application Support\/passvault\/pwbd\.sock$/);
});

test("PvIpcClient：连字符路由、顺序 ID、多行响应分发", async () => {
  const daemon = await startMockPvDaemon((method, params) => ({ method, echo: params }));
  const client = new PvIpcClient({ socketPath: daemon.socketPath, timeoutMs: 5_000 });
  try {
    const first = await client.request("item-list", { query: "" });
    assert.deepEqual(first, { method: "item_list", echo: { query: "" } });
    const second = await client.request("com.mactool.ts.passvault.sync-now", {});
    assert.deepEqual(second, { method: "sync_now", echo: {} });
    const third = await client.callCommand("audit-tail", { limit: 3 });
    assert.deepEqual(third, { method: "audit_tail", echo: { limit: 3 } });

    assert.deepEqual(
      daemon.requests.map((r) => [r.id, r.method]),
      [
        [1, "item_list"],
        [2, "sync_now"],
        [3, "audit_tail"],
      ],
    );
  } finally {
    client.close();
    await daemon.close();
  }
});

test("PvIpcClient：远端错误原文透传为 PvIpcRemoteError", async () => {
  const daemon = await startMockPvDaemon(() => {
    throw new Error("vault is locked");
  });
  const client = new PvIpcClient({ socketPath: daemon.socketPath, timeoutMs: 5_000 });
  try {
    await assert.rejects(client.request("status", {}), (err) => {
      assert.ok(err instanceof PvIpcRemoteError);
      assert.equal(err.message, "vault is locked");
      assert.equal(err.remoteError, "vault is locked");
      assert.equal(err.method, "status");
      return true;
    });
  } finally {
    client.close();
    await daemon.close();
  }
});

test("PvIpcClient：socket 缺失时降级为带引导文案的 PvIpcUnavailableError", async () => {
  const dir = mkdtempSync(path.join(tmpdir(), "pv-missing-"));
  const missing = path.join(dir, "nope.sock");
  const client = new PvIpcClient({ socketCandidates: [missing], timeoutMs: 2_000 });
  await assert.rejects(client.request("status", {}), (err) => {
    assert.ok(err instanceof PvIpcUnavailableError, `期望 PvIpcUnavailableError，实际 ${err}`);
    assert.match(err.message, /pwbd\.sock/);
    assert.match(err.message, /MACTOOL_PASSVAULT_SOCKET/);
    assert.match(err.message, /解锁保险库/);
    assert.deepEqual(err.candidates, [missing]);
    return true;
  });
  client.close();
});

test("PvIpcClient：无响应在超时后以 PvIpcTimeoutError 拒绝", async () => {
  const daemon = await startMockPvDaemon(() => "__hang__");
  const client = new PvIpcClient({ socketPath: daemon.socketPath });
  try {
    await assert.rejects(client.request("status", {}, { timeoutMs: 150 }), (err) => {
      assert.ok(err instanceof PvIpcTimeoutError);
      assert.equal(err.method, "status");
      assert.equal(err.timeoutMs, 150);
      return true;
    });
  } finally {
    client.close();
    await daemon.close();
  }
});
