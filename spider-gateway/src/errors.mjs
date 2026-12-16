export class GatewayError extends Error {
  constructor(code, message, status = 500, options = {}) {
    super(message, options);
    this.name = "GatewayError";
    this.code = code;
    this.status = status;
  }
}

export function describeError(error) {
  // fetch failed 本身无信息量，带上底层 cause 链的
  // code（ENOTFOUND/ECONNRESET/UND_ERR_CONNECT_TIMEOUT
  // 等），诊断才能分清 DNS/连接/TLS 问题。
  const codes = [];
  let cursor = error;
  while (cursor && codes.length < 4) {
    if (cursor.code && !codes.includes(cursor.code)) codes.push(cursor.code);
    cursor = cursor.cause;
  }
  let base = error?.cause?.message || error?.message || String(error || "unknown error");
  const resource = error?.cause?.resource || error?.resource
    || error?.cause?.path || error?.path;
  if (resource) base += ` @${resource}`;
  const raw = codes.length ? `${base} [${codes.join("/")}]` : base;
  // Keep diagnostics useful without leaking credential-bearing URLs.
  return raw
    .replace(/https?:\/\/[^\s"']+/gi, (value) => {
      try { return new URL(value).origin; } catch { return "[url]"; }
    })
    .slice(0, 300);
}

export function asGatewayError(error) {
  if (error instanceof GatewayError) {
    if (error.cause && !error.message.includes(describeError(error))) {
      return new GatewayError(error.code, `${error.message}: ${describeError(error)}`,
        error.status, { cause: error.cause });
    }
    return error;
  }
  return new GatewayError("INTERNAL_ERROR",
    `Spider Gateway internal error: ${describeError(error)}`, 500, { cause: error });
}
