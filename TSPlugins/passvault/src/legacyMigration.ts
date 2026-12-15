// 旧版 PassVault（com.mactool.feature.passvault / pwbd.sock + sync.json）一次性安全迁移工具。
//
// 安全与隔离约定：
//   - 仅在用户显式触发 legacy-probe / migrate-legacy 时临时连接旧版 pwbd.sock，
//     并在 finally 中立即关闭连接；日常运行零依赖旧插件；
//   - 严禁将任何明文口令、DEK、S3 access_key/secret_key 写入返回值、审计或日志；
//   - resolve destination:"file" 产出的 0600 临时文件在读入内存后于 finally 中立即 unlink；
//   - 迁移 sync.json 时自动为 fs.path 与 s3.prefix 追加 "/ts-v1"（可配置），与旧版 Rust
//     pv-sync 对象彻底隔离，避免互相覆盖或损坏；
//   - 绝不删除或修改旧版 vault.db 或 sync.json。

import { readFile, stat, unlink } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import type { PluginContext } from "@mactool/sdk";
import {
  LEGACY_PLUGIN_ID,
  PvIpcClient,
  PvIpcRemoteError,
  PvIpcUnavailableError,
} from "./pvIpcClient.js";
import {
  normalizeRelayConfig,
  toPublicRelayInfo,
  type PublicRelayInfo,
  type SyncEngine,
  type SyncRelayConfig,
} from "./syncEngine.js";
import type { VaultStore } from "./vaultStore.js";

export const LEGACY_DIR_ENV = "MACTOOL_PASSVAULT_LEGACY_DIR";
const LEGACY_RESOLVE_TIMEOUT_MS = 120_000;

export function resolveLegacyDataDir(options: {
  legacyDir?: string;
  env?: Record<string, string | undefined>;
  homeDir?: string;
} = {}): string {
  if (options.legacyDir?.trim()) return path.resolve(options.legacyDir.trim());
  const env = options.env ?? process.env;
  const fromEnv = env[LEGACY_DIR_ENV]?.trim();
  if (fromEnv) return path.resolve(fromEnv);
  const home = options.homeDir ?? os.homedir();
  return path.join(home, "Library", "Application Support", "MacTool-Data", "plugins", LEGACY_PLUGIN_ID);
}

export interface ParsedLegacySyncConfig {
  deviceName?: string;
  pollSecs: number;
  relays: SyncRelayConfig[];
  relaysPublic: PublicRelayInfo[];
}

function asObj(value: unknown): Record<string, unknown> | null {
  return value && typeof value === "object" && !Array.isArray(value)
    ? (value as Record<string, unknown>)
    : null;
}

function pickStr(rec: Record<string, unknown>, ...keys: string[]): string {
  for (const k of keys) {
    const v = rec[k];
    if (typeof v === "string" && v.trim().length > 0) return v.trim();
  }
  return "";
}

function isolateFsPath(originalPath: string, suffix: string): string {
  const cleanSuffix = suffix.replace(/^\/+|\/+$/g, "");
  const resolved = path.resolve(originalPath);
  if (!cleanSuffix) return resolved;
  if (path.basename(resolved) === cleanSuffix) return resolved;
  return path.join(resolved, cleanSuffix);
}

function isolateS3Prefix(originalPrefix: string | undefined, suffix: string): string {
  const cleanOrig = (originalPrefix ?? "").trim().replace(/^\/+|\/+$/g, "");
  const cleanSuffix = suffix.replace(/^\/+|\/+$/g, "");
  if (!cleanSuffix) return cleanOrig;
  if (!cleanOrig) return cleanSuffix;
  if (cleanOrig === cleanSuffix || cleanOrig.endsWith(`/${cleanSuffix}`)) return cleanOrig;
  return `${cleanOrig}/${cleanSuffix}`;
}

