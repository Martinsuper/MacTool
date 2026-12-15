// 纯 TypeScript 密码学原语：零外部依赖，全部基于 Node.js 内置 node:crypto。
//
// 算法约定：
//   - 对称认证加密：AES-256-GCM（12 字节随机 IV + 16 字节 Auth Tag + 上下文 AAD）
//   - 子密钥派生：HKDF-SHA256（同步配置/meta/快照使用独立上下文 subkey，隔离域）
//   - 口令派生与校验：scrypt（N=32768, r=8, p=1, maxmem=64MiB）+ timingSafeEqual

import {
  createCipheriv,
  createDecipheriv,
  createHash,
  createHmac,
  hkdfSync,
  randomBytes,
  scryptSync,
  timingSafeEqual,
} from "node:crypto";

export const DEK_BYTES = 32;
const AES_GCM_IV_BYTES = 12;
const AES_GCM_TAG_BYTES = 16;
const SCRYPT_N = 32_768;
const SCRYPT_R = 8;
const SCRYPT_P = 1;
const SCRYPT_MAXMEM = 64 * 1024 * 1024;

export interface EncryptedEnvelope {
  v: 1;
  alg: "aes-256-gcm";
  iv: string;
  tag: string;
  ciphertext: string;
}

export interface PassphraseEncryptedEnvelope {
  v: 1;
  kdf: "scrypt";
  salt: string;
  N: number;
  r: number;
  p: number;
  envelope: EncryptedEnvelope;
}

export function zeroBuffer(buffer: Buffer | null | undefined): void {
  if (buffer && Buffer.isBuffer(buffer)) {
    buffer.fill(0);
  }
}

export function generateDEK(): Buffer {
  return randomBytes(DEK_BYTES);
}

export function dekToBase64(dek: Buffer): string {
  if (!Buffer.isBuffer(dek) || dek.length !== DEK_BYTES) {
    throw new Error(`DEK 长度无效（期望 ${DEK_BYTES} 字节，实际 ${dek?.length ?? 0}）`);
  }
  return dek.toString("base64");
}

export function dekFromBase64(encoded: string): Buffer {
  if (typeof encoded !== "string" || encoded.trim().length === 0) {
    throw new Error("DEK 为空或格式无效");
  }
  const buffer = Buffer.from(encoded.trim(), "base64");
  if (buffer.length !== DEK_BYTES) {
    zeroBuffer(buffer);
    throw new Error(`DEK 长度无效（必须为 ${DEK_BYTES} 字节）`);
  }
  return buffer;
}

export function cloneKey(key: Buffer): Buffer {
  if (!Buffer.isBuffer(key) || key.length !== DEK_BYTES) {
    throw new Error(`密钥长度无效（期望 ${DEK_BYTES} 字节）`);
  }
  return Buffer.from(key);
}

export function deriveSubkey(dek: Buffer, salt: string, info: string): Buffer {
  if (!Buffer.isBuffer(dek) || dek.length !== DEK_BYTES) {
    throw new Error(`派生子密钥失败：主 DEK 必须为 ${DEK_BYTES} 字节`);
  }
  const raw = hkdfSync(
    "sha256",
    dek,
    Buffer.from(salt, "utf8"),
    Buffer.from(info, "utf8"),
    DEK_BYTES,
  );
  return Buffer.from(raw);
}

export function sha256Hex(data: Buffer | string): string {
  return createHash("sha256").update(data).digest("hex");
}

export function hmacSha256(key: Buffer | string, data: Buffer | string): Buffer {
  return createHmac("sha256", key).update(data).digest();
}

export function deviceFingerprint(deviceId: string): string {
  const hex = createHash("sha256").update(deviceId, "utf8").digest("hex").toUpperCase().slice(0, 16);
  return `${hex.slice(0, 4)}-${hex.slice(4, 8)}-${hex.slice(8, 12)}-${hex.slice(12, 16)}`;
}

export function encryptJson(key: Buffer, aad: string, value: unknown): EncryptedEnvelope {
  if (!Buffer.isBuffer(key) || key.length !== DEK_BYTES) {
    throw new Error("加密失败：密钥长度无效");
  }
  const iv = randomBytes(AES_GCM_IV_BYTES);
  const cipher = createCipheriv("aes-256-gcm", key, iv);
  cipher.setAAD(Buffer.from(aad, "utf8"));
  const plaintext = Buffer.from(JSON.stringify(value), "utf8");
  try {
    const encrypted = Buffer.concat([cipher.update(plaintext), cipher.final()]);
    const tag = cipher.getAuthTag();
    return {
      v: 1,
      alg: "aes-256-gcm",
      iv: iv.toString("base64"),
      tag: tag.toString("base64"),
      ciphertext: encrypted.toString("base64"),
    };
  } finally {
    zeroBuffer(plaintext);
  }
}

