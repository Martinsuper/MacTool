import { writeFileSync } from "node:fs";
import { join } from "node:path";

let capturedApi;
let capturedDataDir;

export default {
  mcpTools: ["alpha_echo"],
  commands: {
    "com.example.alpha.ping": async (input, ctx, api) => {
      capturedApi = api;
      const capabilityOutput = await api.capability.request("ui.hud", { message: "你好 alpha" });
      const snapshot = await api.settings.snapshot();
      await api.ui.update("view-1", {
        kind: "detail",
        id: "view-1",
        navigationTitle: "Alpha",
        markdown: "# Alpha",
      });
      return {
        echo: input,
        pluginID: api.pluginID,
        capabilityOutput,
        settingsRevision: snapshot.revision,
        settingsValues: snapshot.values,
      };
    },
    "com.example.alpha.boom": async () => {
      throw new Error("alpha boom");
    },
    "com.example.alpha.wait": async (input, ctx) => {
      await new Promise((resolve, reject) => {
        ctx.signal.addEventListener(
          "abort",
          () => {
            const err = new Error("alpha wait aborted");
            err.name = "AbortError";
            reject(err);
          },
          { once: true },
        );
      });
      return { done: true };
    },
    "com.example.alpha.leak": async () => {
      Promise.reject(new Error("alpha stray rejection"));
      return { leaked: true };
    },
  },
  services: {
    "com.example.alpha.provider": {
      "com.example.alpha.echo-method": async (input) => ({ serviceEcho: input }),
    },
  },
  async activate(api) {
    capturedApi = api;
    capturedDataDir = api.dataDir;
    api.registerCommand("com.example.alpha.dynamic", async () => ({ dynamic: true, pluginID: api.pluginID }));
    api.onUIEvent(async (event, uiCtx) => {
      if (event.kind === "searchChanged") {
        return {
          kind: "list",
          id: uiCtx.viewSessionID,
          searchText: event.query,
          sections: [{ id: "main", items: [] }],
        };
      }
      return { handled: false };
    });
  },
  async deactivate(reason) {
    if (capturedDataDir) {
      try {
        writeFileSync(join(capturedDataDir, "deactivated.txt"), String(reason), "utf8");
      } catch {
        // test marker only
      }
    }
    void capturedApi;
  },
};
