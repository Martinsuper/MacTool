// 纯 TypeScript 多设备端到端加密同步引擎（零外部进程/SDK 依赖）。
//
// 支持两种中继（最多 2 个中继双写 + 故障降级 + 恢复自动对账回填）：
//   1. fs 文件夹中继（iCloud Drive / Syncthing / 本地目录，原子写入）；
//   2. S3 兼容对象存储中继（纯 TS AWS SigV4 + Node fetch，支持 path-style 与 virtual-host-style）。
//
// 密文与密钥安全：
//   - 所有远端对象使用 HKDF 派生的独立子密钥进行 AES-256-GCM 认证加密（携带 vaultId 上下文 AAD）；
//   - 本地 sync.enc.json 中的含密钥中继列表同样以 AES-256-GCM 密文落盘（0600），
//     文件头部仅保留脱敏后的公开定位信息，供锁定态只读展示；
//   - 配对码格式：PVTS1.<base64url>，仅内存生成返回，绝不落盘或打印。

import { randomBytes, randomUUID } from "node:crypto";
import { chmod, mkdir, readdir, readFile, rename, rm, stat, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import type { PluginContext } from "@mactool/sdk";
import {
  S3RelayClient,
  classifySyncError,
  type S3RelayConfig,
  type SyncErrorKind,
} from "./s3Client.js";
import {
  decryptJson,
  dekFromBase64,
  dekToBase64,
  deriveSubkey,
  deviceFingerprint,
  encryptJson,
  zeroBuffer,
  type EncryptedEnvelope,
} from "./vaultCrypto.js";
import {
  SKIP_BIOMETRIC_ENV,
  ensureSecureDirectory,
  writeFileAtomicSecure,
  type VaultPlaintext,
  type VaultRecord,
  type VaultStore,
  type VaultTombstone,
} from "./vaultStore.js";

const SYNC_CONFIG_FILE = "sync.enc.json";
const SYNC_CONFIG_FORMAT = "pvts-sync-cfg-v1";
const META_FILE_KEY = "meta.enc.json";
const SNAPSHOTS_DIR = "snapshots";
const PAIRING_PREFIX = "PVTS1.";
const DEFAULT_POLL_SECS = 300;
const MIN_POLL_SECS = 5;
const MUTATION_DEBOUNCE_MS = 2_000;

export interface FsRelayConfig {
  kind: "fs";
  path: string;
}

export type SyncRelayConfig = FsRelayConfig | S3RelayConfig;

export interface PublicRelayInfo {
  index: number;
  kind: "fs" | "s3";
  path?: string;
  endpoint?: string;
  region?: string;
  bucket?: string;
  prefix?: string;
  virtual_host_style?: boolean;
}

export interface SyncPeerInfo {
  device_id: string;
  name: string;
  fingerprint: string;
  is_self: boolean;
  added_at: number;
}

interface SyncDeviceRecord {
  deviceId: string;
  name: string;
  fingerprint: string;
  addedAt: number;
  revokedAt?: number;
}

interface SyncMetaPayload {
  format: "pvts-meta-v1";
  vaultId: string;
  metaVersion: number;
  updatedAt: number;
  devices: SyncDeviceRecord[];
}

interface SyncSnapshotPayload {
  format: "pvts-snapshot-v1";
  vaultId: string;
  deviceId: string;
  deviceName: string;
  seq: number;
  updatedAt: number;
  items: Record<string, VaultRecord>;
  tombstones: Record<string, VaultTombstone>;
}

interface SyncConfigDisk {
  format: typeof SYNC_CONFIG_FORMAT;
  enabled: boolean;
  vaultId: string;
  deviceId: string;
  deviceName: string;
  pollSecs: number;
  metaVersion: number;
  seq: number;
  lastSyncAt?: number;
  relaysPublic: PublicRelayInfo[];
  relaysEnvelope: EncryptedEnvelope;
}

interface SyncRuntimeState {
  disk: SyncConfigDisk;
  relays: SyncRelayConfig[];
  cachedMeta?: SyncMetaPayload;
  dirtyPush: boolean;
  lastError?: { kind: SyncErrorKind; friendly: string; raw: string };
  relayLagObjects: number[];
}

export interface SyncStatusResponse {
  enabled: boolean;
  configured: boolean;
  vault_id?: string;
  device_id?: string;
  device_name?: string;
  relay_kind?: string;
  relays?: PublicRelayInfo[];
  poll_secs?: number;
  meta_version?: number;
  queued_ops: number;
  last_sync_at?: number;
  peers?: SyncPeerInfo[];
  relay_lag_objects?: number[];
  error?: string;
  error_kind?: SyncErrorKind;
  error_friendly?: string;
}

export interface SyncNowResult {
  pulled_ops: number;
  pushed_ops: number;
  applied: number;
  skipped: number;
  renamed_conflicts: number;
  gaps: number;
  fetch_errors: number;
  seq_reuse_detected: boolean;
  rollback_detected: boolean;
  relay_lag_objects: number[];
  relay_degraded: boolean;
  peers: SyncPeerInfo[];
}

interface PairingCodePayload {
  v: 1;
  vaultId: string;
  dek: string;
  relays: SyncRelayConfig[];
  pollSecs: number;
}

interface RelayDriver {
  readonly index: number;
  readonly config: SyncRelayConfig;
  getObject(relativeKey: string): Promise<string | null>;
  putObject(relativeKey: string, content: string): Promise<void>;
  listKeys(subPrefix?: string): Promise<string[]>;
}

function configSubkey(dek: Buffer): Buffer {
  return deriveSubkey(dek, "mactool-pv-sync-v1", "sync-config");
}

function metaSubkey(dek: Buffer): Buffer {
  return deriveSubkey(dek, "mactool-pv-sync-v1", "meta");
}

function snapshotSubkey(dek: Buffer): Buffer {
  return deriveSubkey(dek, "mactool-pv-sync-v1", "snapshot");
}

function configAad(vaultId: string): string {
  return `pvts-sync-cfg:${vaultId}`;
}

function metaAad(vaultId: string): string {
  return `${vaultId}:meta`;
}

function snapshotAad(vaultId: string, deviceId: string): string {
  return `${vaultId}:snapshot:${deviceId}`;
}

export function normalizeRelayConfig(raw: unknown): SyncRelayConfig {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) {
    throw new Error("中继配置必须是对象");
  }
  const rec = raw as Record<string, unknown>;
  const kind = typeof rec.kind === "string" ? rec.kind.trim().toLowerCase() : "";
  if (kind === "fs") {
    const fsPath = typeof rec.path === "string" ? rec.path.trim() : "";
    if (!fsPath) throw new Error("fs 中继缺少文件夹路径 path");
    return { kind: "fs", path: path.resolve(fsPath) };
  }
  if (kind === "s3") {
    const endpoint = typeof rec.endpoint === "string" ? rec.endpoint.trim() : "";
    const region = typeof rec.region === "string" ? rec.region.trim() : "";
    const bucket = typeof rec.bucket === "string" ? rec.bucket.trim() : "";
    const accessKey = typeof rec.access_key === "string" ? rec.access_key.trim() : "";
    const secretKey = typeof rec.secret_key === "string" ? rec.secret_key : "";
    const prefix = typeof rec.prefix === "string" ? rec.prefix.trim().replace(/^\/+|\/+$/g, "") : "";
    if (!endpoint || !region || !bucket || !accessKey || !secretKey) {
      throw new Error("S3 中继配置不完整（需填写 endpoint / region / bucket / access_key / secret_key）");
    }
    return {
      kind: "s3",
      endpoint,
      region,
      bucket,
      prefix,
      access_key: accessKey,
      secret_key: secretKey,
      virtual_host_style: rec.virtual_host_style === true,
    };
  }
  throw new Error(`不支持的中继类型：${kind || "（空）"}`);
}