function convertSingleLegacyRelay(raw: unknown, prefixSuffix: string): SyncRelayConfig | null {
  const rec = asObj(raw);
  if (!rec) return null;

  // 兼容 Rust serde 枚举形态 { Fs: { path } } / { S3: { ... } }
  const fsInner = asObj(rec.Fs) ?? asObj(rec.fs);
  if (fsInner) {
    const fsPath = pickStr(fsInner, "path", "dir", "root");
    if (!fsPath) return null;
    return normalizeRelayConfig({ kind: "fs", path: isolateFsPath(fsPath, prefixSuffix) });
  }
  const s3Inner = asObj(rec.S3) ?? asObj(rec.s3);
  if (s3Inner) {
    return convertSingleLegacyRelay({ kind: "s3", ...s3Inner }, prefixSuffix);
  }

  const kindRaw = pickStr(rec, "kind", "type").toLowerCase();
  if (kindRaw === "fs") {
    const fsPath = pickStr(rec, "path", "dir", "root");
    if (!fsPath) return null;
    return normalizeRelayConfig({ kind: "fs", path: isolateFsPath(fsPath, prefixSuffix) });
  }
  if (kindRaw === "s3" || rec.bucket || rec.endpoint) {
    const endpoint = pickStr(rec, "endpoint");
    const region = pickStr(rec, "region") || "us-east-1";
    const bucket = pickStr(rec, "bucket");
    const prefix = isolateS3Prefix(typeof rec.prefix === "string" ? rec.prefix : "", prefixSuffix);
    const accessKey = pickStr(rec, "access_key", "accessKey", "access_key_id");
    const secretKey =
      typeof rec.secret_key === "string"
        ? rec.secret_key
        : typeof rec.secretKey === "string"
          ? rec.secretKey
          : typeof rec.secret_access_key === "string"
            ? rec.secret_access_key
            : "";
    const virtualHost = rec.virtual_host_style === true || rec.virtualHostStyle === true;
    if (!endpoint || !bucket || !accessKey || !secretKey) return null;
    return normalizeRelayConfig({
      kind: "s3",
      endpoint,
      region,
      bucket,
      prefix,
      access_key: accessKey,
      secret_key: secretKey,
      virtual_host_style: virtualHost,
    });
  }
  return null;
}

/**
 * 解析旧版 sync.json 并为中继路径/前缀追加隔离后缀（默认 "ts-v1"），
 * 确保纯 TS 同步对象不会污染旧版 Rust pv-sync 存储布局。
 */
export function parseLegacySyncJson(raw: unknown, prefixSuffix = "ts-v1"): ParsedLegacySyncConfig | null {
  const root = asObj(raw);
  if (!root) return null;

  const candidates: unknown[] = [];
  if (Array.isArray(root.relays)) {
    candidates.push(...root.relays);
  } else if (root.relay !== undefined) {
    candidates.push(root.relay);
  } else if (root.kind !== undefined || root.Fs !== undefined || root.S3 !== undefined || root.bucket !== undefined || root.path !== undefined) {
    candidates.push(root);
  }

  const relays: SyncRelayConfig[] = [];
  for (const item of candidates.slice(0, 2)) {
    const converted = convertSingleLegacyRelay(item, prefixSuffix);
    if (converted) relays.push(converted);
  }
  if (relays.length === 0) return null;

  const pollRaw = typeof root.poll_secs === "number" ? root.poll_secs : typeof root.pollSecs === "number" ? root.pollSecs : 300;
  const pollSecs = Math.max(5, Math.round(pollRaw || 300));
  const deviceName = pickStr(root, "device_name", "deviceName") || undefined;

  return {
    ...(deviceName ? { deviceName } : {}),
    pollSecs,
    relays,
    relaysPublic: relays.map((r, i) => toPublicRelayInfo(r, i)),
  };
}

export interface LegacyProbeResult {
  legacyDir: string;
  vaultDbExists: boolean;
  syncConfigExists: boolean;
  syncRelaysPublic: PublicRelayInfo[];
  daemonReachable: boolean;
  legacyLocked: boolean;
  legacyItemCount?: number;
  message: string;
}

async function fileExists(target: string): Promise<boolean> {
  try {
    const info = await stat(target);
    return info.isFile();
  } catch {
    return false;
  }
}

async function readLegacySyncPublic(legacyDir: string, prefixSuffix = "ts-v1"): Promise<{
  exists: boolean;
  parsed: ParsedLegacySyncConfig | null;
}> {
  const syncPath = path.join(legacyDir, "sync.json");
  if (!(await fileExists(syncPath))) return { exists: false, parsed: null };
  try {
    const text = await readFile(syncPath, "utf8");
    const json = JSON.parse(text) as unknown;
    return { exists: true, parsed: parseLegacySyncJson(json, prefixSuffix) };
  } catch {
    return { exists: true, parsed: null };
  }
}

