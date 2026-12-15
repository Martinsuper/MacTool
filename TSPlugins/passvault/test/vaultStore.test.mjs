// VaultStore 内核测试：建库/增删改查零明文、标题唯一、锁定/解锁（含生物识别开关）、
// 空闲自动锁定、无头审批队列、加密备份导入导出策略与审计脱敏。
// 全部数据目录经 mkdtempSync 隔离，钥匙串与生物识别为内存模拟。

import assert from "node:assert/strict";
import { mkdtempSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import test from "node:test";

import { VaultStore } from "../dist/index.mjs";

const PASSWORD_SENTINEL = "VAULT-STORE-PW-SENTINEL-9f27";
const TOKEN_SENTINEL = "VAULT-STORE-TOKEN-SENTINEL-41ab";
const HEADLESS_PASSPHRASE = "headless-passphrase-for-store-test";

function makeMockCtx() {
  const secrets = new Map();
  const state = { biometricOk: true, biometricCalls: 0 };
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
          state.biometricCalls += 1;
          return state.biometricOk
            ? { authenticated: true }
            : { authenticated: false, error: "模拟生物识别失败" };
        },
      },
    },
  };
  return { ctx, secrets, state };
}

function freshStore() {
  const dataDir = mkdtempSync(path.join(tmpdir(), "pv-store-"));
  const { ctx, secrets, state } = makeMockCtx();
  const store = new VaultStore({ dataDir });
  return { store, ctx, secrets, state, dataDir };
}

const delay = (ms) => new Promise((r) => setTimeout(r, ms));

