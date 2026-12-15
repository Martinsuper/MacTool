// MarkReview TS 插件单元测试：open / review 挂起+裁决（含真实文件写回）/
// inbox / status / open-file / save-file / 8 槽位钉位 / 取消与停用清理。
// 对象在 dist/index.mjs，须先 npm run build。

import assert from "node:assert/strict";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { test } from "node:test";

import { createMarkReviewPlugin, PIN_SLOTS } from "../dist/index.mjs";

const ID = "com.mactool.ts.markreview";
const cmd = (suffix) => plugin.commands[`${ID}.${suffix}`];

function makeCtx({ signal } = {}) {
  const calls = [];
  let winSeq = 0;
  const api = {
    ui: {
      openWebView: async (spec) => {
        calls.push(["openWebView", spec]);
        return { windowID: `win-${++winSeq}` };
      },
      postWebViewMessage: async (message) => {
        calls.push(["postWebViewMessage", message]);
        return { delivered: true };
      },
      closeWebView: async (windowID) => {
        calls.push(["closeWebView", windowID]);
        return { closed: true };
      },
      hud: async (input) => {
        calls.push(["hud", input]);
        return { shown: true };
      },
      openFileDialog: async () => ({ cancelled: true, paths: [] }),
      saveFileDialog: async () => ({ cancelled: true }),
    },
    storage: {
      kv: {
        get: async () => ({ found: false }),
        set: async () => ({ saved: true }),
      },
    },
    log: { debug() {}, info() {}, warn() {}, error() {} },
  };
  const ctx = {
    api,
    mactool: api,
    signal,
    commandID: "com.mactool.ts.markreview.test",
    checkCancellation() {
      if (signal?.aborted) {
        const err = new Error("操作已被取消");
        err.name = "AbortError";
        throw err;
      }
    },
  };
  return { ctx, calls };
}

let plugin;
function freshPlugin(options) {
  plugin = createMarkReviewPlugin(options);
  plugin.activate();
  return plugin;
}

async function waitFor(check, message = "条件未在期限内成立") {
  const deadline = Date.now() + 3000;
  while (Date.now() < deadline) {
    if (await check()) return;
    await new Promise((resolve) => setTimeout(resolve, 5));
  }
  throw new Error(message);
}

function tempMd(content) {
  const dir = mkdtempSync(path.join(tmpdir(), "markreview-ts-"));
  const file = path.join(dir, "doc.md");
  writeFileSync(file, content, "utf8");
  return { dir, file };
}

test("manifest：命令 ID 点分 kebab-case、视图/热键/MCP 与插件定义一致", async () => {
  const { readFile } = await import("node:fs/promises");
  const manifest = JSON.parse(await readFile(new URL("../manifest.json", import.meta.url), "utf8"));
  assert.equal(manifest.id, ID);
  assert.equal(manifest.version, "1.0.0");
  assert.deepEqual(manifest.execution, {
    mode: "extensionHost",
    entry: "dist/index.mjs",
    webviewRoot: "dist/web",
  });
  const ids = manifest.contributions.commands.map((c) => c.id);
  for (const id of ids) {
    assert.match(id, /^[a-z0-9]+(\.[a-z0-9-]+)+$/, `命令 ID 须为点分 kebab-case：${id}`);
    assert.ok(!id.includes("_"), `命令 ID 不得含下划线：${id}`);
  }
  const expected = [
    "open", "review", "inbox", "status",
    "get-document", "submit-review", "open-file", "save-file", "get-review-list",
    "focus-window", "get-pin-state", "set-pin", "pin-next", "set-expanded", "get-slot-occupancy",
  ].map((s) => `${ID}.${s}`);
  assert.deepEqual(ids, expected);
  const byId = new Map(manifest.contributions.commands.map((c) => [c.id, c]));
  assert.equal(byId.get(`${ID}.open`).mode, "view");
  assert.equal(byId.get(`${ID}.review`).mode, "view");
  assert.equal(byId.get(`${ID}.review`).timeoutMs, 1800000);
  assert.equal(byId.get(`${ID}.inbox`).mode, "view");
  assert.equal(byId.get(`${ID}.status`).mode, "noView");
  assert.deepEqual(manifest.contributions.hotkeys, [
    { command: `${ID}.open`, defaultShortcut: "Option+Command+M" },
  ]);
  assert.deepEqual(
    manifest.contributions.views.map((v) => [v.id, v.kind, v.entry, v.window.width, v.window.pinnable]),
    [
      ["review", "webview", "index.html", 1040, true],
      ["inbox", "webview", "inbox.html", 520, true],
    ],
  );
  assert.deepEqual(
    manifest.contributions.mcpTools.map((t) => [t.name, t.command]),
    [
      ["review_markdown", `${ID}.review`],
      ["open_markdown_file", `${ID}.open`],
    ],
  );
  assert.deepEqual(
    manifest.contributions.mcpTools[1].inputSchema.required,
    ["file_path"],
  );
  assert.deepEqual(
    manifest.capabilities.map((c) => c.id),
    [
      "ui.webview.open", "ui.webview.post-message", "ui.webview.close",
      "ui.dialog.open-file", "ui.dialog.save-file", "ui.hud",
      "storage.kv.get", "storage.kv.set",
    ],
  );
  // 插件定义注册的命令/MCP 与清单一致
  freshPlugin();
  assert.deepEqual(Object.keys(plugin.commands).sort(), [...expected].sort());
  assert.deepEqual(Object.keys(plugin.mcpTools).sort(), ["open_markdown_file", "review_markdown"]);
});