export function decryptJson<T>(key: Buffer, expectedAad: string, envelope: EncryptedEnvelope): T {
  if (!Buffer.isBuffer(key) || key.length !== DEK_BYTES) {
    throw new Error("解密失败：密钥长度无效");
  }
  if (!envelope || envelope.v !== 1 || envelope.alg !== "aes-256-gcm") {
    throw new Error("密文格式或加密算法不受支持");
  }
  const iv = Buffer.from(envelope.iv, "base64");
  const tag = Buffer.from(envelope.tag, "base64");
  const ciphertext = Buffer.from(envelope.ciphertext, "base64");
  if (iv.length !== AES_GCM_IV_BYTES || tag.length !== AES_GCM_TAG_BYTES) {
    throw new Error("密文头部长度无效");
  }
  const decipher = createDecipheriv("aes-256-gcm", key, iv);
  decipher.setAAD(Buffer.from(expectedAad, "utf8"));
  decipher.setAuthTag(tag);
  const decrypted = Buffer.concat([decipher.update(ciphertext), decipher.final()]);
  try {
    return JSON.parse(decrypted.toString("utf8")) as T;
  } finally {
    zeroBuffer(decrypted);
  }
}

export function encryptWithPassphrase(
  passphrase: string,
  aad: string,
  value: unknown,
): PassphraseEncryptedEnvelope {
  if (typeof passphrase !== "string" || passphrase.length === 0) {
    throw new Error("口令不能为空");
  }
  const salt = randomBytes(16);
  const derived = scryptSync(passphrase, salt, DEK_BYTES, {
    N: SCRYPT_N,
    r: SCRYPT_R,
    p: SCRYPT_P,
    maxmem: SCRYPT_MAXMEM,
  });
  try {
    return {
      v: 1,
      kdf: "scrypt",
      salt: salt.toString("base64"),
      N: SCRYPT_N,
      r: SCRYPT_R,
      p: SCRYPT_P,
      envelope: encryptJson(derived, aad, value),
    };
  } finally {
    zeroBuffer(derived);
  }
}

export function decryptWithPassphrase<T>(
  passphrase: string,
  expectedAad: string,
  payload: PassphraseEncryptedEnvelope,
): T {
  if (typeof passphrase !== "string" || passphrase.length === 0) {
    throw new Error("口令不能为空");
  }
  if (!payload || payload.v !== 1 || payload.kdf !== "scrypt") {
    throw new Error("备份密文格式无效");
  }
  const salt = Buffer.from(payload.salt, "base64");
  const N = typeof payload.N === "number" && payload.N >= 1024 ? payload.N : SCRYPT_N;
  const r = typeof payload.r === "number" && payload.r >= 1 ? payload.r : SCRYPT_R;
  const p = typeof payload.p === "number" && payload.p >= 1 ? payload.p : SCRYPT_P;
  const derived = scryptSync(passphrase, salt, DEK_BYTES, {
    N,
    r,
    p,
    maxmem: Math.max(SCRYPT_MAXMEM, 256 * N * r),
  });
  try {
    return decryptJson<T>(derived, expectedAad, payload.envelope);
  } finally {
    zeroBuffer(derived);
  }
}

export function hashPassphrase(passphrase: string): string {
  if (typeof passphrase !== "string" || passphrase.length === 0) {
    throw new Error("确认口令不能为空");
  }
  const salt = randomBytes(16);
  const derived = scryptSync(passphrase, salt, DEK_BYTES, {
    N: SCRYPT_N,
    r: SCRYPT_R,
    p: SCRYPT_P,
    maxmem: SCRYPT_MAXMEM,
  });
  try {
    return `scrypt$${SCRYPT_N}$${SCRYPT_R}$${SCRYPT_P}$${salt.toString("base64")}$${derived.toString("base64")}`;
  } finally {
    zeroBuffer(derived);
  }
}

export function verifyPassphrase(passphrase: string, encodedHash: string): boolean {
  if (typeof passphrase !== "string" || typeof encodedHash !== "string") return false;
  const parts = encodedHash.split("$");
  if (parts.length !== 6 || parts[0] !== "scrypt") return false;
  const N = Number(parts[1]);
  const r = Number(parts[2]);
  const p = Number(parts[3]);
  if (!Number.isFinite(N) || !Number.isFinite(r) || !Number.isFinite(p)) return false;
  const salt = Buffer.from(parts[4], "base64");
  const expected = Buffer.from(parts[5], "base64");
  if (salt.length === 0 || expected.length !== DEK_BYTES) return false;
  const derived = scryptSync(passphrase, salt, DEK_BYTES, {
    N,
    r,
    p,
    maxmem: Math.max(SCRYPT_MAXMEM, 256 * N * r),
  });
  try {
    return timingSafeEqual(derived, expected);
  } finally {
    zeroBuffer(derived);
  }
}