test("VaultStore 主流程：needsSetup -> init -> CRUD 零明文 -> 锁定/解锁", async () => {
  const { store, ctx, state, dataDir } = freshStore();
  try {
    // needsSetup
    let status = await store.getStatus();
    assert.equal(status.needsSetup, true);
    assert.equal(status.locked, false);
    assert.equal(status.engine, "pure-ts");
    await assert.rejects(store.listItems(""), /vault not initialized/);

    // initVault（生物识别通过）
    status = await store.initVault(ctx, { actor: "test/main" });
    assert.equal(status.needsSetup, false);
    assert.equal(status.locked, false);
    assert.equal(status.itemCount, 0);
    await assert.rejects(store.initVault(ctx, {}), /已存在，不能重复初始化/);

    // addItem（密码 + 自定义敏感字段）
    const added = await store.addItem(
      {
        title: "GitHub",
        username: "alice@example.com",
        url: "https://github.com",
        notes: "work account",
        tags: ["dev", "code"],
        password: PASSWORD_SENTINEL,
        fields: [{ name: "api_token", value: TOKEN_SENTINEL, sensitive: true }],
      },
      "test/main",
    );
    assert.equal(added.title, "GitHub");
    assert.equal(typeof added.id, "number");
    assert.ok(added.uid);
    assert.ok(!JSON.stringify(added).includes(PASSWORD_SENTINEL));

    // 大小写不敏感重名拒绝
    await assert.rejects(store.addItem({ title: "github" }), /已存在（标题唯一且不区分大小写）/);
    await assert.rejects(store.addItem({ title: " GITHUB " }), /已存在/);
    await assert.rejects(store.addItem({ title: "   " }), /标题不能为空/);

    // list/search/get 全部零明文
    const listed = await store.listItems("");
    assert.equal(listed.length, 1);
    assert.equal(listed[0].title, "GitHub");
    assert.equal(listed[0].username, "alice@example.com");
    assert.equal(listed[0].ref, `pv://${added.id}`);
    assert.ok(!JSON.stringify(listed).includes(PASSWORD_SENTINEL));
    assert.ok(!JSON.stringify(listed).includes(TOKEN_SENTINEL));

    const searched = await store.searchItems("git");
    assert.equal(searched.length, 1);
    assert.equal((await store.searchItems("no-such-thing")).length, 0);
    assert.ok(!JSON.stringify(searched).includes(PASSWORD_SENTINEL));

    const detail = await store.getItem("GitHub");
    assert.equal(detail.id, added.id);
    assert.equal(detail.notes, "work account");
    assert.deepEqual(
      detail.fields.map((f) => f.name).sort(),
      ["api_token", "password"],
    );
    for (const field of detail.fields) {
      assert.deepEqual(Object.keys(field).sort(), ["id", "name", "sensitive"], "字段详情只应含元数据");
    }
    assert.ok(!JSON.stringify(detail).includes(PASSWORD_SENTINEL));
    assert.ok(!JSON.stringify(detail).includes(TOKEN_SENTINEL));

    // 磁盘密文文件不得含明文口令
    const diskText = readFileSync(store.vaultPath, "utf8");
    assert.ok(!diskText.includes(PASSWORD_SENTINEL), "vault.enc.json 不应含明文口令");
    assert.ok(!diskText.includes(TOKEN_SENTINEL), "vault.enc.json 不应含明文令牌");
    assert.equal(statSync(store.vaultPath).mode & 0o777, 0o600);

    // 内部 resolve 是唯一明文入口（供投放剪贴板/文件）
    const resolved = await store.resolveFieldSecret({ id_or_title: "GitHub", field: "password" });
    assert.equal(resolved.value, PASSWORD_SENTINEL);
    const resolvedByRef = await store.resolveFieldSecret({ ref: `pv://${added.id}#api_token` });
    assert.equal(resolvedByRef.value, TOKEN_SENTINEL);

    // updateItem：改名/用户名/标签，并拒绝撞名
    await store.addItem({ title: "Bank", password: "bank-pw-placeholder" }, "test/main");
    await assert.rejects(
      store.updateItem({ idOrTitle: "Bank", title: "github" }),
      /已存在/,
    );
    const updated = await store.updateItem(
      { idOrTitle: "GitHub", title: "GitHub Work", username: "alice2@example.com", tags: ["oss"] },
      "test/main",
    );
    assert.equal(updated.title, "GitHub Work");
    const afterUpdate = await store.getItem(String(added.id));
    assert.equal(afterUpdate.title, "GitHub Work");
    assert.equal(afterUpdate.username, "alice2@example.com");
    assert.deepEqual(afterUpdate.tags, ["oss"]);

    // setField 新增 + 覆盖；removeField 删除并对不存在字段报错
    await store.setField("GitHub Work", "recovery_code", "RECOVERY-CODE-1234", true, "test/main");
    assert.equal(
      (await store.resolveFieldSecret({ ref: `pv://${added.id}#recovery_code` })).value,
      "RECOVERY-CODE-1234",
    );
    await store.setField(String(added.id), "password", "ROTATED-PASSWORD-777", true, "test/main");
    assert.equal(
      (await store.resolveFieldSecret({ ref: `pv://${added.id}#password` })).value,
      "ROTATED-PASSWORD-777",
    );
    const removedField = await store.removeField("GitHub Work", "recovery_code", "test/main");
    assert.equal(removedField.removed, true);
    await assert.rejects(store.removeField("GitHub Work", "recovery_code"), /不存在字段/);
    await assert.rejects(store.resolveFieldSecret({ ref: `pv://${added.id}#recovery_code` }), /不包含字段/);

    // removeItem（含墓碑语义：标题可再次创建）
    const removed = await store.removeItem("Bank", "test/main");
    assert.equal(removed.removed, true);
    await assert.rejects(store.getItem("Bank"), /未找到条目/);
    assert.equal((await store.listItems("")).length, 1);

    // lock：清零 DEK 后拒绝一切读取
    const statusBeforeLock = await store.getStatus();
    assert.equal(statusBeforeLock.itemCount, 1);
    const lockedStatus = await store.lock("test/main");
    assert.equal(lockedStatus.locked, true);
    assert.equal(store.isUnlocked(), false);
    await assert.rejects(store.listItems(""), /vault is locked/);
    await assert.rejects(store.getItem("GitHub Work"), /vault is locked/);
    await assert.rejects(store.addItem({ title: "Nope" }), /vault is locked/);
    assert.throws(() => store.getDEKCopy(), /vault is locked/);

    // unlock：显式开启「要求生物识别」后，生物识别失败拒绝，成功恢复
    // （默认偏好已改为免锁 requireBiometricOnUnlock=false，本段验证开启时的语义）
    await store.updateSettings({ requireBiometricOnUnlock: true }, "test/main");
    state.biometricOk = false;
    await assert.rejects(store.unlock(ctx, { actor: "test/main" }), /模拟生物识别失败/);
    assert.equal(store.isUnlocked(), false);
    state.biometricOk = true;
    const unlockedStatus = await store.unlock(ctx, { actor: "test/main" });
    assert.equal(unlockedStatus.locked, false);
    assert.equal((await store.listItems("")).length, 1);
    assert.equal(
      (await store.resolveFieldSecret({ ref: `pv://${added.id}#password` })).value,
      "ROTATED-PASSWORD-777",
      "锁定/解锁往返不应丢失数据",
    );
  } finally {
    await store.dispose().catch(() => undefined);
    rmSync(dataDir, { recursive: true, force: true });
  }
});

