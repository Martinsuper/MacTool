import { spawn } from "node:child_process";
import path from "node:path";
import { fileURLToPath } from "node:url";

export const HOST_DIR = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
export const HOST_BIN = path.join(HOST_DIR, "dist", "host.mjs");
export const FIXTURES_DIR = path.join(HOST_DIR, "test", "fixtures");

export function encodeFrame(payload) {
  const byteLength = Buffer.byteLength(payload, "utf8");
  return Buffer.concat([
    Buffer.from(`Content-Length: ${byteLength}\r\n\r\n`, "ascii"),
    Buffer.from(payload, "utf8"),
  ]);
}

/** Minimal Swift-host stand-in speaking the same wire protocol. */
export class HostClient {
  constructor() {
    this.proc = spawn(process.execPath, [HOST_BIN], { stdio: ["pipe", "pipe", "pipe"] });
    this.buffer = Buffer.alloc(0);
    this.pending = new Map();
    this.nextId = 1;
    this.inbound = []; // {method, params}
    this.stderrText = "";
    this.exited = null;
    this.inboundHandlers = {
      "extHost.inbound.capability": (params) => ({
        operationID: "cap-op-1",
        output: { capabilityEcho: params.request.input, capabilityID: params.request.capabilityID },
      }),
      "extHost.inbound.settingsSnapshot": () => ({ revision: 3, values: { theme: "dark" } }),
      "extHost.inbound.settingsUpdate": () => ({ revision: 4 }),
      "extHost.inbound.uiUpdate": () => ({ ok: true }),
    };
    this.proc.stdout.on("data", (chunk) => this.onData(chunk));
    this.proc.stderr.on("data", (chunk) => {
      this.stderrText += chunk.toString("utf8");
    });
    this.proc.on("exit", (code, signal) => {
      this.exited = { code, signal };
      for (const [id, entry] of this.pending) {
        clearTimeout(entry.timer);
        entry.reject(new Error(`host exited (code=${code}) while request ${id} pending; stderr=${this.stderrText}`));
        this.pending.delete(id);
      }
    });
  }

  onData(chunk) {
    this.buffer = Buffer.concat([this.buffer, chunk]);
    for (;;) {
      const headerEnd = this.buffer.indexOf("\r\n\r\n", 0, "ascii");
      if (headerEnd === -1) return;
      const header = this.buffer.subarray(0, headerEnd).toString("ascii");
      const match = /Content-Length:\s*(\d+)/i.exec(header);
      if (!match) throw new Error(`bad frame header from host: ${header}`);
      const length = Number(match[1]);
      const bodyStart = headerEnd + 4;
      if (this.buffer.length < bodyStart + length) return;
      const payload = this.buffer.subarray(bodyStart, bodyStart + length).toString("utf8");
      this.buffer = this.buffer.subarray(bodyStart + length);
      this.onMessage(JSON.parse(payload));
    }
  }

  onMessage(message) {
    if (typeof message.method === "string" && message.id !== undefined && message.id !== null) {
      // Inbound request from the extension host.
      this.inbound.push({ method: message.method, params: message.params });
      const handler = this.inboundHandlers[message.method];
      const respond = (result) =>
        this.writeRaw({ jsonrpc: "2.0", id: message.id, result });
      const respondError = (error) =>
        this.writeRaw({ jsonrpc: "2.0", id: message.id, error });
      Promise.resolve()
        .then(() => (handler ? handler(message.params) : null))
        .then(respond, (err) =>
          respondError({ code: 1100, message: String(err?.message ?? err), data: { kind: "businessFailure", outcome: "none", retry: "never" } }),
        );
      return;
    }
    const entry = this.pending.get(message.id);
    if (!entry) return;
    this.pending.delete(message.id);
    clearTimeout(entry.timer);
    if (message.error) {
      const err = new Error(message.error.message ?? "rpc error");
      err.rpcError = message.error;
      entry.reject(err);
    } else {
      entry.resolve(message.result);
    }
  }

  writeRaw(message) {
    this.proc.stdin.write(encodeFrame(JSON.stringify(message)));
  }

  writeFrameBuffer(buffer) {
    this.proc.stdin.write(buffer);
  }

  request(method, params, timeoutMs = 8000) {
    const id = `host-req-${this.nextId++}`;
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        this.pending.delete(id);
        reject(new Error(`timeout waiting for ${method}; stderr=${this.stderrText}`));
      }, timeoutMs);
      this.pending.set(id, { resolve, reject, timer });
      this.writeRaw({ jsonrpc: "2.0", id, method, params });
    });
  }

  notify(method, params) {
    this.writeRaw({ jsonrpc: "2.0", method, params });
  }

  async waitExit(timeoutMs = 8000) {
    const start = Date.now();
    while (this.exited === null && Date.now() - start < timeoutMs) {
      await new Promise((r) => setTimeout(r, 25));
    }
    if (this.exited === null) throw new Error(`host did not exit; stderr=${this.stderrText}`);
    return this.exited;
  }

  endStdin() {
    this.proc.stdin.end();
  }

  kill(signal = "SIGKILL") {
    try {
      this.proc.kill(signal);
    } catch {
      /* already dead */
    }
  }
}

export function operationContext(overrides = {}) {
  return {
    sessionID: "session-test-1",
    generation: "gen-1",
    operationID: "op-1",
    remainingBudgetMs: 60000,
    ...overrides,
  };
}

export const delay = (ms) => new Promise((r) => setTimeout(r, ms));
