// SyncEngine 同步测试：
//  1) 双设备 fs 中继端到端（配对码入网、离线双向合并、tombstone 传播、
//     同名冲突副本自动重命名、撤销设备阻断同步）；
//  2) S3 SigV4 实测（node:http 内存 S3 服务端校验签名头、ListObjectsV2 分页、
//     path/virtual-host 构造）与 fs+S3 双写降级/恢复对账回填。

import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { mkdtempSync, readFileSync, rmSync, existsSync } from "node:fs";
import http from "node:http";
import { tmpdir } from "node:os";
import path from "node:path";
import test from "node:test";

import {
  S3RelayClient,
  SyncEngine,
  VaultStore,
  buildSignedS3Request,
  classifySyncError,
  decodePairingCode,
} from "../dist/index.mjs";

const delay = (ms) => new Promise((r) => setTimeout(r, ms));

function makeMockCtx() {
  const secrets = new Map();
  const state = { biometricOk: true };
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
          return state.biometricOk
            ? { authenticated: true }
            : { authenticated: false, error: "模拟生物识别失败" };
        },
      },
    },
  };
  return { ctx, secrets, state };
}

function makeDevice(label) {
  const dataDir = mkdtempSync(path.join(tmpdir(), `pv-sync-${label}-`));
  const { ctx } = makeMockCtx();
  const store = new VaultStore({ dataDir });
  const sync = new SyncEngine(store);
  return { label, dataDir, ctx, store, sync };
}

async function disposeDevice(device) {
  await device.sync.dispose().catch(() => undefined);
  await device.store.dispose().catch(() => undefined);
  rmSync(device.dataDir, { recursive: true, force: true });
}

// ---------------------------------------------------------------------------
// 内存 S3 兼容服务端（path-style）：逐请求校验 SigV4 头并记录，支持分页列表。
// ---------------------------------------------------------------------------

function xmlEscape(text) {
  return text.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;");
}

