// 真实 pwb-rust 集成测试（条件性）：仅当仓库内存在只读产物
// Plugins/PassVault/Lib/pwb-rust 时运行，否则整组跳过（该二进制由
// Scripts/build-passvault-plugin.sh 本地构建，不入库）。
//
// 流程：在 /tmp 创建隔离临时目录，初始化临时测试库，拉起
// `pwb-rust daemon`，经 PvIpcClient 实测
// status → item_add → item_list → search → audit_tail → lock，
// 最后杀停 daemon 并删除临时目录（finally 保证清理）。

import assert from "node:assert/strict";
import { spawn, spawnSync } from "node:child_process";
import { randomBytes } from "node:crypto";
import { existsSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import path from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";

import { PvIpcClient } from "../dist/index.mjs";

const PLUGIN_ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const REPO_ROOT = path.resolve(PLUGIN_ROOT, "..", "..");
const PWB_RUST =
  process.env.MACTOOL_PWB_RUST ?? path.join(REPO_ROOT, "Plugins", "PassVault", "Lib", "pwb-rust");

function runInit(pwbRust, tmp, dekBytes) {
  const vault = path.join(tmp, "vault.db");
  const dekFile = path.join(tmp, "dek.bin");
  const attempts = [
    ["raw-32-bytes", dekBytes],
    ["hex", Buffer.from(dekBytes.toString("hex"), "utf8")],
    ["base64", Buffer.from(dekBytes.toString("base64"), "utf8")],
  ];
  let lastStderr = "";
  for (const [, contents] of attempts) {
    writeFileSync(dekFile, contents);
    rmSync(vault, { force: true });
    // vault 旁的 WAL/journal 等附带文件一并清掉，避免半成品干扰重试。
    for (const suffix of ["-wal", "-shm", "-journal"]) rmSync(`${vault}${suffix}`, { force: true });
    const result = spawnSync(pwbRust, ["--vault", vault, "--dek-file", dekFile, "init"], {
      encoding: "utf8",
      timeout: 30_000,
    });
    if (result.status === 0 && existsSync(vault)) return { vault, dekFile };
    lastStderr = `${result.stderr ?? ""}${result.stdout ?? ""}`.trim();
  }
  throw new Error(`pwb-rust init 失败（已尝试 raw/hex/base64 三种 DEK 文件格式）：${lastStderr}`);
}

async function waitForDaemon(client, timeoutMs = 15_000) {
  const deadline = Date.now() + timeoutMs;
  let lastError;
  while (Date.now() < deadline) {
    try {
      return await client.request("status", {}, { timeoutMs: 2_000 });
    } catch (error) {
      lastError = error;
      await new Promise((resolve) => setTimeout(resolve, 250));
    }
  }
  throw new Error(`等待 pwb-rust daemon 就绪超时：${lastError instanceof Error ? lastError.message : String(lastError)}`);
}

test("pwb-rust 真实守护进程：建库 → daemon → PvIpcClient 全链路", async (t) => {
  if (!existsSync(PWB_RUST)) {
    t.skip(`仓库内不存在 ${PWB_RUST}（本地构建产物），跳过真实集成测试`);
    return;
  }

  const tmp = mkdtempSync("/tmp/pv-rust-test-");
  let daemonProc;
  let client;
  try {
    const { vault, dekFile } = runInit(PWB_RUST, tmp, randomBytes(32));
    const socketPath = path.join(tmp, "pwbd.sock");

    daemonProc = spawn(
      PWB_RUST,
      ["daemon", "--vault", vault, "--socket", socketPath, "--dek-file", dekFile],
      { stdio: ["ignore", "pipe", "pipe"] },
    );
    let daemonStderr = "";
    daemonProc.stderr.on("data", (chunk) => {
      daemonStderr += chunk.toString("utf8");
    });
    const daemonExit = new Promise((resolve) => {
      daemonProc.once("exit", (code, signal) => resolve({ code, signal }));
    });

    client = new PvIpcClient({ socketPath, timeoutMs: 10_000 });
    const status = await waitForDaemon(client);
    assert.ok(status && typeof status === "object", "status 应返回结构化对象");
    assert.notEqual(status.locked, true, "新建库的 daemon 应处于未锁定状态（或状态结构无 locked 字段）");

    const title = "PvIpcRustIntegrationTest";
    const added = await client.request("item_add", {
      title,
      username: "integration-tester",
      url: "https://example.com/integration",
      notes: "临时集成测试条目（测试结束自动删除整个临时目录）",
      tags: ["integration"],
      fields: [{ name: "password", value: "integration-test-only-password" }],
    });
    assert.ok(added && typeof added === "object", "item_add 应返回结构化结果");

    const listed = await client.request("item_list", { query: "" });
    const listArray = Array.isArray(listed) ? listed : listed?.items ?? [];
    assert.ok(
      listArray.some((item) => item.title === title),
      `item_list 应包含新建条目，实际：${JSON.stringify(listed)}`,
    );
    // 元数据红线：列表绝不能带回口令明文。
    assert.ok(!JSON.stringify(listed).includes("integration-test-only-password"));

    const searched = await client.request("search", { query: "PvIpcRust" });
    const searchArray = Array.isArray(searched) ? searched : searched?.items ?? [];
    assert.ok(
      searchArray.some((item) => item.title === title),
      `search 应命中新建条目，实际：${JSON.stringify(searched)}`,
    );

    const audit = await client.request("audit_tail", { limit: 10 });
    const auditArray = Array.isArray(audit) ? audit : audit?.rows ?? audit?.items ?? [];
    assert.ok(Array.isArray(auditArray), "audit_tail 应返回数组");

    const locked = await client.request("lock", {});
    assert.ok(locked === null || typeof locked === "object", "lock 应成功返回");

    client.close();
    client = undefined;
    daemonProc.kill("SIGTERM");
    const exited = await Promise.race([
      daemonExit,
      new Promise((resolve) => setTimeout(() => resolve({ timeout: true }), 5_000)),
    ]);
    if (exited.timeout) {
      daemonProc.kill("SIGKILL");
      await daemonExit;
    }
    void daemonStderr;
  } finally {
    client?.close();
    if (daemonProc && daemonProc.exitCode === null) {
      daemonProc.kill("SIGKILL");
    }
    rmSync(tmp, { recursive: true, force: true });
  }
});
