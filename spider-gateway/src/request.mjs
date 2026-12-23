import { GatewayError } from "./errors.mjs";

const ACTIONS = new Set(["home", "homeVod", "category", "detail", "search", "player"]);
// Require one Unicode provider segment and the actual end of the string.
const CATVOD_API = /^\/spider\/[\p{L}\p{N}_-]+\/\d{1,2}(?![\s\S])/u;

function requiredString(value, name, maximum = 4096) {
  if (typeof value !== "string" || value.trim() === "") {
    throw new GatewayError("INVALID_REQUEST", `${name} must be a non-empty string`, 400);
  }
  if (value.length > maximum) {
    throw new GatewayError("INVALID_REQUEST", `${name} is too long`, 400);
  }
  return value;
}

function optionalString(value, name, maximum = 256 * 1024) {
  if (value === undefined || value === null) return "";
  if (typeof value !== "string" || value.length > maximum) {
    throw new GatewayError("INVALID_REQUEST", `${name} must be a string`, 400);
  }
  return value;
}

// 接口隔离标识（Swift 侧规范化接口地址哈希）：只认十六进制，
// 防路径穿越；缺失为旧客户端/桌面形态，走 legacy 目录。
export function validateConfigId(value) {
  if (value === undefined || value === null || value === "") return "";
  if (typeof value !== "string" || !/^[a-f0-9]{8,64}$/.test(value)) {
    throw new GatewayError("INVALID_REQUEST", "configId must be hex", 400);
  }
  return value;
}

export function validateCloudConfig(value) {
  if (value === undefined || value === null) return null;
  if (!value || typeof value !== "object" || Array.isArray(value)) {
    throw new GatewayError("INVALID_REQUEST", "cloudConfig must be an object", 400);
  }
  const result = {};
  for (const [key, entry] of Object.entries(value).slice(0, 32)) {
    if (typeof entry === "string" && entry.length <= 32768) {
      result[key] = entry;
    }
  }
  return result;
}

export function validateInvokeRequest(body) {
  if (!body || typeof body !== "object" || Array.isArray(body)) {
    throw new GatewayError("INVALID_REQUEST", "Request body must be a JSON object", 400);
  }
  if (body.version !== 1) throw new GatewayError("UNSUPPORTED_VERSION", "Only protocol version 1 is supported", 400);
  if (!ACTIONS.has(body.action)) throw new GatewayError("UNSUPPORTED_ACTION", "Unsupported Spider action", 400);
  if (!body.site || typeof body.site !== "object" || Array.isArray(body.site)) {
    throw new GatewayError("INVALID_REQUEST", "site must be an object", 400);
  }
  const site = {
    key: requiredString(body.site.key, "site.key", 256),
    api: requiredString(body.site.api, "site.api", 512),
    jar: requiredString(body.site.jar, "site.jar", 8192),
    ext: optionalString(body.site.ext, "site.ext"),
    quickSearch: body.site.quickSearch === true
  };
  if (!site.api.startsWith("csp_") && !CATVOD_API.test(site.api)) {
    throw new GatewayError("UNSUPPORTED_API", "site.api must be csp_* or a valid /spider/<key>/<type> path", 400);
  }
  const args = body.arguments;
  if (!args || typeof args !== "object" || Array.isArray(args)) {
    throw new GatewayError("INVALID_REQUEST", "arguments must be an object", 400);
  }
  validateArguments(body.action, args);
  return { action: body.action, site, arguments: args,
    configId: validateConfigId(body.configId),
    committedConfigId: validateConfigId(body.committedConfigId),
    // 跨仓救援开关：默认关，用户确认后 Swift 才传 true。
    allowCrossWarehouseRescue: body.allowCrossWarehouseRescue === true,
    cloudConfig: validateCloudConfig(body.cloudConfig) };
}

export function validateCatalogRequest(body) {
  if (!body || typeof body !== "object" || Array.isArray(body)) {
    throw new GatewayError("INVALID_REQUEST", "Request body must be a JSON object", 400);
  }
  return { bundle: requiredString(body.bundle, "bundle", 8192),
    configId: validateConfigId(body.configId),
    committedConfigId: validateConfigId(body.committedConfigId),
    // 跨仓救援开关：默认关，用户确认后 Swift 才传 true。
    allowCrossWarehouseRescue: body.allowCrossWarehouseRescue === true,
    cloudConfig: validateCloudConfig(body.cloudConfig) };
}

function validateArguments(action, args) {
  switch (action) {
    case "home":
      if (typeof args.filter !== "boolean") invalid("arguments.filter must be a boolean");
      break;
    case "homeVod":
      break;
    case "category":
      requiredString(args.tid, "arguments.tid");
      requiredString(args.page, "arguments.page", 32);
      if (typeof args.filter !== "boolean") invalid("arguments.filter must be a boolean");
      if (!args.extend || typeof args.extend !== "object" || Array.isArray(args.extend)) invalid("arguments.extend must be an object");
      break;
    case "detail":
      if (!Array.isArray(args.ids) || args.ids.length === 0 || args.ids.length > 100 || args.ids.some((id) => typeof id !== "string" || id === "")) {
        invalid("arguments.ids must be a non-empty string array");
      }
      break;
    case "search":
      requiredString(args.keyword, "arguments.keyword");
      requiredString(args.page, "arguments.page", 32);
      if (typeof args.quick !== "boolean") invalid("arguments.quick must be a boolean");
      break;
    case "player":
      if (typeof args.flag !== "string") invalid("arguments.flag must be a string");
      requiredString(args.id, "arguments.id");
      if (!Array.isArray(args.vipFlags) || args.vipFlags.some((flag) => typeof flag !== "string")) invalid("arguments.vipFlags must be a string array");
      if (args.verifyResource !== undefined && typeof args.verifyResource !== "boolean") invalid("arguments.verifyResource must be a boolean");
      break;
  }
}

function invalid(message) {
  throw new GatewayError("INVALID_REQUEST", message, 400);
}