export function toPublicRelayInfo(relay: SyncRelayConfig, index: number): PublicRelayInfo {
  if (relay.kind === "fs") {
    return { index, kind: "fs", path: relay.path };
  }
  return {
    index,
    kind: "s3",
    endpoint: relay.endpoint,
    region: relay.region,
    bucket: relay.bucket,
    prefix: relay.prefix ?? "",
    virtual_host_style: relay.virtual_host_style === true,
  };
}

class FsRelayDriver implements RelayDriver {
  readonly index: number;
  readonly config: FsRelayConfig;
  readonly rootDir: string;

  constructor(index: number, config: FsRelayConfig) {
    this.index = index;
    this.config = config;
    this.rootDir = path.resolve(config.path);
  }

  private resolveSafe(relativeKey: string): string {
    const clean = relativeKey.replace(/^\/+/, "");
    const resolved = path.resolve(this.rootDir, clean);
    if (resolved !== this.rootDir && !resolved.startsWith(`${this.rootDir}${path.sep}`)) {
      throw new Error(`非法中继对象路径：${relativeKey}`);
    }
    return resolved;
  }

  async getObject(relativeKey: string): Promise<string | null> {
    const target = this.resolveSafe(relativeKey);
    try {
      return await readFile(target, "utf8");
    } catch (error) {
      if ((error as NodeJS.ErrnoException)?.code === "ENOENT") return null;
      throw error;
    }
  }

  async putObject(relativeKey: string, content: string): Promise<void> {
    const target = this.resolveSafe(relativeKey);
    const parent = path.dirname(target);
    await mkdir(parent, { recursive: true, mode: 0o700 });
    await chmod(parent, 0o700).catch(() => undefined);
    const tmp = `${target}.tmp.${randomBytes(6).toString("hex")}`;
    await writeFile(tmp, content, { encoding: "utf8", mode: 0o600 });
    await chmod(tmp, 0o600).catch(() => undefined);
    await rename(tmp, target);
  }

  async listKeys(subPrefix = ""): Promise<string[]> {
    const startDir = subPrefix ? this.resolveSafe(subPrefix) : this.rootDir;
    const out: string[] = [];
    async function walk(dir: string, relBase: string): Promise<void> {
      let entries;
      try {
        entries = await readdir(dir, { withFileTypes: true });
      } catch (error) {
        if ((error as NodeJS.ErrnoException)?.code === "ENOENT") return;
        throw error;
      }
      for (const entry of entries) {
        if (entry.name.includes(".tmp.")) continue;
        const rel = relBase ? `${relBase}/${entry.name}` : entry.name;
        const full = path.join(dir, entry.name);
        if (entry.isDirectory()) {
          await walk(full, rel);
        } else if (entry.isFile()) {
          out.push(rel);
        }
      }
    }
    await walk(startDir, subPrefix.replace(/^\/+|\/+$/g, ""));
    return out;
  }
}

class S3DriverAdapter implements RelayDriver {
  readonly index: number;
  readonly config: S3RelayConfig;
  readonly client: S3RelayClient;

  constructor(index: number, config: S3RelayConfig) {
    this.index = index;
    this.config = config;
    this.client = new S3RelayClient(config);
  }

  getObject(relativeKey: string): Promise<string | null> {
    return this.client.getObject(relativeKey);
  }

  putObject(relativeKey: string, content: string): Promise<void> {
    return this.client.putObject(relativeKey, content);
  }

