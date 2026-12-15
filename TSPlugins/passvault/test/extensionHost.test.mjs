// 真实 Runtime/ExtensionHost 端到端测试：spawn 真实 dist/host.mjs 加载本插件
// dist/index.mjs，数据目录仅经 MACTOOL_PASSVAULT_DATA_DIR（临时目录）注入，
// 钥匙串/生物识别/剪贴板/审批/视图/WebView/存储 KV 全部经宿主能力通道由本测试
// 模拟应答，不启动任何 pwbd.sock（纯 TS 独立版零守护进程依赖）。
//
// 前置：Runtime/ExtensionHost/dist/host.mjs 与本插件 dist/index.mjs 必须已构建；
// 缺失时直接断言失败（绝不skip 掩盖未构建）。

import assert from "node:assert/strict";
import {
  existsSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  statSync,
  unlinkSync,
} from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";

import { HOST_BIN, HostClient, operationContext } from "../../../Runtime/ExtensionHost/test/harness.mjs";

const PLUGIN_ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const PLUGIN_ID = "com.mactool.ts.passvault";
const PREFIX = `${PLUGIN_ID}.`;
const PW_SENTINEL = "E2E-HOST-PW-SENTINEL-5c81";
const EXPECTED_MCP_TOOLS = [
  "passvault_add_item",
  "passvault_audit_tail",
  "passvault_item_list",
  "passvault_resolve",
  "passvault_search",
  "passvault_status",
  "passvault_update_item",
];

