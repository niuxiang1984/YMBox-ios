export class GatewayError extends Error {
  constructor(code, message, status = 500, options = {}) {
    super(message, options);
    this.name = "GatewayError";
    this.code = code;
    this.status = status;
  }
}

export function describeError(error) {
  const raw = error?.cause?.message || error?.message || String(error || "unknown error");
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
