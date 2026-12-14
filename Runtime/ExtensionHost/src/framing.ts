// Content-Length framing for the shared Extension Host stdio transport.
//
// Wire format: `Content-Length: <bytes>\r\n\r\n<UTF-8 JSON payload>`
// - Lengths are BYTE counts of the UTF-8 payload; always computed with
//   Buffer.byteLength(payload, "utf8"), never String.length.
// - Single frame ceiling: 1 MiB (1048576 bytes), aligned with RPCLimits.standard.
// - stdout is reserved for protocol frames; diagnostics go to stderr.

import type { Readable, Writable } from "node:stream";

export const MAX_FRAME_BYTES = 1048576;
const MAX_HEADER_BYTES = 8192;
const HEADER_TERMINATOR_CRLF = "\r\n\r\n";
const HEADER_TERMINATOR_LF = "\n\n";

export class FrameError extends Error {
  constructor(message: string) {
    super(message);
    this.name = "FrameError";
  }
}

export class FrameTooLargeError extends FrameError {
  readonly declaredBytes: number;
  constructor(declaredBytes: number) {
    super(`frame length ${declaredBytes} exceeds maximum ${MAX_FRAME_BYTES} bytes`);
    this.name = "FrameTooLargeError";
    this.declaredBytes = declaredBytes;
  }
}

/** Encode one payload string into a complete wire frame. */
export function encodeFrame(payload: string): Buffer {
  const byteLength = Buffer.byteLength(payload, "utf8");
  if (byteLength > MAX_FRAME_BYTES) {
    throw new FrameTooLargeError(byteLength);
  }
  const header = Buffer.from(`Content-Length: ${byteLength}\r\n\r\n`, "ascii");
  return Buffer.concat([header, Buffer.from(payload, "utf8")]);
}

/** Write a whole frame, respecting stream backpressure. */
export async function writeFrame(stream: Writable, payload: string): Promise<void> {
  const frame = encodeFrame(payload);
  await new Promise<void>((resolve, reject) => {
    let settled = false;
    const cleanup = (): void => {
      stream.off("error", onError);
    };
    const onError = (err: Error): void => {
      if (settled) return;
      settled = true;
      cleanup();
      reject(err);
    };
    stream.once("error", onError);
    // The write callback fires once this chunk has been flushed, which is
    // what provides backpressure handling for slow consumers.
    stream.write(frame, (err) => {
      if (settled) return;
      settled = true;
      cleanup();
      if (err) reject(err);
      else resolve();
    });
  });
}

/**
 * Incremental frame parser. Bytes may arrive split at any boundary
 * (including inside a multi-byte UTF-8 sequence or inside the header);
 * complete payloads are decoded only once fully buffered, so partial
 * characters are never mangled. Multiple coalesced frames in one chunk
 * are all returned.
 */
export class FrameParser {
  private buffer: Buffer = Buffer.alloc(0);
  private expectedLength: number | null = null;

  /** Number of payload bytes still expected (null while awaiting a header). */
  get pendingPayloadBytes(): number | null {
    return this.expectedLength;
  }

  push(chunk: Buffer | string): string[] {
    const incoming = typeof chunk === "string" ? Buffer.from(chunk, "utf8") : chunk;
    if (incoming.length > 0) {
      this.buffer = this.buffer.length === 0 ? Buffer.from(incoming) : Buffer.concat([this.buffer, incoming]);
    }
    const payloads: string[] = [];
    for (;;) {
      if (this.expectedLength === null) {
        const headerEnd = this.findHeaderEnd();
        if (headerEnd === null) {
          if (this.buffer.length > MAX_HEADER_BYTES) {
            throw new FrameError(`frame header exceeds ${MAX_HEADER_BYTES} bytes without terminator`);
          }
          break;
        }
        const headerText = this.buffer.subarray(0, headerEnd.index).toString("ascii");
        const length = FrameParser.parseContentLength(headerText);
        this.buffer = this.buffer.subarray(headerEnd.index + headerEnd.length);
        this.expectedLength = length;
      }
      if (this.buffer.length < this.expectedLength) break;
      const payloadBytes = this.buffer.subarray(0, this.expectedLength);
      this.buffer = this.buffer.subarray(this.expectedLength);
      this.expectedLength = null;
      payloads.push(payloadBytes.toString("utf8"));
    }
    return payloads;
  }