test("真实 Extension Host 端到端：纯 TS 密码库全链路（无 pwbd.sock）", async () => {
  assert.ok(existsSync(HOST_BIN), `Extension Host 未构建（${HOST_BIN}），请先在 Runtime/ExtensionHost 执行 npm run build`);
  const pluginEntry = path.join(PLUGIN_ROOT, "dist", "index.mjs");
  assert.ok(existsSync(pluginEntry), `插件未构建（${pluginEntry}），请先在 TSPlugins/passvault 执行 npm run build`);

  const manifest = JSON.parse(readFileSync(path.join(PLUGIN_ROOT, "manifest.json"), "utf8"));
  assert.ok(
    Array.isArray(manifest.contributions.menus) && manifest.contributions.menus.length > 0,
    "manifest 应声明 contributions.menus 菜单项",
  );
  const declaredCommandIDs = new Set(manifest.contributions.commands.map((c) => c.id));
  for (const menu of manifest.contributions.menus) {
    assert.ok(
      declaredCommandIDs.has(menu.command),
      `菜单项引用的命令 ${menu.command} 应在 contributions.commands 中声明`,
    );
  }
  const granted = [
    ...new Set([
      ...manifest.capabilities.map((c) => c.id),
      "storage.kv.delete",
      "storage.kv.list",
      "ui.toast",
      "secrets.delete",
    ]),
  ];

  const dataDir = mkdtempSync(path.join(tmpdir(), "passvault-host-e2e-"));
  const relayDir = mkdtempSync(path.join(tmpdir(), "passvault-host-relay-"));
  const state = {
    secrets: new Map(),
    kv: new Map(),
    clipboardWrites: [],
    approvalApproved: true,
    biometricOk: true,
    renderCalls: [],
    updateCalls: [],
    resolveFilePath: undefined,
  };

  // 仅经临时数据目录环境变量把宿主子进程指向隔离目录；并确保不残留旧版 socket 配置。
  const previousDataDir = process.env.MACTOOL_PASSVAULT_DATA_DIR;
  const previousSocket = process.env.MACTOOL_PASSVAULT_SOCKET;
  process.env.MACTOOL_PASSVAULT_DATA_DIR = dataDir;
  delete process.env.MACTOOL_PASSVAULT_SOCKET;

  const client = new HostClient();
  // HostClient spawn 已继承当前 env；构造后恢复本进程环境，避免污染同进程其它用例。
  if (previousDataDir === undefined) delete process.env.MACTOOL_PASSVAULT_DATA_DIR;
  else process.env.MACTOOL_PASSVAULT_DATA_DIR = previousDataDir;
  if (previousSocket !== undefined) process.env.MACTOOL_PASSVAULT_SOCKET = previousSocket;

  const TOKEN = "token-passvault-host-e2e";
  client.inboundHandlers["extHost.inbound.capability"] = (params) => {
    const { capabilityID, input } = params.request;
    let output;
    switch (capabilityID) {
      case "secrets.get":
        output = state.secrets.has(input.key)
          ? { found: true, value: state.secrets.get(input.key) }
          : { found: false };
        break;
      case "secrets.set":
        state.secrets.set(input.key, input.value);
        output = { saved: true };
        break;
      case "secrets.delete":
        output = { deleted: state.secrets.delete(input.key) };
        break;
      case "auth.biometric":
        output = state.biometricOk
          ? { authenticated: true }
          : { authenticated: false, error: "模拟生物识别失败" };
        break;
      case "clipboard.write":
        state.clipboardWrites.push(input);
        output = { written: true, changeCount: state.clipboardWrites.length };
        break;
      case "ui.approval.request":
        output = { approved: state.approvalApproved };
        break;
      case "ui.view.render":
        state.renderCalls.push(input);
        output = { viewSessionID: "e2e-view-1" };
        break;
      case "ui.view.update":
        state.updateCalls.push(input);
        output = { updated: true };
        break;
      case "ui.webview.open":
        output = { windowID: "e2e-win-1" };
        break;
      case "ui.webview.post-message":
        output = { delivered: true };
        break;
      case "ui.webview.close":
        output = { closed: true };
        break;
      case "ui.hud":
        output = { shown: true };
        break;
      case "ui.toast":
        output = { shown: true };
        break;
      case "storage.kv.get":
        output = state.kv.has(input.key)
          ? { found: true, value: state.kv.get(input.key) }
          : { found: false };
        break;
      case "storage.kv.set":
        state.kv.set(input.key, input.value);
        output = { saved: true };
        break;
      case "storage.kv.delete":
        output = { deleted: state.kv.delete(input.key) };
        break;
      case "storage.kv.list":
        output = { keys: [...state.kv.keys()].filter((k) => !input.prefix || k.startsWith(input.prefix)) };
        break;
      default:
        throw new Error(`unexpected capability: ${capabilityID}`);
    }
    return { operationID: "e2e-cap-op", output };
  };

  const execCommand = (suffix, input, operationID) =>
    client.request(
      "extHost.command.execute",
      {
        pluginID: PLUGIN_ID,
        context: operationContext({ operationID, generation: "gen-1" }),
        commandID: `${PREFIX}${suffix}`,
        input,
      },
      30_000,
    );
  const capsSince = (mark) =>
    client.inbound
      .slice(mark)
      .filter((c) => c.method === "extHost.inbound.capability")
      .map((c) => c.params.request.capabilityID);

  try {
    const init = await client.request("extHost.initialize", {
      hostSessionID: "session-passvault-host-e2e",
      protocolVersion: 1,
    });
    assert.equal(init.runtime, "node");

    const loaded = await client.request("extHost.plugin.load", {
      pluginID: PLUGIN_ID,
      pluginVersion: "1.0.0",
      entryPath: pluginEntry,
      packageDir: PLUGIN_ROOT,
      dataDir,
      pluginToken: TOKEN,
      grantedCapabilities: granted,
      webviewRoot: path.join(PLUGIN_ROOT, "dist", "web"),
    });
    assert.deepEqual(
      [...loaded.commandIDs].sort(),
      manifest.contributions.commands.map((c) => c.id).sort(),
      "加载的命令集应与 manifest 一致",
    );
    assert.deepEqual([...loaded.mcpTools].sort(), EXPECTED_MCP_TOOLS, "应核对 7 个 MCP 工具");

    const activated = await client.request("extHost.plugin.activate", {
      pluginID: PLUGIN_ID,
      generation: "gen-1",
      pluginToken: TOKEN,
      grantedCapabilities: granted,
    });
    assert.equal(activated.generation, "gen-1");

    // status：needsSetup=true（临时数据目录为空库）
    const status0 = await execCommand("status", {}, "op-host-status0");
    assert.equal(status0.output.needsSetup, true);
    assert.equal(status0.output.engine, "pure-ts");
    assert.equal(status0.output.dataDir, dataDir);

    // vault-init：经模拟钥匙串 secrets.set + auth.biometric 建库
    let mark = client.inbound.length;
    const initOut = await execCommand("vault-init", {}, "op-host-init");
    assert.equal(initOut.output.needsSetup, false);
    assert.equal(initOut.output.locked, false);
    assert.ok(capsSince(mark).includes("secrets.set"), "建库应经能力通道写钥匙串 DEK");
    assert.ok(state.secrets.has("vault.dek"), "模拟钥匙串应持有 DEK 条目");
    assert.equal(state.secrets.get("vault.dek").length, 44, "DEK Base64（32 字节）长度应为 44");

    // item-add：只回 {id,uid,title}，不回显口令
    const added = await execCommand(
      "item-add",
      {
        title: "GitHub",
        username: "alice@example.com",
        url: "https://github.com",
        tags: ["dev"],
        password: PW_SENTINEL,
      },
      "op-host-add",
    );
    assert.equal(added.output.title, "GitHub");
    assert.ok(added.output.id !== undefined && added.output.uid, "item-add 应返回 id/uid");
    assert.ok(!JSON.stringify(added.output).includes(PW_SENTINEL));
    const itemId = added.output.id;

    // search：零明文
    const searchOut = await execCommand("search", { query: "git" }, "op-host-search");
    assert.equal(searchOut.output.length, 1);
    assert.equal(searchOut.output[0].title, "GitHub");
    assert.ok(!JSON.stringify(searchOut.output).includes(PW_SENTINEL), "search 不应含口令明文");

    // quick-search：ui.view.render 出列表，视图序列化零明文
    mark = client.inbound.length;
    const quick = await execCommand("quick-search", { query: "git" }, "op-host-quick");
    assert.equal(quick.output.count, 1);
    assert.equal(quick.output.viewSessionID, "e2e-view-1");
    assert.ok(!JSON.stringify(quick.output).includes(PW_SENTINEL));
    assert.ok(capsSince(mark).includes("ui.view.render"));
    assert.equal(state.renderCalls.length, 1);
    assert.ok(!JSON.stringify(state.renderCalls[0]).includes(PW_SENTINEL), "渲染视图不应含口令明文");

    // ui.event(searchChanged)：经 ui.view.update 刷新过滤结果
    mark = client.inbound.length;
    const uiSearch = await client.request(
      "extHost.ui.event",
      {
        pluginID: PLUGIN_ID,
        viewSessionID: "e2e-view-1",
        event: { kind: "searchChanged", query: "git" },
      },
      30_000,
    );
    assert.equal(uiSearch.handled, true);
    assert.ok(capsSince(mark).includes("ui.view.update"), "searchChanged 应触发 ui.view.update");
    assert.ok(state.updateCalls.length >= 1);
    assert.ok(!JSON.stringify(state.updateCalls.at(-1)).includes(PW_SENTINEL));

    // ui.event(copy-password)：审批通过后隐秘剪贴板投放
    state.approvalApproved = true;
    const clipboardBefore = state.clipboardWrites.length;
    const uiCopy = await client.request(
      "extHost.ui.event",
      {
        pluginID: PLUGIN_ID,
        viewSessionID: "e2e-view-1",
        event: {
          kind: "actionTriggered",
          actionID: "copy-password",
          itemID: String(itemId),
          values: { itemID: String(itemId), field: "password", title: "GitHub" },
        },
      },
      30_000,
    );
    assert.equal(uiCopy.handled, true);
    assert.equal(state.clipboardWrites.length, clipboardBefore + 1, "copy-password 应写入剪贴板一次");
    const copiedWrite = state.clipboardWrites.at(-1);
    assert.equal(copiedWrite.text, PW_SENTINEL);
    assert.equal(copiedWrite.concealed, true, "口令投放应使用隐秘模式");

    // resolve 批准 -> 隐秘剪贴板（回执零明文）
    state.approvalApproved = true;
    const approved = await execCommand(
      "resolve",
      { ref: `pv://${itemId}#password`, caller: "mcp-e2e" },
      "op-host-resolve-ok",
    );
    assert.equal(approved.output.delivered, true);
    assert.equal(approved.output.destination, "clipboard");
    assert.ok(!JSON.stringify(approved.output).includes(PW_SENTINEL), "resolve 回执不应含明文");
    assert.equal(state.clipboardWrites.at(-1).text, PW_SENTINEL);
    assert.equal(state.clipboardWrites.at(-1).concealed, true);

    // resolve 拒绝 -> delivered:false 且不投放
    state.approvalApproved = false;
    const writesBeforeReject = state.clipboardWrites.length;
    const rejected = await execCommand(
      "resolve",
      { ref: `pv://${itemId}#password`, caller: "mcp-e2e" },
      "op-host-resolve-no",
    );
    assert.deepEqual(rejected.output, { delivered: false, reason: "rejected" });
    assert.equal(state.clipboardWrites.length, writesBeforeReject, "拒绝时不应投放剪贴板");

    // resolve destination:file -> 0600 临时文件含口令、回执零明文
    state.approvalApproved = true;
    const fileOut = await execCommand(
      "resolve",
      { ref: `pv://${itemId}#password`, caller: "mcp-e2e", destination: "file" },
      "op-host-resolve-file",
    );
    assert.equal(fileOut.output.delivered, true);
    assert.equal(fileOut.output.destination, "file");
    assert.ok(fileOut.output.path, "file 投放应返回临时路径");
    state.resolveFilePath = fileOut.output.path;
    assert.ok(!JSON.stringify(fileOut.output).includes(PW_SENTINEL));
    assert.equal(readFileSync(fileOut.output.path, "utf8"), PW_SENTINEL);
    assert.equal(statSync(fileOut.output.path).mode & 0o777, 0o600, "投放临时文件应为 0600");

    // sync-enable + sync-now（fs 中继到临时 relay 目录）
    const syncEnabled = await execCommand(
      "sync-enable",
      {
        device_name: "HostE2EDevice",
        relays: [{ kind: "fs", path: relayDir }],
        poll_secs: 3600,
        skipBiometric: true,
      },
      "op-host-sync-enable",
    );
    assert.equal(syncEnabled.output.enabled, true);
    assert.ok(!JSON.stringify(syncEnabled.output).includes(PW_SENTINEL));
    const syncNowOut = await execCommand("sync-now", {}, "op-host-sync-now");
    assert.equal(syncNowOut.output.relay_degraded, false);

    // 本段显式恢复「要求 Touch ID + 自动锁定」偏好以验证锁定语义（默认已改为免锁）
    await execCommand(
      "vault-settings",
      { requireBiometricOnUnlock: true, autoLockMinutes: 15 },
      "op-host-lock-prefs",
    );

    // lock 后拒绝读取；unlock（跳过生物识别开关）后恢复
    const lockedOut = await execCommand("lock", {}, "op-host-lock");
    assert.equal(lockedOut.output.locked, true);
    await assert.rejects(
      execCommand("search", { query: "git" }, "op-host-search-locked"),
      (err) => {
        assert.match(err.message, /locked|锁定/);
        return true;
      },
    );

    // 生物识别失败时 unlock 也应拒绝（开关语义经宿主能力验证）
    state.biometricOk = false;
    await assert.rejects(
      execCommand("unlock", {}, "op-host-unlock-denied"),
      (err) => {
        assert.match(err.message, /模拟生物识别失败|failed|失败/);
        return true;
      },
    );
    state.biometricOk = true;
    const unlockedOut = await execCommand("unlock", { skipBiometric: true }, "op-host-unlock");
    assert.equal(unlockedOut.output.locked, false);
    const searchAfter = await execCommand("search", { query: "git" }, "op-host-search-after");
    assert.equal(searchAfter.output.length, 1);

    // 免锁偏好：关闭 Touch ID 要求后，锁定状态在下一次命令调用时自动解锁
    await execCommand(
      "vault-settings",
      { requireBiometricOnUnlock: false, autoLockMinutes: 0 },
      "op-host-nolock-prefs",
    );
    const relocked = await execCommand("lock", {}, "op-host-relock");
    assert.equal(relocked.output.locked, true);
    const autoStatus = await execCommand("status", {}, "op-host-autounlock-status");
    assert.equal(autoStatus.output.locked, false, "免锁偏好下 status 应自动解锁");
    const searchNoLock = await execCommand("search", { query: "git" }, "op-host-search-nolock");
    assert.equal(searchNoLock.output.length, 1);

    // open：WebView 打开 + 状态推送
    mark = client.inbound.length;
    const opened = await execCommand("open", {}, "op-host-open");
    assert.equal(opened.output.windowID, "e2e-win-1");
    assert.deepEqual(capsSince(mark), ["ui.webview.open", "ui.webview.post-message"]);

    // settings 首开竞态：settings 后 status.requestedTab=settings；再 open 后回到 vault
    mark = client.inbound.length;
    const settingsOpened = await execCommand("settings", {}, "op-host-settings");
    assert.equal(settingsOpened.output.windowID, "e2e-win-1");
    assert.equal(settingsOpened.output.tab, "settings");
    assert.deepEqual(capsSince(mark), ["ui.webview.open", "ui.webview.post-message"]);
    const statusAfterSettings = await execCommand("status", {}, "op-host-status-after-settings");
    assert.equal(statusAfterSettings.output.requestedTab, "settings");

    mark = client.inbound.length;
    const openedVaultTab = await execCommand("open", {}, "op-host-open-vault-tab");
    assert.equal(openedVaultTab.output.windowID, "e2e-win-1");
    assert.equal(openedVaultTab.output.tab, "vault");
    assert.deepEqual(capsSince(mark), ["ui.webview.open", "ui.webview.post-message"]);
    const statusAfterOpen = await execCommand("status", {}, "op-host-status-after-open");
    assert.equal(statusAfterOpen.output.requestedTab, "vault");

    // 干净停用并以 code 0 退出
    const deactivated = await client.request("extHost.plugin.deactivate", {
      pluginID: PLUGIN_ID,
      generation: "gen-1",
      reason: "disabled",
    });
    assert.deepEqual(deactivated, { generation: "gen-1", released: true, residuals: [] });
    client.endStdin();
    const exited = await client.waitExit(15_000);
    assert.equal(exited.code, 0, `host stderr=${client.stderrText}`);
  } finally {
    client.kill();
    if (state.resolveFilePath) {
      try {
        unlinkSync(state.resolveFilePath);
      } catch {
        /* deactivate 已清理或不存在 */
      }
    }
    if (previousDataDir === undefined) delete process.env.MACTOOL_PASSVAULT_DATA_DIR;
    else process.env.MACTOOL_PASSVAULT_DATA_DIR = previousDataDir;
    if (previousSocket !== undefined) process.env.MACTOOL_PASSVAULT_SOCKET = previousSocket;
    else delete process.env.MACTOOL_PASSVAULT_SOCKET;
    rmSync(dataDir, { recursive: true, force: true });
    rmSync(relayDir, { recursive: true, force: true });
  }
});