function startMemoryS3() {
  const objects = new Map();
  const requests = [];
  const violations = [];
  const PAGE_SIZE = 2;

  const server = http.createServer((req, res) => {
    const chunks = [];
    req.on("data", (chunk) => chunks.push(chunk));
    req.on("end", () => {
      const body = Buffer.concat(chunks);
      const url = new URL(req.url, "http://127.0.0.1");
      const auth = req.headers.authorization ?? "";
      const headers = {
        authorization: auth,
        date: req.headers["x-amz-date"] ?? "",
        contentSha256: req.headers["x-amz-content-sha256"] ?? "",
        host: req.headers.host ?? "",
      };
      requests.push({ method: req.method, pathname: url.pathname, search: url.search, headers });

      const authMatch =
        /^AWS4-HMAC-SHA256 Credential=([^/]+)\/(\d{8})\/([^/]+)\/s3\/aws4_request, SignedHeaders=host;x-amz-content-sha256;x-amz-date, Signature=([0-9a-f]{64})$/.exec(
          auth,
        );
      const bodyHash = createHash("sha256").update(body).digest("hex");
      if (!authMatch) violations.push(`${req.method} ${url.pathname} Authorization 格式不符: ${auth}`);
      if (!/^\d{8}T\d{6}Z$/.test(headers.date)) violations.push(`${req.method} x-amz-date 缺失/格式错: ${headers.date}`);
      if (headers.contentSha256 !== bodyHash) violations.push(`${req.method} x-amz-content-sha256 与 body 不匹配`);
      if (!headers.host) violations.push(`${req.method} Host 头缺失`);
      if (violations.length > 0 && (req.method === "PUT" || req.method === "GET" || req.method === "DELETE")) {
        // 仅记录违规不中断业务，以便测试尾统一断言（避免级联式误报掩盖首因）。
      }

      const segments = url.pathname.split("/").filter((s) => s.length > 0).map((s) => decodeURIComponent(s));
      const bucket = segments[0] ?? "";
      const key = segments.slice(1).join("/");

      if (req.method === "GET" && url.searchParams.get("list-type") === "2") {
        const prefix = url.searchParams.get("prefix") ?? "";
        const offset = Number.parseInt(url.searchParams.get("continuation-token") ?? "0", 10) || 0;
        const allKeys = [...objects.keys()].filter((k) => k.startsWith(prefix)).sort();
        const page = allKeys.slice(offset, offset + PAGE_SIZE);
        const truncated = offset + PAGE_SIZE < allKeys.length;
        const contents = page
          .map((k) => `<Contents><Key>${xmlEscape(k)}</Key><Size>${Buffer.byteLength(objects.get(k))}</Size></Contents>`)
          .join("");
        const nextToken = truncated ? `<NextContinuationToken>${offset + PAGE_SIZE}</NextContinuationToken>` : "";
        res.writeHead(200, { "Content-Type": "application/xml" });
        res.end(
          `<?xml version="1.0" encoding="UTF-8"?><ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">` +
            `<Name>${xmlEscape(bucket)}</Name><Prefix>${xmlEscape(prefix)}</Prefix>` +
            `<KeyCount>${page.length}</KeyCount><MaxKeys>${PAGE_SIZE}</MaxKeys>` +
            `<IsTruncated>${truncated}</IsTruncated>${nextToken}${contents}</ListBucketResult>`,
        );
        return;
      }

      if (req.method === "PUT" && key) {
        objects.set(key, body.toString("utf8"));
        res.writeHead(200);
        res.end();
        return;
      }
      if (req.method === "DELETE" && key) {
        objects.delete(key);
        res.writeHead(204);
        res.end();
        return;
      }
      if (req.method === "GET" && key) {
        if (!objects.has(key)) {
          res.writeHead(404, { "Content-Type": "application/xml" });
          res.end(`<?xml version="1.0"?><Error><Code>NoSuchKey</Code><Message>not found</Message></Error>`);
          return;
        }
        res.writeHead(200, { "Content-Type": "application/json; charset=utf-8" });
        res.end(objects.get(key));
        return;
      }
      res.writeHead(400, { "Content-Type": "application/xml" });
      res.end(`<?xml version="1.0"?><Error><Code>BadRequest</Code><Message>${req.method} ${url.pathname}</Message></Error>`);
    });
  });

  return {
    server,
    objects,
    requests,
    violations,
    port: 0,
    async listen(port = 0) {
      await new Promise((resolve, reject) => {
        server.once("error", reject);
        server.listen(port, "127.0.0.1", resolve);
      });
      this.port = server.address().port;
    },
    async close() {
      server.closeAllConnections?.();
      await new Promise((resolve) => server.close(() => resolve()));
    },
  };
}

// ---------------------------------------------------------------------------
// 双设备 fs 中继端到端
// ---------------------------------------------------------------------------