  /** True when EOF arrived mid-frame (header parsed but payload incomplete, or partial header). */
  hasPartialFrame(): boolean {
    return this.expectedLength !== null || this.buffer.length > 0;
  }

  private findHeaderEnd(): { index: number; length: number } | null {
    const crlfIndex = this.buffer.indexOf(HEADER_TERMINATOR_CRLF, 0, "ascii");
    const lfIndex = this.buffer.indexOf(HEADER_TERMINATOR_LF, 0, "ascii");
    if (crlfIndex === -1 && lfIndex === -1) return null;
    if (crlfIndex !== -1 && (lfIndex === -1 || crlfIndex <= lfIndex)) {
      return { index: crlfIndex, length: HEADER_TERMINATOR_CRLF.length };
    }
    return { index: lfIndex, length: HEADER_TERMINATOR_LF.length };
  }

  private static parseContentLength(headerText: string): number {
    for (const line of headerText.split(/\r\n|\n/)) {
      const colon = line.indexOf(":");
      if (colon <= 0) continue;
      const name = line.slice(0, colon).trim().toLowerCase();
      if (name !== "content-length") continue;
      const raw = line.slice(colon + 1).trim();
      if (!/^\d+$/.test(raw)) {
        throw new FrameError(`invalid Content-Length value: ${JSON.stringify(raw)}`);
      }
      const value = Number(raw);
      if (!Number.isSafeInteger(value)) {
        throw new FrameError(`invalid Content-Length value: ${JSON.stringify(raw)}`);
      }
      if (value > MAX_FRAME_BYTES) {
        throw new FrameTooLargeError(value);
      }
      return value;
    }
    throw new FrameError("missing Content-Length header");
  }
}

export interface FrameReaderCallbacks {
  onPayload: (payload: string) => void;
  onEnd?: () => void;
  onError?: (error: Error) => void;
}

/**
 * Attaches a FrameParser to a readable stream. A framing error is reported
 * via onError and the reader stops itself (the protocol stream is then
 * unusable; EOF semantics take over in the caller).
 */
export class FrameReader {
  private readonly parser = new FrameParser();
  private stopped = false;

  constructor(
    private readonly stream: Readable,
    private readonly callbacks: FrameReaderCallbacks,
  ) {
    stream.on("data", this.handleData);
    stream.on("end", this.handleEnd);
    stream.on("error", this.handleError);
  }

  dispose(): void {
    if (this.stopped) return;
    this.stopped = true;
    this.stream.off("data", this.handleData);
    this.stream.off("end", this.handleEnd);
    this.stream.off("error", this.handleError);
  }

  private handleData = (chunk: Buffer | string): void => {
    if (this.stopped) return;
    let payloads: string[];
    try {
      payloads = this.parser.push(chunk);
    } catch (err) {
      this.stopped = true;
      this.dispose();
      this.callbacks.onError?.(err instanceof Error ? err : new Error(String(err)));
      return;
    }
    for (const payload of payloads) {
      this.callbacks.onPayload(payload);
    }
  };

  private handleEnd = (): void => {
    if (this.stopped) return;
    this.stopped = true;
    if (this.parser.hasPartialFrame()) {
      console.error("[extension-host] stdin EOF with a partially received frame; discarding it");
    }
    this.callbacks.onEnd?.();
  };

  private handleError = (err: Error): void => {
    if (this.stopped) return;
    this.stopped = true;
    this.callbacks.onError?.(err);
  };
}