export async function probeLegacySource(options: {
  socketPath?: string;
  legacyDir?: string;
  prefixSuffix?: string;
} = {}): Promise<LegacyProbeResult> {
  const legacyDir = resolveLegacyDataDir({ legacyDir: options.legacyDir });
  const vaultDbExists = await fileExists(path.join(legacyDir, "vault.db"));
  const syncInfo = await readLegacySyncPublic(legacyDir, options.prefixSuffix ?? "ts-v1");
  const relaysPublic = syncInfo.parsed?.relaysPublic ?? [];

  const client = new PvIpcClient({
    ...(options.socketPath ? { socketPath: options.socketPath } : {}),
    timeoutMs: 5_000,
  });

  try {
    const status = await client.request("status", {});
    const statusObj = asObj(status);
    const locked = statusObj?.locked === true;
    if (locked) {
      return {
        legacyDir,
        vaultDbExists,
        syncConfigExists: syncInfo.exists,
        syncRelaysPublic: relaysPublic,
        daemonReachable: true,
        legacyLocked: true,
        message: "检测到旧版守护进程运行中但已锁定，请先在旧版密码库窗口解锁后再执行迁移。",
      };
    }
    let itemCount: number | undefined;
    try {
      const listed = await client.request("item_list", { query: "" });
      const arr = Array.isArray(listed)
        ? listed
        : asObj(listed) && Array.isArray(asObj(listed)!.items)
          ? (asObj(listed)!.items as unknown[])
          : [];
      itemCount = arr.length;
    } catch {
      itemCount = undefined;
    }
    return {
      legacyDir,
      vaultDbExists,
      syncConfigExists: syncInfo.exists,
      syncRelaysPublic: relaysPublic,
      daemonReachable: true,
      legacyLocked: false,
      ...(itemCount !== undefined ? { legacyItemCount: itemCount } : {}),
      message: `已连接旧版密码库（已解锁${itemCount !== undefined ? `，共 ${itemCount} 个条目` : ""}），可一键迁移。`,
    };
  } catch (error) {
    if (error instanceof PvIpcRemoteError && error.message.toLowerCase().includes("locked")) {
      return {
        legacyDir,
        vaultDbExists,
        syncConfigExists: syncInfo.exists,
        syncRelaysPublic: relaysPublic,
        daemonReachable: true,
        legacyLocked: true,
        message: "旧版密码库当前已锁定，请先在旧版窗口解锁后再试。",
      };
    }
    if (error instanceof PvIpcUnavailableError || error instanceof Error) {
      return {
        legacyDir,
        vaultDbExists,
        syncConfigExists: syncInfo.exists,
        syncRelaysPublic: relaysPublic,
        daemonReachable: false,
        legacyLocked: false,
        message: vaultDbExists
          ? "检测到旧版 vault.db，但旧版守护进程 pwbd.sock 未运行或未启用；请先在 MacTool 中启用并解锁旧版密码库后点击迁移。"
          : "未检测到旧版密码库数据与守护进程（pwbd.sock）。",
      };
    }
    return {
      legacyDir,
      vaultDbExists,
      syncConfigExists: syncInfo.exists,
      syncRelaysPublic: relaysPublic,
      daemonReachable: false,
      legacyLocked: false,
      message: "未检测到运行中的旧版密码库。",
    };
  } finally {
    client.close();
  }
}

export interface MigrateLegacyOptions {
  socketPath?: string;
  legacyDir?: string;
  prefixSuffix?: string;
  includeSecrets?: boolean;
  includeSyncRelays?: boolean;
  conflictPolicy?: "skip" | "overwrite";
  skipBiometric?: boolean;
  deviceName?: string;
}

export interface MigrateLegacyResult {
  migratedItems: number;
  skippedItems: number;
  migratedFields: number;
  failedFields: number;
  syncMigrated: boolean;
  relayCount: number;
  warnings: string[];
}

function extractResolvedTempPath(result: unknown): string | undefined {
  const rec = asObj(result);
  if (!rec) return undefined;
  for (const key of ["path", "file", "file_path", "filePath"]) {
    const val = rec[key];
    if (typeof val === "string" && val.trim().length > 0) return val.trim();
  }
  return undefined;
}

function extractDirectSecretFallback(result: unknown): string | undefined {
  const rec = asObj(result);
  if (!rec) return undefined;
  for (const key of ["value", "text", "secret", "password"]) {
    const val = rec[key];
    if (typeof val === "string" && val.length > 0) return val;
  }
  return undefined;
}