test("双设备 fs 中继端到端：入网/离线合并/tombstone/冲突重命名/撤销阻断", async () => {
  const relayDir = mkdtempSync(path.join(tmpdir(), "pv-relay-fs-"));
  const deviceA = makeDevice("a");
  const deviceB = makeDevice("b");
  try {
    // 设备 A 建库、添条目、开同步
    await deviceA.store.initVault(deviceA.ctx, { actor: "test/a" });
    await deviceA.store.addItem(
      { title: "SharedOne", username: "alice", password: "A-PW-ONE-111", notes: "baseline" },
      "test/a",
    );
    await deviceA.store.addItem(
      { title: "SharedTwo", username: "alice", password: "A-PW-TWO-222" },
      "test/a",
    );
    const enableResult = await deviceA.sync.enableSync(
      deviceA.ctx,
      { device_name: "DeviceA", relays: [{ kind: "fs", path: relayDir }], poll_secs: 3600 },
      { skipBiometric: true },
    );
    assert.equal(enableResult.enabled, true);
    assert.ok(existsSync(path.join(relayDir, "meta.enc.json")), "fs 中继应有 meta.enc.json");

    // 配对码 -> 设备 B 入网并完整拉取
    const { code, vault_id } = await deviceA.sync.generatePairingCode(deviceA.ctx, { skipBiometric: true });
    assert.ok(code.startsWith("PVTS1."), "配对码应以 PVTS1. 开头");
    assert.equal(decodePairingCode(code).vaultId, vault_id);
    assert.throws(() => decodePairingCode("PVTS0.garbage"), /必须以 PVTS1\. 开头/);

    const joinResult = await deviceB.sync.joinWithPairingCode(
      deviceB.ctx,
      { code, device_name: "DeviceB" },
      { skipBiometric: true },
    );
    assert.equal(joinResult.joined, true);
    assert.equal(joinResult.item_count, 2);
    const bItemsAfterJoin = await deviceB.store.listItems("");
    assert.deepEqual(bItemsAfterJoin.map((i) => i.title).sort(), ["SharedOne", "SharedTwo"]);
    assert.equal(
      (await deviceB.store.resolveFieldSecret({ id_or_title: "SharedOne", field: "password" })).value,
      "A-PW-ONE-111",
      "设备 B 应完整拉取并解密 A 的条目口令",
    );

    // 离线各自编辑新增条目，后双向同步合并
    await delay(20);
    await deviceA.store.addItem({ title: "FromAOffline", password: "PW-A-OFFLINE" }, "test/a");
    await delay(20);
    await deviceB.store.addItem({ title: "FromBOffline", password: "PW-B-OFFLINE" }, "test/b");
    await deviceA.sync.syncNow();
    await deviceB.sync.syncNow();
    await deviceA.sync.syncNow();
    for (const device of [deviceA, deviceB]) {
      const titles = (await device.store.listItems("")).map((i) => i.title);
      assert.ok(titles.includes("FromAOffline"), `${device.label} 应含 A 离线条目`);
      assert.ok(titles.includes("FromBOffline"), `${device.label} 应含 B 离线条目`);
    }
    assert.equal(
      (await deviceB.store.resolveFieldSecret({ id_or_title: "FromAOffline", field: "password" })).value,
      "PW-A-OFFLINE",
    );
    assert.equal(
      (await deviceA.store.resolveFieldSecret({ id_or_title: "FromBOffline", field: "password" })).value,
      "PW-B-OFFLINE",
    );

    // 离线分歧编辑同一条目：较新时间戳（B）胜出并双向收敛
    await delay(25);
    await deviceA.store.updateItem({ idOrTitle: "SharedOne", notes: "edited-by-A" }, "test/a");
    await delay(25);
    await deviceB.store.updateItem({ idOrTitle: "SharedOne", notes: "edited-by-B" }, "test/b");
    await deviceA.sync.syncNow();
    await deviceB.sync.syncNow();
    await deviceA.sync.syncNow();
    assert.equal((await deviceA.store.getItem("SharedOne")).notes, "edited-by-B");
    assert.equal((await deviceB.store.getItem("SharedOne")).notes, "edited-by-B");

    // 删除 tombstone 传播：A 删除后 B 不得再见该条目且不复活
    await deviceA.store.addItem({ title: "ToDelete", password: "PW-DELETE-ME" }, "test/a");
    await deviceA.sync.syncNow();
    await deviceB.sync.syncNow();
    assert.ok((await deviceB.store.listItems("")).some((i) => i.title === "ToDelete"));
    await delay(20);
    await deviceA.store.removeItem("ToDelete", "test/a");
    await deviceA.sync.syncNow();
    await deviceB.sync.syncNow();
    await assert.rejects(deviceB.store.getItem("ToDelete"), /未找到条目/);
    await deviceB.sync.syncNow();
    await deviceA.sync.syncNow();
    await assert.rejects(deviceA.store.getItem("ToDelete"), /未找到条目/, "tombstone 不应被旧快照复活");

    // 同名不同 UID 冲突：A/B 离线各建同名（大小写不同）条目，合并时自动重命名冲突副本
    await delay(20);
    await deviceA.store.addItem({ title: "SharedName", password: "PW-FROM-A-111" }, "test/a");
    await delay(25);
    await deviceB.store.addItem({ title: "sharedname", password: "PW-FROM-B-222" }, "test/b");
    await deviceA.sync.syncNow();
    await deviceB.sync.syncNow();
    await deviceA.sync.syncNow();
    await deviceB.sync.syncNow();
    for (const device of [deviceA, deviceB]) {
      const family = (await device.store.listItems("")).filter((i) =>
        i.title.toLowerCase().startsWith("sharedname"),
      );
      assert.equal(family.length, 2, `${device.label} 应保留同名双条目（原名 + 冲突副本）`);
      assert.equal(family.filter((i) => i.title.includes("冲突副本")).length, 1);
      const passwords = new Set();
      for (const meta of family) {
        passwords.add(
          (await device.store.resolveFieldSecret({ id_or_title: meta.uid, field: "password" })).value,
        );
      }
      assert.deepEqual(passwords, new Set(["PW-FROM-A-111", "PW-FROM-B-222"]));
    }

    // 撤销设备 B：阻断其后续同步，A 不再接收 B 的新条目
    const { peers } = await deviceA.sync.listDevices();
    assert.equal(peers.length, 2);
    const peerB = peers.find((p) => !p.is_self);
    assert.ok(peerB, "设备列表应包含对端 B");
    assert.equal(peerB.name, "DeviceB");
    const removed = await deviceA.sync.removeDevice(deviceA.ctx, peerB.device_id, { skipBiometric: true });
    assert.equal(removed.removed, true);

    await deviceB.store.addItem({ title: "RevokedItem", password: "PW-REVOKED" }, "test/b");
    await assert.rejects(deviceB.sync.syncNow(), /revoked|已撤销/);
    await deviceA.sync.syncNow();
    assert.ok(
      !(await deviceA.store.listItems("")).some((i) => i.title === "RevokedItem"),
      "被撤销设备的后续条目不应进入 A 的密码库",
    );
    const bStatus = await deviceB.sync.getStatus();
    assert.equal(bStatus.error_kind, "protocol");
  } finally {
    await disposeDevice(deviceA);
    await disposeDevice(deviceB);
    rmSync(relayDir, { recursive: true, force: true });
  }
});

