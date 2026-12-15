// 纯 TS 密码学原语测试：DEK 生成/编码、AES-256-GCM 加解密与篡改拒绝、
// HKDF 子密钥域隔离、口令加解密往返、口令哈希校验与设备指纹。

import assert from "node:assert/strict";
import test from "node:test";

import {
  DEK_BYTES,
  cloneKey,
  decryptJson,
  decryptWithPassphrase,
  dekFromBase64,
  dekToBase64,
  deriveSubkey,
  deviceFingerprint,
  encryptJson,
  encryptWithPassphrase,
  generateDEK,
  hashPassphrase,
  verifyPassphrase,
  zeroBuffer,
} from "../dist/index.mjs";

function tamperBase64(encoded) {
  const buf = Buffer.from(encoded, "base64");
  buf[0] ^= 0xff;
  return buf.toString("base64");
}

test("DEK 生成：32 字节随机、两次不重复、Base64 往返一致", () => {
  const a = generateDEK();
  const b = generateDEK();
  assert.equal(a.length, DEK_BYTES);
  assert.equal(DEK_BYTES, 32);
  assert.ok(!a.equals(b), "两次生成的 DEK 不应相同");

  const encoded = dekToBase64(a);
  assert.equal(typeof encoded, "string");
  const roundTripped = dekFromBase64(encoded);
  assert.ok(roundTripped.equals(a));
  assert.ok(dekFromBase64(`  ${encoded}  `).equals(a), "应容忍首尾空白");

  const cloned = cloneKey(a);
  assert.ok(cloned.equals(a));
  assert.notEqual(cloned, a, "cloneKey 应返回独立副本");
  cloned.fill(0xaa);
  assert.ok(!a.equals(cloned), "修改副本不应影响原 DEK");
});

test("DEK 长度校验：非 32 字节一律拒绝", () => {
  assert.throws(() => dekToBase64(Buffer.alloc(16)), /DEK 长度无效/);
  assert.throws(() => dekToBase64(Buffer.alloc(33)), /DEK 长度无效/);
  assert.throws(() => dekToBase64("not-a-buffer"), /DEK 长度无效/);
  assert.throws(() => dekFromBase64(Buffer.alloc(16).toString("base64")), /DEK 长度无效/);
  assert.throws(() => dekFromBase64(Buffer.alloc(64).toString("base64")), /DEK 长度无效/);
  assert.throws(() => dekFromBase64(""), /DEK 为空/);
  assert.throws(() => dekFromBase64("   "), /DEK 为空/);
  assert.throws(() => cloneKey(Buffer.alloc(16)), /密钥长度无效/);
  assert.throws(() => deriveSubkey(Buffer.alloc(16), "salt", "info"), /主 DEK 必须为 32 字节/);
});

test("zeroBuffer：将缓冲区清零且对空值安全", () => {
  const buf = Buffer.from("sensitive-key-material!!");
  zeroBuffer(buf);
  assert.ok(buf.every((byte) => byte === 0), "清零后全部字节应为 0");
  assert.doesNotThrow(() => zeroBuffer(null));
  assert.doesNotThrow(() => zeroBuffer(undefined));
});

test("AES-256-GCM：加解密往返、信封结构与每次 IV 随机", () => {
  const key = generateDEK();
  const value = { title: "GitHub", nested: { list: [1, 2, 3] }, flag: true };
  const envelope = encryptJson(key, "ctx-aad", value);

  assert.equal(envelope.v, 1);
  assert.equal(envelope.alg, "aes-256-gcm");
  assert.equal(Buffer.from(envelope.iv, "base64").length, 12, "IV 应为 12 字节");
  assert.equal(Buffer.from(envelope.tag, "base64").length, 16, "Auth Tag 应为 16 字节");
  assert.ok(Buffer.from(envelope.ciphertext, "base64").length > 0);
  assert.ok(!JSON.stringify(envelope).includes("GitHub"), "密文中不应出现明文");

  assert.deepEqual(decryptJson(key, "ctx-aad", envelope), value);

  const second = encryptJson(key, "ctx-aad", value);
  assert.notEqual(second.iv, envelope.iv, "每次加密应使用随机 IV");
  assert.notEqual(second.ciphertext, envelope.ciphertext);
});

