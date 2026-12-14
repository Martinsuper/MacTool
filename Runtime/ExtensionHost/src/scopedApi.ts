// High-level MacToolAPI facade builders for scoped plugins running inside the
// shared Node.js Extension Host. Bridges SDK namespaces (`clipboard`, `ui`,
// `http`, `storage.kv`, `files`, `secrets`, `auth`, `system`, `statusBar`,
// `process`) onto `extHost.inbound.capability` with exact kebab-case
// StandardCapabilityID literals.

import { platformError } from "./rpc.js";

type AnyRecord = Record<string, unknown>;

export interface ScopedApiBridge {
  readonly defaultRoute: string;
  invokeCapability: (capabilityID: string, input: unknown) => Promise<unknown>;
  settingsSnapshot: (...args: unknown[]) => Promise<unknown>;
  settingsUpdate: (...args: unknown[]) => Promise<unknown>;
  uiUpdate: (...args: unknown[]) => Promise<unknown>;
}

const CAPABILITY_ID = {
  clipboardRead: "clipboard.read",
  clipboardWrite: "clipboard.write",
  uiHud: "ui.hud",
  uiToast: "ui.toast",
  uiViewRender: "ui.view.render",
  uiViewUpdate: "ui.view.update",
  uiWebviewOpen: "ui.webview.open",
  uiWebviewPostMessage: "ui.webview.post-message",
  uiWebviewClose: "ui.webview.close",
  uiApprovalRequest: "ui.approval.request",
  uiDialogOpenFile: "ui.dialog.open-file",
  uiDialogSaveFile: "ui.dialog.save-file",
  networkEgress: "network.egress",
  fileRead: "file.read",
  fileWrite: "file.write",
  storageKVGet: "storage.kv.get",
  storageKVSet: "storage.kv.set",
  storageKVDelete: "storage.kv.delete",
  storageKVList: "storage.kv.list",
  secretsGet: "secrets.get",
  secretsSet: "secrets.set",
  secretsDelete: "secrets.delete",
  authBiometric: "auth.biometric",
  systemOpen: "system.open",
  systemFrontmostApp: "system.frontmost-app",
  systemSelectedText: "system.selected-text",
  statusBarUpdate: "status-bar.update",
  processExec: "process.exec",
} as const;

function asRecord(value: unknown): AnyRecord | null {
  return value !== null && typeof value === "object" && !Array.isArray(value)
    ? (value as AnyRecord)
    : null;
}

function cleanDefined(source: AnyRecord): AnyRecord {
  const out: AnyRecord = {};
  for (const [key, value] of Object.entries(source)) {
    if (value !== undefined) out[key] = value;
  }
  return out;
}

function requireNonEmptyString(value: unknown, field: string): string {
  if (typeof value !== "string" || value.length === 0) {
    throw platformError("invalidState", `${field} must be a non-empty string`);
  }
  return value;
}

function toBase64(data: unknown): string {
  if (typeof data === "string") {
    return Buffer.from(data, "utf8").toString("base64");
  }
  if (data instanceof Uint8Array) {
    return Buffer.from(data.buffer, data.byteOffset, data.byteLength).toString("base64");
  }
  throw platformError("invalidState", "binary payload must be string or Uint8Array");
}

function isInteractiveView(value: unknown): boolean {
  const record = asRecord(value);
  return record !== null && (record.kind === "list" || record.kind === "detail" || record.kind === "form");
}

