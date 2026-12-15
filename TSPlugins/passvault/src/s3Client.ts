// 纯 TypeScript AWS SigV4 S3 兼容对象存储客户端与同步错误分类器（零外部依赖）。
//
// 支持路径风格（path-style）与虚拟主机风格（virtual-host-style，兼容阿里云 OSS 等），
// 兼容 AWS S3、七牛 Kodo、Cloudflare R2、MinIO 及测试用本地 HTTP S3 替身。

import { hmacSha256, sha256Hex } from "./vaultCrypto.js";

const DEFAULT_TIMEOUT_MS = 60_000;

export interface S3RelayConfig {
  kind: "s3";
  endpoint: string;
  region: string;
  bucket: string;
  prefix?: string;
  access_key: string;
  secret_key: string;
  virtual_host_style?: boolean;
}

export type SyncErrorKind = "network" | "auth" | "protocol" | "other";

export interface SyncErrorClassification {
  kind: SyncErrorKind;
  friendly: string;
  raw: string;
}

export class S3HttpError extends Error {
  readonly status: number;
  readonly code?: string;
  readonly bodyText: string;

  constructor(method: string, url: string, status: number, bodyText: string) {
    const codeMatch = /<Code>([^<]+)<\/Code>/i.exec(bodyText);
    const code = codeMatch?.[1]?.trim();
    const detail = code ? `${code} (HTTP ${status})` : `HTTP ${status}`;
    super(`S3 ${method} ${url} 失败：${detail}${bodyText ? ` — ${bodyText.slice(0, 300)}` : ""}`);
    this.name = "S3HttpError";
    this.status = status;
    this.code = code;
    this.bodyText = bodyText;
  }
}

export function classifySyncError(error: unknown): SyncErrorClassification {
  const raw = error instanceof Error ? error.message : String(error);
  const lower = raw.toLowerCase();

  const authMarkers = [
    "accessdenied",
    "access denied",
    "signaturedoesnotmatch",
    "invalidaccesskeyid",
    "invalid access key",
    "forbidden",
    "http 401",
    "http 403",
    "unauthorized",
    "credentials",
  ];
  if (authMarkers.some((marker) => lower.includes(marker))) {
    return {
      kind: "auth",
      friendly: "中继凭据或权限被拒绝，请检查中继配置（Access Key / Secret 与桶权限）。",
      raw,
    };
  }

  const networkMarkers = [
    "timed out",
    "timeout",
    "aborterror",
    "econnrefused",
    "econnreset",
    "enotfound",
    "ehostunreach",
    "enetunreach",
    "fetch failed",
    "network is unreachable",
    "connection refused",
    "connection reset",
    "temporary",
    "http 500",
    "http 502",
    "http 503",
    "http 504",
  ];
  if (networkMarkers.some((marker) => lower.includes(marker))) {
    return {
      kind: "network",
      friendly: "中继网络暂时不可达，本地数据不受影响，将自动重试；恢复后自动同步。",
      raw,
    };
  }

  const protocolMarkers = [
    "belongs to another vault",
    "meta_version",
    "rollback",
    "revoked",
    "vault_id",
    "已撤销",
    "回滚",
    "不属于当前",
    "解密失败",
    "unsupported",
    "bad decrypt",
  ];
  if (protocolMarkers.some((marker) => lower.includes(marker))) {
    return {
      kind: "protocol",
      friendly: "同步数据异常（保险库不匹配 / 版本回退 / 设备被撤销 / 密钥不一致），请展开详情查看。",
      raw,
    };
  }

  return {
    kind: "other",
    friendly: "同步出现错误，详情如下；本地数据不受影响。",
    raw,
  };
}

