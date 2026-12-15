# 密码库（纯 TypeScript 独立插件）

`com.mactool.ts.passvault`：100% 纯 TypeScript `extensionHost` 独立加密密码库插件，**零外部守护进程 / 二进制依赖**（不依赖 `pwbd.sock` 或 Rust `pwb-rust`），完全基于 Node.js 内置密码学（`node:crypto`）、MacTool 宿主能力（macOS Keychain `secrets.*` + `auth.biometric` Touch ID + 宿主审批 + 隐秘剪贴板 + `ui.dialog.*` + `ui.list` + 托管 WebView）构建，同时完整保留 **多设备端到端加密同步（`fs` 文件夹 + `S3` 兼容对象存储双写）** 与 **旧版 `com.mactool.feature.passvault` 一键无损迁移**。

## 架构与安全设计

```
Command Palette (Option+Shift+P) / 托管 WebView (Option+Command+P) / MCP 网关
                                │
        MacTool 宿主（原生 UI、审批浮窗、Keychain、Touch ID、统一 MCP 网关）
                                │  Content-Length JSON-RPC（pluginToken 隔离）
                        共享 Node Extension Host
                                │
                    TSPlugins/passvault/dist/index.mjs
       ├── vaultCrypto.ts     (AES-256-GCM / HKDF-SHA256 / scrypt / zeroBuffer)
       ├── vaultStore.ts      (vault.enc.json + audit.jsonl + settings.json + 自动锁定)
       ├── syncEngine.ts      (fs 文件夹 + S3 双写 / PVTS1 配对码 / 设备撤销)
       ├── s3Client.ts        (纯 TS AWS SigV4：支持 path-style & virtual-host-style)
       └── legacyMigration.ts (按需从 pwbd.sock + sync.json 迁移并自动隔离 ts-v1 前缀)
```

### 密钥与数据隔离
- **主密钥（DEK）**：32 字节随机密钥仅通过 `ctx.api.secrets.set/get` 保存在宿主管理的 macOS Keychain（`com.mactool.plugin.secret.com.mactool.ts.passvault` / `vault.dek`），`vault.enc.json` 与 `sync.enc.json` 磁盘仅保存 AES-256-GCM 密文（目录 `0700`，文件 `0600`）。
- **锁定态**：锁定或插件停用时立即 `zeroBuffer(dek)` 清零内存密钥与无头审批队列，拒绝一切读取与同步操作。
- **零明文泄漏**：`search` / `item-list` / `item-get` / `audit-tail` 与 WebView DOM 永远不含字段值；`resolve` 经宿主审批后仅写入 `concealed: true` 剪贴板（默认 30 秒 TTL）或 `0600` 临时文件（到期自动 `unlink`），只返回投放回执 `{ delivered: true, ... }`。

## 多设备端到端加密同步

- **fs 中继**：iCloud Drive / Syncthing / 本地共享文件夹（原子写 + 重命名），可在 WebView 中一键呼出原生文件夹选择框。
- **S3 兼容中继**：内置零依赖纯 TS AWS Signature Version 4 客户端，支持 SevenCow/Qiniu Kodo、Cloudflare R2、MinIO、阿里云 OSS（`virtual_host_style` 开关）。
- **双写备份与故障降级**：支持主/副最多 2 个中继同时写入；单中继离线时降级继续并上报 `relay_lag_objects` / `relay_degraded`，恢复后自动回填对账。
- **多设备入网与撤销**：Touch ID 确认生成 `PVTS1.` 配对码；新设备可直接通过配对码拉取加密元数据与快照加入网格；支持设备指纹核对与撤销。

## 从旧版 `com.mactool.feature.passvault` 迁移

1. 暂时保持旧版插件启用且已解锁；
2. 打开新版「密码库（TS）」点击 **「从旧版密码库迁移」**（首次引导页与「设置」页均有入口）；
3. 勾选「同时迁移同步中继配置」：插件会通过旧版 `resolve(destination:"file")` 在本地进程内安全读取每条密文字段并立即删除临时文件，**同步配置自动为 `fs.path` 与 `s3.prefix` 追加 `/ts-v1` 隔离前缀**，绝不污染旧版数据或同步对象；
4. 确认新版条目与同步均正常运行后，即可在 MacTool 插件管理页关闭旧版插件，彻底独立运行。

## 命令与 MCP 工具

- **热键**：`Option+Command+P` 打开主界面；`Option+Shift+P` 唤出命令面板快速搜索（可在 MacTool 设置中自定义覆盖）。
- **MCP 工具（共 7 个）**：`passvault_status`、`passvault_search`、`passvault_resolve`、`passvault_item_list`、`passvault_audit_tail`、`passvault_add_item`、`passvault_update_item`。

## 构建与测试

```bash
cd SDK/TypeScript/sdk && npm install --no-package-lock && npm run build
cd TSPlugins/passvault && npm install --no-package-lock
npm run typecheck && npm run build && npm test
```
