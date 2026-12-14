import assert from "node:assert/strict";
import { existsSync, mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { test } from "node:test";
import { FIXTURES_DIR, HostClient, delay, operationContext } from "./harness.mjs";

const SESSION = "session-test-1";

async function initialize(client) {
  const result = await client.request("extHost.initialize", {
    hostSessionID: SESSION,
    protocolVersion: 1,
  });
  assert.equal(result.runtime, "node");
  assert.equal(result.protocolVersion, 1);
  return result;
}

async function loadPlugin(client, { pluginID, entry, token, dataDir }) {
  return client.request("extHost.plugin.load", {
    pluginID,
    pluginVersion: "1.0.0",
    entryPath: entry,
    packageDir: FIXTURES_DIR,
    dataDir,
    pluginToken: token,
    grantedCapabilities: ["ui.hud"],
  });
}

async function activatePlugin(client, pluginID, generation, token) {
  return client.request("extHost.plugin.activate", {
    pluginID,
    generation,
    pluginToken: token,
    grantedCapabilities: ["ui.hud"],
  });
}

test("two plugins load/activate in isolation; capability carries pluginToken and operation context", async () => {
  const client = new HostClient();
  const dataDir = mkdtempSync(path.join(tmpdir(), "mactool-alpha-"));
  try {
    await initialize(client);

    const alphaLoad = await loadPlugin(client, {
      pluginID: "com.example.alpha",
      entry: "alpha.mjs",
      token: "token-alpha",
      dataDir,
    });
    assert.deepEqual(alphaLoad, {
      loaded: true,
      commandIDs: ["com.example.alpha.ping", "com.example.alpha.boom", "com.example.alpha.wait", "com.example.alpha.leak"],
      mcpTools: ["alpha_echo"],
    });

    const betaLoad = await loadPlugin(client, {
      pluginID: "com.example.beta",
      entry: "beta.mjs",
      token: "token-beta",
      dataDir,
    });
    assert.deepEqual(betaLoad.commandIDs, ["com.example.beta.ping"]);

    const alphaAct = await activatePlugin(client, "com.example.alpha", "gen-1", "token-alpha");
    assert.equal(alphaAct.generation, "gen-1");
    assert.ok(alphaAct.commandIDs.includes("com.example.alpha.dynamic"));
    assert.ok(alphaAct.commandIDs.includes("com.example.alpha.ping"));

    const betaAct = await activatePlugin(client, "com.example.beta", "gen-1", "token-beta");
    assert.deepEqual(betaAct.commandIDs, ["com.example.beta.ping"]);

    // Health: active, RSS present.
    const health = await client.request("extHost.plugin.health", { pluginID: "com.example.alpha" });
    assert.equal(health.state, "active");
    assert.equal(health.generation, "gen-1");
    assert.equal(health.activeOperations, 0);
    assert.equal(typeof health.memoryRSSBytes, "number");
    assert.ok(health.memoryRSSBytes > 0);

    // Alpha ping round-trips through capability + settings + ui inbound calls.
    const ctx = operationContext({ operationID: "op-alpha-1", generation: "gen-1" });
    const result = await client.request("extHost.command.execute", {
      pluginID: "com.example.alpha",
      context: ctx,
      commandID: "com.example.alpha.ping",
      input: { q: "你好" },
    });
    assert.equal(result.operationID, "op-alpha-1");
    assert.deepEqual(result.streams, []);
    assert.equal(result.output.pluginID, "com.example.alpha");
    assert.deepEqual(result.output.echo, { q: "你好" });
    assert.equal(result.output.capabilityOutput.capabilityID, "ui.hud");
    assert.equal(result.output.settingsRevision, 3);

    const capabilityCall = client.inbound.find((c) => c.method === "extHost.inbound.capability");
    assert.ok(capabilityCall, "expected an inbound capability request");
    assert.equal(capabilityCall.params.pluginToken, "token-alpha");
    assert.equal(capabilityCall.params.request.capabilityID, "ui.hud");
    assert.equal(capabilityCall.params.request.context.operationID, "op-alpha-1");
    assert.equal(capabilityCall.params.request.context.generation, "gen-1");
    assert.equal(capabilityCall.params.request.context.sessionID, SESSION);
    assert.deepEqual(capabilityCall.params.request.input, { message: "你好 alpha" });

    const settingsCall = client.inbound.find((c) => c.method === "extHost.inbound.settingsSnapshot");
    assert.ok(settingsCall, "expected an inbound settingsSnapshot request");
    assert.equal(settingsCall.params.pluginToken, "token-alpha");
    assert.equal(settingsCall.params.request.route, "com.example.alpha");
    assert.equal(settingsCall.params.request.context.operationID, "op-alpha-1");

    const uiCall = client.inbound.find((c) => c.method === "extHost.inbound.uiUpdate");
    assert.ok(uiCall, "expected an inbound uiUpdate request");
    assert.equal(uiCall.params.pluginToken, "token-alpha");
    assert.equal(uiCall.params.viewSessionID, "view-1");
    assert.equal(uiCall.params.view.kind, "detail");

    // Beta is isolated: own token, own output.
    const betaResult = await client.request("extHost.command.execute", {
      pluginID: "com.example.beta",
      context: operationContext({ operationID: "op-beta-1", generation: "gen-1" }),
      commandID: "com.example.beta.ping",
      input: { x: 1 },
    });
    assert.equal(betaResult.output.pluginID, "com.example.beta");
    assert.equal(betaResult.output.beta, true);

    // Dynamic command registered during activate.
    const dyn = await client.request("extHost.command.execute", {
      pluginID: "com.example.alpha",
      context: operationContext({ operationID: "op-alpha-dyn", generation: "gen-1" }),
      commandID: "com.example.alpha.dynamic",
      input: {},
    });
    assert.deepEqual(dyn.output, { dynamic: true, pluginID: "com.example.alpha" });

    // Service invoke.
    const svc = await client.request("extHost.service.invoke", {
      pluginID: "com.example.alpha",
      context: operationContext({ operationID: "op-svc-1", generation: "gen-1" }),
      providerID: "com.example.alpha.provider",
      configurationID: "cfg-1",
      contractID: "com.example.alpha.contract",
      contractVersion: "1.0.0",
      methodID: "com.example.alpha.echo-method",
      input: { hello: "world" },
    });
    assert.deepEqual(svc.output, { serviceEcho: { hello: "world" } });

    // UI event routed to alpha's onUIEvent handler.
    const uiResult = await client.request("extHost.ui.event", {
      pluginID: "com.example.alpha",
      viewSessionID: "view-9",
      event: { kind: "searchChanged", query: "abc" },
    });
    assert.equal(uiResult.handled, true);
    assert.equal(uiResult.view.searchText, "abc");
    assert.equal(uiResult.view.id, "view-9");

    // Deactivate alpha, then EOF should still exit cleanly.
    const deact = await client.request("extHost.plugin.deactivate", {
      pluginID: "com.example.alpha",
      generation: "gen-1",
      reason: "disabled",
    });
    assert.deepEqual(deact, { generation: "gen-1", released: true, residuals: [] });
    assert.ok(existsSync(path.join(dataDir, "deactivated.txt")));
    assert.equal(readFileSync(path.join(dataDir, "deactivated.txt"), "utf8"), "disabled");
  } finally {
    client.kill();
  }
});

test("a throwing plugin command and a stray rejection do not crash the host", async () => {
  const client = new HostClient();
  try {
    await initialize(client);
    await loadPlugin(client, { pluginID: "com.example.alpha", entry: "alpha.mjs", token: "token-alpha", dataDir: FIXTURES_DIR });
    await loadPlugin(client, { pluginID: "com.example.beta", entry: "beta.mjs", token: "token-beta", dataDir: FIXTURES_DIR });
    await activatePlugin(client, "com.example.alpha", "gen-1", "token-alpha");
    await activatePlugin(client, "com.example.beta", "gen-1", "token-beta");

    await assert.rejects(
      client.request("extHost.command.execute", {
        pluginID: "com.example.alpha",
        context: operationContext({ operationID: "op-boom-1", generation: "gen-1" }),
        commandID: "com.example.alpha.boom",
        input: {},
      }),
      (err) => {
        assert.equal(err.rpcError.code, 1100);
        assert.equal(err.rpcError.data.kind, "businessFailure");
        assert.equal(err.rpcError.data.operationID, "op-boom-1");
        assert.equal(err.rpcError.data.outcome, "none");
        return true;
      },
    );

    // Stray unhandledRejection inside a command.
    const leak = await client.request("extHost.command.execute", {
      pluginID: "com.example.alpha",
      context: operationContext({ operationID: "op-leak-1", generation: "gen-1" }),
      commandID: "com.example.alpha.leak",
      input: {},
    });
    assert.deepEqual(leak.output, { leaked: true });
    await delay(150);

    // Host still alive; beta and alpha both keep working.
    const beta = await client.request("extHost.command.execute", {
      pluginID: "com.example.beta",
      context: operationContext({ operationID: "op-beta-2", generation: "gen-1" }),
      commandID: "com.example.beta.ping",
      input: {},
    });
    assert.equal(beta.output.beta, true);

    const dyn = await client.request("extHost.command.execute", {
      pluginID: "com.example.alpha",
      context: operationContext({ operationID: "op-alpha-2", generation: "gen-1" }),
      commandID: "com.example.alpha.dynamic",
      input: {},
    });
    assert.equal(dyn.output.dynamic, true);
    assert.match(client.stderrText, /unhandledRejection isolated/);
  } finally {
    client.kill();
  }
});

test("extHost.task.cancel cooperatively cancels a running operation", async () => {
  const client = new HostClient();
  try {
    await initialize(client);
    await loadPlugin(client, { pluginID: "com.example.alpha", entry: "alpha.mjs", token: "token-alpha", dataDir: FIXTURES_DIR });
    await activatePlugin(client, "com.example.alpha", "gen-1", "token-alpha");

    const ctx = operationContext({ operationID: "op-wait-1", generation: "gen-1" });
    const pending = client.request("extHost.command.execute", {
      pluginID: "com.example.alpha",
      context: ctx,
      commandID: "com.example.alpha.wait",
      input: {},
    });
    // Let the operation start, then cancel it.
    await delay(150);
    const health = await client.request("extHost.plugin.health", { pluginID: "com.example.alpha" });
    assert.equal(health.activeOperations, 1);

    const cancel = await client.request("extHost.task.cancel", {
      pluginID: "com.example.alpha",
      context: ctx,
      reason: "user cancelled",
    });
    assert.deepEqual(cancel, { operationID: "op-wait-1", ack: "accepted" });

    await assert.rejects(pending, (err) => {
      assert.equal(err.rpcError.code, 1004);
      assert.equal(err.rpcError.data.kind, "cancelled");
      assert.equal(err.rpcError.data.operationID, "op-wait-1");
      return true;
    });

    // Cancelling the finished operation reports alreadyFinished; unknown -> notFound.
    const again = await client.request("extHost.task.cancel", {
      pluginID: "com.example.alpha",
      context: ctx,
      reason: "again",
    });
    assert.equal(again.ack, "alreadyFinished");

    const unknown = await client.request("extHost.task.cancel", {
      pluginID: "com.example.alpha",
      context: operationContext({ operationID: "op-nope", generation: "gen-1" }),
      reason: "nobody",
    });
    assert.equal(unknown.ack, "notFound");
  } finally {
    client.kill();
  }
});

test("extHost.plugin.reload switches generation and picks up changed code", async () => {
  const client = new HostClient();
  const dir = mkdtempSync(path.join(tmpdir(), "mactool-reload-"));
  const entry = path.join(dir, "plugin.mjs");
  const writePlugin = (version) =>
    writeFileSync(
      entry,
      `export default {
        commands: {
          "com.example.reload.version": async () => ({ version: ${version} }),
        },
        async activate() {},
        async deactivate() {},
      };\n`,
      "utf8",
    );
  try {
    await initialize(client);
    writePlugin(1);
    const load = await client.request("extHost.plugin.load", {
      pluginID: "com.example.reload",
      pluginVersion: "1.0.0",
      entryPath: entry,
      packageDir: dir,
      dataDir: dir,
      pluginToken: "token-reload-1",
      grantedCapabilities: [],
    });
    assert.deepEqual(load.commandIDs, ["com.example.reload.version"]);
    await client.request("extHost.plugin.activate", {
      pluginID: "com.example.reload",
      generation: "gen-1",
      pluginToken: "token-reload-1",
      grantedCapabilities: [],
    });

    const before = await client.request("extHost.command.execute", {
      pluginID: "com.example.reload",
      context: operationContext({ operationID: "op-reload-1", generation: "gen-1" }),
      commandID: "com.example.reload.version",
      input: {},
    });
    assert.deepEqual(before.output, { version: 1 });

    writePlugin(2);
    const reloaded = await client.request("extHost.plugin.reload", {
      pluginID: "com.example.reload",
      generation: "gen-2",
      entryPath: entry,
      pluginToken: "token-reload-2",
      grantedCapabilities: [],
    });
    assert.equal(reloaded.generation, "gen-2");
    assert.deepEqual(reloaded.commandIDs, ["com.example.reload.version"]);

    const after = await client.request("extHost.command.execute", {
      pluginID: "com.example.reload",
      context: operationContext({ operationID: "op-reload-2", generation: "gen-2" }),
      commandID: "com.example.reload.version",
      input: {},
    });
    assert.deepEqual(after.output, { version: 2 });

    // Old generation is now stale.
    await assert.rejects(
      client.request("extHost.command.execute", {
        pluginID: "com.example.reload",
        context: operationContext({ operationID: "op-reload-3", generation: "gen-1" }),
        commandID: "com.example.reload.version",
        input: {},
      }),
      (err) => {
        assert.equal(err.rpcError.code, 1009);
        assert.equal(err.rpcError.data.kind, "staleGeneration");
        return true;
      },
    );
  } finally {
    client.kill();
  }
});

test("stdin EOF gracefully deactivates active plugins and exits 0", async () => {
  const client = new HostClient();
  const dataDir = mkdtempSync(path.join(tmpdir(), "mactool-eof-"));
  try {
    await initialize(client);
    await loadPlugin(client, { pluginID: "com.example.alpha", entry: "alpha.mjs", token: "token-alpha", dataDir });
    await activatePlugin(client, "com.example.alpha", "gen-1", "token-alpha");

    client.endStdin();
    const exited = await client.waitExit(8000);
    assert.equal(exited.code, 0);
    const marker = path.join(dataDir, "deactivated.txt");
    assert.ok(existsSync(marker), "deactivate marker should be written before exit");
    assert.equal(readFileSync(marker, "utf8"), "shutdown");
  } finally {
    client.kill();
  }
});

test("SIGTERM gracefully deactivates active plugins and exits 0", async () => {
  const client = new HostClient();
  const dataDir = mkdtempSync(path.join(tmpdir(), "mactool-sigterm-"));
  try {
    await initialize(client);
    await loadPlugin(client, { pluginID: "com.example.alpha", entry: "alpha.mjs", token: "token-alpha", dataDir });
    await activatePlugin(client, "com.example.alpha", "gen-1", "token-alpha");

    client.kill("SIGTERM");
    const exited = await client.waitExit(8000);
    assert.equal(exited.code, 0);
    assert.equal(exited.signal, null);
    assert.equal(readFileSync(path.join(dataDir, "deactivated.txt"), "utf8"), "shutdown");
  } finally {
    client.kill();
  }
});

test("high-level SDK MacToolAPI facade routes clipboard/ui/storage.kv and settings with pluginToken", async () => {
  const client = new HostClient();
  const dir = mkdtempSync(path.join(tmpdir(), "mactool-sdk-facade-"));
  const entry = path.join(dir, "plugin.mjs");
  writeFileSync(
    entry,
    `export default {
      mcpTools: { sdk_tool: async () => ({ ok: true }) },
      commands: {
        "com.example.sdk.run": async (_input, ctx) => {
          ctx.checkCancellation();
          const clip = await ctx.api.clipboard.read();
          const hud = await ctx.api.ui.hud({ message: "ok" });
          const kv = await ctx.api.storage.kv.set("k", 1);
          const snap = await ctx.api.settings.get("com.example.sdk");
          return { clip, hud, kv, snap };
        },
      },
      async activate(ctx) {
        if (!ctx.api || typeof ctx.api.clipboard?.read !== "function") {
          throw new Error("missing high-level ctx.api during activate");
        }
        ctx.log.info("activated");
      },
    };\n`,
    "utf8",
  );
  try {
    await initialize(client);
    const loaded = await client.request("extHost.plugin.load", {
      pluginID: "com.example.sdk",
      pluginVersion: "1.0.0",
      entryPath: entry,
      packageDir: dir,
      dataDir: dir,
      pluginToken: "token-sdk-1",
      grantedCapabilities: ["clipboard.read", "ui.hud", "storage.kv.set"],
    });
    assert.deepEqual(loaded.mcpTools, ["sdk_tool"]);
    await client.request("extHost.plugin.activate", {
      pluginID: "com.example.sdk",
      generation: "gen-1",
      pluginToken: "token-sdk-1",
      grantedCapabilities: ["clipboard.read", "ui.hud", "storage.kv.set"],
    });
    const exec = await client.request("extHost.command.execute", {
      pluginID: "com.example.sdk",
      context: operationContext({ operationID: "op-sdk-1", generation: "gen-1" }),
      commandID: "com.example.sdk.run",
      input: {},
    });
    assert.equal(exec.output.snap.route, "com.example.sdk");
    const capCalls = client.inbound.filter((c) => c.method === "extHost.inbound.capability");
    assert.equal(capCalls.length, 3);
    assert.deepEqual(
      capCalls.map((c) => [c.params.pluginToken, c.params.request.capabilityID]),
      [
        ["token-sdk-1", "clipboard.read"],
        ["token-sdk-1", "ui.hud"],
        ["token-sdk-1", "storage.kv.set"],
      ],
    );
    assert.deepEqual(capCalls[1].params.request.input, { message: "ok" });
    assert.deepEqual(capCalls[2].params.request.input, { key: "k", value: 1 });
  } finally {
    client.kill();
  }
});