export async function migrateFromLegacy(
  ctx: PluginContext,
  store: VaultStore,
  syncEngine: SyncEngine,
  options: MigrateLegacyOptions = {},
): Promise<MigrateLegacyResult> {
  const legacyDir = resolveLegacyDataDir({ legacyDir: options.legacyDir });
  const prefixSuffix = options.prefixSuffix ?? "ts-v1";
  const includeSecrets = options.includeSecrets !== false;
  const includeSyncRelays = options.includeSyncRelays !== false;
  const conflictPolicy = options.conflictPolicy === "overwrite" ? "overwrite" : "skip";

  const client = new PvIpcClient({
    ...(options.socketPath ? { socketPath: options.socketPath } : {}),
    timeoutMs: 30_000,
  });

  const warnings: string[] = [];
  let migratedItems = 0;
  let skippedItems = 0;
  let migratedFields = 0;
  let failedFields = 0;
  let syncMigrated = false;
  let relayCount = 0;

  try {
    // 先探测旧版守护进程：不可达/锁定时直接失败，绝不先创建新空库再报错留半截状态。
    let daemonStatus: Record<string, unknown> | null;
    try {
      daemonStatus = asObj(await client.request("status", {}, { timeoutMs: 5_000 }));
    } catch (error) {
      if (error instanceof PvIpcUnavailableError) {
        throw new Error(
          `旧版密码库守护进程不可达，尚未创建新库：请先在 MacTool「设置」中启用旧版「密码库」插件并打开其窗口解锁，然后重试迁移。原始错误：${error.message}`,
        );
      }
      throw error;
    }
    if (daemonStatus?.locked === true) {
      throw new Error("旧版密码库当前已锁定，请先在旧版密码库窗口通过 Touch ID 解锁后再点击迁移");
    }

    const status = await store.getStatus();
    if (status.needsSetup) {
      await store.initVault(ctx, {
        skipBiometric: options.skipBiometric,
        actor: "com.mactool.ts.passvault/migrate",
      });
    } else if (status.locked) {
      throw new Error("新版密码库当前处于锁定状态，请先解锁后再执行迁移");
    }

    const rawList = await client.request("item_list", { query: "" });
    const listArr = Array.isArray(rawList)
      ? rawList
      : asObj(rawList) && Array.isArray(asObj(rawList)!.items)
        ? (asObj(rawList)!.items as unknown[])
        : [];

    const existingItems = await store.listItems("");
    const existingByTitle = new Map(existingItems.map((item) => [item.title.toLowerCase(), item]));

    for (const rawMeta of listArr) {
      const meta = asObj(rawMeta);
      if (!meta) continue;
      const rawId = meta.id;
      const metaTitle = typeof meta.title === "string" ? meta.title.trim() : "";
      const selector =
        typeof rawId === "number" || typeof rawId === "string" ? String(rawId) : metaTitle;
      if (!selector) continue;

      let detail: Record<string, unknown>;
      try {
        const fetched = await client.request("item_get", { id_or_title: selector });
        detail = asObj(fetched) ?? meta;
      } catch (error) {
        const msg = error instanceof Error ? error.message : String(error);
        warnings.push(`读取条目「${metaTitle || selector}」详情失败：${msg}`);
        continue;
      }

      const title = (typeof detail.title === "string" ? detail.title.trim() : "") || metaTitle;
      if (!title) continue;

      const existingMatch = existingByTitle.get(title.toLowerCase());
      if (existingMatch && conflictPolicy === "skip") {
        skippedItems += 1;
        continue;
      }

      const username = typeof detail.username === "string" ? detail.username : undefined;
      const url = typeof detail.url === "string" ? detail.url : undefined;
      const notes = typeof detail.notes === "string" ? detail.notes : undefined;
      const tags = Array.isArray(detail.tags)
        ? detail.tags.filter((t): t is string => typeof t === "string" && t.trim().length > 0)
        : [];
      const rawFields = Array.isArray(detail.fields) ? detail.fields : [];

      const extractedFields: Array<{ name: string; value: string; sensitive: boolean }> = [];
      if (includeSecrets) {
        for (const f of rawFields) {
          const fieldRec = asObj(f);
          const fieldName = typeof fieldRec?.name === "string" ? fieldRec.name.trim() : "";
          if (!fieldName) continue;
          const itemRefId =
            typeof detail.id === "number" || typeof detail.id === "string"
              ? String(detail.id)
              : selector;
          try {
            const resolved = await client.request(
              "resolve",
              {
                ref: `pv://${itemRefId}#${fieldName}`,
                destination: "file",
                ttl: 15,
                caller: "mactool-plugin/ui",
              },
              { timeoutMs: LEGACY_RESOLVE_TIMEOUT_MS },
            );
            const tempPath = extractResolvedTempPath(resolved);
            let secretValue: string | undefined;
            if (tempPath) {
              try {
                secretValue = await readFile(tempPath, "utf8");
              } finally {
                await unlink(tempPath).catch(() => undefined);
              }
            } else {
              secretValue = extractDirectSecretFallback(resolved);
            }
            if (typeof secretValue === "string" && secretValue.length > 0) {
              extractedFields.push({
                name: fieldName,
                value: secretValue,
                sensitive: fieldRec?.sensitive !== false,
              });
              migratedFields += 1;
            } else {
              failedFields += 1;
              warnings.push(`条目「${title}」字段「${fieldName}」未返回可用密文或为空`);
            }
          } catch (error) {
            failedFields += 1;
            const msg = error instanceof Error ? error.message : String(error);
            warnings.push(`条目「${title}」字段「${fieldName}」导出失败：${msg}`);
          }
        }
      }

      if (existingMatch && conflictPolicy === "overwrite") {
        await store.updateItem(
          {
            idOrTitle: String(existingMatch.id),
            title,
            username: username ?? null,
            url: url ?? null,
            notes: notes ?? null,
            tags,
          },
          "com.mactool.ts.passvault/migrate",
        );
        for (const field of extractedFields) {
          await store.setField(
            String(existingMatch.id),
            field.name,
            field.value,
            field.sensitive,
            "com.mactool.ts.passvault/migrate",
          );
        }
        migratedItems += 1;
      } else {
        const created = await store.addItem(
          {
            title,
            username,
            url,
            notes,
            tags,
            fields: extractedFields,
          },
          "com.mactool.ts.passvault/migrate",
        );
        existingByTitle.set(title.toLowerCase(), {
          id: created.id,
          uid: created.uid,
          title: created.title,
          tags,
          ref: `pv://${created.id}`,
        });
        migratedItems += 1;
      }
    }
  } finally {
    client.close();
  }

  if (includeSyncRelays) {
    const syncPath = path.join(legacyDir, "sync.json");
    if (await fileExists(syncPath)) {
      try {
        const rawSyncText = await readFile(syncPath, "utf8");
        const parsedSync = parseLegacySyncJson(JSON.parse(rawSyncText), prefixSuffix);
        if (parsedSync) {
          const currentSyncStatus = await syncEngine.getStatus();
          if (!currentSyncStatus.enabled) {
            relayCount = parsedSync.relays.length;
            try {
              await syncEngine.enableSync(
                ctx,
                {
                  device_name: options.deviceName || parsedSync.deviceName || os.hostname(),
                  relays: parsedSync.relays,
                  poll_secs: parsedSync.pollSecs,
                },
                {
                  skipBiometric: options.skipBiometric,
                  actor: "com.mactool.ts.passvault/migrate",
                },
              );
              syncMigrated = true;
            } catch (syncError) {
              const postStatus = await syncEngine.getStatus();
              syncMigrated = postStatus.configured;
              const msg = syncError instanceof Error ? syncError.message : String(syncError);
              warnings.push(`同步中继配置已迁入（前缀已隔离为 ${prefixSuffix}），但首次远端同步暂未完成：${msg}`);
            }
          }
        }
      } catch (error) {
        const msg = error instanceof Error ? error.message : String(error);
        warnings.push(`读取或解析旧版 sync.json 失败：${msg}`);
      }
    }
  }

  await store.appendAudit(
    "com.mactool.ts.passvault/migrate",
    "migrate.legacy",
    "com.mactool.feature.passvault",
    `migrated=${migratedItems}, skipped=${skippedItems}, fields=${migratedFields}, failedFields=${failedFields}, syncMigrated=${syncMigrated}`,
  );

  return {
    migratedItems,
    skippedItems,
    migratedFields,
    failedFields,
    syncMigrated,
    relayCount,
    warnings,
  };
}