test("VaultStore 空闲自动锁定：短 autoLockMinutes 计时器到期后锁定", async () => {
  const dataDir = mkdtempSync(path.join(tmpdir(), "pv-autolock-"));
  // settings.json 中 autoLockMinutes 允许小数（读取路径不取整），0.02 分钟 ≈ 1.2 秒。
  writeFileSync(
    path.join(dataDir, "settings.json"),
    JSON.stringify({
      autoLockMinutes: 0.02,
      clipboardTtlSeconds: 30,
      requireBiometricOnUnlock: true,
      approvalCacheSeconds: 300,
    }),
  );
  const { ctx } = makeMockCtx();
  const store = new VaultStore({ dataDir });
  try {
    await store.initVault(ctx, { actor: "test/autolock" });
    await store.addItem({ title: "AutolockItem", password: "pw-autolock" }, "test/autolock");
    assert.equal(store.isUnlocked(), true);

    const deadline = Date.now() + 8_000;
    while (store.isUnlocked() && Date.now() < deadline) {
      await delay(100);
    }
    assert.equal(store.isUnlocked(), false, "空闲超过 autoLock 时限应自动锁定");
    await assert.rejects(store.listItems(""), /vault is locked/);
    const status = await store.getStatus();
    assert.equal(status.locked, true);
  } finally {
    await store.dispose().catch(() => undefined);
    rmSync(dataDir, { recursive: true, force: true });
  }
});

test("VaultStore 无头审批：错误口令 5 次作废、正确口令批准且审计不记口令", async () => {
  const { store, ctx, dataDir } = freshStore();
  try {
    await store.initVault(ctx, { actor: "test/headless" });
    const added = await store.addItem(
      { title: "HeadlessItem", password: PASSWORD_SENTINEL },
      "test/headless",
    );
    await store.updateSettings({ headlessPassphrase: HEADLESS_PASSPHRASE }, "test/headless");
    assert.equal(store.getPublicSettingsSync().hasHeadlessPassphrase, true);
    const settingsText = readFileSync(store.settingsPath, "utf8");
    assert.ok(!settingsText.includes(HEADLESS_PASSPHRASE), "settings.json 只应保存口令哈希");

    const pending = await store.createPendingHeadless({
      caller: "mcp-test",
      ref: `pv://${added.id}#password`,
      destination: "clipboard",
      ttl: 30,
    });
    assert.equal(pending.delivered, false);
    assert.equal(pending.pending, true);
    assert.ok(pending.request_id);
    assert.ok(pending.expires_secs >= 30);

    const listed = await store.listPendingHeadless();
    assert.equal(listed.requests.length, 1);
    assert.equal(listed.requests[0].id, pending.request_id);

    // 错误口令：前 4 次提示剩余次数，第 5 次作废请求
    for (let attempt = 1; attempt <= 4; attempt += 1) {
      await assert.rejects(
        store.approvePendingHeadless(pending.request_id, `wrong-${attempt}`),
        new RegExp(`剩余尝试 ${5 - attempt} 次`),
      );
    }
    await assert.rejects(
      store.approvePendingHeadless(pending.request_id, "wrong-5"),
      /错误次数过多，该请求已作废/,
    );
    // 作废后即使正确口令也无法批准
    await assert.rejects(
      store.approvePendingHeadless(pending.request_id, HEADLESS_PASSPHRASE),
      /不存在或已过期/,
    );
    assert.equal((await store.listPendingHeadless()).requests.length, 0);

    // 新请求 + 正确口令批准成功
    const pending2 = await store.createPendingHeadless({
      caller: "mcp-test",
      ref: `pv://${added.id}#password`,
      destination: "file",
      ttl: 15,
    });
    const approvedEntry = await store.approvePendingHeadless(pending2.request_id, HEADLESS_PASSPHRASE, "test/headless");
    assert.equal(approvedEntry.id, pending2.request_id);
    assert.equal(approvedEntry.destination, "file");
    assert.equal(approvedEntry.ref, `pv://${added.id}#password`);

    // 审计：有记录但绝不含口令值
    const audit = await store.auditTail(100);
    const auditText = JSON.stringify(audit);
    assert.ok(auditText.includes("resolve.headless_locked"));
    assert.ok(auditText.includes("resolve.headless_approved"));
    assert.ok(!auditText.includes(HEADLESS_PASSPHRASE), "审计不得记录无头口令");
    assert.ok(!auditText.includes("wrong-1"), "审计不得记录错误口令尝试值");
    assert.ok(!auditText.includes(PASSWORD_SENTINEL), "审计不得记录条目口令");
  } finally {
    await store.dispose().catch(() => undefined);
    rmSync(dataDir, { recursive: true, force: true });
  }
});

