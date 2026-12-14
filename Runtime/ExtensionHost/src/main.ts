// Extension Host process entry point.
//
// stdin/stdout carry only Content-Length framed JSON-RPC 2.0; every
// diagnostic goes to stderr. On SIGINT/SIGTERM or stdin EOF all active
// plugins are deactivated in order before the process exits. A plugin's
// unhandledRejection is logged and isolated; it never kills the host.

import { pathToFileURL } from "node:url";
import type { Readable, Writable } from "node:stream";
import { FrameReader, writeFrame } from "./framing.js";
import { PluginManager } from "./pluginManager.js";
import { RpcChannel } from "./rpc.js";

export interface HostHandle {
  rpc: RpcChannel;
  manager: PluginManager;
  shutdown: (reason?: string) => Promise<void>;
  dispose: () => void;
}

export function createHost(
  io: { stdin: Readable; stdout: Writable },
  options: { onShutdownComplete?: () => void } = {},
): HostHandle {
  const rpc = new RpcChannel((payload) => writeFrame(io.stdout, payload));
  const manager = new PluginManager(rpc);
  rpc.setDispatcher((method, params, ctx) => manager.handle(method, params, ctx));

  let shutdownPromise: Promise<void> | null = null;
  const reader = new FrameReader(io.stdin, {
    onPayload: (payload) => {
      void rpc.handleMessage(payload).catch((err) => {
        console.error(`[extension-host] failed to handle message: ${String(err)}`);
      });
    },
    onEnd: () => {
      void shutdown("shutdown").then(() => options.onShutdownComplete?.());
    },
    onError: (err) => {
      console.error(`[extension-host] framing/stream error: ${err.message}`);
      void shutdown("shutdown").then(() => options.onShutdownComplete?.());
    },
  });

  async function shutdown(reason = "shutdown"): Promise<void> {
    if (shutdownPromise) return shutdownPromise;
    shutdownPromise = (async () => {
      try {
        await manager.shutdownAll(reason);
      } catch (err) {
        console.error(`[extension-host] shutdown failed: ${String(err)}`);
      } finally {
        rpc.close();
        reader.dispose();
      }
    })();
    return shutdownPromise;
  }

  return {
    rpc,
    manager,
    shutdown,
    dispose: () => {
      reader.dispose();
      rpc.close();
    },
  };
}

function main(): void {
  // stdout is protocol-only: keep plugin console output off it.
  console.log = (...args: unknown[]) => console.error(...args);
  console.info = (...args: unknown[]) => console.error(...args);
  process.on("unhandledRejection", (reason) => {
    console.error(
      `[extension-host] unhandledRejection isolated: ${reason instanceof Error ? reason.message : String(reason)}`,
    );
  });
  process.on("uncaughtException", (err) => {
    console.error(`[extension-host] uncaughtException isolated: ${err.message}`);
  });
  process.stdout.on("error", (err) => {
    const code = (err as { code?: unknown }).code;
    console.error(`[extension-host] stdout error: ${err.message}`);
    if (code === "EPIPE") {
      void host.shutdown("shutdown").then(() => process.exit(0));
    }
  });

  let exiting = false;
  const exitNow = (): void => {
    if (exiting) return;
    exiting = true;
    process.exit(0);
  };
  const host = createHost(
    { stdin: process.stdin, stdout: process.stdout },
    { onShutdownComplete: exitNow },
  );

  const gracefulExit = (reason: string): void => {
    void host.shutdown(reason).then(exitNow);
  };
  process.on("SIGINT", () => gracefulExit("shutdown"));
  process.on("SIGTERM", () => gracefulExit("shutdown"));
}

const entry = process.argv[1];
const isMain = entry !== undefined && import.meta.url === pathToFileURL(entry).href;
if (isMain) {
  main();
}

export { FrameParser, FrameReader, FrameError, FrameTooLargeError, MAX_FRAME_BYTES, encodeFrame, writeFrame } from "./framing.js";
export {
  RpcChannel,
  RpcError,
  ReservedRPCCode,
  platformError,
  toRpcErrorObject,
  isAbortError,
} from "./rpc.js";
export { PluginManager } from "./pluginManager.js";