  listKeys(subPrefix = ""): Promise<string[]> {
    return this.client.listKeys(subPrefix);
  }
}

function createRelayDriver(relay: SyncRelayConfig, index: number): RelayDriver {
  return relay.kind === "fs" ? new FsRelayDriver(index, relay) : new S3DriverAdapter(index, relay);
}

function serializeDevicesForPublic(devices: SyncDeviceRecord[], selfDeviceId: string): SyncPeerInfo[] {
  return devices
    .filter((d) => !d.revokedAt)
    .map((d) => ({
      device_id: d.deviceId,
      name: d.name,
      fingerprint: d.fingerprint,
      is_self: d.deviceId === selfDeviceId,
      added_at: d.addedAt,
    }));
}

async function requireBiometricIfNeeded(
  ctx: PluginContext,
  reason: string,
  skipBiometric?: boolean,
): Promise<void> {
  if (skipBiometric || process.env[SKIP_BIOMETRIC_ENV] === "1") return;
  const auth = await ctx.api.auth.biometric(reason);
  if (auth.authenticated === false) {
    throw new Error(auth.error ?? "Touch ID 验证未通过，操作已取消");
  }
}

export function decodePairingCode(codeRaw: string): PairingCodePayload {
  const trimmed = codeRaw.trim();
  if (!trimmed.startsWith(PAIRING_PREFIX)) {
    throw new Error(`配对码格式无效：必须以 ${PAIRING_PREFIX} 开头`);
  }
  const body = trimmed.slice(PAIRING_PREFIX.length);
  let parsed: PairingCodePayload;
  try {
    const jsonText = Buffer.from(body, "base64url").toString("utf8");
    parsed = JSON.parse(jsonText) as PairingCodePayload;
  } catch {
    throw new Error("配对码无法解析（Base64URL 或 JSON 损坏）");
  }
  if (!parsed || parsed.v !== 1 || !parsed.vaultId || !parsed.dek || !Array.isArray(parsed.relays) || parsed.relays.length === 0) {
    throw new Error("配对码缺少必要字段");
  }
  // 校验 DEK 为 32 字节
  const testDek = dekFromBase64(parsed.dek);
  zeroBuffer(testDek);
  const normalizedRelays = parsed.relays.slice(0, 2).map((r) => normalizeRelayConfig(r));
  return {
    v: 1,
    vaultId: parsed.vaultId,
    dek: parsed.dek,
    relays: normalizedRelays,
    pollSecs: Math.max(MIN_POLL_SECS, Math.round(parsed.pollSecs || DEFAULT_POLL_SECS)),
  };
}

export class SyncEngine {
  readonly store: VaultStore;
  readonly configPath: string;

  #runtime: SyncRuntimeState | null = null;
  #pollTimer: ReturnType<typeof setInterval> | null = null;
  #debounceTimer: ReturnType<typeof setTimeout> | null = null;
  #inFlightSync: Promise<SyncNowResult> | null = null;
  #now: () => number;

  constructor(store: VaultStore, options: { now?: () => number } = {}) {
    this.store = store;
    this.configPath = path.join(store.dataDir, SYNC_CONFIG_FILE);
    this.#now = options.now ?? (() => Date.now());
  }

  private async readDiskConfig(): Promise<SyncConfigDisk | null> {
    try {
      const info = await stat(this.configPath);
      if (!info.isFile()) return null;
      const raw = await readFile(this.configPath, "utf8");
      const parsed = JSON.parse(raw) as SyncConfigDisk;
      if (!parsed || parsed.format !== SYNC_CONFIG_FORMAT || !parsed.vaultId) return null;
      return parsed;
    } catch (error) {
      if ((error as NodeJS.ErrnoException)?.code === "ENOENT") return null;
      throw error;
    }
  }

  private async persistDiskConfig(disk: SyncConfigDisk, relays: SyncRelayConfig[], dek: Buffer): Promise<void> {
    const key = configSubkey(dek);
    try {
      const nextDisk: SyncConfigDisk = {
        ...disk,
        relaysPublic: relays.map((r, i) => toPublicRelayInfo(r, i)),
        relaysEnvelope: encryptJson(key, configAad(disk.vaultId), relays),
      };
      await writeFileAtomicSecure(this.configPath, JSON.stringify(nextDisk, null, 2));
      if (this.#runtime) {
        this.#runtime.disk = nextDisk;
      }
    } finally {
      zeroBuffer(key);
    }
  }

  private async ensureRuntimeLoaded(): Promise<SyncRuntimeState | null> {
    if (!this.store.isUnlocked()) return null;
    if (this.#runtime) return this.#runtime;

    const disk = await this.readDiskConfig();
    if (!disk) return null;

    const dek = this.store.getDEKCopy();
    const key = configSubkey(dek);
    try {
      const relaysRaw = decryptJson<SyncRelayConfig[]>(key, configAad(disk.vaultId), disk.relaysEnvelope);
      const relays = relaysRaw.map((r) => normalizeRelayConfig(r));
      this.#runtime = {
        disk,
        relays,
        dirtyPush: false,
        relayLagObjects: relays.map(() => 0),
      };
      return this.#runtime;
    } finally {
      zeroBuffer(key);
      zeroBuffer(dek);
    }
  }