// ---------------------------------------------------------------------------
// S3 SigV4 构造与客户端分页
// ---------------------------------------------------------------------------

test("S3 签名构造：path-style 与 virtual-host-style 路径/Host/授权头", () => {
  const base = {
    kind: "s3",
    endpoint: "http://127.0.0.1:9000",
    region: "us-east-1",
    bucket: "my-bucket",
    prefix: "sync",
    access_key: "AKTESTEXAMPLE",
    secret_key: "secret-for-signing-test",
  };
  const now = new Date("2026-01-02T03:04:05.000Z");

  const pathStyle = buildSignedS3Request({
    method: "PUT",
    config: { ...base, virtual_host_style: false },
    objectKey: "sync/snapshots/dev1.enc.json",
    body: "hello-body",
    now,
  });
  const pathUrl = new URL(pathStyle.url);
  assert.equal(pathUrl.hostname, "127.0.0.1");
  assert.equal(pathUrl.pathname, "/my-bucket/sync/snapshots/dev1.enc.json");
  assert.equal(pathStyle.headers.Host, "127.0.0.1:9000");
  assert.equal(pathStyle.headers["x-amz-date"], "20260102T030405Z");
  assert.equal(
    pathStyle.headers["x-amz-content-sha256"],
    createHash("sha256").update("hello-body").digest("hex"),
  );
  assert.match(
    pathStyle.headers.Authorization,
    /^AWS4-HMAC-SHA256 Credential=AKTESTEXAMPLE\/20260102\/us-east-1\/s3\/aws4_request, SignedHeaders=host;x-amz-content-sha256;x-amz-date, Signature=[0-9a-f]{64}$/,
  );
  assert.ok(pathStyle.canonicalRequest.startsWith("PUT\n/my-bucket/sync/snapshots/dev1.enc.json\n"));

  // virtual-host-style 以域名端点构造（IP 端点下 WHATWG URL 主机名解析不接受 bucket 前缀）。
  const virtual = buildSignedS3Request({
    method: "GET",
    config: { ...base, endpoint: "https://storage.example.com", virtual_host_style: true },
    objectKey: "sync/meta.enc.json",
    now,
  });
  const virtualUrl = new URL(virtual.url);
  assert.equal(virtualUrl.hostname, "my-bucket.storage.example.com");
  assert.equal(virtualUrl.pathname, "/sync/meta.enc.json");
  assert.equal(virtual.headers.Host, "my-bucket.storage.example.com");
  assert.notEqual(
    virtual.headers.Authorization,
    pathStyle.headers.Authorization,
    "两种风格的签名应因 Host/URI 不同而不同",
  );

  // 列表 canonical query 按编码后键排序：list-type 在 prefix 之前
  const listReq = buildSignedS3Request({
    method: "GET",
    config: { ...base, virtual_host_style: false },
    query: { prefix: "sync/snapshots", "list-type": "2" },
    now,
  });
  assert.ok(new URL(listReq.url).search.includes("list-type=2"));
  assert.ok(listReq.canonicalRequest.includes("\nlist-type=2&prefix=sync%2Fsnapshots\n"));

  // 错误分类
  assert.equal(classifySyncError(new Error("S3 GET failed: SignatureDoesNotMatch (HTTP 403)")).kind, "auth");
  assert.equal(classifySyncError(new Error("fetch failed: ECONNREFUSED")).kind, "network");
  assert.equal(classifySyncError(new Error("本设备已被撤销 revoked")).kind, "protocol");
});