test("AES-256-GCM：密文/tag/IV 篡改与 AAD 不匹配均被拒绝", () => {
  const key = generateDEK();
  const envelope = encryptJson(key, "expected-aad", { secret: "s3cr3t" });

  assert.throws(
    () => decryptJson(key, "expected-aad", { ...envelope, ciphertext: tamperBase64(envelope.ciphertext) }),
    /Unsupported state|authenticate|decrypt/i,
  );
  assert.throws(
    () => decryptJson(key, "expected-aad", { ...envelope, tag: tamperBase64(envelope.tag) }),
    /Unsupported state|authenticate|decrypt/i,
  );
  assert.throws(
    () => decryptJson(key, "expected-aad", { ...envelope, iv: tamperBase64(envelope.iv) }),
    /Unsupported state|authenticate|decrypt/i,
  );
  assert.throws(() => decryptJson(key, "wrong-aad", envelope), /Unsupported state|authenticate|decrypt/i);
  assert.throws(() => decryptJson(generateDEK(), "expected-aad", envelope), /Unsupported state|authenticate|decrypt/i);
  assert.throws(() => decryptJson(key, "expected-aad", { ...envelope, alg: "aes-128-gcm" }), /不受支持/);
  assert.throws(() => decryptJson(Buffer.alloc(16), "expected-aad", envelope), /密钥长度无效/);
  assert.throws(() => encryptJson(Buffer.alloc(16), "aad", {}), /密钥长度无效/);
});

test("HKDF 子密钥：同参数确定性、域隔离（info/salt 不同即不同钥）", () => {
  const dek = generateDEK();
  const a1 = deriveSubkey(dek, "salt-1", "info-a");
  const a2 = deriveSubkey(dek, "salt-1", "info-a");
  const b = deriveSubkey(dek, "salt-1", "info-b");
  const c = deriveSubkey(dek, "salt-2", "info-a");

  assert.equal(a1.length, 32);
  assert.ok(a1.equals(a2), "相同参数应派生相同子密钥");
  assert.ok(!a1.equals(b), "不同 info（上下文域）必须隔离");
  assert.ok(!a1.equals(c), "不同 salt 必须隔离");
  assert.ok(!a1.equals(dek), "子密钥不应等于主 DEK");
});

test("encryptWithPassphrase/decryptWithPassphrase：往返、错口令与 AAD 拒绝", () => {
  const payload = encryptWithPassphrase("correct horse battery staple", "backup-aad", {
    items: ["x"],
    n: 42,
  });
  assert.equal(payload.v, 1);
  assert.equal(payload.kdf, "scrypt");
  assert.equal(payload.N, 32768);
  assert.equal(Buffer.from(payload.salt, "base64").length, 16);

  assert.deepEqual(decryptWithPassphrase("correct horse battery staple", "backup-aad", payload), {
    items: ["x"],
    n: 42,
  });
  assert.throws(
    () => decryptWithPassphrase("wrong passphrase", "backup-aad", payload),
    /Unsupported state|authenticate|decrypt/i,
  );
  assert.throws(
    () => decryptWithPassphrase("correct horse battery staple", "other-aad", payload),
    /Unsupported state|authenticate|decrypt/i,
  );
  assert.throws(() => encryptWithPassphrase("", "aad", {}), /口令不能为空/);
  assert.throws(() => decryptWithPassphrase("", "aad", payload), /口令不能为空/);

  const again = encryptWithPassphrase("correct horse battery staple", "backup-aad", { items: ["x"], n: 42 });
  assert.notEqual(again.salt, payload.salt, "每次口令加密应使用随机盐");
});

test("hashPassphrase/verifyPassphrase：格式、正确校验与错误拒绝", () => {
  const encoded = hashPassphrase("headless-confirm-secret");
  const parts = encoded.split("$");
  assert.equal(parts.length, 6);
  assert.equal(parts[0], "scrypt");
  assert.equal(parts[1], "32768");
  assert.ok(!encoded.includes("headless-confirm-secret"), "哈希中不应含口令明文");

  assert.equal(verifyPassphrase("headless-confirm-secret", encoded), true);
  assert.equal(verifyPassphrase("not-the-passphrase", encoded), false);
  assert.equal(verifyPassphrase("headless-confirm-secret", "garbage"), false);
  assert.equal(verifyPassphrase("headless-confirm-secret", "scrypt$bad"), false);
  assert.equal(verifyPassphrase("", encoded), false);
  assert.throws(() => hashPassphrase(""), /不能为空/);

  const second = hashPassphrase("headless-confirm-secret");
  assert.notEqual(second, encoded, "随机盐使两次哈希不同");
  assert.equal(verifyPassphrase("headless-confirm-secret", second), true);
});

test("deviceFingerprint：XXXX-XXXX-XXXX-XXXX 确定性格式且按设备区分", () => {
  const fp1 = deviceFingerprint("device-id-1111");
  const fp2 = deviceFingerprint("device-id-1111");
  const fp3 = deviceFingerprint("device-id-2222");
  assert.equal(fp1, fp2, "同设备 ID 应得到同指纹");
  assert.match(fp1, /^[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}$/);
  assert.notEqual(fp1, fp3, "不同设备应得到不同指纹");
  assert.ok(!fp1.includes("device-id"), "指纹不应明文包含设备 ID");
});