export function buildHighLevelApiSurface(bridge: ScopedApiBridge): AnyRecord {
  const invoke = bridge.invokeCapability;

  const clipboard = {
    read: () => invoke(CAPABILITY_ID.clipboardRead, {}),
    write: (input: unknown) => {
      const wire = typeof input === "string" ? { text: input } : cleanDefined({ ...(asRecord(input) ?? {}) });
      return invoke(CAPABILITY_ID.clipboardWrite, wire);
    },
  };

  const ui = {
    hud: (input: unknown) => {
      const wire = typeof input === "string" ? { message: input } : cleanDefined({ ...(asRecord(input) ?? {}) });
      return invoke(CAPABILITY_ID.uiHud, wire);
    },
    toast: (input: unknown) => {
      const wire = typeof input === "string" ? { title: input } : cleanDefined({ ...(asRecord(input) ?? {}) });
      return invoke(CAPABILITY_ID.uiToast, wire);
    },
    renderView: (input: unknown) => {
      const wire = isInteractiveView(input) ? { view: input } : cleanDefined({ ...(asRecord(input) ?? {}) });
      return invoke(CAPABILITY_ID.uiViewRender, wire);
    },
    updateView: (a: unknown, b?: unknown) => {
      if (typeof a === "string") {
        const viewSessionID = requireNonEmptyString(a, "ui.updateView.viewSessionID");
        return invoke(CAPABILITY_ID.uiViewUpdate, { viewSessionID, view: b });
      }
      return invoke(CAPABILITY_ID.uiViewUpdate, cleanDefined({ ...(asRecord(a) ?? {}) }));
    },
    openWebView: (input: unknown) =>
      invoke(CAPABILITY_ID.uiWebviewOpen, cleanDefined({ ...(asRecord(input) ?? {}) })),
    postWebViewMessage: (a: unknown, b?: unknown, c?: unknown) => {
      if (typeof a === "string") {
        const wire: AnyRecord = {
          windowID: requireNonEmptyString(a, "ui.postWebViewMessage.windowID"),
          event: requireNonEmptyString(b, "ui.postWebViewMessage.event"),
        };
        if (c !== undefined) wire.payload = c;
        return invoke(CAPABILITY_ID.uiWebviewPostMessage, wire);
      }
      return invoke(CAPABILITY_ID.uiWebviewPostMessage, cleanDefined({ ...(asRecord(a) ?? {}) }));
    },
    closeWebView: (input: unknown) => {
      const wire =
        typeof input === "string"
          ? { windowID: requireNonEmptyString(input, "ui.closeWebView.windowID") }
          : { windowID: requireNonEmptyString(asRecord(input)?.windowID, "ui.closeWebView.windowID") };
      return invoke(CAPABILITY_ID.uiWebviewClose, wire);
    },
    requestApproval: (input: unknown) =>
      invoke(CAPABILITY_ID.uiApprovalRequest, cleanDefined({ ...(asRecord(input) ?? {}) })),
    openFileDialog: (input?: unknown) =>
      invoke(CAPABILITY_ID.uiDialogOpenFile, cleanDefined({ ...(asRecord(input) ?? {}) })),
    saveFileDialog: (input?: unknown) => {
      const wire = typeof input === "string" ? { title: input } : cleanDefined({ ...(asRecord(input) ?? {}) });
      return invoke(CAPABILITY_ID.uiDialogSaveFile, wire);
    },
    // Preserve Track A low-level uiUpdate methods alongside Track B helpers.
    update: bridge.uiUpdate,
    render: bridge.uiUpdate,
    push: bridge.uiUpdate,
    setView: bridge.uiUpdate,
  };

  const httpFetch = (input: unknown) => {
    const rec = asRecord(input) ?? {};
    const wire: AnyRecord = {
      account: requireNonEmptyString(rec.account, "http.fetch.account"),
      url: requireNonEmptyString(rec.url, "http.fetch.url"),
    };
    if (rec.method !== undefined) wire.method = rec.method;
    if (rec.headers !== undefined) wire.headers = rec.headers;
    if (rec.bodyBase64 !== undefined) {
      wire.bodyBase64 = rec.bodyBase64;
    } else if (rec.body !== undefined) {
      wire.bodyBase64 = toBase64(rec.body);
    }
    if (rec.credentialRef !== undefined) wire.credentialRef = rec.credentialRef;
    return invoke(CAPABILITY_ID.networkEgress, wire);
  };

  const kv = {
    get: (key: unknown) =>
      invoke(CAPABILITY_ID.storageKVGet, { key: requireNonEmptyString(key, "storage.kv.get.key") }),
    set: (key: unknown, value: unknown) =>
      invoke(CAPABILITY_ID.storageKVSet, {
        key: requireNonEmptyString(key, "storage.kv.set.key"),
        value: value ?? null,
      }),
    delete: (key: unknown) =>
      invoke(CAPABILITY_ID.storageKVDelete, { key: requireNonEmptyString(key, "storage.kv.delete.key") }),
    list: (prefix?: unknown) => {
      const value = typeof prefix === "string" ? prefix : asRecord(prefix)?.prefix;
      const wire: AnyRecord = {};
      if (value !== undefined) wire.prefix = value;
      return invoke(CAPABILITY_ID.storageKVList, wire);
    },
  };

  const files = {
    read: (input: unknown) => {
      const rec = asRecord(input) ?? {};
      requireNonEmptyString(rec.account, "files.read.account");
      requireNonEmptyString(rec.path, "files.read.path");
      return invoke(CAPABILITY_ID.fileRead, cleanDefined(rec));
    },
    write: (input: unknown) => {
      const rec = asRecord(input) ?? {};
      const account = requireNonEmptyString(rec.account, "files.write.account");
      const targetPath = requireNonEmptyString(rec.path, "files.write.path");
      const wire: AnyRecord = { account, path: targetPath };
      if (rec.dataBase64 !== undefined) {
        wire.dataBase64 = rec.dataBase64;
      } else if (rec.data !== undefined) {
        wire.dataBase64 = toBase64(rec.data);
      } else {
        throw platformError("invalidState", "files.write requires data or dataBase64");
      }
      return invoke(CAPABILITY_ID.fileWrite, wire);
    },
  };

  const secrets = {
    get: (key: unknown) =>
      invoke(CAPABILITY_ID.secretsGet, { key: requireNonEmptyString(key, "secrets.get.key") }),
    set: (key: unknown, value: unknown) =>
      invoke(CAPABILITY_ID.secretsSet, {
        key: requireNonEmptyString(key, "secrets.set.key"),
        value: requireNonEmptyString(value, "secrets.set.value"),
      }),
    delete: (key: unknown) =>
      invoke(CAPABILITY_ID.secretsDelete, { key: requireNonEmptyString(key, "secrets.delete.key") }),
  };

  const auth = {
    biometric: (reason: unknown) => {
      const text = typeof reason === "string" ? reason : asRecord(reason)?.reason;
      return invoke(CAPABILITY_ID.authBiometric, {
        reason: requireNonEmptyString(text, "auth.biometric.reason"),
      });
    },
  };

  const system = {
    open: (target: unknown) => {
      const value = typeof target === "string" ? target : asRecord(target)?.target;
      return invoke(CAPABILITY_ID.systemOpen, {
        target: requireNonEmptyString(value, "system.open.target"),
      });
    },
    frontmostApp: () => invoke(CAPABILITY_ID.systemFrontmostApp, {}),
    selectedText: () => invoke(CAPABILITY_ID.systemSelectedText, {}),
  };

  const statusBar = {
    update: (input: unknown) =>
      invoke(CAPABILITY_ID.statusBarUpdate, cleanDefined({ ...(asRecord(input) ?? {}) })),
  };

  const processExec = (input: unknown) => {
    const rec = asRecord(input) ?? {};
    requireNonEmptyString(rec.executable, "process.exec.executable");
    return invoke(CAPABILITY_ID.processExec, cleanDefined(rec));
  };

  const settingsGet = async (...args: unknown[]): Promise<unknown> => {
    const first = args[0];
    const requestedRoute =
      typeof first === "string"
        ? first
        : typeof asRecord(first)?.route === "string"
          ? (asRecord(first)?.route as string)
          : bridge.defaultRoute;
    const raw = await bridge.settingsSnapshot(...args);
    const rec = asRecord(raw);
    if (rec && rec.route === undefined) {
      return { route: requestedRoute, ...rec };
    }
    return raw;
  };

  return {
    clipboard,
    ui,
    http: { fetch: httpFetch },
    network: { fetch: httpFetch, egress: httpFetch },
    storage: { kv, ...kv },
    files,
    file: files,
    secrets,
    auth,
    system,
    statusBar,
    statusbar: statusBar,
    process: { exec: processExec, run: processExec },
    settings: {
      snapshot: bridge.settingsSnapshot,
      get: settingsGet,
      update: bridge.settingsUpdate,
      set: bridge.settingsUpdate,
      save: bridge.settingsUpdate,
    },
  };
}
