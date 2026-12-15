// 测试用 pv-ipc 模拟守护进程：Unix Domain Socket 上每行一个 JSON 对象，
// 语义与真实 pwbd.sock 一致（请求 {id,method,params}，响应 {id,ok,result|error}）。
// responder(method, params) 返回值即 result；抛错或返回 {__error: "..."} 则回 ok=false。

import { mkdtempSync, rmSync } from "node:fs";
import net from "node:net";
import { tmpdir } from "node:os";
import path from "node:path";

export async function startMockPvDaemon(responder) {
  const dir = mkdtempSync(path.join(tmpdir(), "pv-mock-"));
  const socketPath = path.join(dir, "s.sock");
  const requests = [];
  const sockets = new Set();

  const server = net.createServer((socket) => {
    sockets.add(socket);
    socket.on("close", () => sockets.delete(socket));
    socket.on("error", () => {});
    let buffer = "";
    socket.setEncoding("utf8");
    socket.on("data", (chunk) => {
      buffer += chunk;
      let idx;
      while ((idx = buffer.indexOf("\n")) >= 0) {
        const line = buffer.slice(0, idx).trim();
        buffer = buffer.slice(idx + 1);
        if (!line) continue;
        let request;
        try {
          request = JSON.parse(line);
        } catch {
          continue;
        }
        requests.push({ id: request.id, method: request.method, params: request.params ?? {} });
        handleLine(socket, request);
      }
    });
  });

  async function handleLine(socket, request) {
    const respond = (payload) => {
      if (!socket.destroyed) socket.write(`${JSON.stringify(payload)}\n`);
    };
    let outcome;
    try {
      outcome = await responder(request.method, request.params ?? {});
    } catch (error) {
      respond({
        id: request.id,
        ok: false,
        error: error instanceof Error ? error.message : String(error),
      });
      return;
    }
    if (outcome && typeof outcome === "object" && "__error" in outcome) {
      respond({ id: request.id, ok: false, error: outcome.__error });
      return;
    }
    if (outcome === "__hang__") return; // 供超时测试：故意不回。
    respond({ id: request.id, ok: true, result: outcome ?? null });
  }

  await new Promise((resolve, reject) => {
    server.once("error", reject);
    server.listen(socketPath, resolve);
  });

  return {
    socketPath,
    requests,
    clear() {
      requests.length = 0;
    },
    async close() {
      for (const socket of sockets) socket.destroy();
      await new Promise((resolve) => server.close(resolve));
      rmSync(dir, { recursive: true, force: true });
    },
  };
}
