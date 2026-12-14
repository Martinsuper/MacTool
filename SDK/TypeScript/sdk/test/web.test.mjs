import assert from "node:assert/strict";
import test from "node:test";

import {
  MacToolWebBridgeUnavailableError,
  createMacToolWebBridge,
  invoke,
  isMacToolHosted,
  mactool,
  on,
} from "../dist/web.mjs";

function fakeHostWindow(layout = "mactool-window") {
  const calls = [];
  const handlers = new Map();
  const injected = {
    async invoke(command, args) {
      calls.push(["invoke", command, args]);
      return { command, args };
    },
    on(event, handler) {
      calls.push(["on", event]);
      handlers.set(event, handler);
      return () => calls.push(["off", event]);
    },
  };
  const controls = {
    pin: (slot) => calls.push(["pin", slot]),
    unpin: () => calls.push(["unpin"]),
    expand: () => calls.push(["expand"]),
    close: () => calls.push(["close"]),
  };
  const dialog = {
    open: async (options) => {
      calls.push(["dialog.open", options]);
      return { cancelled: false, paths: ["/tmp/a.txt"] };
    },
    save: async (options) => {
      calls.push(["dialog.save", options]);
      return { cancelled: false, path: "/tmp/out.txt" };
    },
  };
  let win;
  if (layout === "mactool-window") {
    injected.window = controls;
    injected.dialog = dialog;
    win = { mactool: injected };
  } else if (layout === "toplevel") {
    win = { mactool: injected, ...controls, dialog };
  } else {
    injected.pin = controls.pin;
    injected.unpin = controls.unpin;
    injected.expand = controls.expand;
    injected.close = controls.close;
    injected.dialog = dialog;
    win = { mactool: injected };
  }
  return { win, calls, emit: (event, payload) => handlers.get(event)?.(payload) };
}

test("mactool-window 布局：invoke/on/pin/dialog 均转发到注入对象", async () => {
  const { win, calls, emit } = fakeHostWindow("mactool-window");
  const bridge = createMacToolWebBridge(win);
  assert.equal(bridge.isHosted, true);
  assert.equal(isMacToolHosted(win), true);

  assert.deepEqual(await bridge.invoke("query", { q: 1 }), {
    command: "query",
    args: { q: 1 },
  });

  let received;
  const off = bridge.on("progress", (payload) => {
    received = payload;
  });
  emit("progress", { pct: 50 });
  assert.deepEqual(received, { pct: 50 });
  off();
  assert.deepEqual(calls.at(-1), ["off", "progress"]);

  await bridge.pin("top-right");
  await bridge.unpin();
  await bridge.window.expand();
  await bridge.close();
  assert.deepEqual(calls.filter((c) => ["pin", "unpin", "expand", "close"].includes(c[0])), [
    ["pin", "top-right"],
    ["unpin"],
    ["expand"],
    ["close"],
  ]);

  assert.deepEqual(await bridge.openDialog({ title: "打开" }), {
    cancelled: false,
    paths: ["/tmp/a.txt"],
  });
  assert.deepEqual(await bridge.dialog.save({ defaultName: "out.txt" }), {
    cancelled: false,
    path: "/tmp/out.txt",
  });
});

test("顶层 window 控件布局（window.pin / window.dialog）同样可达", async () => {
  const { win, calls } = fakeHostWindow("toplevel");
  const bridge = createMacToolWebBridge(win);
  await bridge.pin();
  await bridge.dialog.open();
  assert.deepEqual(calls[0], ["pin", undefined]);
  assert.equal(calls[1][0], "dialog.open");
});

test("mactool.* 直挂布局同样可达", async () => {
  const { win } = fakeHostWindow("mactool-direct");
  const bridge = createMacToolWebBridge(win);
  await bridge.expand();
  assert.equal(bridge.isHosted, true);
});

test("非宿主浏览器环境：isHosted=false 且调用抛出清晰错误", async () => {
  const bridge = createMacToolWebBridge({});
  assert.equal(bridge.isHosted, false);
  assert.equal(isMacToolHosted({}), false);
  await assert.rejects(
    () => bridge.invoke("query"),
    (err) => {
      assert.ok(err instanceof MacToolWebBridgeUnavailableError);
      assert.match(err.message, /MacTool 托管 WebView/);
      assert.match(err.message, /window\.mactool/);
      return true;
    },
  );
  await assert.rejects(() => bridge.pin(), MacToolWebBridgeUnavailableError);
  await assert.rejects(() => bridge.openDialog(), MacToolWebBridgeUnavailableError);
  assert.throws(() => bridge.on("evt", () => {}), MacToolWebBridgeUnavailableError);
});

test("默认单例随调用时全局 window 解析（惰性绑定）", async () => {
  const previous = globalThis.window;
  try {
    delete globalThis.window;
    assert.equal(mactool.isHosted, false);
    await assert.rejects(() => invoke("query"), MacToolWebBridgeUnavailableError);

    const { win } = fakeHostWindow("mactool-window");
    globalThis.window = win;
    assert.equal(mactool.isHosted, true);
    assert.deepEqual(await invoke("suffix-command", { a: 2 }), {
      command: "suffix-command",
      args: { a: 2 },
    });
    const off = on("evt", () => {});
    off();
  } finally {
    if (previous === undefined) delete globalThis.window;
    else globalThis.window = previous;
  }
});