test("open：打开审阅页、推送文档，get-document/status 可查", async () => {
  freshPlugin();
  const { ctx, calls } = makeCtx();
  const opened = await cmd("open")({ content: "# 标题\n正文", title: "演示" }, ctx);
  assert.deepEqual(opened, { windowID: "win-1", label: "review-1", opened: true });

  const openCall = calls.find(([name]) => name === "openWebView");
  assert.equal(openCall[1].viewID, "review-1");
  assert.match(openCall[1].entry, /^index\.html\?label=review-1$/);
  const post = calls.find(([name]) => name === "postWebViewMessage");
  assert.equal(post[1].event, "document:opened");
  assert.equal(post[1].payload.content, "# 标题\n正文");
  assert.equal(post[1].payload.title, "演示");

  const doc = await cmd("get-document")({ label: "review-1" }, makeCtx().ctx);
  assert.equal(doc.content, "# 标题\n正文");
  assert.equal(doc.file_path, null);
  assert.equal(doc.request_id, null);

  const status = await cmd("status")({}, makeCtx().ctx);
  assert.deepEqual(status, { running: true, windows: ["review-1"], pending: 0 });
});

test("open：按 file_path 读取真实文件；无 content/file_path 时报错", async () => {
  freshPlugin();
  const { dir, file } = tempMd("# 文件内容\n");
  try {
    const opened = await cmd("open")({ file_path: file }, makeCtx().ctx);
    assert.equal(opened.opened, true);
    const doc = await cmd("get-document")({ label: opened.label }, makeCtx().ctx);
    assert.equal(doc.content, "# 文件内容\n");
    assert.equal(doc.file_path, file);
    await assert.rejects(cmd("open")({}, makeCtx().ctx), /必须提供 content 或 file_path 之一/);
    await assert.rejects(
      cmd("open")({ file_path: path.join(dir, "不存在.md") }, makeCtx().ctx),
      /无法读取文件/,
    );
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("review 批准：挂起后经 submit-review 唤醒并写回原文件", async () => {
  freshPlugin();
  const { dir, file } = tempMd("# 原始\n");
  try {
    const reviewCtx = makeCtx();
    const reviewPromise = cmd("review")({ file_path: file, title: "审批" }, reviewCtx.ctx);
    await waitFor(async () => (await cmd("status")({}, makeCtx().ctx)).pending === 1);

    const doc = await cmd("get-document")({ label: "review-1" }, makeCtx().ctx);
    assert.ok(doc.request_id, "应生成 request_id");
    assert.equal(doc.requestId, doc.request_id);
    const list = await cmd("get-review-list")({}, makeCtx().ctx);
    assert.equal(list[0].state, "待审阅");

    const submitCtx = makeCtx();
    const submitted = await cmd("submit-review")(
      {
        request_id: doc.request_id,
        status: "approved",
        content: "# 已通过的新内容\n",
        comment: null,
        file_path: file,
      },
      submitCtx.ctx,
    );
    assert.equal(submitted.resolved, true);
    assert.equal(submitted.label, "review-1");

    const result = await reviewPromise;
    assert.deepEqual(result, {
      status: "approved",
      content: "# 已通过的新内容\n",
      comment: null,
      file_path: file,
    });
    assert.equal(readFileSync(file, "utf8"), "# 已通过的新内容\n");
    assert.ok(submitCtx.calls.some(([name]) => name === "closeWebView"));

    const status = await cmd("status")({}, makeCtx().ctx);
    assert.deepEqual(status, { running: true, windows: [], pending: 0 });
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("review 提出修改：回传批注与内容，不写回文件", async () => {
  freshPlugin();
  const { dir, file } = tempMd("# 原始\n");
  try {
    const reviewPromise = cmd("review")({ content: "# 草稿\n", file_path: file }, makeCtx().ctx);
    await waitFor(async () => (await cmd("status")({}, makeCtx().ctx)).pending === 1);
    const doc = await cmd("get-document")({ label: "review-1" }, makeCtx().ctx);
    await cmd("submit-review")(
      { requestId: doc.requestId, status: "changes_requested", content: "# 改后\n", comment: "请调整措辞", file_path: file },
      makeCtx().ctx,
    );
    const result = await reviewPromise;
    assert.deepEqual(result, {
      status: "changes_requested",
      content: "# 改后\n",
      comment: "请调整措辞",
      file_path: file,
    });
    assert.equal(readFileSync(file, "utf8"), "# 原始\n");
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("review 超时：拒绝并清理挂起状态", async () => {
  freshPlugin({ reviewTimeoutMs: 30 });
  const promise = cmd("review")({ content: "x" }, makeCtx().ctx);
  await assert.rejects(promise, (err) => err.name === "TimeoutError" && /超时/.test(err.message));
  const status = await cmd("status")({}, makeCtx().ctx);
  assert.deepEqual(status, { running: true, windows: [], pending: 0 });
});

test("review 取消：ctx.signal 触发后拒绝并清理", async () => {
  freshPlugin();
  const controller = new AbortController();
  const { ctx } = makeCtx({ signal: controller.signal });
  const promise = cmd("review")({ content: "x" }, ctx);
  await waitFor(async () => (await cmd("status")({}, makeCtx().ctx)).pending === 1);
  controller.abort();
  await assert.rejects(promise, (err) => err.name === "AbortError");
  const status = await cmd("status")({}, makeCtx().ctx);
  assert.equal(status.pending, 0);
  assert.deepEqual(status.windows, []);
});

test("submit-review：未知 request_id 报错", async () => {
  freshPlugin();
  await assert.rejects(
    cmd("submit-review")({ request_id: "rev-不存在", status: "approved", content: "x" }, makeCtx().ctx),
    /未找到该 request_id 对应的待审阅请求/,
  );
});

test("inbox：打开列表窗口，重复打开复用同一窗口；列表条目可聚焦", async () => {
  freshPlugin();
  const first = makeCtx();
  const a = await cmd("inbox")({}, first.ctx);
  assert.deepEqual(a, { windowID: "win-1", label: "inbox", opened: true });
  const b = await cmd("inbox")({}, makeCtx().ctx);
  assert.equal(b.windowID, "win-1");
  assert.equal(first.calls.filter(([n]) => n === "openWebView").length, 1);

  await cmd("open")({ content: "# 待审\n" }, makeCtx().ctx);
  const list = await cmd("get-review-list")({}, makeCtx().ctx);
  assert.equal(list.length, 1);
  assert.equal(list[0].label, "review-1");
  assert.equal(list[0].state, "预览中");
  assert.equal(list[0].pinned, false);
  assert.ok(typeof list[0].waiting_secs === "number");

  const focusCtx = makeCtx();
  const focused = await cmd("focus-window")({ label: "review-1" }, focusCtx.ctx);
  assert.equal(focused.focused, true);
  assert.equal(focused.label, "review-1");
  assert.ok(focusCtx.calls.some(([n, m]) => n === "postWebViewMessage" && m.event === "focus"));

  const status = await cmd("status")({}, makeCtx().ctx);
  assert.deepEqual(status.windows, ["inbox", "review-1"]);
});

test("open-file/save-file：真实本地文件读写并更新会话文档", async () => {
  freshPlugin();
  const { dir, file } = tempMd("# 磁盘内容\n");
  const other = path.join(dir, "另一篇.md");
  try {
    await cmd("open")({ content: "# 初始\n" }, makeCtx().ctx);
    const doc = await cmd("open-file")({ path: file, label: "review-1" }, makeCtx().ctx);
    assert.equal(doc.content, "# 磁盘内容\n");
    assert.equal(doc.file_path, file);
    assert.equal(doc.title, "doc.md");

    const saved = await cmd("save-file")({ path: other, file_path: other, content: "# 已保存\n", label: "review-1" }, makeCtx().ctx);
    assert.equal(saved.saved, true);
    assert.equal(readFileSync(other, "utf8"), "# 已保存\n");

    const after = await cmd("get-document")({ label: "review-1" }, makeCtx().ctx);
    assert.equal(after.content, "# 已保存\n");
    assert.equal(after.file_path, other);

    await assert.rejects(cmd("open-file")({ path: path.join(dir, "没有.md") }, makeCtx().ctx), /无法读取/);
    await assert.rejects(cmd("save-file")({ path: other }, makeCtx().ctx), /必须提供 content/);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("8 槽位钉位：占用冲突、pin-next 轮换、展开状态与占用表", async () => {
  freshPlugin();
  assert.equal(PIN_SLOTS.length, 8);
  await cmd("open")({ content: "一", title: "甲" }, makeCtx().ctx);
  await cmd("open")({ content: "二", title: "乙" }, makeCtx().ctx);

  const initial = await cmd("get-pin-state")({ label: "review-1" }, makeCtx().ctx);
  assert.equal(initial.pinned, false);
  assert.equal(initial.slot, null);
  assert.equal(initial.request_id, null);

  const pinned = await cmd("set-pin")({ label: "review-1", slot: "top-right" }, makeCtx().ctx);
  assert.equal(pinned.pinned, true);
  assert.equal(pinned.slot, "top-right");

  await assert.rejects(
    cmd("set-pin")({ label: "review-2", slot: "top-right" }, makeCtx().ctx),
    /已被 review-1 占用/,
  );
  await assert.rejects(cmd("set-pin")({ label: "review-1", slot: "中间" }, makeCtx().ctx), /未知槽位/);

  const next = await cmd("pin-next")({ label: "review-2" }, makeCtx().ctx);
  assert.equal(next.pinned, true);
  assert.equal(next.slot, "top-left");

  const expanded = await cmd("set-expanded")({ label: "review-2", expanded: true }, makeCtx().ctx);
  assert.equal(expanded.expanded, true);

  const occupancy = await cmd("get-slot-occupancy")({}, makeCtx().ctx);
  assert.deepEqual(occupancy, [
    { slot: "top-right", label: "review-1", title: "甲" },
    { slot: "top-left", label: "review-2", title: "乙" },
  ]);

  // 与存量一致：已钉时 pin-next 取消钉位；slot=null 同样取消。
  const unpinned = await cmd("pin-next")({ label: "review-1" }, makeCtx().ctx);
  assert.equal(unpinned.pinned, false);
  assert.equal(unpinned.slot, null);
  const repinned = await cmd("set-pin")({ requestId: undefined, label: "review-1", slot: "top-right" }, makeCtx().ctx);
  assert.equal(repinned.pinned, true);
  const cleared = await cmd("set-pin")({ label: "review-1", slot: null }, makeCtx().ctx);
  assert.equal(cleared.pinned, false);
});

test("槽位占满时 pin-next 抛错没有空闲槽位", async () => {
  freshPlugin();
  for (let i = 0; i < PIN_SLOTS.length; i++) {
    await cmd("open")({ content: `${i}` }, makeCtx().ctx);
    await cmd("set-pin")({ label: `review-${i + 1}`, slot: PIN_SLOTS[i] }, makeCtx().ctx);
  }
  await cmd("open")({ content: "溢出" }, makeCtx().ctx);
  await assert.rejects(cmd("pin-next")({ label: `review-${PIN_SLOTS.length + 1}` }, makeCtx().ctx), /没有空闲槽位/);
  const occupancy = await cmd("get-slot-occupancy")({}, makeCtx().ctx);
  assert.equal(occupancy.length, 8);
});

test("deactivate：拒绝残留挂起请求并清空状态，重新激活可恢复", async () => {
  freshPlugin();
  const promise = cmd("review")({ content: "x" }, makeCtx().ctx);
  await waitFor(async () => (await cmd("status")({}, makeCtx().ctx)).pending === 1);
  plugin.deactivate();
  await assert.rejects(promise, /插件已停用/);
  const stopped = await cmd("status")({}, makeCtx().ctx);
  assert.deepEqual(stopped, { running: false, windows: [], pending: 0 });
  await assert.rejects(cmd("open")({ content: "x" }, makeCtx().ctx), /插件未激活/);

  plugin.activate();
  const running = await cmd("status")({}, makeCtx().ctx);
  assert.equal(running.running, true);
});