/** RFC 3986 百分号编码（AWS SigV4 严格编码：! ' ( ) * 也必须转义）。 */
export function encodeUriRfc3986(input: string): string {
  return encodeURIComponent(input).replace(
    /[!'()*]/g,
    (ch) => `%${ch.charCodeAt(0).toString(16).toUpperCase()}`,
  );
}

function encodeObjectPath(key: string): string {
  return key
    .split("/")
    .filter((segment) => segment.length > 0)
    .map((segment) => encodeUriRfc3986(segment))
    .join("/");
}

function normalizePrefix(prefix: string | undefined): string {
  if (!prefix) return "";
  return prefix.trim().replace(/^\/+|\/+$/g, "");
}

function decodeXmlEntities(text: string): string {
  return text
    .replace(/&lt;/g, "<")
    .replace(/&gt;/g, ">")
    .replace(/&quot;/g, '"')
    .replace(/&apos;/g, "'")
    .replace(/&#39;/g, "'")
    .replace(/&#x([0-9a-fA-F]+);/g, (_, hex: string) =>
      String.fromCodePoint(Number.parseInt(hex, 16)),
    )
    .replace(/&#([0-9]+);/g, (_, dec: string) =>
      String.fromCodePoint(Number.parseInt(dec, 10)),
    )
    .replace(/&amp;/g, "&");
}

function extractXmlTagValues(xml: string, tagName: string): string[] {
  const pattern = new RegExp(`<${tagName}>([\\s\\S]*?)<\\/${tagName}>`, "g");
  const values: string[] = [];
  let match: RegExpExecArray | null;
  while ((match = pattern.exec(xml)) !== null) {
    values.push(decodeXmlEntities(match[1].trim()));
  }
  return values;
}

export interface SignedRequestParams {
  method: "GET" | "PUT" | "DELETE" | "HEAD";
  config: S3RelayConfig;
  objectKey?: string;
  query?: Record<string, string>;
  body?: Buffer | string;
  now?: Date;
}

export interface SignedRequestResult {
  url: string;
  headers: Record<string, string>;
  amzDate: string;
  canonicalRequest: string;
  stringToSign: string;
}

export function buildSignedS3Request(params: SignedRequestParams): SignedRequestResult {
  const { config, method } = params;
  const endpointRaw = config.endpoint.trim();
  const parsedEndpoint = new URL(
    /^https?:\/\//i.test(endpointRaw) ? endpointRaw : `https://${endpointRaw}`,
  );
  const region = config.region.trim() || "us-east-1";
  const bucket = config.bucket.trim();
  if (!bucket) throw new Error("S3 配置缺少 bucket");
  if (!config.access_key.trim() || !config.secret_key) {
    throw new Error("S3 配置缺少 access_key 或 secret_key");
  }

  const targetUrl = new URL(parsedEndpoint.toString());
  const basePath = parsedEndpoint.pathname.replace(/\/+$/, "");
  const encodedKey = params.objectKey ? encodeObjectPath(params.objectKey) : "";

  if (config.virtual_host_style === true) {
    targetUrl.hostname = `${bucket}.${parsedEndpoint.hostname}`;
    if (encodedKey) {
      targetUrl.pathname = `${basePath}/${encodedKey}` || "/";
    } else {
      targetUrl.pathname = basePath ? `${basePath}/` : "/";
    }
  } else {
    const encodedBucket = encodeUriRfc3986(bucket);
    targetUrl.pathname = encodedKey
      ? `${basePath}/${encodedBucket}/${encodedKey}`
      : `${basePath}/${encodedBucket}`;
  }

  const queryPairs = Object.entries(params.query ?? {})
    .map(([k, v]) => [encodeUriRfc3986(k), encodeUriRfc3986(v)] as const)
    .sort((a, b) => (a[0] === b[0] ? (a[1] < b[1] ? -1 : a[1] > b[1] ? 1 : 0) : a[0] < b[0] ? -1 : 1));
  const canonicalQueryString = queryPairs.map(([k, v]) => `${k}=${v}`).join("&");
  targetUrl.search = canonicalQueryString ? `?${canonicalQueryString}` : "";

  const now = params.now ?? new Date();
  const iso = now.toISOString().replace(/[:-]|\.\d{3}/g, "");
  const amzDate = iso;
  const dateStamp = iso.slice(0, 8);

  const payloadBuffer =
    params.body === undefined
      ? Buffer.alloc(0)
      : Buffer.isBuffer(params.body)
        ? params.body
        : Buffer.from(params.body, "utf8");
  const payloadHash = sha256Hex(payloadBuffer);

  const hostHeader = targetUrl.host;
  const canonicalUri = targetUrl.pathname || "/";
  const canonicalHeaders =
    `host:${hostHeader}\n` +
    `x-amz-content-sha256:${payloadHash}\n` +
    `x-amz-date:${amzDate}\n`;
  const signedHeaders = "host;x-amz-content-sha256;x-amz-date";

  const canonicalRequest = [
    method,
    canonicalUri,
    canonicalQueryString,
    canonicalHeaders,
    signedHeaders,
    payloadHash,
  ].join("\n");

  const credentialScope = `${dateStamp}/${region}/s3/aws4_request`;
  const stringToSign = [
    "AWS4-HMAC-SHA256",
    amzDate,
    credentialScope,
    sha256Hex(canonicalRequest),
  ].join("\n");

  const kDate = hmacSha256(`AWS4${config.secret_key}`, dateStamp);
  const kRegion = hmacSha256(kDate, region);
  const kService = hmacSha256(kRegion, "s3");
  const kSigning = hmacSha256(kService, "aws4_request");
  const signature = hmacSha256(kSigning, stringToSign).toString("hex");

  const authorization =
    `AWS4-HMAC-SHA256 Credential=${config.access_key.trim()}/${credentialScope}, ` +
    `SignedHeaders=${signedHeaders}, Signature=${signature}`;

  const headers: Record<string, string> = {
    Host: hostHeader,
    "x-amz-date": amzDate,
    "x-amz-content-sha256": payloadHash,
    Authorization: authorization,
  };
  if (method === "PUT") {
    headers["Content-Type"] = "application/json; charset=utf-8";
  }

  return {
    url: targetUrl.toString(),
    headers,
    amzDate,
    canonicalRequest,
    stringToSign,
  };
}

export class S3RelayClient {
  readonly config: S3RelayConfig;
  readonly cleanPrefix: string;
  readonly timeoutMs: number;

  constructor(config: S3RelayConfig, timeoutMs = DEFAULT_TIMEOUT_MS) {
    this.config = {
      ...config,
      prefix: normalizePrefix(config.prefix),
    };
    this.cleanPrefix = this.config.prefix ?? "";
    this.timeoutMs = timeoutMs;
  }

  fullObjectKey(relativeKey: string): string {
    const cleanRelative = relativeKey.replace(/^\/+/, "");
    return this.cleanPrefix ? `${this.cleanPrefix}/${cleanRelative}` : cleanRelative;
  }

  stripPrefix(fullKey: string): string {
    if (!this.cleanPrefix) return fullKey.replace(/^\/+/, "");
    const prefixWithSlash = `${this.cleanPrefix}/`;
    return fullKey.startsWith(prefixWithSlash) ? fullKey.slice(prefixWithSlash.length) : fullKey;
  }

  async getObject(relativeKey: string): Promise<string | null> {
    const signed = buildSignedS3Request({
      method: "GET",
      config: this.config,
      objectKey: this.fullObjectKey(relativeKey),
    });
    const response = await fetch(signed.url, {
      method: "GET",
      headers: signed.headers,
      signal: AbortSignal.timeout(this.timeoutMs),
    });
    const bodyText = await response.text();
    if (response.status === 404 || bodyText.includes("<Code>NoSuchKey</Code>")) {
      return null;
    }
    if (!response.ok) {
      throw new S3HttpError("GET", signed.url, response.status, bodyText);
    }
    return bodyText;
  }

  async putObject(relativeKey: string, content: string): Promise<void> {
    const body = Buffer.from(content, "utf8");
    const signed = buildSignedS3Request({
      method: "PUT",
      config: this.config,
      objectKey: this.fullObjectKey(relativeKey),
      body,
    });
    const response = await fetch(signed.url, {
      method: "PUT",
      headers: signed.headers,
      body: new Uint8Array(body),
      signal: AbortSignal.timeout(this.timeoutMs),
    });
    if (!response.ok) {
      const bodyText = await response.text().catch(() => "");
      throw new S3HttpError("PUT", signed.url, response.status, bodyText);
    }
  }

  async deleteObject(relativeKey: string): Promise<void> {
    const signed = buildSignedS3Request({
      method: "DELETE",
      config: this.config,
      objectKey: this.fullObjectKey(relativeKey),
    });
    const response = await fetch(signed.url, {
      method: "DELETE",
      headers: signed.headers,
      signal: AbortSignal.timeout(this.timeoutMs),
    });
    if (response.status === 404) return;
    if (!response.ok) {
      const bodyText = await response.text().catch(() => "");
      throw new S3HttpError("DELETE", signed.url, response.status, bodyText);
    }
  }

  async listKeys(subPrefix = ""): Promise<string[]> {
    const fullPrefix = subPrefix ? this.fullObjectKey(subPrefix) : this.cleanPrefix;
    const keys: string[] = [];
    let continuationToken: string | undefined;

    for (;;) {
      const query: Record<string, string> = {
        "list-type": "2",
      };
      if (fullPrefix) query.prefix = fullPrefix;
      if (continuationToken) query["continuation-token"] = continuationToken;

      const signed = buildSignedS3Request({
        method: "GET",
        config: this.config,
        query,
      });
      const response = await fetch(signed.url, {
        method: "GET",
        headers: signed.headers,
        signal: AbortSignal.timeout(this.timeoutMs),
      });
      const xml = await response.text();
      if (!response.ok) {
        throw new S3HttpError("GET", signed.url, response.status, xml);
      }

      for (const key of extractXmlTagValues(xml, "Key")) {
        keys.push(this.stripPrefix(key));
      }

      const truncated = extractXmlTagValues(xml, "IsTruncated")[0]?.toLowerCase() === "true";
      const nextToken = extractXmlTagValues(xml, "NextContinuationToken")[0];
      if (!truncated || !nextToken) break;
      continuationToken = nextToken;
    }

    return keys;
  }
}