test("VaultStore 加密备份：0600 与密文无明文，skip/overwrite 导入策略", async () => {
  const src = freshStore();
  const backupPath = path.join(src.dataDir, "backup-outside.enc.json");
  // 备份文件放在独立临时目录，避免 initVault 的数据目录清理误伤语义（仍在 tmp 下）。
  const backupDir = mkdtempSync(path.join(tmpdir(), "pv-backup-"));
  const actualBackupPath = path.join(backupDir, "vault-backup.enc.json");
  try {
    await src.store.initVault(src.ctx, { actor: "test/backup-src" });
    await src.store.addItem(
      {
        title: "BackupGitHub",
        username: "bob@example.com",
        tags: ["dev"],
        password: PASSWORD_SENTINEL,
        fields: [{ name: "api_token", value: TOKEN_SENTINEL }],
      },
      "test/backup-src",
    );
    await src.store.addItem({ title: "BackupBank", password: "bank-backup-pw" }, "test/backup-src");

    const exported = await src.store.exportEncryptedBackup(
      "backup-passphrase-1",
      actualBackupPath,
      "test/backup-src",
    );
    assert.equal(exported.itemCount, 2);
    assert.equal(path.resolve(exported.path), path.resolve(actualBackupPath));
    assert.equal(statSync(actualBackupPath).mode & 0o777, 0o600, "备份文件权限应为 0600");
    const backupText = readFileSync(actualBackupPath, "utf8");
    assert.ok(!backupText.includes(PASSWORD_SENTINEL), "备份密文不应含明文口令");
    assert.ok(!backupText.includes(TOKEN_SENTINEL), "备份密文不应含明文令牌");
    assert.ok(!backupText.includes("BackupGitHub"), "备份密文不应含明文标题");

    // 新库导入（skip 策略默认）：全量迁入
    const dst = freshStore();
    try {
      await dst.store.initVault(dst.ctx, { actor: "test/backup-dst" });
      const first = await dst.store.importEncryptedBackup(
        "backup-passphrase-1",
        actualBackupPath,
        "skip",
        "test/backup-dst",
      );
      assert.deepEqual(first, { imported: 2, updated: 0, skipped: 0 });
      assert.equal(
        (await dst.store.resolveFieldSecret({ id_or_title: "BackupGitHub", field: "password" })).value,
        PASSWORD_SENTINEL,
      );
      assert.equal(
        (await dst.store.resolveFieldSecret({ id_or_title: "BackupGitHub", field: "api_token" })).value,
        TOKEN_SENTINEL,
      );

      // 再次导入 skip：同名条目全部跳过且不覆盖本地修改
      await dst.store.setField("BackupGitHub", "password", "LOCAL-EDIT-999", true, "test/backup-dst");
      const second = await dst.store.importEncryptedBackup(
        "backup-passphrase-1",
        actualBackupPath,
        "skip",
        "test/backup-dst",
      );
      assert.deepEqual(second, { imported: 0, updated: 0, skipped: 2 });
      assert.equal(
        (await dst.store.resolveFieldSecret({ id_or_title: "BackupGitHub", field: "password" })).value,
        "LOCAL-EDIT-999",
        "skip 策略不应覆盖本地修改",
      );

      // overwrite 策略：恢复为备份值
      const third = await dst.store.importEncryptedBackup(
        "backup-passphrase-1",
        actualBackupPath,
        "overwrite",
        "test/backup-dst",
      );
      assert.deepEqual(third, { imported: 0, updated: 2, skipped: 0 });
      assert.equal(
        (await dst.store.resolveFieldSecret({ id_or_title: "BackupGitHub", field: "password" })).value,
        PASSWORD_SENTINEL,
        "overwrite 策略应恢复备份口令",
      );

      // 错误口令导入被拒
      await assert.rejects(
        dst.store.importEncryptedBackup("wrong-backup-passphrase", actualBackupPath, "skip"),
        /Unsupported state|authenticate|decrypt/i,
      );

      // 审计不得含任何备份口令/条目口令
      const auditText = JSON.stringify(await dst.store.auditTail(100));
      assert.ok(!auditText.includes("backup-passphrase-1"));
      assert.ok(!auditText.includes(PASSWORD_SENTINEL));
    } finally {
      await dst.store.dispose().catch(() => undefined);
      rmSync(dst.dataDir, { recursive: true, force: true });
    }
    void backupPath;
  } finally {
    await src.store.dispose().catch(() => undefined);
    rmSync(src.dataDir, { recursive: true, force: true });
    rmSync(backupDir, { recursive: true, force: true });
  }
});
