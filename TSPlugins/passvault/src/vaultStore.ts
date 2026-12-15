// 纯 TypeScript 独立加密密码库内核（零外部守护进程 / SQLCipher 依赖）。
//
// 安全与存储约定：
//   - 数据目录：MACTOOL_PASSVAULT_DATA_DIR 或
//     ~/Library/Application Support/MacTool-Data/plugins/com.mactool.ts.passvault/
//   - 权限：目录 0700，所有文件 0600，写入一律先写临时文件再 rename 原子替换；
//   - DEK（32 字节）：只由宿主 macOS Keychain（secrets.set / secrets.get）持久化，
//     本插件磁盘上只保存 AES-256-GCM 密文（vault.enc.json）；
//   - 锁定 / 停用时立即 zeroBuffer(dek) 并清空内存中的条目明文与无头待批缓存；
//   - 搜索/列表/详情/审计永远不返回秘密字段明文，唯一解密入口是内部 resolveFieldSecret()。

import { randomBytes, randomUUID } from "node:crypto";
import { chmod, mkdir, readFile, rename, stat, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import type { PluginContext } from "@mactool/sdk";
import {
  cloneKey,
  decryptJson,
  decryptWithPassphrase,
  dekFromBase64,
  dekToBase64,
  encryptJson,
  encryptWithPassphrase,
  generateDEK,
  hashPassphrase,
  verifyPassphrase,
  zeroBuffer,
  type EncryptedEnvelope,
  type PassphraseEncryptedEnvelope,
} from "./vaultCrypto.js";

export const PLUGIN_DATA_DIR_NAME = "com.mactool.ts.passvault";
export const DATA_DIR_ENV = "MACTOOL_PASSVAULT_DATA_DIR";
export const SKIP_BIOMETRIC_ENV = "MACTOOL_PASSVAULT_SKIP_BIOMETRIC";
export const DEFAULT_DEK_SECRET_KEY = "vault.dek";

const VAULT_FILE = "vault.enc.json";
const SETTINGS_FILE = "settings.json";
const AUDIT_FILE = "audit.jsonl";
const MAX_AUDIT_LINES = 5000;
const VAULT_FORMAT = "mactool-passvault-ts-v1";
const BACKUP_FORMAT = "mactool-passvault-backup-v1";
const HEADLESS_MAX_ATTEMPTS = 5;

export interface VaultFieldRecord {
  id: number;
  name: string;
  value: string;
  sensitive: boolean;
}

export interface VaultRecord {
  id: number;
  uid: string;
  title: string;
  username?: string;
  url?: string;
  notes?: string;
  tags: string[];
  fields: VaultFieldRecord[];
  createdAt: number;
  updatedAt: number;
  updatedBy?: string;
}

export interface VaultTombstone {
  uid: string;
  deletedAt: number;
  deletedBy?: string;
}

export interface VaultPlaintext {
  version: 1;
  vaultId: string;
  nextNumericId: number;
  items: Record<string, VaultRecord>;
  tombstones: Record<string, VaultTombstone>;
}

interface VaultDiskEnvelope {
  format: typeof VAULT_FORMAT;
  vaultId: string;
  kdf: "keychain-dek-v1";
  envelope: EncryptedEnvelope;
}

export interface VaultSettings {
  autoLockMinutes: number;
  clipboardTtlSeconds: number;
  requireBiometricOnUnlock: boolean;
  approvalCacheSeconds: number;
  headlessPassphraseHash?: string;
}

export interface PublicVaultSettings {
  autoLockMinutes: number;
  clipboardTtlSeconds: number;
  requireBiometricOnUnlock: boolean;
  approvalCacheSeconds: number;
  hasHeadlessPassphrase: boolean;
}

export interface AuditEntry {
  ts: number;
  actor: string;
  action: string;
  subject: string;
  detail: string;
}

export interface PublicItemMeta {
  id: number;
  uid: string;
  title: string;
  username?: string;
  url?: string;
  tags: string[];
  ref: string;
}

export interface PublicFieldMeta {
  id: number;
  name: string;
  sensitive: boolean;
}

export interface PublicItemDetail extends PublicItemMeta {
  notes: string | null;
  fields: PublicFieldMeta[];
  createdAt: number;
  updatedAt: number;
}

export interface PendingHeadlessEntry {
  id: string;
  caller: string;
  ref: string;
  destination: "clipboard" | "file";
  ttl: number;
  reason: string;
  createdAt: number;
  expiresSecs: number;
  attempts: number;
}

export interface VaultStatusSummary {
  running: true;
  engine: "pure-ts";
  standalone: true;
  needsSetup: boolean;
  locked: boolean;
  vaultId?: string;
  itemCount?: number;
  dataDir: string;
  vaultPath: string;
  settings: PublicVaultSettings;
}

export interface AddItemInput {
  title: string;
  username?: string | null;
  url?: string | null;
  notes?: string | null;
  tags?: string[];
  password?: string;
  fields?: Array<{ name: string; value: string; sensitive?: boolean }>;
  uid?: string;
  createdAt?: number;
  updatedAt?: number;
}

export interface UpdateItemInput {
  idOrTitle: string;
  title?: string;
  username?: string | null;
  url?: string | null;
  notes?: string | null;
  tags?: string[];
}

export interface MergeOutcome {
  applied: number;
  skipped: number;
  renamedConflicts: number;
}

interface BackupPayload {
  version: 1;
  exportedAt: number;
  items: Array<{
    uid?: string;
    title: string;
    username?: string;
    url?: string;
    notes?: string;
    tags: string[];
    fields: Array<{ name: string; value: string; sensitive?: boolean }>;
    createdAt?: number;
    updatedAt?: number;
  }>;
}

interface BackupFileDisk {
  format: typeof BACKUP_FORMAT;
  exportedAt: number;
  itemCount: number;
  payload: PassphraseEncryptedEnvelope;
}

export interface VaultStoreOptions {
  dataDir?: string;
  secretKeyName?: string;
  onMutation?: () => void;
  now?: () => number;
}

export function resolveVaultDataDir(options: { dataDir?: string; env?: Record<string, string | undefined>; homeDir?: string } = {}): string {
  if (options.dataDir?.trim()) return path.resolve(options.dataDir.trim());
  const env = options.env ?? process.env;
  const fromEnv = env[DATA_DIR_ENV]?.trim();
  if (fromEnv) return path.resolve(fromEnv);
  const home = options.homeDir ?? os.homedir();
  return path.join(home, "Library", "Application Support", "MacTool-Data", "plugins", PLUGIN_DATA_DIR_NAME);
}

const DEFAULT_SETTINGS: VaultSettings = {
  // 默认免锁：不开生物识别、不自动锁定；命令入口在该偏好下自动解锁（见 index.ts）。
  // 用户可在「设置 → 本地安全偏好」改回要求 Touch ID 与空闲自动锁定。
  autoLockMinutes: 0,
  clipboardTtlSeconds: 30,
  requireBiometricOnUnlock: false,
  approvalCacheSeconds: 300,
};

function vaultAad(vaultId: string): string {
  return `${VAULT_FORMAT}:${vaultId}`;
}

export async function ensureSecureDirectory(dir: string): Promise<void> {
  await mkdir(dir, { recursive: true, mode: 0o700 });
  await chmod(dir, 0o700).catch(() => undefined);
}

export async function writeFileAtomicSecure(filePath: string, data: string): Promise<void> {
  const dir = path.dirname(filePath);
  await ensureSecureDirectory(dir);
  const tmpPath = `${filePath}.tmp.${randomBytes(6).toString("hex")}`;
  await writeFile(tmpPath, data, { encoding: "utf8", mode: 0o600 });
  await chmod(tmpPath, 0o600).catch(() => undefined);
  await rename(tmpPath, filePath);
}

function normalizeOptionalString(value: string | null | undefined): string | undefined {
  if (value === null || value === undefined) return undefined;
  const trimmed = value.trim();
  return trimmed.length > 0 ? trimmed : undefined;
}

function normalizeTags(tags: unknown): string[] {
  if (!Array.isArray(tags)) return [];
  const seen = new Set<string>();
  const out: string[] = [];
  for (const tag of tags) {
    if (typeof tag !== "string") continue;
    const trimmed = tag.trim();
    if (!trimmed || seen.has(trimmed)) continue;
    seen.add(trimmed);
    out.push(trimmed);
  }
  return out;
}

function clonePlaintext(state: VaultPlaintext): VaultPlaintext {
  const items: Record<string, VaultRecord> = {};
  for (const [uid, rec] of Object.entries(state.items)) {
    items[uid] = {
      ...rec,
      tags: [...rec.tags],
      fields: rec.fields.map((f) => ({ ...f })),
    };
  }
  const tombstones: Record<string, VaultTombstone> = {};
  for (const [uid, tomb] of Object.entries(state.tombstones)) {
    tombstones[uid] = { ...tomb };
  }
  return {
    version: 1,
    vaultId: state.vaultId,
    nextNumericId: state.nextNumericId,
    items,
    tombstones,
  };
}

function toPublicMeta(item: VaultRecord): PublicItemMeta {
  return {
    id: item.id,
    uid: item.uid,
    title: item.title,
    ...(item.username ? { username: item.username } : {}),
    ...(item.url ? { url: item.url } : {}),
    tags: [...item.tags],
    ref: `pv://${item.id}`,
  };
}

function toPublicDetail(item: VaultRecord): PublicItemDetail {
  return {
    ...toPublicMeta(item),
    notes: item.notes ?? null,
    fields: item.fields.map((f) => ({ id: f.id, name: f.name, sensitive: f.sensitive })),
    createdAt: item.createdAt,
    updatedAt: item.updatedAt,
  };
}

export function parseResolveTarget(input: { ref?: unknown; id_or_title?: unknown; field?: unknown }): {
  idOrTitle: string;
  field: string;
} {
  const rawField = typeof input.field === "string" && input.field.trim() ? input.field.trim() : "";
  const rawRef = typeof input.ref === "string" ? input.ref.trim() : "";
  if (rawRef) {
    const stripped = rawRef.startsWith("pv://") ? rawRef.slice(5) : rawRef;
    const hashIndex = stripped.indexOf("#");
    if (hashIndex >= 0) {
      const target = stripped.slice(0, hashIndex).trim();
      const fieldFromRef = stripped.slice(hashIndex + 1).trim();
      if (!target) throw new Error(`无效凭据引用：${rawRef}`);
      return { idOrTitle: target, field: fieldFromRef || rawField || "password" };
    }
    if (!stripped) throw new Error(`无效凭据引用：${rawRef}`);
    return { idOrTitle: stripped, field: rawField || "password" };
  }
  const direct = typeof input.id_or_title === "string"
    ? input.id_or_title.trim()
    : typeof input.id_or_title === "number"
      ? String(input.id_or_title)
      : "";
  if (!direct) throw new Error("缺少 ref 或 id_or_title 参数");
  return { idOrTitle: direct, field: rawField || "password" };
}

export class VaultStore {
  readonly dataDir: string;
  readonly vaultPath: string;
  readonly settingsPath: string;
  readonly auditPath: string;
  readonly secretKeyName: string;

  #dek: Buffer | null = null;
  #state: VaultPlaintext | null = null;
  #vaultIdCache: string | null = null;
  #settings: VaultSettings = { ...DEFAULT_SETTINGS };
  #settingsLoaded = false;
  #idleTimer: ReturnType<typeof setTimeout> | null = null;
  #pendingHeadless = new Map<string, PendingHeadlessEntry>();
  #onMutation?: () => void;
  #now: () => number;
  #writeQueue: Promise<unknown> = Promise.resolve();

  constructor(options: VaultStoreOptions = {}) {
    this.dataDir = resolveVaultDataDir({ dataDir: options.dataDir });
    this.vaultPath = path.join(this.dataDir, VAULT_FILE);
    this.settingsPath = path.join(this.dataDir, SETTINGS_FILE);
    this.auditPath = path.join(this.dataDir, AUDIT_FILE);
    this.secretKeyName = options.secretKeyName ?? DEFAULT_DEK_SECRET_KEY;
    this.#onMutation = options.onMutation;
    this.#now = options.now ?? (() => Date.now());
  }

  setOnMutation(callback: (() => void) | undefined): void {
    this.#onMutation = callback;
  }

  private runSerialized<T>(work: () => Promise<T>): Promise<T> {
    const next = this.#writeQueue.then(work, work);
    this.#writeQueue = next.then(
      () => undefined,
      () => undefined,
    );
    return next;
  }

  private clearIdleTimer(): void {
    if (this.#idleTimer !== null) {
      clearTimeout(this.#idleTimer);
      this.#idleTimer = null;
    }
  }

  private touchActivity(): void {
    this.clearIdleTimer();
    if (!this.#dek || !this.#state) return;
    const minutes = this.#settings.autoLockMinutes;
    if (!(minutes > 0)) return;
    const delayMs = Math.max(1_000, Math.round(minutes * 60_000));
    this.#idleTimer = setTimeout(() => {
      void this.lock("system/auto-lock");
    }, delayMs);
    this.#idleTimer.unref?.();
  }

  private async ensureSettingsLoaded(): Promise<VaultSettings> {
    if (this.#settingsLoaded) return this.#settings;
    try {
      const raw = await readFile(this.settingsPath, "utf8");
      const parsed = JSON.parse(raw) as Partial<VaultSettings>;
      this.#settings = {
        autoLockMinutes:
          typeof parsed.autoLockMinutes === "number" && Number.isFinite(parsed.autoLockMinutes) && parsed.autoLockMinutes >= 0
            ? parsed.autoLockMinutes
            : DEFAULT_SETTINGS.autoLockMinutes,
        clipboardTtlSeconds:
          typeof parsed.clipboardTtlSeconds === "number" && Number.isFinite(parsed.clipboardTtlSeconds)
            ? Math.min(300, Math.max(1, Math.round(parsed.clipboardTtlSeconds)))
            : DEFAULT_SETTINGS.clipboardTtlSeconds,
        requireBiometricOnUnlock:
          typeof parsed.requireBiometricOnUnlock === "boolean"
            ? parsed.requireBiometricOnUnlock
            : DEFAULT_SETTINGS.requireBiometricOnUnlock,
        approvalCacheSeconds:
          typeof parsed.approvalCacheSeconds === "number" && Number.isFinite(parsed.approvalCacheSeconds) && parsed.approvalCacheSeconds >= 0
            ? Math.round(parsed.approvalCacheSeconds)
            : DEFAULT_SETTINGS.approvalCacheSeconds,
        ...(typeof parsed.headlessPassphraseHash === "string" && parsed.headlessPassphraseHash
          ? { headlessPassphraseHash: parsed.headlessPassphraseHash }
          : {}),
      };
    } catch {
      this.#settings = { ...DEFAULT_SETTINGS };
    }
    this.#settingsLoaded = true;
    return this.#settings;
  }

  private async saveSettings(): Promise<void> {
    await writeFileAtomicSecure(this.settingsPath, JSON.stringify(this.#settings, null, 2));
  }

  private async readDiskEnvelope(): Promise<VaultDiskEnvelope | null> {
    try {
      const raw = await readFile(this.vaultPath, "utf8");
      const parsed = JSON.parse(raw) as VaultDiskEnvelope;
      if (parsed.format !== VAULT_FORMAT || !parsed.vaultId || !parsed.envelope) {
        throw new Error("vault.enc.json 格式无效");
      }
      this.#vaultIdCache = parsed.vaultId;
      return parsed;
    } catch (error) {
      if ((error as NodeJS.ErrnoException)?.code === "ENOENT") {
        return null;
      }
      throw error;
    }
  }

  async existsOnDisk(): Promise<boolean> {
    try {
      const info = await stat(this.vaultPath);
      return info.isFile();
    } catch {
      return false;
    }
  }

  isUnlocked(): boolean {
    return this.#dek !== null && this.#state !== null;
  }

  getVaultId(): string | null {
    return this.#state?.vaultId ?? this.#vaultIdCache;
  }

  getDEKCopy(): Buffer {
    if (!this.#dek) throw new Error("vault is locked");
    return cloneKey(this.#dek);
  }

  getPublicSettingsSync(): PublicVaultSettings {
    return {
      autoLockMinutes: this.#settings.autoLockMinutes,
      clipboardTtlSeconds: this.#settings.clipboardTtlSeconds,
      requireBiometricOnUnlock: this.#settings.requireBiometricOnUnlock,
      approvalCacheSeconds: this.#settings.approvalCacheSeconds,
      hasHeadlessPassphrase: Boolean(this.#settings.headlessPassphraseHash),
    };
  }

  async getStatus(): Promise<VaultStatusSummary> {
    await this.ensureSettingsLoaded();
    const diskExists = await this.existsOnDisk();
    if (!diskExists && !this.#state) {
      return {
        running: true,
        engine: "pure-ts",
        standalone: true,
        needsSetup: true,
        locked: false,
        dataDir: this.dataDir,
        vaultPath: this.vaultPath,
        settings: this.getPublicSettingsSync(),
      };
    }
    if (!this.#vaultIdCache && diskExists) {
      await this.readDiskEnvelope().catch(() => null);
    }
    return {
      running: true,
      engine: "pure-ts",
      standalone: true,
      needsSetup: false,
      locked: !this.isUnlocked(),
      ...(this.getVaultId() ? { vaultId: this.getVaultId()! } : {}),
      ...(this.#state ? { itemCount: Object.keys(this.#state.items).length } : {}),
      dataDir: this.dataDir,
      vaultPath: this.vaultPath,
      settings: this.getPublicSettingsSync(),
    };
  }

  async updateSettings(
    patch: Partial<{
      autoLockMinutes: number;
      clipboardTtlSeconds: number;
      requireBiometricOnUnlock: boolean;
      approvalCacheSeconds: number;
      headlessPassphrase: string | null;
    }>,
    actor = "com.mactool.ts.passvault/web",
  ): Promise<PublicVaultSettings> {
    await this.ensureSettingsLoaded();
    if (typeof patch.autoLockMinutes === "number" && Number.isFinite(patch.autoLockMinutes) && patch.autoLockMinutes >= 0) {
      this.#settings.autoLockMinutes = Math.round(patch.autoLockMinutes);
    }
    if (typeof patch.clipboardTtlSeconds === "number" && Number.isFinite(patch.clipboardTtlSeconds)) {
      this.#settings.clipboardTtlSeconds = Math.min(300, Math.max(1, Math.round(patch.clipboardTtlSeconds)));
    }
    if (typeof patch.requireBiometricOnUnlock === "boolean") {
      this.#settings.requireBiometricOnUnlock = patch.requireBiometricOnUnlock;
    }
    if (typeof patch.approvalCacheSeconds === "number" && Number.isFinite(patch.approvalCacheSeconds) && patch.approvalCacheSeconds >= 0) {
      this.#settings.approvalCacheSeconds = Math.round(patch.approvalCacheSeconds);
    }
    if (patch.headlessPassphrase === null || patch.headlessPassphrase === "") {
      delete this.#settings.headlessPassphraseHash;
    } else if (typeof patch.headlessPassphrase === "string") {
      this.#settings.headlessPassphraseHash = hashPassphrase(patch.headlessPassphrase);
    }
    await this.saveSettings();
    this.touchActivity();
    await this.appendAudit(actor, "settings.update", "vault", "更新安全与锁定设置");
    return this.getPublicSettingsSync();
  }

  private async persistLockedState(state: VaultPlaintext, dek: Buffer): Promise<void> {
    const disk: VaultDiskEnvelope = {
      format: VAULT_FORMAT,
      vaultId: state.vaultId,
      kdf: "keychain-dek-v1",
      envelope: encryptJson(dek, vaultAad(state.vaultId), state),
    };
    await writeFileAtomicSecure(this.vaultPath, JSON.stringify(disk));
  }

  async initVault(
    ctx: PluginContext,
    options: { skipBiometric?: boolean; actor?: string } = {},
  ): Promise<VaultStatusSummary> {
    return this.runSerialized(async () => {
      await this.ensureSettingsLoaded();
      if (await this.existsOnDisk()) {
        throw new Error("密码库已存在，不能重复初始化；如需恢复请直接解锁或先清理数据目录");
      }
      if (
        this.#settings.requireBiometricOnUnlock &&
        !options.skipBiometric &&
        process.env[SKIP_BIOMETRIC_ENV] !== "1"
      ) {
        try {
          const auth = await ctx.api.auth.biometric("创建纯 TypeScript 密码库并生成钥匙串密钥");
          if (auth.authenticated === false) {
            throw new Error(auth.error ?? "身份验证未通过，已取消创建密码库");
          }
        } catch (error) {
          // 若宿主策略允许/未授生物识别可返回明确错误
          throw error;
        }
      }
      const vaultId = randomUUID();
      const dek = generateDEK();
      try {
        await ctx.api.secrets.set(this.secretKeyName, dekToBase64(dek));
        const initial: VaultPlaintext = {
          version: 1,
          vaultId,
          nextNumericId: 1,
          items: {},
          tombstones: {},
        };
        await this.persistLockedState(initial, dek);
        zeroBuffer(this.#dek);
        this.#dek = cloneKey(dek);
        this.#state = initial;
        this.#vaultIdCache = vaultId;
        this.touchActivity();
        await this.appendAudit(options.actor ?? "com.mactool.ts.passvault/ui", "vault.init", vaultId, "初始化独立加密密码库");
      } finally {
        zeroBuffer(dek);
      }
      return this.getStatus();
    });
  }

  async installExternalState(
    ctx: PluginContext,
    dek: Buffer,
    state: VaultPlaintext,
    actor = "com.mactool.ts.passvault/sync",
  ): Promise<void> {
    return this.runSerialized(async () => {
      await this.ensureSettingsLoaded();
      await ensureSecureDirectory(this.dataDir);
      await ctx.api.secrets.set(this.secretKeyName, dekToBase64(dek));
      const cloned = clonePlaintext(state);
      await this.persistLockedState(cloned, dek);
      zeroBuffer(this.#dek);
      this.#dek = cloneKey(dek);
      this.#state = cloned;
      this.#vaultIdCache = cloned.vaultId;
      this.touchActivity();
      await this.appendAudit(actor, "vault.join", cloned.vaultId, `入网同步并写入 ${Object.keys(cloned.items).length} 个条目`);
    });
  }

  async unlock(
    ctx: PluginContext,
    options: { skipBiometric?: boolean; actor?: string } = {},
  ): Promise<VaultStatusSummary> {
    return this.runSerialized(async () => {
      await this.ensureSettingsLoaded();
      const disk = await this.readDiskEnvelope();
      if (!disk) {
        throw new Error("vault not initialized");
      }
      if (this.isUnlocked()) {
        this.touchActivity();
        return this.getStatus();
      }
      const requireBio =
        this.#settings.requireBiometricOnUnlock &&
        !options.skipBiometric &&
        process.env[SKIP_BIOMETRIC_ENV] !== "1";
      if (requireBio) {
        const auth = await ctx.api.auth.biometric("解锁密码库");
        if (auth.authenticated === false) {
          throw new Error(auth.error ?? "生物识别未通过，已取消解锁");
        }
      }
      const secret = await ctx.api.secrets.get(this.secretKeyName);
      if (!secret.found || !secret.value) {
        throw new Error("系统钥匙串中未找到保险库解密密钥，请确认钥匙串权限或通过加密备份/配对码恢复");
      }
      const dek = dekFromBase64(secret.value);
      try {
        const plaintext = decryptJson<VaultPlaintext>(dek, vaultAad(disk.vaultId), disk.envelope);
        zeroBuffer(this.#dek);
        this.#dek = cloneKey(dek);
        this.#state = plaintext;
        this.#vaultIdCache = disk.vaultId;
        this.touchActivity();
        await this.appendAudit(options.actor ?? "com.mactool.ts.passvault/ui", "vault.unlock", disk.vaultId, "解锁密码库");
      } finally {
        zeroBuffer(dek);
      }
      return this.getStatus();
    });
  }

  async lock(actor = "com.mactool.ts.passvault/ui"): Promise<VaultStatusSummary> {
    this.clearIdleTimer();
    const hadSession = this.isUnlocked();
    zeroBuffer(this.#dek);
    this.#dek = null;
    this.#state = null;
    this.#pendingHeadless.clear();
    if (hadSession) {
      await this.appendAudit(actor, "vault.lock", this.#vaultIdCache ?? "vault", "锁定密码库").catch(() => undefined);
    }
    return this.getStatus();
  }

  async dispose(): Promise<void> {
    this.clearIdleTimer();
    zeroBuffer(this.#dek);
    this.#dek = null;
    this.#state = null;
    this.#pendingHeadless.clear();
  }

  private async requireUnlocked(): Promise<{ state: VaultPlaintext; dek: Buffer }> {
    if (this.#state && this.#dek) {
      this.touchActivity();
      return { state: this.#state, dek: this.#dek };
    }
    if (!(await this.existsOnDisk())) {
      throw new Error("vault not initialized");
    }
    throw new Error("vault is locked");
  }

  private findItemRecord(state: VaultPlaintext, idOrTitle: string): VaultRecord | undefined {
    const trimmed = idOrTitle.trim();
    if (!trimmed) return undefined;
    if (/^\d+$/.test(trimmed)) {
      const targetId = Number(trimmed);
      for (const item of Object.values(state.items)) {
        if (item.id === targetId) return item;
      }
    }
    if (state.items[trimmed]) return state.items[trimmed];
    const lower = trimmed.toLowerCase();
    for (const item of Object.values(state.items)) {
      if (item.title.toLowerCase() === lower) return item;
    }
    return undefined;
  }

  private ensureUniqueTitle(state: VaultPlaintext, title: string, excludeUid?: string): void {
    const lower = title.toLowerCase();
    for (const item of Object.values(state.items)) {
      if (item.uid === excludeUid) continue;
      if (item.title.toLowerCase() === lower) {
        throw new Error(`条目标题「${title}」已存在（标题唯一且不区分大小写）`);
      }
    }
  }

  async listItems(query = "", limit?: number): Promise<PublicItemMeta[]> {
    const { state } = await this.requireUnlocked();
    const needle = query.trim().toLowerCase();
    const sorted = Object.values(state.items).sort((a, b) => a.id - b.id);
    const filtered = needle
      ? sorted.filter((item) =>
          [item.title, item.username ?? "", item.url ?? "", item.tags.join(" ")]
            .join(" ")
            .toLowerCase()
            .includes(needle),
        )
      : sorted;
    const bounded =
      typeof limit === "number" && Number.isFinite(limit) && limit > 0
        ? filtered.slice(0, Math.min(500, Math.floor(limit)))
        : filtered;
    return bounded.map(toPublicMeta);
  }

  async searchItems(query: string, limit = 20): Promise<PublicItemMeta[]> {
    const clamped = Math.min(100, Math.max(1, Math.floor(limit || 20)));
    return this.listItems(query, clamped);
  }

  async getItem(idOrTitle: string): Promise<PublicItemDetail> {
    const { state } = await this.requireUnlocked();
    const item = this.findItemRecord(state, idOrTitle);
    if (!item) throw new Error(`未找到条目：${idOrTitle}`);
    return toPublicDetail(item);
  }

  async addItem(
    input: AddItemInput,
    actor = "com.mactool.ts.passvault/ui",
  ): Promise<{ id: number; uid: string; title: string }> {
    return this.runSerialized(async () => {
      const { state, dek } = await this.requireUnlocked();
      const title = input.title.trim();
      if (!title) throw new Error("条目标题不能为空");
      this.ensureUniqueTitle(state, title);

      const now = input.updatedAt ?? this.#now();
      const createdAt = input.createdAt ?? now;
      const uid = input.uid?.trim() || randomUUID();
      const id = state.nextNumericId++;

      const fields: VaultFieldRecord[] = [];
      const seenFieldNames = new Set<string>();
      const pushField = (nameRaw: string, value: string, sensitive = true) => {
        const name = nameRaw.trim();
        if (!name || value.length === 0) return;
        const lower = name.toLowerCase();
        const existingIdx = fields.findIndex((f) => f.name.toLowerCase() === lower);
        if (existingIdx >= 0) {
          fields[existingIdx] = { id: fields[existingIdx].id, name, value, sensitive };
        } else {
          fields.push({ id: fields.length + 1, name, value, sensitive });
          seenFieldNames.add(lower);
        }
      };

      if (Array.isArray(input.fields)) {
        for (const f of input.fields) {
          if (f && typeof f.name === "string" && typeof f.value === "string") {
            pushField(f.name, f.value, f.sensitive !== false);
          }
        }
      }
      if (typeof input.password === "string" && input.password.length > 0 && !seenFieldNames.has("password")) {
        pushField("password", input.password, true);
      }

      const record: VaultRecord = {
        id,
        uid,
        title,
        ...(normalizeOptionalString(input.username) ? { username: normalizeOptionalString(input.username) } : {}),
        ...(normalizeOptionalString(input.url) ? { url: normalizeOptionalString(input.url) } : {}),
        ...(normalizeOptionalString(input.notes) ? { notes: input.notes?.trimEnd() } : {}),
        tags: normalizeTags(input.tags),
        fields,
        createdAt,
        updatedAt: now,
        updatedBy: actor,
      };
      state.items[uid] = record;
      delete state.tombstones[uid];
      await this.persistLockedState(state, dek);
      await this.appendAudit(actor, "item.add", title, `id=${id}, fields=${fields.length}`);
      this.#onMutation?.();
      return { id, uid, title };
    });
  }

  async updateItem(
    input: UpdateItemInput,
    actor = "com.mactool.ts.passvault/ui",
  ): Promise<{ id: number; uid: string; title: string }> {
    return this.runSerialized(async () => {
      const { state, dek } = await this.requireUnlocked();
      const target = this.findItemRecord(state, input.idOrTitle);
      if (!target) throw new Error(`未找到条目：${input.idOrTitle}`);

      let nextTitle = target.title;
      if (typeof input.title === "string") {
        const trimmed = input.title.trim();
        if (!trimmed) throw new Error("条目标题不能为空");
        this.ensureUniqueTitle(state, trimmed, target.uid);
        nextTitle = trimmed;
      }

      const changedFields: string[] = [];
      if (nextTitle !== target.title) {
        target.title = nextTitle;
        changedFields.push("title");
      }
      if (input.username !== undefined) {
        const nextUser = normalizeOptionalString(input.username);
        if (nextUser) target.username = nextUser;
        else delete target.username;
        changedFields.push("username");
      }
      if (input.url !== undefined) {
        const nextUrl = normalizeOptionalString(input.url);
        if (nextUrl) target.url = nextUrl;
        else delete target.url;
        changedFields.push("url");
      }
      if (input.notes !== undefined) {
        const nextNotes = input.notes === null ? undefined : input.notes.trim().length > 0 ? input.notes : undefined;
        if (nextNotes) target.notes = nextNotes;
        else delete target.notes;
        changedFields.push("notes");
      }
      if (input.tags !== undefined) {
        target.tags = normalizeTags(input.tags);
        changedFields.push("tags");
      }

      target.updatedAt = this.#now();
      target.updatedBy = actor;
      await this.persistLockedState(state, dek);
      await this.appendAudit(actor, "item.update", target.title, changedFields.join(",") || "no-op");
      this.#onMutation?.();
      return { id: target.id, uid: target.uid, title: target.title };
    });
  }

  async removeItem(idOrTitle: string, actor = "com.mactool.ts.passvault/ui"): Promise<{ removed: boolean; title: string }> {
    return this.runSerialized(async () => {
      const { state, dek } = await this.requireUnlocked();
      const target = this.findItemRecord(state, idOrTitle);
      if (!target) throw new Error(`未找到条目：${idOrTitle}`);
      delete state.items[target.uid];
      state.tombstones[target.uid] = {
        uid: target.uid,
        deletedAt: this.#now(),
        deletedBy: actor,
      };
      await this.persistLockedState(state, dek);
      await this.appendAudit(actor, "item.remove", target.title, `id=${target.id}`);
      this.#onMutation?.();
      return { removed: true, title: target.title };
    });
  }

  async setField(
    idOrTitle: string,
    fieldName: string,
    value: string,
    sensitive = true,
    actor = "com.mactool.ts.passvault/ui",
  ): Promise<{ id: number; name: string }> {
    return this.runSerialized(async () => {
      const { state, dek } = await this.requireUnlocked();
      const target = this.findItemRecord(state, idOrTitle);
      if (!target) throw new Error(`未找到条目：${idOrTitle}`);
      const trimmedName = fieldName.trim();
      if (!trimmedName) throw new Error("字段名不能为空");
      if (typeof value !== "string" || value.length === 0) throw new Error("字段值不能为空");

      const lower = trimmedName.toLowerCase();
      const idx = target.fields.findIndex((f) => f.name.toLowerCase() === lower);
      if (idx >= 0) {
        target.fields[idx] = { ...target.fields[idx], name: trimmedName, value, sensitive };
      } else {
        const nextFieldId = target.fields.reduce((max, f) => Math.max(max, f.id), 0) + 1;
        target.fields.push({ id: nextFieldId, name: trimmedName, value, sensitive });
      }
      target.updatedAt = this.#now();
      target.updatedBy = actor;
      await this.persistLockedState(state, dek);
      await this.appendAudit(actor, "item.set_field", target.title, `field=${trimmedName}`);
      this.#onMutation?.();
      return { id: target.id, name: trimmedName };
    });
  }

  async removeField(
    idOrTitle: string,
    fieldName: string,
    actor = "com.mactool.ts.passvault/ui",
  ): Promise<{ id: number; name: string; removed: boolean }> {
    return this.runSerialized(async () => {
      const { state, dek } = await this.requireUnlocked();
      const target = this.findItemRecord(state, idOrTitle);
      if (!target) throw new Error(`未找到条目：${idOrTitle}`);
      const trimmedName = fieldName.trim();
      const lower = trimmedName.toLowerCase();
      const before = target.fields.length;
      target.fields = target.fields.filter((f) => f.name.toLowerCase() !== lower);
      if (target.fields.length === before) {
        throw new Error(`条目「${target.title}」不存在字段：${trimmedName}`);
      }
      target.updatedAt = this.#now();
      target.updatedBy = actor;
      await this.persistLockedState(state, dek);
      await this.appendAudit(actor, "item.remove_field", target.title, `field=${trimmedName}`);
      this.#onMutation?.();
      return { id: target.id, name: trimmedName, removed: true };
    });
  }

  /**
   * 仅限插件内部投放隐秘剪贴板 / 0600 临时文件使用，绝不可将返回值序列进 RPC / 日志。
   */
  async resolveFieldSecret(
    refOrTarget: { ref?: unknown; id_or_title?: unknown; field?: unknown },
  ): Promise<{ title: string; field: string; value: string; uid: string; numericId: number }> {
    const { state } = await this.requireUnlocked();
    const { idOrTitle, field } = parseResolveTarget(refOrTarget);
    const target = this.findItemRecord(state, idOrTitle);
    if (!target) throw new Error(`未找到条目：${idOrTitle}`);

    const lowerField = field.toLowerCase();
    const exact = target.fields.find((f) => f.name === field) ?? target.fields.find((f) => f.name.toLowerCase() === lowerField);
    if (exact) {
      return { title: target.title, field: exact.name, value: exact.value, uid: target.uid, numericId: target.id };
    }
    if (lowerField === "username" && target.username) {
      return { title: target.title, field: "username", value: target.username, uid: target.uid, numericId: target.id };
    }
    if (lowerField === "url" && target.url) {
      return { title: target.title, field: "url", value: target.url, uid: target.uid, numericId: target.id };
    }
    throw new Error(`条目「${target.title}」不包含字段「${field}」`);
  }

  exportSnapshotState(): VaultPlaintext {
    if (!this.#state || !this.#dek) throw new Error("vault is locked");
    return clonePlaintext(this.#state);
  }

  async mergeRemoteState(
    remoteItems: Record<string, VaultRecord>,
    remoteTombstones: Record<string, VaultTombstone>,
    remoteDeviceName: string,
    actor = "com.mactool.ts.passvault/sync",
  ): Promise<MergeOutcome> {
    return this.runSerialized(async () => {
      const { state, dek } = await this.requireUnlocked();
      const allUids = new Set([
        ...Object.keys(state.items),
        ...Object.keys(state.tombstones),
        ...Object.keys(remoteItems),
        ...Object.keys(remoteTombstones),
      ]);

      let applied = 0;
      let skipped = 0;
      let renamedConflicts = 0;

      const candidateItems: Record<string, VaultRecord> = {};
      const nextTombstones: Record<string, VaultTombstone> = {};

      for (const uid of allUids) {
        const localItem = state.items[uid];
        const localTomb = state.tombstones[uid];
        const remoteItem = remoteItems[uid];
        const remoteTomb = remoteTombstones[uid];

        // 选取每个节点对 uid 的最新状态（同时刻删除优先于更新）
        const localTs = Math.max(localItem?.updatedAt ?? 0, localTomb?.deletedAt ?? 0);
        const localIsDeleted = Boolean(localTomb && localTomb.deletedAt >= (localItem?.updatedAt ?? 0));
        const remoteTs = Math.max(remoteItem?.updatedAt ?? 0, remoteTomb?.deletedAt ?? 0);
        const remoteIsDeleted = Boolean(remoteTomb && remoteTomb.deletedAt >= (remoteItem?.updatedAt ?? 0));

        if (remoteTs === 0) {
          if (localIsDeleted && localTomb) nextTombstones[uid] = { ...localTomb };
          else if (localItem) candidateItems[uid] = { ...localItem, tags: [...localItem.tags], fields: localItem.fields.map((f) => ({ ...f })) };
          continue;
        }
        if (localTs === 0) {
          applied += 1;
          if (remoteIsDeleted && remoteTomb) {
            nextTombstones[uid] = { ...remoteTomb };
          } else if (remoteItem) {
            const allocatedId = state.nextNumericId++;
            candidateItems[uid] = {
              ...remoteItem,
              id: allocatedId,
              uid,
              tags: [...(remoteItem.tags ?? [])],
              fields: (remoteItem.fields ?? []).map((f, idx) => ({ ...f, id: idx + 1 })),
            };
          }
          continue;
        }

        const remoteWins =
          remoteTs > localTs ||
          (remoteTs === localTs && remoteIsDeleted && !localIsDeleted) ||
          (remoteTs === localTs && remoteIsDeleted === localIsDeleted && (remoteItem?.updatedBy ?? "") > (localItem?.updatedBy ?? ""));

        if (!remoteWins) {
          if (localIsDeleted && localTomb) nextTombstones[uid] = { ...localTomb };
          else if (localItem) candidateItems[uid] = { ...localItem, tags: [...localItem.tags], fields: localItem.fields.map((f) => ({ ...f })) };
          if (remoteTs > 0 && !localIsDeleted && !remoteIsDeleted && remoteTs === localTs) skipped += 1;
          continue;
        }

        if (remoteIsDeleted && remoteTomb) {
          if (!localIsDeleted || remoteTomb.deletedAt > (localTomb?.deletedAt ?? 0)) {
            applied += 1;
          }
          nextTombstones[uid] = { ...remoteTomb };
        } else if (remoteItem) {
          const changed =
            !localItem ||
            localIsDeleted ||
            JSON.stringify({ ...localItem, id: 0 }) !== JSON.stringify({ ...remoteItem, id: 0 });
          if (changed) applied += 1;
          else skipped += 1;
          const preservedId = localItem?.id ?? state.nextNumericId++;
          candidateItems[uid] = {
            ...remoteItem,
            id: preservedId,
            uid,
            tags: [...(remoteItem.tags ?? [])],
            fields: (remoteItem.fields ?? []).map((f, idx) => ({ ...f, id: idx + 1 })),
          };
        }
      }

      // 大小写不敏感重名冲突处理：较新者保留原标题，较旧者改名为「标题 (冲突副本 设备名)」
      const ordered = Object.values(candidateItems).sort((a, b) => {
        if (b.updatedAt !== a.updatedAt) return b.updatedAt - a.updatedAt;
        return a.uid.localeCompare(b.uid);
      });
      const occupiedTitles = new Set<string>();
      for (const item of ordered) {
        const lower = item.title.toLowerCase();
        if (!occupiedTitles.has(lower)) {
          occupiedTitles.add(lower);
          continue;
        }
        const suffixBase = `${item.title} (冲突副本 ${remoteDeviceName || "远端"})`;
        let renamed = suffixBase;
        let counter = 2;
        while (occupiedTitles.has(renamed.toLowerCase())) {
          renamed = `${suffixBase} ${counter++}`;
        }
        item.title = renamed;
        occupiedTitles.add(renamed.toLowerCase());
        renamedConflicts += 1;
        applied += 1;
      }

      if (applied > 0 || Object.keys(nextTombstones).length !== Object.keys(state.tombstones).length) {
        state.items = candidateItems;
        state.tombstones = nextTombstones;
        await this.persistLockedState(state, dek);
        if (applied > 0) {
          await this.appendAudit(actor, "sync.merge", remoteDeviceName, `applied=${applied}, conflicts=${renamedConflicts}`);
        }
      }
      return { applied, skipped, renamedConflicts };
    });
  }

  async exportEncryptedBackup(
    passphrase: string,
    filePath: string,
    actor = "com.mactool.ts.passvault/web",
  ): Promise<{ path: string; itemCount: number }> {
    const { state } = await this.requireUnlocked();
    const targetPath = path.resolve(filePath);
    const records = Object.values(state.items).sort((a, b) => a.id - b.id);
    const payload: BackupPayload = {
      version: 1,
      exportedAt: this.#now(),
      items: records.map((item) => ({
        uid: item.uid,
        title: item.title,
        ...(item.username ? { username: item.username } : {}),
        ...(item.url ? { url: item.url } : {}),
        ...(item.notes ? { notes: item.notes } : {}),
        tags: [...item.tags],
        fields: item.fields.map((f) => ({ name: f.name, value: f.value, sensitive: f.sensitive })),
        createdAt: item.createdAt,
        updatedAt: item.updatedAt,
      })),
    };
    const disk: BackupFileDisk = {
      format: BACKUP_FORMAT,
      exportedAt: payload.exportedAt,
      itemCount: records.length,
      payload: encryptWithPassphrase(passphrase, BACKUP_FORMAT, payload),
    };
    await writeFileAtomicSecure(targetPath, JSON.stringify(disk, null, 2));
    await this.appendAudit(actor, "backup.export", path.basename(targetPath), `items=${records.length}`);
    return { path: targetPath, itemCount: records.length };
  }

  async importEncryptedBackup(
    passphrase: string,
    filePath: string,
    conflictPolicy: "skip" | "overwrite" = "skip",
    actor = "com.mactool.ts.passvault/web",
  ): Promise<{ imported: number; updated: number; skipped: number }> {
    return this.runSerialized(async () => {
      const { state, dek } = await this.requireUnlocked();
      const raw = await readFile(path.resolve(filePath), "utf8");
      const disk = JSON.parse(raw) as BackupFileDisk;
      if (!disk || disk.format !== BACKUP_FORMAT || !disk.payload) {
        throw new Error("不支持的备份文件格式");
      }
      const backup = decryptWithPassphrase<BackupPayload>(passphrase, BACKUP_FORMAT, disk.payload);
      if (!backup || !Array.isArray(backup.items)) {
        throw new Error("备份文件内容无效");
      }

      let imported = 0;
      let updated = 0;
      let skipped = 0;
      const now = this.#now();

      for (const entry of backup.items) {
        const title = typeof entry.title === "string" ? entry.title.trim() : "";
        if (!title) continue;
        const existing = this.findItemRecord(state, title);
        const mappedFields: VaultFieldRecord[] = (entry.fields ?? [])
          .filter((f) => typeof f.name === "string" && f.name.trim() && typeof f.value === "string" && f.value.length > 0)
          .map((f, idx) => ({
            id: idx + 1,
            name: f.name.trim(),
            value: f.value,
            sensitive: f.sensitive !== false,
          }));

        if (existing) {
          if (conflictPolicy === "overwrite") {
            if (normalizeOptionalString(entry.username)) existing.username = normalizeOptionalString(entry.username);
            else delete existing.username;
            if (normalizeOptionalString(entry.url)) existing.url = normalizeOptionalString(entry.url);
            else delete existing.url;
            if (entry.notes?.trim()) existing.notes = entry.notes;
            else delete existing.notes;
            existing.tags = normalizeTags(entry.tags);
            existing.fields = mappedFields;
            existing.updatedAt = now;
            existing.updatedBy = actor;
            updated += 1;
          } else {
            skipped += 1;
          }
          continue;
        }

        const uid = entry.uid && !state.items[entry.uid] ? entry.uid : randomUUID();
        state.items[uid] = {
          id: state.nextNumericId++,
          uid,
          title,
          ...(normalizeOptionalString(entry.username) ? { username: normalizeOptionalString(entry.username) } : {}),
          ...(normalizeOptionalString(entry.url) ? { url: normalizeOptionalString(entry.url) } : {}),
          ...(entry.notes?.trim() ? { notes: entry.notes } : {}),
          tags: normalizeTags(entry.tags),
          fields: mappedFields,
          createdAt: entry.createdAt ?? now,
          updatedAt: now,
          updatedBy: actor,
        };
        delete state.tombstones[uid];
        imported += 1;
      }

      if (imported > 0 || updated > 0) {
        await this.persistLockedState(state, dek);
        this.#onMutation?.();
      }
      await this.appendAudit(actor, "backup.import", path.basename(filePath), `imported=${imported}, updated=${updated}, skipped=${skipped}`);
      return { imported, updated, skipped };
    });
  }

  // ---------------------------------------------------------------------------
  // 无头（Headless）待批准队列与审计
  // ---------------------------------------------------------------------------

  async createPendingHeadless(input: {
    caller: string;
    ref: string;
    destination: "clipboard" | "file";
    ttl: number;
    reason?: string;
    expiresSecs?: number;
  }): Promise<{ delivered: false; pending: true; request_id: string; expires_secs: number }> {
    await this.requireUnlocked();
    this.pruneExpiredPending();
    const id = randomBytes(8).toString("hex");
    const expiresSecs = Math.min(600, Math.max(30, Math.round(input.expiresSecs ?? 120)));
    const entry: PendingHeadlessEntry = {
      id,
      caller: input.caller || "mcp",
      ref: input.ref,
      destination: input.destination,
      ttl: input.ttl,
      reason: input.reason || `请求披露 ${input.ref}（${input.destination}）`,
      createdAt: this.#now(),
      expiresSecs,
      attempts: 0,
    };
    this.#pendingHeadless.set(id, entry);
    return { delivered: false, pending: true, request_id: id, expires_secs: expiresSecs };
  }

  private pruneExpiredPending(): void {
    const now = this.#now();
    for (const [id, entry] of this.#pendingHeadless.entries()) {
      if ((now - entry.createdAt) / 1000 >= entry.expiresSecs) {
        this.#pendingHeadless.delete(id);
      }
    }
  }

  async listPendingHeadless(): Promise<{
    requests: Array<{
      id: string;
      caller: string;
      reason: string;
      age_secs: number;
      expires_secs: number;
      attempts: number;
    }>;
  }> {
    if (!this.isUnlocked()) return { requests: [] };
    this.pruneExpiredPending();
    const now = this.#now();
    const requests = [...this.#pendingHeadless.values()].map((entry) => ({
      id: entry.id,
      caller: entry.caller,
      reason: entry.reason,
      age_secs: Math.max(0, Math.floor((now - entry.createdAt) / 1000)),
      expires_secs: entry.expiresSecs,
      attempts: entry.attempts,
    }));
    return { requests };
  }

  async approvePendingHeadless(
    requestId: string,
    passphrase: string,
    actor = "com.mactool.ts.passvault/web",
  ): Promise<PendingHeadlessEntry> {
    await this.requireUnlocked();
    await this.ensureSettingsLoaded();
    this.pruneExpiredPending();
    const entry = this.#pendingHeadless.get(requestId);
    if (!entry) {
      throw new Error("待批准请求不存在或已过期");
    }
    if (!this.#settings.headlessPassphraseHash) {
      throw new Error("尚未设置无头批准确认口令，请先在「设置」页设置");
    }
    entry.attempts += 1;
    if (!verifyPassphrase(passphrase, this.#settings.headlessPassphraseHash)) {
      if (entry.attempts >= HEADLESS_MAX_ATTEMPTS) {
        this.#pendingHeadless.delete(requestId);
        await this.appendAudit(actor, "resolve.headless_locked", entry.ref, "确认口令连续错误已作废");
        throw new Error("确认口令错误次数过多，该请求已作废");
      }
      throw new Error(`确认口令不正确（剩余尝试 ${HEADLESS_MAX_ATTEMPTS - entry.attempts} 次）`);
    }
    this.#pendingHeadless.delete(requestId);
    await this.appendAudit(actor, "resolve.headless_approved", entry.ref, `caller=${entry.caller}`);
    return entry;
  }

  async appendAudit(actor: string, action: string, subject: string, detail: string): Promise<void> {
    const row: AuditEntry = {
      ts: Math.floor(this.#now() / 1000),
      actor,
      action,
      subject,
      detail,
    };
    await ensureSecureDirectory(this.dataDir);
    let existingLines: string[] = [];
    try {
      const text = await readFile(this.auditPath, "utf8");
      existingLines = text.split("\n").filter((line) => line.trim().length > 0);
    } catch {
      existingLines = [];
    }
    existingLines.push(JSON.stringify(row));
    if (existingLines.length > MAX_AUDIT_LINES) {
      existingLines = existingLines.slice(existingLines.length - MAX_AUDIT_LINES);
    }
    await writeFileAtomicSecure(this.auditPath, `${existingLines.join("\n")}\n`);
  }

  async auditTail(limit = 100): Promise<AuditEntry[]> {
    const clamped = Math.min(500, Math.max(1, Math.floor(limit || 100)));
    try {
      const text = await readFile(this.auditPath, "utf8");
      const lines = text.split("\n").filter((line) => line.trim().length > 0);
      const parsed: AuditEntry[] = [];
      for (let i = lines.length - 1; i >= 0 && parsed.length < clamped; i -= 1) {
        try {
          parsed.push(JSON.parse(lines[i]) as AuditEntry);
        } catch {
          /* skip malformed line */
        }
      }
      return parsed;
    } catch {
      return [];
    }
  }
}