  private stopTimers(): void {
    if (this.#pollTimer !== null) {
      clearInterval(this.#pollTimer);
      this.#pollTimer = null;
    }
    if (this.#debounceTimer !== null) {
      clearTimeout(this.#debounceTimer);
      this.#debounceTimer = null;
    }
  }

  private startPollingIfEnabled(): void {
    if (this.#pollTimer !== null) {
      clearInterval(this.#pollTimer);
      this.#pollTimer = null;
    }
    if (!this.#runtime || !this.#runtime.disk.enabled || !this.store.isUnlocked()) return;
    const pollMs = Math.max(MIN_POLL_SECS, this.#runtime.disk.pollSecs) * 1000;
    this.#pollTimer = setInterval(() => {
      if (!this.store.isUnlocked() || !this.#runtime?.disk.enabled) return;
      void this.syncNow().catch(() => undefined);
    }, pollMs);
    this.#pollTimer.unref?.();
  }

  async onVaultUnlocked(): Promise<void> {
    const rt = await this.ensureRuntimeLoaded().catch(() => null);
    if (rt?.disk.enabled) {
      this.startPollingIfEnabled();
    }
  }

  onVaultLocked(): void {
    this.stopTimers();
    this.#runtime = null;
  }

  notifyLocalMutation(): void {
    if (!this.#runtime?.disk.enabled || !this.store.isUnlocked()) return;
    this.#runtime.dirtyPush = true;
    if (this.#debounceTimer !== null) clearTimeout(this.#debounceTimer);
    this.#debounceTimer = setTimeout(() => {
      this.#debounceTimer = null;
      if (!this.store.isUnlocked() || !this.#runtime?.disk.enabled) return;
      void this.syncNow().catch(() => undefined);
    }, MUTATION_DEBOUNCE_MS);
    this.#debounceTimer.unref?.();
  }

  async getStatus(): Promise<SyncStatusResponse> {
    const unlockedRt = await this.ensureRuntimeLoaded().catch((error) => {
      const classified = classifySyncError(error);
      return { error: classified } as const;
    });

    if (unlockedRt && "error" in unlockedRt) {
      const disk = await this.readDiskConfig().catch(() => null);
      return {
        enabled: false,
        configured: Boolean(disk),
        ...(disk ? { vault_id: disk.vaultId, device_id: disk.deviceId, device_name: disk.deviceName, relays: disk.relaysPublic } : {}),
        queued_ops: 0,
        error: unlockedRt.error.raw,
        error_kind: unlockedRt.error.kind,
        error_friendly: unlockedRt.error.friendly,
      };
    }

    if (unlockedRt) {
      const { disk, cachedMeta, dirtyPush, lastError, relayLagObjects } = unlockedRt;
      const peers = cachedMeta
        ? serializeDevicesForPublic(cachedMeta.devices, disk.deviceId)
        : [
            {
              device_id: disk.deviceId,
              name: disk.deviceName,
              fingerprint: deviceFingerprint(disk.deviceId),
              is_self: true,
              added_at: disk.lastSyncAt ?? 0,
            },
          ];
      return {
        enabled: disk.enabled,
        configured: true,
        vault_id: disk.vaultId,
        device_id: disk.deviceId,
        device_name: disk.deviceName,
        relay_kind: disk.relaysPublic.map((r) => r.kind).join("+") || "fs",
        relays: disk.relaysPublic,
        poll_secs: disk.pollSecs,
        meta_version: disk.metaVersion,
        queued_ops: dirtyPush ? 1 : 0,
        ...(disk.lastSyncAt ? { last_sync_at: disk.lastSyncAt } : {}),
        peers,
        relay_lag_objects: relayLagObjects,
        ...(lastError
          ? {
              error: lastError.raw,
              error_kind: lastError.kind,
              error_friendly: lastError.friendly,
            }
          : {}),
      };
    }

    const disk = await this.readDiskConfig().catch(() => null);
    if (!disk) {
      return { enabled: false, configured: false, queued_ops: 0 };
    }
    return {
      enabled: disk.enabled,
      configured: true,
      vault_id: disk.vaultId,
      device_id: disk.deviceId,
      device_name: disk.deviceName,
      relay_kind: disk.relaysPublic.map((r) => r.kind).join("+") || "fs",
      relays: disk.relaysPublic,
      poll_secs: disk.pollSecs,
      meta_version: disk.metaVersion,
      queued_ops: 0,
      ...(disk.lastSyncAt ? { last_sync_at: disk.lastSyncAt } : {}),
    };
  }

  async listDevices(): Promise<{ peers: SyncPeerInfo[] }> {
    const rt = await this.ensureRuntimeLoaded();
    if (!rt) return { peers: [] };
    if (!rt.cachedMeta) {
      const dek = this.store.getDEKCopy();
      try {
        const remote = await this.pullHighestMeta(rt.relays, dek, rt.disk.vaultId);
        if (remote.meta) rt.cachedMeta = remote.meta;
      } catch {
        /* 无法连上中继时回退本机 */
      } finally {
        zeroBuffer(dek);
      }
    }
    const peers = rt.cachedMeta
      ? serializeDevicesForPublic(rt.cachedMeta.devices, rt.disk.deviceId)
      : [
          {
            device_id: rt.disk.deviceId,
            name: rt.disk.deviceName,
            fingerprint: deviceFingerprint(rt.disk.deviceId),
            is_self: true,
            added_at: this.#now(),
          },
        ];
    return { peers };
  }

  async enableSync(
    ctx: PluginContext,
    input: { device_name?: string; relays?: unknown[]; poll_secs?: number },
    options: { skipBiometric?: boolean; actor?: string } = {},
  ): Promise<SyncStatusResponse> {
    if (!this.store.isUnlocked()) {
      throw new Error("请先解锁密码库后再启用同步");
    }
    const deviceName = (input.device_name?.trim() || os.hostname() || "Mac").slice(0, 64);
    const rawRelays = Array.isArray(input.relays) ? input.relays : [];
    if (rawRelays.length === 0 || rawRelays.length > 2) {
      throw new Error("请至少配置 1 个中继（最多支持 2 个中继双写）");
    }
    const relays = rawRelays.map((r) => normalizeRelayConfig(r));
    const pollSecs = Math.max(MIN_POLL_SECS, Math.round(Number(input.poll_secs) || DEFAULT_POLL_SECS));

    await requireBiometricIfNeeded(ctx, "启用 PassVault 多设备加密同步", options.skipBiometric);

    const dek = this.store.getDEKCopy();
    try {
      const vaultId = this.store.getVaultId();
      if (!vaultId) throw new Error("vault not initialized");
      const existing = await this.ensureRuntimeLoaded().catch(() => null);
      const deviceId = existing?.disk.deviceId ?? randomUUID();
      const now = this.#now();

      const selfDevice: SyncDeviceRecord = {
        deviceId,
        name: deviceName,
        fingerprint: deviceFingerprint(deviceId),
        addedAt: now,
      };
      const meta: SyncMetaPayload = {
        format: "pvts-meta-v1",
        vaultId,
        metaVersion: (existing?.disk.metaVersion ?? 0) + 1,
        updatedAt: now,
        devices: [selfDevice],
      };

      const disk: SyncConfigDisk = {
        format: SYNC_CONFIG_FORMAT,
        enabled: true,
        vaultId,
        deviceId,
        deviceName,
        pollSecs,
        metaVersion: meta.metaVersion,
        seq: existing?.disk.seq ?? 0,
        lastSyncAt: now,
        relaysPublic: relays.map((r, i) => toPublicRelayInfo(r, i)),
        relaysEnvelope: { v: 1, alg: "aes-256-gcm", iv: "", tag: "", ciphertext: "" },
      };
      this.#runtime = {
        disk,
        relays,
        cachedMeta: meta,
        dirtyPush: true,
        relayLagObjects: relays.map(() => 0),
      };
      await this.persistDiskConfig(disk, relays, dek);
      await this.syncNow();
      this.startPollingIfEnabled();
      await this.store.appendAudit(
        options.actor ?? "com.mactool.ts.passvault/web",
        "sync.enable",
        deviceName,
        `relays=${relays.map((r) => r.kind).join("+")}`,
      );
      return this.getStatus();
    } finally {
      zeroBuffer(dek);
    }
  }

  private async pullHighestMeta(
    relays: SyncRelayConfig[],
    dek: Buffer,
    vaultId: string,
  ): Promise<{
    meta: SyncMetaPayload | null;
    presentPerRelay: boolean[];
    fetchErrors: number;
    errors: unknown[];
  }> {
    const mKey = metaSubkey(dek);
    let highest: SyncMetaPayload | null = null;
    const presentPerRelay: boolean[] = [];
    let fetchErrors = 0;
    const errors: unknown[] = [];

    try {
      for (let i = 0; i < relays.length; i += 1) {
        const driver = createRelayDriver(relays[i], i);
        try {
          const raw = await driver.getObject(META_FILE_KEY);
          if (!raw) {
            presentPerRelay.push(false);
            continue;
          }
          presentPerRelay.push(true);
          const env = JSON.parse(raw) as EncryptedEnvelope;
          const decoded = decryptJson<SyncMetaPayload>(mKey, metaAad(vaultId), env);
          if (decoded.vaultId !== vaultId) {
            throw new Error(`中继 ${i} 的数据 belongs to another vault (${decoded.vaultId})`);
          }
          if (!highest || decoded.metaVersion > highest.metaVersion) {
            highest = decoded;
          }
        } catch (error) {
          presentPerRelay.push(false);
          fetchErrors += 1;
          errors.push(error);
        }
      }
      return { meta: highest, presentPerRelay, fetchErrors, errors };
    } finally {
      zeroBuffer(mKey);
    }
  }

  syncNow(): Promise<SyncNowResult> {
    if (this.#inFlightSync) return this.#inFlightSync;
    const run = this.performSyncNow().finally(() => {
      if (this.#inFlightSync === run) this.#inFlightSync = null;
    });
    this.#inFlightSync = run;
    return run;
  }

  private async performSyncNow(): Promise<SyncNowResult> {
    const rt = await this.ensureRuntimeLoaded();
    if (!rt || !rt.disk.enabled) {
      throw new Error("尚未启用同步");
    }
    if (!this.store.isUnlocked()) {
      throw new Error("vault is locked");
    }

    const dek = this.store.getDEKCopy();
    const { disk, relays } = rt;
    const drivers = relays.map((r, i) => createRelayDriver(r, i));

    let pulledOps = 0;
    let pushedOps = 0;
    let applied = 0;
    let skipped = 0;
    let renamedConflicts = 0;
    let fetchErrors = 0;
    let rollbackDetected = false;
    const relayErrors: unknown[] = [];

    const mKey = metaSubkey(dek);
    const sKey = snapshotSubkey(dek);

    try {
      // 1) 从所有可达中继拉取最高版本 meta.enc.json
      const metaPull = await this.pullHighestMeta(relays, dek, disk.vaultId);
      fetchErrors += metaPull.fetchErrors;
      relayErrors.push(...metaPull.errors);

      // 若全部中继都读失败且尚未初始化过任何远端对象，检查是否因为全不可达
      const reachableMeta = metaPull.meta;
      if (reachableMeta && reachableMeta.metaVersion < (rt.cachedMeta?.metaVersion ?? 0)) {
        rollbackDetected = true;
        throw new Error(`检测到中继 meta.json 版本回退（rollback：远端 ${reachableMeta.metaVersion} < 本地 ${rt.cachedMeta?.metaVersion}）`);
      }

      const activeMeta: SyncMetaPayload = reachableMeta
        ? {
            ...reachableMeta,
            devices: reachableMeta.devices.map((d) => ({ ...d })),
          }
        : {
            format: "pvts-meta-v1",
            vaultId: disk.vaultId,
            metaVersion: Math.max(1, disk.metaVersion),
            updatedAt: this.#now(),
            devices: [
              {
                deviceId: disk.deviceId,
                name: disk.deviceName,
                fingerprint: deviceFingerprint(disk.deviceId),
                addedAt: this.#now(),
              },
            ],
          };

      const selfRecord = activeMeta.devices.find((d) => d.deviceId === disk.deviceId);
      if (selfRecord?.revokedAt) {
        this.stopTimers();
        throw new Error("本设备已被同步网格撤销（revoked），停止同步");
      }
      if (!selfRecord) {
        activeMeta.devices.push({
          deviceId: disk.deviceId,
          name: disk.deviceName,
          fingerprint: deviceFingerprint(disk.deviceId),
          addedAt: this.#now(),
        });
        activeMeta.metaVersion += 1;
        activeMeta.updatedAt = this.#now();
      }

      const revokedSet = new Set(
        activeMeta.devices.filter((d) => Boolean(d.revokedAt)).map((d) => d.deviceId),
      );

      // 2) 收集所有中继上已存在的非撤销设备快照，取每台设备最新 seq / updatedAt
      const keysPerRelay = new Map<number, Set<string>>();
      const bestSnapshots = new Map<string, { payload: SyncSnapshotPayload; rawEnvelopeText: string }>();

      for (const driver of drivers) {
        try {
          const keys = await driver.listKeys(SNAPSHOTS_DIR);
          keysPerRelay.set(driver.index, new Set(keys));
          for (const key of keys) {
            if (!key.endsWith(".enc.json")) continue;
            const peerId = path.basename(key, ".enc.json");
            if (peerId === disk.deviceId || revokedSet.has(peerId)) continue;
            const raw = await driver.getObject(key);
            if (!raw) continue;
            const env = JSON.parse(raw) as EncryptedEnvelope;
            const decoded = decryptJson<SyncSnapshotPayload>(sKey, snapshotAad(disk.vaultId, peerId), env);
            if (decoded.vaultId !== disk.vaultId) {
              throw new Error(`设备 ${peerId} 快照 belongs to another vault`);
            }
            const existing = bestSnapshots.get(peerId);
            if (
              !existing ||
              decoded.seq > existing.payload.seq ||
              (decoded.seq === existing.payload.seq && decoded.updatedAt > existing.payload.updatedAt)
            ) {
              bestSnapshots.set(peerId, { payload: decoded, rawEnvelopeText: raw });
            }
          }
        } catch (error) {
          fetchErrors += 1;
          relayErrors.push(error);
        }
      }

      // 3) 合并所有远端设备快照到本地 VaultStore
      for (const { payload } of bestSnapshots.values()) {
        pulledOps += Object.keys(payload.items).length + Object.keys(payload.tombstones).length;
        const mergeOutcome = await this.store.mergeRemoteState(
          payload.items,
          payload.tombstones,
          payload.deviceName || payload.deviceId,
        );
        applied += mergeOutcome.applied;
        skipped += mergeOutcome.skipped;
        renamedConflicts += mergeOutcome.renamedConflicts;
      }

      // 4) 准备最新 meta 与本机快照密文，并向所有中继推送与回填缺失对象
      disk.seq += 1;
      const now = this.#now();
      const snapshotData = this.store.exportSnapshotState();
      const selfSnapshot: SyncSnapshotPayload = {
        format: "pvts-snapshot-v1",
        vaultId: disk.vaultId,
        deviceId: disk.deviceId,
        deviceName: disk.deviceName,
        seq: disk.seq,
        updatedAt: now,
        items: snapshotData.items,
        tombstones: snapshotData.tombstones,
      };
      const metaRaw = JSON.stringify(encryptJson(mKey, metaAad(disk.vaultId), activeMeta));
      const selfSnapshotKey = `${SNAPSHOTS_DIR}/${disk.deviceId}.enc.json`;
      const selfSnapshotRaw = JSON.stringify(
        encryptJson(sKey, snapshotAad(disk.vaultId, disk.deviceId), selfSnapshot),
      );

      const expectedObjects = new Map<string, string>([
        [META_FILE_KEY, metaRaw],
        [selfSnapshotKey, selfSnapshotRaw],
      ]);
      for (const [peerId, { rawEnvelopeText }] of bestSnapshots.entries()) {
        expectedObjects.set(`${SNAPSHOTS_DIR}/${peerId}.enc.json`, rawEnvelopeText);
      }

      const relayLag = relays.map(() => 0);
      let succeededRelays = 0;

      for (const driver of drivers) {
        const existingKeys = keysPerRelay.get(driver.index);
        const objectsToWrite: Array<[string, string]> = [
          [META_FILE_KEY, metaRaw],
          [selfSnapshotKey, selfSnapshotRaw],
        ];
        // 对缺少任意其他设备快照的中继执行回填
        for (const [objKey, objBody] of expectedObjects.entries()) {
          if (objKey === META_FILE_KEY || objKey === selfSnapshotKey) continue;
          if (!existingKeys || !existingKeys.has(objKey)) {
            objectsToWrite.push([objKey, objBody]);
          }
        }

        let failedCount = 0;
        for (const [objKey, objBody] of objectsToWrite) {
          try {
            await driver.putObject(objKey, objBody);
            if (objKey === selfSnapshotKey || objKey === META_FILE_KEY) pushedOps += 1;
          } catch (error) {
            failedCount += 1;
            relayErrors.push(error);
          }
        }
        relayLag[driver.index] = failedCount;
        if (failedCount === 0) succeededRelays += 1;
      }

      if (succeededRelays === 0 && relayErrors.length > 0) {
        const classified = classifySyncError(relayErrors[0]);
        rt.lastError = classified;
        rt.relayLagObjects = relayLag;
        throw relayErrors[0] instanceof Error ? relayErrors[0] : new Error(classified.raw);
      }

      rt.cachedMeta = activeMeta;
      rt.relayLagObjects = relayLag;
      rt.dirtyPush = relayLag.some((n) => n > 0);
      disk.metaVersion = activeMeta.metaVersion;
      disk.lastSyncAt = now;

      if (relayLag.some((n) => n > 0) && relayErrors.length > 0) {
        rt.lastError = classifySyncError(relayErrors[0]);
      } else {
        delete rt.lastError;
      }
      await this.persistDiskConfig(disk, relays, dek);

      return {
        pulled_ops: pulledOps,
        pushed_ops: pushedOps,
        applied,
        skipped,
        renamed_conflicts: renamedConflicts,
        gaps: 0,
        fetch_errors: fetchErrors,
        seq_reuse_detected: false,
        rollback_detected: rollbackDetected,
        relay_lag_objects: relayLag,
        relay_degraded: relayLag.some((n) => n > 0),
        peers: serializeDevicesForPublic(activeMeta.devices, disk.deviceId),
      };
    } catch (error) {
      rt.lastError = classifySyncError(error);
      throw error;
    } finally {
      zeroBuffer(mKey);
      zeroBuffer(sKey);
      zeroBuffer(dek);
    }
  }

  async updateRelay(
    ctx: PluginContext,
    rawAction: Record<string, unknown>,
    options: { skipBiometric?: boolean; actor?: string } = {},
  ): Promise<SyncStatusResponse> {
    const rt = await this.ensureRuntimeLoaded();
    if (!rt || !rt.disk.enabled) throw new Error("尚未启用同步");
    const action = (rawAction.action && typeof rawAction.action === "object"
      ? rawAction.action
      : rawAction) as Record<string, unknown>;
    const kind = typeof action.kind === "string" ? action.kind.trim().toLowerCase() : "";

    const nextRelays = [...rt.relays];
    if (kind === "add") {
      if (nextRelays.length >= 2) throw new Error("最多仅支持同时配置 2 个中继");
      nextRelays.push(normalizeRelayConfig(action.relay));
    } else if (kind === "replace") {
      const idx = typeof action.index === "number" ? Math.floor(action.index) : 0;
      if (idx < 0 || idx >= nextRelays.length) throw new Error(`无效的中继下标：${idx}`);
      nextRelays[idx] = normalizeRelayConfig(action.relay);
    } else if (kind === "remove") {
      const idx = typeof action.index === "number" ? Math.floor(action.index) : -1;
      if (idx <= 0 || idx >= nextRelays.length) throw new Error("主中继（index 0）不可直接移除，请用 replace 替换");
      nextRelays.splice(idx, 1);
    } else {
      throw new Error(`不支持的中继更新动作：${kind || "（空）"}`);
    }

    await requireBiometricIfNeeded(ctx, "更新 PassVault 同步中继配置", options.skipBiometric);

    const dek = this.store.getDEKCopy();
    try {
      rt.relays = nextRelays;
      rt.relayLagObjects = nextRelays.map(() => 0);
      await this.persistDiskConfig(rt.disk, nextRelays, dek);
      await this.syncNow();
      await this.store.appendAudit(
        options.actor ?? "com.mactool.ts.passvault/web",
        "sync.relay_update",
        kind,
        `relays=${nextRelays.length}`,
      );
      return this.getStatus();
    } finally {
      zeroBuffer(dek);
    }
  }

  async removeDevice(
    ctx: PluginContext,
    deviceId: string,
    options: { skipBiometric?: boolean; actor?: string } = {},
  ): Promise<{ removed: boolean; device_id: string }> {
    const rt = await this.ensureRuntimeLoaded();
    if (!rt || !rt.disk.enabled) throw new Error("尚未启用同步");
    const targetId = deviceId.trim();
    if (!targetId) throw new Error("缺少 device_id");
    if (targetId === rt.disk.deviceId) throw new Error("不能撤销本机设备，如需退出请停用同步");

    await requireBiometricIfNeeded(ctx, "撤销同步设备", options.skipBiometric);

    const dek = this.store.getDEKCopy();
    const mKey = metaSubkey(dek);
    try {
      await this.syncNow().catch(() => undefined);
      const meta = rt.cachedMeta;
      if (!meta) throw new Error("无法加载同步设备列表");
      const target = meta.devices.find((d) => d.deviceId === targetId && !d.revokedAt);
      if (!target) throw new Error(`未找到可撤销设备：${targetId}`);

      target.revokedAt = this.#now();
      meta.metaVersion += 1;
      meta.updatedAt = this.#now();
      rt.disk.metaVersion = meta.metaVersion;

      const metaRaw = JSON.stringify(encryptJson(mKey, metaAad(rt.disk.vaultId), meta));
      let pushedAny = false;
      for (let i = 0; i < rt.relays.length; i += 1) {
        try {
          await createRelayDriver(rt.relays[i], i).putObject(META_FILE_KEY, metaRaw);
          pushedAny = true;
        } catch {
          /* 部分中继滞后会在下次 syncNow 对账 */
        }
      }
      if (!pushedAny) throw new Error("推送设备撤销记录失败，请检查中继连通性");
      await this.persistDiskConfig(rt.disk, rt.relays, dek);
      await this.store.appendAudit(
        options.actor ?? "com.mactool.ts.passvault/web",
        "sync.device_remove",
        target.name || targetId,
        targetId,
      );
      return { removed: true, device_id: targetId };
    } finally {
      zeroBuffer(mKey);
      zeroBuffer(dek);
    }
  }

  async generatePairingCode(
    ctx: PluginContext,
    options: { skipBiometric?: boolean; actor?: string } = {},
  ): Promise<{ code: string; vault_id: string }> {
    const rt = await this.ensureRuntimeLoaded();
    if (!rt || !rt.disk.enabled) throw new Error("请先启用同步后再生成配对码");

    await requireBiometricIfNeeded(ctx, "生成包含保险库密钥的同步配对码", options.skipBiometric);

    const dek = this.store.getDEKCopy();
    try {
      const payload: PairingCodePayload = {
        v: 1,
        vaultId: rt.disk.vaultId,
        dek: dekToBase64(dek),
        relays: rt.relays,
        pollSecs: rt.disk.pollSecs,
      };
      const encoded = Buffer.from(JSON.stringify(payload), "utf8").toString("base64url");
      await this.store.appendAudit(
        options.actor ?? "com.mactool.ts.passvault/web",
        "sync.code",
        rt.disk.vaultId,
        "生成新设备配对码",
      );
      return {
        code: `${PAIRING_PREFIX}${encoded}`,
        vault_id: rt.disk.vaultId,
      };
    } finally {
      zeroBuffer(dek);
    }
  }

  async joinWithPairingCode(
    ctx: PluginContext,
    input: { code: string; device_name?: string },
    options: { skipBiometric?: boolean; actor?: string } = {},
  ): Promise<{ joined: true; vault_id: string; item_count: number; status: SyncStatusResponse }> {
    if (await this.store.existsOnDisk()) {
      throw new Error("当前目录已存在密码库；如需通过配对码重新入网，请先备份并清理旧数据目录");
    }
    const payload = decodePairingCode(input.code);
    const deviceName = (input.device_name?.trim() || os.hostname() || "Mac").slice(0, 64);

    await requireBiometricIfNeeded(ctx, "使用配对码加入已有同步网格", options.skipBiometric);

    const dek = dekFromBase64(payload.dek);
    const mKey = metaSubkey(dek);
    const sKey = snapshotSubkey(dek);

    try {
      const metaPull = await this.pullHighestMeta(payload.relays, dek, payload.vaultId);
      const now = this.#now();
      const deviceId = randomUUID();
      const selfDevice: SyncDeviceRecord = {
        deviceId,
        name: deviceName,
        fingerprint: deviceFingerprint(deviceId),
        addedAt: now,
      };
      const meta: SyncMetaPayload = metaPull.meta
        ? {
            ...metaPull.meta,
            metaVersion: metaPull.meta.metaVersion + 1,
            updatedAt: now,
            devices: [...metaPull.meta.devices, selfDevice],
          }
        : {
            format: "pvts-meta-v1",
            vaultId: payload.vaultId,
            metaVersion: 1,
            updatedAt: now,
            devices: [selfDevice],
          };

      // 建立空壳 VaultStore，并拉取所有未撤销设备快照合并进来
      const initialState: VaultPlaintext = {
        version: 1,
        vaultId: payload.vaultId,
        nextNumericId: 1,
        items: {},
        tombstones: {},
      };
      await this.store.installExternalState(
        ctx,
        dek,
        initialState,
        options.actor ?? "com.mactool.ts.passvault/sync-join",
      );

      const disk: SyncConfigDisk = {
        format: SYNC_CONFIG_FORMAT,
        enabled: true,
        vaultId: payload.vaultId,
        deviceId,
        deviceName,
        pollSecs: payload.pollSecs,
        metaVersion: meta.metaVersion,
        seq: 0,
        lastSyncAt: now,
        relaysPublic: payload.relays.map((r, i) => toPublicRelayInfo(r, i)),
        relaysEnvelope: { v: 1, alg: "aes-256-gcm", iv: "", tag: "", ciphertext: "" },
      };
      this.#runtime = {
        disk,
        relays: payload.relays,
        cachedMeta: meta,
        dirtyPush: true,
        relayLagObjects: payload.relays.map(() => 0),
      };
      // 先将更新后含本机的 meta 写入中继，再调用 syncNow 合并所有 peer 快照并推本机快照
      const metaRaw = JSON.stringify(encryptJson(mKey, metaAad(payload.vaultId), meta));
      for (let i = 0; i < payload.relays.length; i += 1) {
        await createRelayDriver(payload.relays[i], i).putObject(META_FILE_KEY, metaRaw).catch(() => undefined);
      }
      await this.persistDiskConfig(disk, payload.relays, dek);
      await this.syncNow();
      this.startPollingIfEnabled();

      const status = await this.store.getStatus();
      return {
        joined: true,
        vault_id: payload.vaultId,
        item_count: status.itemCount ?? 0,
        status: await this.getStatus(),
      };
    } finally {
      zeroBuffer(mKey);
      zeroBuffer(sKey);
      zeroBuffer(dek);
    }
  }

  async disableSync(
    ctx: PluginContext,
    options: { skipBiometric?: boolean; actor?: string } = {},
  ): Promise<SyncStatusResponse> {
    await requireBiometricIfNeeded(ctx, "停用 PassVault 多设备同步", options.skipBiometric);
    this.stopTimers();
    this.#runtime = null;
    await rm(this.configPath, { force: true });
    await this.store.appendAudit(
      options.actor ?? "com.mactool.ts.passvault/web",
      "sync.disable",
      "sync",
      "停用本地同步（远端对象保留）",
    );
    return this.getStatus();
  }

  async dispose(): Promise<void> {
    this.stopTimers();
    this.#runtime = null;
  }
}
