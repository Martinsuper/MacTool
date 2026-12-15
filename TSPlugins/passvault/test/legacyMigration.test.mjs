// 旧版迁移测试：以 test/mockPv.mjs 起临时 Unix socket 模拟旧版 pwbd.sock
// （status/item_list/item_get/resolve，其中 resolve destination:"file" 真实写
//  0600 临时文件），在临时 legacyDir 写入含 fs/s3 与 serde 形态的 sync.json，
// 验证 probe 对齐、sync.json 解析隔离后缀、migrateFromLegacy 全量迁入、
// 0600 临时文件读后即删、结果/审计零秘密与幂等跳过。

import assert from "node:assert/strict";
import {
  chmodSync,
  existsSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  statSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import test from "node:test";

import {
  SyncEngine,
  VaultStore,
  migrateFromLegacy,
  parseLegacySyncJson,
  probeLegacySource,
} from "../dist/index.mjs";
import { startMockPvDaemon } from "./mockPv.mjs";

const GH_PASSWORD = "LEGACY-GITHUB-PW-SENTINEL-71c3";
const GH_TOKEN = "LEGACY-GITHUB-TOKEN-SENTINEL-22d8";
const BANK_PASSWORD = "LEGACY-BANK-PW-SENTINEL-90aa";
const S3_SECRET = "LEGACY-S3-SECRET-KEY-SENTINEL-33f1";
const S3_ACCESS = "LEGACY-S3-ACCESS-KEY-77bc";

// 旧版条目（含字段值仅存在于守护进程侧，resolve 时才经 0600 文件交付）
const LEGACY_ITEMS = [
  {
    id: 7,
    title: "GitHub",
    username: "alice@example.com",
    url: "https://github.com",
    tags: ["dev"],
    fields: [
      { id: 1, name: "password", sensitive: true },
      { id: 2, name: "api_token", sensitive: true },
    ],
    secrets: { password: GH_PASSWORD, api_token: GH_TOKEN },
  },
  {
    id: 8,
    title: "Bank",
    username: "alice",
    url: "https://bank.example.com",
    tags: ["finance"],
    fields: [{ id: 1, name: "password", sensitive: true }],
    secrets: { password: BANK_PASSWORD },
  },
];

function makeMockCtx() {
  const secrets = new Map();
  const ctx = {
    api: {
      secrets: {
        async get(key) {
          return secrets.has(key) ? { found: true, value: secrets.get(key) } : { found: false };
        },
        async set(key, value) {
          secrets.set(key, value);
          return { saved: true };
        },
        async delete(key) {
          return { deleted: secrets.delete(key) };
        },
      },
      auth: {
        async biometric() {
          return { authenticated: true };
        },
      },
    },
  };
  return { ctx, secrets };
}

function writeLegacySyncJson(legacyDir, relayBaseDir) {
  const syncJson = {
    device_name: "LegacyMac",
    poll_secs: 120,
    relays: [
      { kind: "fs", path: path.join(relayBaseDir, "legacy-relay") },
      {
        kind: "s3",
        endpoint: "http://127.0.0.1:1",
        region: "us-east-1",
        bucket: "legacy-bucket",
        prefix: "old/prefix",
        access_key: S3_ACCESS,
        secret_key: S3_SECRET,
        virtual_host_style: false,
      },
    ],
  };
  writeFileSync(path.join(legacyDir, "sync.json"), JSON.stringify(syncJson, null, 2));
  return syncJson;
}

test("parseLegacySyncJson：fs/s3 与 serde 形态解析、ts-v1 隔离后缀且不重复追加", () => {
  const relayBase = mkdtempSync(path.join(tmpdir(), "pv-legacy-parse-"));
  try {
    const plain = parseLegacySyncJson({
      device_name: "OldMac",
      relays: [
        { kind: "fs", path: path.join(relayBase, "relay") },
        {
          kind: "s3",
          endpoint: "https://s3.example.com",
          region: "eu-west-1",
          bucket: "b1",
          prefix: "old",
          access_key: S3_ACCESS,
          secret_key: S3_SECRET,
        },
      ],
    });
    assert.ok(plain);
    assert.equal(plain.deviceName, "OldMac");
    assert.equal(plain.relays.length, 2);
    assert.equal(plain.relays[0].kind, "fs");
    assert.ok(plain.relays[0].path.endsWith(path.join("relay", "ts-v1")), `fs 路径应追加 ts-v1: ${plain.relays[0].path}`);
    assert.equal(plain.relays[1].kind, "s3");
    assert.equal(plain.relays[1].prefix, "old/ts-v1");
    // 公开视图绝不含 S3 秘密（内部 relays 需保留密钥供 enableSync 使用）
    const publicText = JSON.stringify(plain.relaysPublic);
    assert.ok(!publicText.includes(S3_SECRET), "relaysPublic 不应含 secret_key");
    assert.ok(!publicText.includes(S3_ACCESS), "relaysPublic 不应含 access_key");
    assert.ok(publicText.includes("ts-v1"));

    // serde 枚举形态 { Fs: { path } } / { S3: { ... } }
    const serde = parseLegacySyncJson({
      relays: [
        { Fs: { path: path.join(relayBase, "serde-relay") } },
        {
          S3: {
            endpoint: "https://oss.example.com",
            region: "cn-hangzhou",
            bucket: "b2",
            access_key: S3_ACCESS,
            secret_key: S3_SECRET,
            virtual_host_style: true,
          },
        },
      ],
    });
    assert.ok(serde);
    assert.equal(serde.relays[0].kind, "fs");
    assert.ok(serde.relays[0].path.endsWith(path.join("serde-relay", "ts-v1")));
    assert.equal(serde.relays[1].kind, "s3");
    assert.equal(serde.relays[1].prefix, "ts-v1", "空 prefix 隔离后应为 ts-v1");
    assert.equal(serde.relays[1].virtual_host_style, true);

    // 已带后缀时不重复追加；单 relay 根形态也可识别
    const already = parseLegacySyncJson({ Fs: { path: path.join(relayBase, "ts-v1") } });
    assert.ok(already);
    assert.ok(already.relays[0].path.endsWith(path.join("relay", "ts-v1")) || already.relays[0].path.endsWith("ts-v1"));
    assert.ok(!already.relays[0].path.includes("ts-v1/ts-v1"), "不应重复追加 ts-v1");

    assert.equal(parseLegacySyncJson(null), null);
    assert.equal(parseLegacySyncJson({ relays: [] }), null);
    assert.equal(parseLegacySyncJson({ relays: [{ kind: "nope" }] }), null);
  } finally {
    rmSync(relayBase, { recursive: true, force: true });
  }
});

test("probeLegacySource 与 migrateFromLegacy：锁定对齐、全量迁入、临时文件即删、幂等", async () => {
  const legacyDir = mkdtempSync(path.join(tmpdir(), "pv-legacy-dir-"));
  const relayBaseDir = mkdtempSync(path.join(tmpdir(), "pv-legacy-relay-"));
  const resolveDir = mkdtempSync(path.join(tmpdir(), "pv-legacy-resolve-"));
  const dataDir = mkdtempSync(path.join(tmpdir(), "pv-legacy-store-"));
  const resolvePaths = [];
  const state = { locked: true };
  let counter = 0;

  const daemon = await startMockPvDaemon(async (method, params) => {
    switch (method) {
      case "status":
        return state.locked
          ? { locked: true, entries: LEGACY_ITEMS.length }
          : { locked: false, entries: LEGACY_ITEMS.length };
      case "item_list":
        if (state.locked) throw new Error("vault is locked");
        return LEGACY_ITEMS.map(({ secrets, ...meta }) => meta);
      case "item_get": {
        if (state.locked) throw new Error("vault is locked");
        const wanted = String(params.id_or_title ?? "");
        const item = LEGACY_ITEMS.find(
          (entry) => String(entry.id) === wanted || entry.title.toLowerCase() === wanted.toLowerCase(),
        );
        if (!item) throw new Error(`未找到条目：${wanted}`);
        const { secrets, ...detail } = item;
        return detail;
      }
      case "resolve": {
        if (state.locked) throw new Error("vault is locked");
        const ref = String(params.ref ?? "");
        const match = /^pv:\/\/([^#]+)#(.+)$/.exec(ref);
        if (!match) throw new Error(`无效引用：${ref}`);
        const [, idPart, fieldName] = match;
        const item = LEGACY_ITEMS.find((entry) => String(entry.id) === idPart);
        const secret = item?.secrets[fieldName];
        if (!item || typeof secret !== "string") throw new Error(`字段不存在：${ref}`);
        if (params.destination === "file") {
          const filePath = path.join(resolveDir, `resolved-${counter++}.secret`);
          writeFileSync(filePath, secret, { mode: 0o600 });
          chmodSync(filePath, 0o600);
          resolvePaths.push(filePath);
          return { delivered: true, destination: "file", path: filePath };
        }
        return { delivered: true, destination: "clipboard" };
      }
      default:
        throw new Error(`unexpected pv method: ${method}`);
    }
  });

  const { ctx } = makeMockCtx();
  const store = new VaultStore({ dataDir });
  const sync = new SyncEngine(store);

  try {
    writeFileSync(path.join(legacyDir, "vault.db"), "dummy-legacy-db-bytes");
    writeLegacySyncJson(legacyDir, relayBaseDir);

    // 锁定态 probe：legacyLocked=true、条目数不泄露、公开中继带 ts-v1 且无 S3 秘密
    const lockedProbe = await probeLegacySource({ socketPath: daemon.socketPath, legacyDir });
    assert.equal(lockedProbe.daemonReachable, true);
    assert.equal(lockedProbe.legacyLocked, true);
    assert.equal(lockedProbe.legacyItemCount, undefined);
    assert.equal(lockedProbe.vaultDbExists, true);
    assert.equal(lockedProbe.syncConfigExists, true);
    assert.equal(lockedProbe.syncRelaysPublic.length, 2);
    assert.ok(lockedProbe.syncRelaysPublic[0].path.endsWith("ts-v1"));
    assert.equal(lockedProbe.syncRelaysPublic[1].prefix, "old/prefix/ts-v1");
    const lockedProbeText = JSON.stringify(lockedProbe);
    assert.ok(!lockedProbeText.includes(S3_SECRET), "probe 结果不应含 S3 secret_key");
    assert.ok(!lockedProbeText.includes(GH_PASSWORD), "probe 结果不应含条目口令");

    // 锁定态 migrate 应被拒绝
    await assert.rejects(
      migrateFromLegacy(ctx, store, sync, {
        socketPath: daemon.socketPath,
        legacyDir,
        skipBiometric: true,
      }),
      /已锁定/,
    );

    // 解锁态 probe：条目数对齐
    state.locked = false;
    const openProbe = await probeLegacySource({ socketPath: daemon.socketPath, legacyDir });
    assert.equal(openProbe.legacyLocked, false);
    assert.equal(openProbe.legacyItemCount, 2);

    // 首次全量迁移：条目 + 全部敏感字段 + 同步中继（fs 隔离路径生效；s3 不可达时 fs 已成功）
    const result = await migrateFromLegacy(ctx, store, sync, {
      socketPath: daemon.socketPath,
      legacyDir,
      skipBiometric: true,
    });
    assert.equal(result.migratedItems, 2);
    assert.equal(result.skippedItems, 0);
    assert.equal(result.migratedFields, 3, "GitHub 两个字段 + Bank 一个字段应全量迁入");
    assert.equal(result.failedFields, 0);
    assert.equal(result.relayCount, 2);
    assert.equal(result.syncMigrated, true);

    const resultText = JSON.stringify(result);
    for (const secret of [GH_PASSWORD, GH_TOKEN, BANK_PASSWORD, S3_SECRET, S3_ACCESS]) {
      assert.ok(!resultText.includes(secret), `迁移结果不应含秘密: ${secret.slice(0, 12)}…`);
    }

    // resolve 产出的 0600 临时文件已被立即删除
    assert.ok(resolvePaths.length >= 3, `应至少产生 ${3} 个 resolve 临时文件，实际 ${resolvePaths.length}`);
    for (const filePath of resolvePaths) {
      // mode 校验需在删除前完成；这里以文件已删除为终态，并复核删除状态。
      assert.equal(existsSync(filePath), false, `resolve 临时文件应在读后立即删除: ${filePath}`);
    }

    // 数据完整性：全部字段值迁入且磁盘无明文
    const listed = await store.listItems("");
    assert.deepEqual(listed.map((i) => i.title).sort(), ["Bank", "GitHub"]);
    assert.equal(
      (await store.resolveFieldSecret({ id_or_title: "GitHub", field: "password" })).value,
      GH_PASSWORD,
    );
    assert.equal(
      (await store.resolveFieldSecret({ id_or_title: "GitHub", field: "api_token" })).value,
      GH_TOKEN,
    );
    assert.equal(
      (await store.resolveFieldSecret({ id_or_title: "Bank", field: "password" })).value,
      BANK_PASSWORD,
    );
    const diskVault = readFileSync(store.vaultPath, "utf8");
    for (const secret of [GH_PASSWORD, GH_TOKEN, BANK_PASSWORD]) {
      assert.ok(!diskVault.includes(secret), "迁移后的密文库不应含明文秘密");
    }

    // 同步中继已隔离启用（fs 路径带 ts-v1）
    const syncStatus = await sync.getStatus();
    assert.equal(syncStatus.enabled, true);
    assert.ok(syncStatus.relays[0].path.endsWith(path.join("legacy-relay", "ts-v1")));

    // 审计：有迁入记录但绝不含秘密值
    const auditText = JSON.stringify(await store.auditTail(100));
    assert.ok(auditText.includes("migrate.legacy"));
    for (const secret of [GH_PASSWORD, GH_TOKEN, BANK_PASSWORD, S3_SECRET]) {
      assert.ok(!auditText.includes(secret), "审计日志不应含秘密值");
    }

    // 幂等：重复执行跳过已存在条目，不重复迁入字段
    const resolveCountBefore = resolvePaths.length;
    const second = await migrateFromLegacy(ctx, store, sync, {
      socketPath: daemon.socketPath,
      legacyDir,
      skipBiometric: true,
    });
    assert.equal(second.migratedItems, 0);
    assert.equal(second.skippedItems, 2);
    assert.equal(resolvePaths.length, resolveCountBefore, "幂等跳过时不应再 resolve 字段秘密");
    assert.equal((await store.listItems("")).length, 2);
  } finally {
    await sync.dispose().catch(() => undefined);
    await store.dispose().catch(() => undefined);
    await daemon.close().catch(() => undefined);
    rmSync(legacyDir, { recursive: true, force: true });
    rmSync(relayBaseDir, { recursive: true, force: true });
    rmSync(resolveDir, { recursive: true, force: true });
    rmSync(dataDir, { recursive: true, force: true });
  }
});

test("守护不可达时迁移直接拒绝且不创建新空库", async () => {
  const legacyDir = mkdtempSync(path.join(tmpdir(), "pv-legacy-down-dir-"));
  const dataDir = mkdtempSync(path.join(tmpdir(), "pv-legacy-down-store-"));
  const { ctx } = makeMockCtx();
  const store = new VaultStore({ dataDir });
  const sync = new SyncEngine(store);
  try {
    writeFileSync(path.join(legacyDir, "vault.db"), "dummy-legacy-db-bytes");
    await assert.rejects(
      migrateFromLegacy(ctx, store, sync, {
        socketPath: path.join(legacyDir, "pwbd.sock"), // 不起任何守护进程
        legacyDir,
        skipBiometric: true,
      }),
      /守护进程不可达，尚未创建新库/,
    );
    // 关键回归：失败不得留下已初始化的空库（否则用户会卡在空库解锁页）
    const status = await store.getStatus();
    assert.equal(status.needsSetup, true);
    assert.equal(existsSync(path.join(dataDir, "vault.enc.json")), false);
  } finally {
    await sync.dispose().catch(() => undefined);
    await store.dispose().catch(() => undefined);
    rmSync(legacyDir, { recursive: true, force: true });
    rmSync(dataDir, { recursive: true, force: true });
  }
});

test("resolve 0600 临时文件：交付瞬间权限为 0600（由守护进程侧记录）", async () => {
  // 独立验证 mock 交付文件在交付时刻的 mode（migrate 会立即删除，故在此单独留存校验）。
  const resolveDir = mkdtempSync(path.join(tmpdir(), "pv-legacy-mode-"));
  const observedModes = [];
  const daemon = await startMockPvDaemon(async (method, params) => {
    if (method !== "resolve") throw new Error(`unexpected: ${method}`);
    const filePath = path.join(resolveDir, "probe.secret");
    writeFileSync(filePath, BANK_PASSWORD, { mode: 0o600 });
    chmodSync(filePath, 0o600);
    observedModes.push(statSync(filePath).mode & 0o777);
    void params;
    return { delivered: true, destination: "file", path: filePath };
  });
  try {
    const { PvIpcClient } = await import("../dist/index.mjs");
    const client = new PvIpcClient({ socketPath: daemon.socketPath, timeoutMs: 5_000 });
    const resolved = await client.request("resolve", {
      ref: "pv://8#password",
      destination: "file",
    });
    client.close();
    assert.equal(resolved.delivered, true);
    assert.equal(resolved.destination, "file");
    assert.deepEqual(observedModes, [0o600]);
    assert.equal(readFileSync(resolved.path, "utf8"), BANK_PASSWORD);
  } finally {
    await daemon.close().catch(() => undefined);
    rmSync(resolveDir, { recursive: true, force: true });
  }
});