test("S3 客户端实测：内存服务端校验签名头、PUT/GET/DELETE 与分页 List", async () => {
  const s3 = startMemoryS3();
  await s3.listen(0);
  const client = new S3RelayClient({
    kind: "s3",
    endpoint: `http://127.0.0.1:${s3.port}`,
    region: "us-east-1",
    bucket: "pv-bucket",
    prefix: "pvts",
    access_key: "AKTESTEXAMPLE",
    secret_key: "secret-for-client-test",
    virtual_host_style: false,
  });
  try {
    for (let i = 0; i < 5; i += 1) {
      await client.putObject(`snapshots/dev${i}.enc.json`, `envelope-${i}`);
    }
    await client.putObject("meta.enc.json", "meta-envelope");

    assert.equal(await client.getObject("snapshots/dev3.enc.json"), "envelope-3");
    assert.equal(await client.getObject("snapshots/missing.enc.json"), null);

    // 服务端每页 2 条：客户端必须跟随 IsTruncated/NextContinuationToken 拉全量
    const snapshotKeys = await client.listKeys("snapshots");
    assert.deepEqual(snapshotKeys.sort(), [
      "snapshots/dev0.enc.json",
      "snapshots/dev1.enc.json",
      "snapshots/dev2.enc.json",
      "snapshots/dev3.enc.json",
      "snapshots/dev4.enc.json",
    ]);
    const allKeys = await client.listKeys("");
    assert.equal(allKeys.length, 6);

    await client.deleteObject("snapshots/dev0.enc.json");
    assert.equal(await client.getObject("snapshots/dev0.enc.json"), null);

    // 每个请求签名头齐备（服务端记录逐项校验，此处再断言一遍记录形态）
    assert.ok(s3.requests.length >= 10);
    for (const req of s3.requests) {
      assert.match(req.headers.authorization, /^AWS4-HMAC-SHA256 Credential=AKTESTEXAMPLE\//);
      assert.match(req.headers.date, /^\d{8}T\d{6}Z$/);
      assert.match(req.headers.contentSha256, /^[0-9a-f]{64}$/);
      assert.ok(req.headers.host.includes("127.0.0.1"), "path-style Host 应为服务端地址");
      assert.ok(req.pathname.startsWith("/pv-bucket/") || req.pathname === "/pv-bucket", `path-style 路径错误: ${req.pathname}`);
    }
    assert.deepEqual(s3.violations, [], `签名头违规: ${s3.violations.join("; ")}`);
  } finally {
    await s3.close().catch(() => undefined);
  }
});

// ---------------------------------------------------------------------------
// 双写降级与恢复对账
// ---------------------------------------------------------------------------

test("双写降级：副 S3 停服时主 fs 仍写入并报 lag，恢复后自动对账回填归零", async () => {
  const s3 = startMemoryS3();
  await s3.listen(0);
  const relayFsDir = mkdtempSync(path.join(tmpdir(), "pv-relay-dual-fs-"));
  const device = makeDevice("dual");
  const s3Config = {
    kind: "s3",
    endpoint: `http://127.0.0.1:${s3.port}`,
    region: "us-east-1",
    bucket: "dual-bucket",
    prefix: "dual",
    access_key: "AKTESTEXAMPLE",
    secret_key: "secret-for-dual-test",
    virtual_host_style: false,
  };
  try {
    await device.store.initVault(device.ctx, { actor: "test/dual" });
    await device.store.addItem({ title: "DualItem1", password: "PW-DUAL-1" }, "test/dual");
    await device.sync.enableSync(
      device.ctx,
      { device_name: "DualDevice", relays: [{ kind: "fs", path: relayFsDir }, s3Config], poll_secs: 3600 },
      { skipBiometric: true },
    );

    const status0 = await device.sync.getStatus();
    const deviceId = status0.device_id;
    assert.ok(deviceId);
    const fsSnapshotPath = path.join(relayFsDir, "snapshots", `${deviceId}.enc.json`);
    assert.ok(existsSync(path.join(relayFsDir, "meta.enc.json")));
    assert.ok(existsSync(fsSnapshotPath));
    assert.ok(s3.objects.has("dual/meta.enc.json"), "副 S3 应有 meta 对象");
    assert.ok(s3.objects.has(`dual/snapshots/${deviceId}.enc.json`), "副 S3 应有本机快照");
    assert.equal(s3.objects.get(`dual/snapshots/${deviceId}.enc.json`), readFileSync(fsSnapshotPath, "utf8"));

    const healthy = await device.sync.syncNow();
    assert.equal(healthy.relay_degraded, false);
    assert.deepEqual(healthy.relay_lag_objects, [0, 0]);

    // 副 S3 停服 -> 本地编辑 -> syncNow 应降级成功（主 fs 照常写）并上报 lag
    await s3.close();
    await device.store.addItem({ title: "DualItemWhileDown", password: "PW-DUAL-DOWN" }, "test/dual");
    const degraded = await device.sync.syncNow();
    assert.equal(degraded.relay_degraded, true, "副 S3 不可达时应上报 relay_degraded");
    assert.equal(degraded.relay_lag_objects[0], 0, "主 fs 中继不应滞后");
    assert.ok(degraded.relay_lag_objects[1] >= 1, `副 S3 应有 lag，实际 ${degraded.relay_lag_objects}`);
    const statusDown = await device.sync.getStatus();
    assert.ok(statusDown.relay_lag_objects[1] >= 1);
    const fsSnapshotWhileDown = readFileSync(fsSnapshotPath, "utf8");
    assert.notEqual(
      s3.objects.get(`dual/snapshots/${deviceId}.enc.json`),
      fsSnapshotWhileDown,
      "停服期间副 S3 快照应落后于主 fs",
    );

    // 恢复副 S3 -> 下次 syncNow 自动对账回填，lag 归零且两中继快照一致
    await s3.listen(s3.port);
    const reconciled = await device.sync.syncNow();
    assert.equal(reconciled.relay_degraded, false);
    assert.deepEqual(reconciled.relay_lag_objects, [0, 0]);
    assert.equal(
      s3.objects.get(`dual/snapshots/${deviceId}.enc.json`),
      readFileSync(fsSnapshotPath, "utf8"),
      "恢复后的对账同步应把最新快照回填到副 S3",
    );
    const statusUp = await device.sync.getStatus();
    assert.deepEqual(statusUp.relay_lag_objects, [0, 0]);

    for (const req of s3.requests) {
      assert.match(req.headers.authorization, /^AWS4-HMAC-SHA256 Credential=AKTESTEXAMPLE\//);
      assert.ok(req.pathname.startsWith("/dual-bucket/") || req.pathname === "/dual-bucket");
    }
    assert.deepEqual(s3.violations, [], `签名头违规: ${s3.violations.join("; ")}`);
  } finally {
    await s3.close().catch(() => undefined);
    await disposeDevice(device);
    rmSync(relayFsDir, { recursive: true, force: true });
  }
});
