import { createHash } from "node:crypto";
import { readBoundedJSON } from "./bounded-response.mjs";
import { GatewayError } from "./errors.mjs";

const CLOUD_PAN_API = "/spider/cloudpan/3";
const DEFAULT_SEARCH_ENDPOINT = "https://so.252035.xyz/api/search";
const VIDEO_EXTENSIONS = new Set(["mp4", "mkv", "mov", "m4v", "avi", "ts", "m2ts", "webm", "flv"]);
const AUDIO_EXTENSIONS = new Set(["mp3", "flac", "m4a", "aac", "wav", "ogg", "opus", "ape", "wma"]);
const PAN123_DOMAINS = new Set(["123pan.com", "www.123pan.com", "123684.com", "www.123684.com", "123865.com", "www.123865.com"]);
const QUARK_DOMAINS = new Set(["pan.quark.cn"]);
// Spider shape (CatVod QuarkApi.getHeaders/api, verified against
// the AndroidCatVodSpider source 2026-12-26): drive-pc.quark.cn
// host, pr=ucpro&fr=pc only (no uc_param_str on file/sort),
// PC Electron UA, Referer https://pan.quark.cn/ (trailing
// slash), Content-Type application/json even on GET, no Accept
// header (OkHttp default), cookie sent verbatim as stored
// (duplicates/order preserved), __puus spliced from Set-Cookie
// and non-200 retried with the rotated cookie. Our drive host +
// no-slash referer + body-only content-type + normalized/
// minimal-pair cookie shape was rejected on file/sort with
// HTTP 401 code 31004 in every cookie form while the same
// config-centre cookie plays via the source spider, so the
// spider shape leads and the drive host stays as an
// auth-rejection fallback rung (earlier drive-pc failure was
// with uc_param_str and a pre-extraction credential, not this
// exact shape). 2026-12-26 device: direct-read warehouse
// value == host value (1114 chars/14 keys) yet every form
// still 401/31004 — shape/cookie-source excluded; the spider
// actually sends its rotated-store cookie ({md5(cookie):
// rotated}, __puus spliced per response, ~3h expiry, server
// re-issues only on a __puus-less config call, AList #9596),
// while push read the pre-rotation original. Fixes: rotated
// store lookup in readRawWarehouseCredentials + config
// refresh rung in quarkJSON. __kp/__kps/ctoken ride in the
// cookie only in every spider/AList shape (never query);
// uc_param_str appears only on file/download (Java spider).
const QUARK_API_BASE = "https://drive-pc.quark.cn/1/clouddrive/";
const QUARK_ALT_API_BASE = "https://drive.quark.cn/1/clouddrive/";
const QUARK_QUERY = "pr=ucpro&fr=pc";
const QUARK_USER_AGENT = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) quark-cloud-drive/2.5.20 Chrome/100.0.4896.160 Electron/18.3.5.4-b478491100 Safari/537.36 Channel/pckk_other_ch";
// UC 网盘 runs the same clouddrive backend as Quark. Request shape
// from the CatVod UCApi spider: pc-api.uc.cn host, pr=UCBrowser
// query, mobile UA, drive.uc.cn referer, __pus/__puus cookie.
const UC_API_BASE = "https://pc-api.uc.cn/1/clouddrive/";
const UC_QUERY = "pr=UCBrowser&fr=pc&sys=darwin&ve=1.8.6&ut=Nk27FcCv6q1eo6rXz8QHR/nIG6qLA3jh7KdL+agFgcOvww==";
const UC_USER_AGENT = "Mozilla/5.0 (Linux; Android 8.0.0; SM-G955U Build/R16NW) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/116.0.0.0 Mobile Safari/537.36";
const UC_DOMAINS = new Set(["drive.uc.cn", "fast.uc.cn", "drive.ucweb.com"]);

const QUARK_CFG = Object.freeze({
  provider: "quark", label: "夸克", domains: QUARK_DOMAINS,
  apiBase: QUARK_API_BASE, apiBases: [QUARK_API_BASE, QUARK_ALT_API_BASE],
  spiderShape: true, query: QUARK_QUERY, userAgent: QUARK_USER_AGENT,
  referer: "https://pan.quark.cn", apiReferer: "https://pan.quark.cn/",
  cookieKey: "quarkCookie",
  cookieDomainSuffix: "quark.cn", playFrom: "夸克网盘-普画"
});
const UC_CFG = Object.freeze({
  provider: "uc", label: "UC", domains: UC_DOMAINS,
  apiBase: UC_API_BASE, query: UC_QUERY, userAgent: UC_USER_AGENT,
  referer: "https://drive.uc.cn", cookieKey: "ucCookie",
  cookieDomainSuffix: "uc.cn", playFrom: "UC网盘-普画"
});
// Provider table aligned with Swift CloudDriveProvider (8):
// search cloud_types covers the first five; 115/tianyi/xunlei
// names exist so detail/play labels never fall back to generic.
const PROVIDER_NAMES = {
  quark: "夸克网盘", aliyun: "阿里云盘", 123: "123网盘",
  baidu: "百度网盘", uc: "UC网盘", 115: "115网盘",
  tianyi: "天翼网盘", xunlei: "迅雷网盘"
};

export const cloudPanSite = Object.freeze({
  key: "builtin_cloudpan",
  name: "☁️ 网盘聚合",
  api: CLOUD_PAN_API,
  type: 3,
  searchable: 1,
  quickSearch: 1,
  filterable: 0
});

export function isCloudPanSite(site) {
  // 只有内置站走自有 cloud-pan。接口包自带 /spider/cloudpan/3
  // 蜘蛛（同 api 不同 key）必须原样走蜘蛛：它自己带轮换 cookie
  // 做 save/play，自有解析绕开轮换正是推送 31004 的结构性候选
  // （ReelFlow 无自有网盘形态、全委托猫源，2026-12-13 静态分析；
  // player 侧同口径见 server 猫源原样解析注释）。
  return site?.key === cloudPanSite.key;
}

function encodePayload(value) {
  return Buffer.from(JSON.stringify(value)).toString("base64url");
}

function decodePayload(value) {
  try {
    return JSON.parse(Buffer.from(value, "base64url").toString("utf8"));
  } catch {
    throw new Error("网盘资源标识无效");
  }
}

function tryDecodePayload(value) {
  try {
    return decodePayload(value);
  } catch {
    return null;
  }
}

function cleanText(value, fallback = "网盘资源") {
  const text = String(value || "").replace(/[\r\n\t]+/g, " ").trim();
  return text.slice(0, 300) || fallback;
}

function normalizeShareURL(raw, password = "") {
  const value = String(raw || "").trim();
  const urlValue = value.match(/https?:\/\/[^\s|，。]+/iu)?.[0] || value;
  const url = new URL(urlValue);
  const embeddedPassword = value.match(/(?:提取码|密码)[:：\s]*([A-Za-z0-9]{2,12})/u)?.[1] || "";
  const resolvedPassword = String(password || embeddedPassword).trim();
  if (resolvedPassword && !url.searchParams.has("pwd")) url.searchParams.set("pwd", resolvedPassword);
  return url.toString();
}

export function createCloudSearchResult(provider, entry) {
  const note = cleanText(entry.note);
  const image = Array.isArray(entry.images) ? String(entry.images.find(Boolean) || "") : "";
  const payload = {
    provider,
    url: normalizeShareURL(entry.url, entry.password),
    password: String(entry.password || ""),
    note,
    image
  };
  const providerName = PROVIDER_NAMES[provider] || "网盘";
  return {
    vod_id: encodePayload(payload),
    vod_name: note,
    vod_pic: image,
    vod_remarks: providerName
  };
}

export async function searchCloudResources(keyword, fetchValue = fetch, endpoint = DEFAULT_SEARCH_ENDPOINT) {
  const query = cleanText(keyword, "");
  if (!query) return [];
  const endpoints = String(endpoint || DEFAULT_SEARCH_ENDPOINT).split(",").map((value) => value.trim()).filter(Boolean);
  let body;
  let lastError;
  for (const endpointValue of endpoints) {
    const url = new URL(endpointValue);
    url.searchParams.set("kw", query);
    url.searchParams.set("res", "merge");
    url.searchParams.set("cloud_types", "quark,aliyun,123,baidu,uc");
    for (const options of [
      { headers: { accept: "application/json" } },
      {
        method: "POST",
        headers: { accept: "application/json", "content-type": "application/json" },
        body: JSON.stringify({ kw: query, res: "merge", cloud_types: ["quark", "aliyun", "123", "baidu", "uc"] })
      }
    ]) {
      try {
        const response = await fetchValue(url, options);
        if (!response.ok) throw new Error(`HTTP ${response.status}`);
        body = await readBoundedJSON(response);
        if (body?.data?.merged_by_type || body?.merged_by_type) break;
        throw new Error(body?.message || "返回数据无效");
      } catch (error) {
        lastError = error;
      }
    }
    if (body?.data?.merged_by_type || body?.merged_by_type) break;
  }
  if (!body) throw new Error(`网盘搜索服务暂时不可用：${lastError?.message || "请求失败"}`);
  // Some PanSou deployments wrap the documented response in a data object.
  const data = body.data || body;
  if ((body?.code !== undefined && body.code !== 0) || !data?.merged_by_type) {
    throw new Error(body?.message || "网盘搜索服务返回无效数据");
  }
  const merged = data.merged_by_type;
  const values = [];
  const seen = new Set();
  for (const provider of ["quark", "aliyun", "123", "baidu", "uc"]) {
    for (const entry of Array.isArray(merged[provider]) ? merged[provider] : []) {
      try {
        const item = createCloudSearchResult(provider, entry);
        const key = `${provider}\0${decodePayload(item.vod_id).url}`;
        if (seen.has(key)) continue;
        seen.add(key);
        values.push(item);
        if (values.length >= 80) return values;
      } catch {
        // Ignore malformed third-party search entries.
      }
    }
  }
  return values;
}

function cloudDetail(payload, playMap) {
  const entries = Object.entries(playMap || {}).filter(([, value]) => typeof value === "string" && value.length > 0);
  if (entries.length === 0) throw new Error("网盘分享中没有找到可播放视频");
  return {
    list: [{
      vod_id: encodePayload(payload),
      vod_name: payload.note,
      vod_pic: payload.image || "",
      vod_content: `${PROVIDER_NAMES[payload.provider] || "网盘"}分享`,
      vod_play_from: entries.map(([flag]) => flag).join("$$$"),
      vod_play_url: entries.map(([, value]) => value).join("$$$")
    }]
  };
}

function parseQuarkShare(payload, cfg = QUARK_CFG) {
  const url = new URL(payload.url);
  if (!cfg.domains.has(url.hostname.toLowerCase())) throw new Error(`不支持的${cfg.label}网盘分享域名`);
  const match = url.pathname.match(/^\/s\/([^/?#]+)/);
  if (!match) throw new Error(`${cfg.label}网盘分享地址无效`);
  return {
    shareId: match[1],
    password: payload.password || url.searchParams.get("pwd") || ""
  };
}

function quarkHeaders(cookie = "", hasBody = false, cfg = QUARK_CFG) {
  if (cfg.spiderShape) {
    // QuarkApi.getHeaders verbatim: UA + Referer (trailing
    // slash) + Content-Type on every call incl. GET + Cookie.
    // OkHttp adds no Accept header of its own.
    const headers = {
      referer: cfg.apiReferer || cfg.referer,
      "content-type": "application/json",
      "user-agent": cfg.userAgent
    };
    if (cookie) headers.cookie = cookie;
    return headers;
  }
  const headers = {
    accept: "application/json, text/plain, */*",
    referer: cfg.referer,
    "user-agent": cfg.userAgent
  };
  if (hasBody) headers["content-type"] = "application/json";
  if (cookie) headers.cookie = cookie;
  return headers;
}

function stripQuarkPuus(cookie) {
  return String(cookie || "").split(";")
    .map(part => part.trim())
    .filter(part => part && !/^__puus=/.test(part))
    .join("; ");
}

// The spider sends the stored cookie verbatim; the pair users
// copy into the config centre is usually just __pus/__puus, but
// the extracted credential is the full web cookie (2026-12-26:
// 1114 chars, 14 keys incl. ctoken/__kp). Full verbatim leads
// (spider shape), the minimal pair is the next rung. Web
// cookies can carry duplicated key sets (two __kp/__kps/__ktd/
// __puus groups); first occurrence wins for the minimal pair —
// last/longest-wins spliced a __pus from one set with a __puus
// from another, a pair the server never issued together.
function minimalQuarkCookie(cookie) {
  const pairs = new Map();
  for (const part of String(cookie || "").split(";")) {
    const pair = part.trim();
    const eq = pair.indexOf("=");
    if (eq <= 0) continue;
    const key = pair.slice(0, eq).trim();
    if ((key === "__pus" || key === "__puus") && !pairs.has(key)) {
      pairs.set(key, pair);
    }
  }
  return ["__pus", "__puus"]
    .filter(key => pairs.has(key))
    .map(key => pairs.get(key)).join("; ");
}

function quarkPlaybackHeaders(playbackURL, cookie, cfg = QUARK_CFG) {
  const headers = {
    referer: cfg.referer,
    "user-agent": cfg.userAgent
  };
  const hostname = new URL(playbackURL).hostname.toLowerCase();
  if (hostname === cfg.cookieDomainSuffix || hostname.endsWith(`.${cfg.cookieDomainSuffix}`)) {
    // Playback headers reach the player verbatim; a newline in
    // the stored credential must not ride along there either.
    const clean = normalizeCloudCookie(cookie);
    if (clean) headers.cookie = clean;
  }
  return headers;
}

// Engine-config scanning can surface the spider's rotated-cookie store
// ({"/quark/<md5-of-cookie>": "<cookie>"}) flattened as
// "<md5>=__pus=...; __puus=...", which corrupts the first pair and is
// rejected as logged-out. Unwrap that shape (and stray quotes) before
// any provider sees the credential.
export function normalizeCloudCookie(raw) {
  let cookie = String(raw || "").trim();
  if (cookie.length >= 2 && cookie.startsWith('"') && cookie.endsWith('"')) {
    cookie = cookie.slice(1, -1).trim();
  }
  const wrapped = cookie.match(/^[0-9a-f]{32}=((?:__pus|__puus|BDUSS)=[\s\S]+)$/i);
  if (wrapped) cookie = wrapped[1].trim();
  // Already a clean cookie string carrying an auth key: return
  // it verbatim (duplicates, order and values untouched), the
  // way the spider sends the stored cookie. Pair-splitting
  // dedupe (longest-wins per key) spliced __pus/__puus across
  // duplicated web-cookie key sets and reordered the rest —
  // a sent form that differs from the spider's despite the
  // same stored credential (file/sort 401/31004, 2026-12-26).
  // Anything dirty (newlines, JSON, empty values, non-ASCII,
  // missing auth key) still goes through repair/rescue below.
  if (cookie && !/[\r\n]/.test(cookie)
      && /(?:^|;\s*)(?:__pus|__puus|BDUSS)=[^;\s]{8,}/.test(cookie)
      && cookie.split(";").every(part => {
        const pair = part.trim();
        if (!pair) return false;
        const eq = pair.indexOf("=");
        return eq > 0
          && /^[!#$%&'*+\-.^_`|~0-9A-Za-z]+$/.test(pair.slice(0, eq).trim())
          && !/[^\x20-\x7e]/.test(pair)
          && pair.slice(eq + 1).trim().length > 0;
      })) {
    return cookie;
  }
  if (cookie.startsWith("{") || cookie.startsWith("[")) {
    try {
      // Cookie-jar exports ([{name,value,domain,...}]) and nested
      // config objects lose __pus/__puus under plain pair splitting
      // (name/value sit on separate lines, no "="), leaving only
      // stray pairs like lastValid=... and a 401/31001 at file/sort
      // despite a 9KB stored credential. Walk the JSON instead.
      const pairs = [];
      const walk = (node, depth) => {
        if (depth > 6 || node === null || typeof node !== "object") return;
        if (Array.isArray(node)) {
          for (const item of node) {
            // Array-of-strings jar: ["__pus=...", "__puus=..."].
            if (typeof item === "string" && item.includes("=")) pairs.push(item);
            else walk(item, depth + 1);
          }
          return;
        }
        const jarName = node.name ?? node.Name ?? node.key ?? node.Key;
        const jarValue = node.value ?? node.Value ?? node.val ?? node.Val;
        if (typeof jarName === "string" && typeof jarValue === "string"
            && jarName && jarValue) {
          pairs.push(`${jarName}=${jarValue}`);
          return;
        }
        for (const [key, value] of Object.entries(node)) {
          if (typeof value === "string" || typeof value === "number") {
            if (String(value).includes("=") && String(value).includes(";")) {
              pairs.push(String(value));
            } else pairs.push(`${key}=${value}`);
          } else walk(value, depth + 1);
        }
      };
      walk(JSON.parse(cookie), 0);
      if (pairs.length > 0) cookie = pairs.join("; ");
    } catch { /* Fall through to pair splitting. */ }
  }
  // Engine scan may hand back a URL-encoded cookie or duplicate
  // keys from merged stores; either shape is rejected as
  // logged-out (401/31004) despite a complete-looking length.
  if (/%3D|%3B/i.test(cookie) && !cookie.includes("=")) {
    try { cookie = decodeURIComponent(cookie); } catch { /* Keep raw. */ }
  }
  const seen = new Map();
  // Stored credentials are not always ";"-joined: the config-centre
  // scan can hand back one pair per line, and a value itself can
  // carry embedded newlines (e.g. lastValid=<url>\n<url>...).
  // Splitting only on ";" made the whole 9KB string one "pair"
  // containing "\n"; it was dropped as a bad pair, no valid pair
  // remained, and the raw dirty string was returned untouched, so
  // fetch rejected the Cookie header (Headers.append TypeError)
  // on the first authenticated call (file/sort) while anonymous
  // share reads still listed episodes. Split on newlines too:
  // the first line of a multi-line value survives, bare
  // continuation lines (no key=) are dropped.
  for (const part of cookie.split(/[;\r\n]+/)) {
    let pair = part.trim().replace(/^[{,]\s*/, "").replace(/[,}]\s*$/, "");
    // Flattened JSON object shape: "key":"value" / "key": "value".
    const jsonPair = pair.match(/^"([!#$%&'*+\-.^_`|~0-9A-Za-z]+)"\s*:\s*"([^"]*)"$/);
    if (jsonPair) pair = `${jsonPair[1]}=${jsonPair[2]}`;
    const eq = pair.indexOf("=");
    if (eq <= 0) continue;
    // A scanned credential can carry control/non-ASCII bytes
    // (flattened JSON, nickname fields); fetch rejects the whole
    // Cookie header with a bare TypeError. Drop only the bad pair.
    if (/[^\x20-\x7e]/.test(pair)) continue;
    const key = pair.slice(0, eq).trim().replace(/^"|"$/g, "");
    if (!/^[!#$%&'*+\-.^_`|~0-9A-Za-z]+$/.test(key)) continue;
    const value = pair.slice(eq + 1).trim().replace(/^"|"$/g, "");
    if (!value) continue;
    // Merged stores can repeat a key (stale + fresh); the longest
    // value wins, an empty/short later duplicate must not
    // overwrite the real __pus/__puus.
    const existing = seen.get(key);
    if (!existing || value.length > existing.length - key.length - 1) {
      seen.set(key, `${key}=${value}`);
    }
  }
  // Rescue the auth keys from shapes pair splitting cannot see
  // (escaped JSON, "key":"value" fragments inside a larger blob):
  // spiders regex __pus/__puus out of the whole stored string.
  // Unescape layers first: the 9297-char config-centre shape
  // (2026-12-25) normalized to lastValid only — auth keys sat
  // behind escaped JSON / name-value separation / unicode
  // escapes that pair splitting and the plain rescue both miss.
  let unescaped = String(raw || "")
    .replace(/\\u([0-9a-fA-F]{4})/g,
      (_, hex) => String.fromCharCode(parseInt(hex, 16)))
    .replace(/\\"/g, '"').replace(/\\n/g, "\n")
    .replace(/\\\//g, "/").replace(/\\\\/g, "\\");
  // 2026-12-26: the 9297-char stored shape still normalized to
  // lastValid only and contains no literal/escaped __pus at
  // all (host missing-key check agrees), so the auth keys sit
  // behind another encoding layer. Peel percent-encoding and
  // long base64 runs before the rescue scan; decoded text is
  // only scanned for auth keys, never returned raw.
  if (/%[0-9a-fA-F]{2}/.test(unescaped)) {
    try { unescaped += "\n" + decodeURIComponent(unescaped); }
    catch { /* Keep raw for the other layers. */ }
  }
  for (const match of unescaped.matchAll(
    /(?:^|[^A-Za-z0-9+/_-])([A-Za-z0-9+/]{120,}={0,2})/g)) {
    try {
      const decoded = Buffer.from(match[1], "base64")
        .toString("utf8");
      if (/__pus|__puus|BDUSS/.test(decoded)) unescaped += "\n" + decoded;
    } catch { /* Not base64. */ }
  }
  for (const key of ["__pus", "__puus", "BDUSS"]) {
    if (seen.has(key)) continue;
    const candidates = [];
    const collect = (pattern) => {
      for (const match of unescaped.matchAll(pattern)) {
        if (match[1]) candidates.push(match[1]);
      }
    };
    // "name":"__pus","value":"..." (either field order/case).
    collect(new RegExp(
      `"(?:name|key)"\\s*:\\s*"${key}"[^}]{0,200}?"(?:value|val)"\\s*:\\s*"([^"]{8,})"`, "gi"));
    collect(new RegExp(
      `"(?:value|val)"\\s*:\\s*"([^"]{8,})"[^}]{0,200}?"(?:name|key)"\\s*:\\s*"${key}"`, "gi"));
    // "__pus":"..." / __pus=... / '__pus': '...'
    // Value charset is "anything but a delimiter": the old
    // allowlist truncated values containing e.g. ':'/'~'/'!'
    // into a plausible-length but wrong credential.
    collect(new RegExp(
      `${key}["']?\\s*[=:]\\s*["']?([^\\s;"',}\\]]{8,})`, "g"));
    // Single-underscore storage keys (_pus/_puus) seen in some
    // config-centre shapes; normalize back to the real name.
    if (key.startsWith("__")) {
      collect(new RegExp(
        `(?:^|[^_A-Za-z0-9])${key.slice(1)}["']?\\s*[=:]\\s*["']?([^\\s;"',}\\]]{8,})`, "g"));
    }
    candidates.sort((a, b) => b.length - a.length);
    if (candidates.length) seen.set(key, `${key}=${candidates[0]}`);
  }
  // Never hand back the raw string when nothing valid survived:
  // a header-invalid credential must become "no credential"
  // (clear login error / anonymous share read), not a TypeError
  // deep inside file/sort.
  return [...seen.values()].join("; ");
}

// Structural fingerprint of a stored credential for diagnostics:
// shape markers and JSON key names only, never values. The
// 9297-char quark shape (2026-12-26) contains no literal __pus,
// so the next failure must report what the blob actually is.
export function credentialShapeFingerprint(raw) {
  const value = String(raw || "");
  const markers = ["__pus", "__puus", "BDUSS", "lastValid", "cookie",
    "name", "value", "%5F", "%3D", "\\u00", "pan.quark"]
    .filter(marker => value.includes(marker));
  let jsonKeys = "";
  const trimmed = value.trim();
  if (trimmed.startsWith("{") || trimmed.startsWith("[")) {
    try {
      const parsed = JSON.parse(trimmed);
      const keysOf = (node) => node && typeof node === "object"
        && !Array.isArray(node)
        ? Object.keys(node).slice(0, 12)
          .map(key => /^[A-Za-z0-9_.\-]{1,32}$/.test(key) ? key : "?")
        : [];
      const top = Array.isArray(parsed)
        ? keysOf(parsed[0]) : keysOf(parsed);
      if (top.length) jsonKeys = ` json键[${top.join(",")}]`;
    } catch { jsonKeys = " json解析失败"; }
  }
  const semicolons = (value.match(/;/g) || []).length;
  const newlines = (value.match(/\n/g) || []).length;
  const first = trimmed ? trimmed[0].replace(/[A-Za-z0-9]/, "字") : "空";
  return `形态长${value.length} 首${first} 分号${semicolons} 换行${newlines}`
    + ` 标记[${markers.join(",") || "无"}]${jsonKeys}`;
}

export function credentialDiagnostic(cookie) {
  const value = String(cookie || "");
  const pairs = value.split(";").map(part => part.trim()).filter(Boolean)
    .map(part => {
      const eq = part.indexOf("=");
      return eq > 0
        ? [part.slice(0, eq).trim(), part.slice(eq + 1)] : [part, ""];
    });
  const keys = pairs.map(([key]) => key).filter(Boolean);
  // Auth-key value lengths + duplicate keys (never values):
  // truncation/splicing across duplicated key sets is only
  // visible this way when file/sort still rejects every form.
  const authLengths = ["__pus", "__puus", "BDUSS"]
    .map(key => {
      const found = pairs.filter(([name]) => name === key);
      return found.length
        ? `${key}长${found.map(([, v]) => v.length).join("/")}` : "";
    }).filter(Boolean).join(" ");
  const duplicates = [...new Set(keys.filter(
    (key, index) => keys.indexOf(key) !== index))];
  // 键名清单不再全列（14 键挤爆诊断 1000 字截断，
  // 步骤尾被截没）：只报长/键数/关键键长/重复键。
  return `凭据长${value.length}/键${keys.length}`
    + (authLengths ? ` ${authLengths}` : "")
    + (duplicates.length ? ` 重复键[${duplicates.join(",")}]` : "");
}

function updateQuarkCookie(credentials, response, cfg = QUARK_CFG) {
  // Merge both accessors: some runtimes expose getSetCookie
  // but return [] while get("set-cookie") carries the value
  // (and vice versa); a missed rotation capture reads exactly
  // like a dead credential on the next rung.
  const parts = [];
  if (typeof response.headers.getSetCookie === "function") {
    try { parts.push(...response.headers.getSetCookie()); } catch { /* fall through */ }
  }
  const combined = response.headers.get("set-cookie");
  if (combined) parts.push(combined);
  const setCookie = parts.join(";");
  // [^;\s] not [^;,\s]: a comma inside the value must not
  // truncate the rotated __puus.
  const refreshed = setCookie.match(/(?:^|[;,]\s*)__puus=([^;\s]+)/)?.[1];
  // 捕获通道可见性：getSetCookie 条数/combined 长/
  // 捕获长进步骤尾，判 NodeMobile 双通道哪条活着。
  if (credentials && typeof credentials === "object") {
    credentials.__setCookieCapture =
      `捕获getSetCookie${parts.length}条/combined长${combined?.length || 0}`
      + `/__puus${refreshed ? `长${refreshed.length}` : "无"}`;
  }
  if (!refreshed) return "";
  if (!credentials?.[cfg.cookieKey]) return refreshed;
  // Rotation is best-effort: never let a credential-store write fail an
  // otherwise successful API call.
  try {
    if (/(?:^|;\s*)__puus=[^;]*/.test(credentials[cfg.cookieKey])) {
      // 重复 __puus 全替换：只换首个时尾部过期重复键
      // 可能被服务端读到（web cookie 双组键实测）。
      credentials[cfg.cookieKey] = credentials[cfg.cookieKey].replace(
        /(^|;\s*)__puus=[^;]*/g,
        (value, sep) => `${sep}__puus=${refreshed}`
      );
    } else {
      credentials[cfg.cookieKey] = `${credentials[cfg.cookieKey]}; __puus=${refreshed}`;
    }
  } catch { /* Keep the pre-rotation cookie for this request. */ }
  return refreshed;
}

function withRefreshedPuus(cookie, refreshed) {
  if (/(?:^|;\s*)__puus=[^;]*/.test(cookie)) {
    return cookie.replace(/(^|;\s*)__puus=[^;]*/g,
      (value, sep) => `${sep}__puus=${refreshed}`);
  }
  return cookie ? `${cookie}; __puus=${refreshed}` : `__puus=${refreshed}`;
}

function quarkStepName(pathValue, cfg = QUARK_CFG) {
  const pathname = new URL(pathValue, cfg.apiBase).pathname;
  return pathname.replace(/^\/1\/clouddrive\//, "") || pathname;
}

const QUARK_AUTH_CODES = [31001, 31004, 32003];

// __puus 约 3 小时过期，服务端仅在请求不带 __puus 时重发
// （AList quark_uc #9596 实测）：带过期 __puus 的 file/sort
// 被拒 401/31004 且响应不下发新值，去 __puus 直打 file/sort
// 同样不重发——重发口是 GET config（去 __puus 全量 cookie）。
// 蜘蛛靠轮换仓 {md5(cookie): 轮换值} 续命、从不走这步；
// 推送读不到轮换仓（或轮换值也过期）时靠 config 刷新兜底。
// 只报长度/状态，绝不报值。
async function refreshQuarkPuusViaConfig(credentials, fetchValue, cfg, cookie) {
  const stripped = stripQuarkPuus(cookie);
  if (!/(?:^|;\s*)__pus=/.test(stripped)) return "";
  for (const apiBase of cfg.apiBases || [cfg.apiBase]) {
    const host = new URL(apiBase).hostname.replace(/\.quark\.cn$/, "");
    let response;
    try {
      response = await fetchValue(new URL(`config?${cfg.query}`, apiBase), {
        method: "GET",
        redirect: "error",
        signal: AbortSignal.timeout(15_000),
        headers: quarkHeaders(stripped, false, cfg)
      });
    } catch (error) {
      if (credentials && typeof credentials === "object") {
        const steps = Array.isArray(credentials.__cloudPanSteps)
          ? credentials.__cloudPanSteps : [];
        steps.push(`${cfg.label}config刷新 网络错误${error?.name || "fetch"} ${host}·去__puus 未重发__puus`);
        credentials.__cloudPanSteps = steps.slice(-20);
      }
      continue;
    }
    const refreshed = updateQuarkCookie(credentials, response, cfg);
    let code;
    try {
      const value = await readBoundedJSON(response);
      code = value?.code ?? value?.status;
    } catch { /* keep HTTP status only */ }
    if (credentials && typeof credentials === "object") {
      const steps = Array.isArray(credentials.__cloudPanSteps)
        ? credentials.__cloudPanSteps : [];
      steps.push(`${cfg.label}config刷新 HTTP ${response.status}`
        + `${code !== undefined ? ` code ${code}` : ""} ${host}·去__puus`
        + ` 头键[${Object.keys(quarkHeaders(stripped, false, cfg)).join(",")}]`
        + (refreshed ? ` 重发__puus长${refreshed.length}` : " 未重发__puus")
        + (credentials.__setCookieCapture
          ? ` ${credentials.__setCookieCapture}` : ""));
      credentials.__cloudPanSteps = steps.slice(-20);
    }
    if (refreshed) return refreshed;
  }
  return "";
}

async function quarkJSON(pathValue, {
  body,
  credentials,
  fetchValue,
  cfg = QUARK_CFG,
  method = body === undefined ? "GET" : "POST"
}) {
  const step = quarkStepName(pathValue, cfg);
  // Callers may pass an absolute drive URL; normalize to a relative path.
  const parsedPath = new URL(pathValue, cfg.apiBase);
  const relativePath = parsedPath.pathname.replace(/^\/1\/clouddrive\//, "")
    + parsedPath.search;
  const originalDownload = parsedPath.pathname.endsWith("/file/download");
  // Normalize at the single authenticated-call choke point, not
  // only in detail/play entry points: every file/sort, save and
  // play call passes here, including source-episode playback.
  const rawShape = credentials?.[cfg.cookieKey]
    ? credentialShapeFingerprint(credentials[cfg.cookieKey]) : "";
  if (credentials?.[cfg.cookieKey]) {
    credentials[cfg.cookieKey] = normalizeCloudCookie(credentials[cfg.cookieKey]);
  }
  const cookie = credentials?.[cfg.cookieKey] || "";
  // 来源只进步骤尾一处（旧版 shapeNote 再复制一份，
  // 两份长注记把诊断 1000 字截断、config 步骤看不到）。
  const shapeNote = /(?:^|;\s*)__(?:pus|puus)=/.test(cookie)
    ? "" : `，${rawShape}`;
  // Ladder, auth-rejection only: spider shape first (drive-pc
  // host + full cookie verbatim, exactly what QuarkApi sends),
  // then minimal pair, then stripped __puus (__puus is a
  // short-lived signature rotated via Set-Cookie and only kept
  // in-process, so after an app restart the stored one may be
  // stale while __pus is still good; stripped lets the server
  // issue a fresh one), then the same cookie forms on the
  // drive host. A Set-Cookie __puus issued by a rejected
  // response is retried immediately in the same form (spider
  // retries non-200 with the rotated cookie; our precomputed
  // forms used to keep sending the stale one). All rungs
  // rejected = request rejected, reported with diagnostics,
  // not as login expiry.
  const stripped = stripQuarkPuus(cookie);
  const minimal = minimalQuarkCookie(cookie);
  const cookieForms = [
    [cookie, "全量"],
    [minimal, "最小对"],
    [stripQuarkPuus(minimal), "去__puus"],
    [stripped, "全量去__puus"]
  ];
  const forms = [];
  const addForm = (formCookie, label, apiBase) => {
    if (formCookie
        && !forms.some(form => form.cookie === formCookie
          && form.apiBase === apiBase)) {
      forms.push({ cookie: formCookie, label, apiBase });
    }
  };
  for (const apiBase of cfg.apiBases || [cfg.apiBase]) {
    const host = new URL(apiBase).hostname.replace(/\.quark\.cn$/, "");
    for (const [formCookie, label] of cookieForms) {
      addForm(formCookie, `${host}·${label}`, apiBase);
    }
  }
  if (forms.length === 0) {
    forms.push({ cookie, label: "无凭据", apiBase: cfg.apiBase });
  }
  // Share token/detail are public reads (verified anonymous);
  // a stored cookie fetch rejects outright (bare TypeError,
  // e.g. oversized/invalid header in NodeMobile) must not block
  // listing a public share. Anonymous is only reached on that
  // TypeError, never as an auth fallback for save/play.
  const shareRead = ["share/sharepage/token", "share/sharepage/detail"].includes(step);
  if (shareRead && cookie) forms.push({ cookie: "", label: "匿名分享读取", apiBase: cfg.apiBase, anonymousRetry: true });
  const tried = [];
  let configRefreshTried = false;
  for (let formIndex = 0; formIndex < forms.length; formIndex += 1) {
    const form = forms[formIndex];
    let response;
    let refreshedPuus = "";
    let anonymousRetry = false;
    // The reference spider retries HTTP 429 (Quark rate-limits bursts
    // such as detail→save→task→play) instead of failing outright.
    for (let attempt = 0; ; attempt += 1) {
      try {
        response = await fetchValue(new URL(relativePath, form.apiBase || cfg.apiBase), {
          method,
          redirect: "error",
          signal: AbortSignal.timeout(15_000),
          headers: quarkHeaders(form.cookie, body !== undefined, cfg),
          ...(body === undefined ? {} : { body: JSON.stringify(body) })
        });
      } catch (error) {
        if (shareRead && form.cookie && error?.name === "TypeError"
            && forms.some((candidate) => candidate.anonymousRetry)) {
          anonymousRetry = true;
          break;
        }
        const cause = String(error?.cause?.message || error?.message || "")
          // Headers.append errors quote the rejected header value
          // (the cookie itself); never echo it into diagnostics.
          .replace(/(Headers\.append:).*/s, "$1 ***")
          .replace(/[A-Za-z0-9_+/=-]{40,}/g, "***").slice(0, 120);
        throw new Error(`${cfg.label}${step}请求网络错误：${error?.name || "fetch"}${cause ? `（${cause}）` : ""}`);
      }
      refreshedPuus = updateQuarkCookie(credentials, response, cfg) || refreshedPuus;
      if (response.status !== 429 || attempt >= 2) break;
      await response.body?.cancel().catch(() => {});
      await new Promise((resolve) => setTimeout(resolve, 1000));
    }
    if (anonymousRetry) {
      tried.push(`${form.label} TypeError`);
      formIndex = forms.findIndex((candidate) => candidate.anonymousRetry) - 1;
      continue;
    }
    let value = null, failureCode;
    try {
      value = await readBoundedJSON(response);
      failureCode = value?.code ?? value?.status;
    } catch { /* Non-JSON body: keep the HTTP status only. */ }
    // Per-step breadcrumb for diagnostics (key names/lengths
    // only, never values): directory/file-sort, save, task,
    // file/v2/play each leave one line.
    if (credentials && typeof credentials === "object") {
      const steps = Array.isArray(credentials.__cloudPanSteps)
        ? credentials.__cloudPanSteps : [];
      if (credentials.__credentialSource
          && !steps.some(step => step.startsWith("凭据来源"))) {
        steps.push(`凭据来源 ${credentials.__credentialSource}`);
      }
      steps.push(`${cfg.label}${step} HTTP ${response.status}`
        + `${failureCode !== undefined ? ` code ${failureCode}` : ""}`
        + ` ${form.label} ${credentialDiagnostic(form.cookie)}`
        + (refreshedPuus ? ` set-cookie__puus长${refreshedPuus.length}` : ""));
      credentials.__cloudPanSteps = steps.slice(-20);
    }
    if (originalDownload && Number(failureCode) === 23018) {
      throw new GatewayError("CLOUD_ORIGINAL_SIZE_LIMIT", `${cfg.label}限制该文件的原画地址`, 422);
    }
    const authRejected = [401, 403].includes(response.status)
      || QUARK_AUTH_CODES.includes(Number(failureCode));
    if (authRejected) {
      // Server issued a fresh __puus on the rejected response:
      // retry this exact form with it before the next rung.
      if (refreshedPuus && !form.refreshedRetry
          && !form.cookie.includes(`__puus=${refreshedPuus}`)) {
        const retryCookie = withRefreshedPuus(form.cookie, refreshedPuus);
        if (!forms.some(candidate => candidate.cookie === retryCookie
            && candidate.apiBase === form.apiBase)) {
          forms.splice(formIndex + 1, 0, {
            cookie: retryCookie, label: `${form.label}+新__puus`,
            apiBase: form.apiBase, refreshedRetry: true
          });
        }
      }
      if (formIndex + 1 < forms.length
          && !forms[formIndex + 1].anonymousRetry) {
        tried.push(`${form.label} HTTP ${response.status}`
          + `${failureCode !== undefined ? ` code ${failureCode}` : ""}`);
        continue;
      }
      // All cookie forms rejected: the stored __puus is the
      // spider's pre-rotation original (expired ~3h, server
      // re-issues only on a __puus-less config call). Refresh
      // once via config and retry this step with the fresh
      // __puus spliced into the full cookie.
      if (!shareRead && !configRefreshTried && cookie) {
        configRefreshTried = true;
        const fresh = await refreshQuarkPuusViaConfig(
          credentials, fetchValue, cfg, cookie);
        const storedPuus = cookie.match(/(?:^|;\s*)__puus=([^;]*)/)?.[1];
        if (fresh && fresh !== storedPuus) {
          tried.push(`${form.label} HTTP ${response.status}`
            + `${failureCode !== undefined ? ` code ${failureCode}` : ""}`);
          for (const apiBase of cfg.apiBases || [cfg.apiBase]) {
            const host = new URL(apiBase).hostname
              .replace(/\.quark\.cn$/, "");
            forms.push({
              cookie: withRefreshedPuus(cookie, fresh),
              label: `${host}·config刷新新__puus`,
              apiBase, refreshedRetry: true
            });
          }
          continue;
        }
      }
    }
    const triedNote = tried.length ? `，已试${tried.join("/")}` : "";
    // 步骤尾（config 刷新重发与否等）进错误尾：此前只进
    // __cloudPanSteps，抛错时诊断看不到刷新结果，无法判层。
    const stepsTail = Array.isArray(credentials?.__cloudPanSteps)
      ? credentials.__cloudPanSteps.filter(step =>
          step.includes("config刷新") || step.includes("凭据来源"))
          .slice(-3).map(step => step.slice(0, 420))
      : [];
    const stepsNote = stepsTail.length ? `，步骤[${stepsTail.join(" | ")}]` : "";
    if (!response.ok) {
      if (authRejected) {
        throw new GatewayError("CLOUD_AUTH_REQUIRED",
          `${cfg.label}请求被拒（${step} HTTP ${response.status}${failureCode !== undefined ? `，code ${failureCode}` : ""}${triedNote}${stepsNote}，${credentialDiagnostic(cookie)}${shapeNote}）`, 401);
      }
      if ([429, 503].includes(response.status)) throw new GatewayError("CLOUD_BUSY", `${cfg.label}暂时繁忙（${step} HTTP ${response.status}）`, 503);
      throw new Error(`${cfg.label}${step}返回 HTTP ${response.status}${failureCode !== undefined ? `，code ${failureCode}` : ""}`);
    }
    if (failureCode !== undefined && ![0, 200].includes(Number(failureCode))) {
      if (authRejected) {
        throw new GatewayError("CLOUD_AUTH_REQUIRED",
          `${cfg.label}请求被拒（${step} HTTP ${response.status}，code ${failureCode}${triedNote}${stepsNote}，${credentialDiagnostic(cookie)}${shapeNote}）`, 401);
      }
      throw new Error(`${cfg.label}${step}失败（code ${failureCode}）`);
    }
    // Stripped-__puus form succeeded: if the server issued no fresh
    // __puus, drop the stale one from the stored credential so later
    // calls do not repeat the doomed first form. Keep the rest of
    // the stored cookie untouched.
    const originalPuus = cookie
      .match(/(?:^|;\s*)__puus=([^;]*)/)?.[1];
    if (!/(?:^|;\s*)__puus=/.test(form.cookie)
        && originalPuus && credentials?.[cfg.cookieKey]
        && credentials[cfg.cookieKey].includes(
          `__puus=${originalPuus}`)) {
      try {
        credentials[cfg.cookieKey] =
          stripQuarkPuus(credentials[cfg.cookieKey]);
      } catch { /* Best effort. */ }
    }
    return value;
  }
  throw new Error(`${cfg.label}${step}失败`);
}

async function quarkShareToken(share, credentials, fetchValue, cfg = QUARK_CFG) {
  const body = await quarkJSON(`share/sharepage/token?${cfg.query}`, {
    body: { pwd_id: share.shareId, passcode: share.password },
    credentials,
    fetchValue,
    cfg
  });
  const token = body?.data?.stoken;
  if (!token) throw new Error(`${cfg.label}分享链接已失效，或提取码不正确`);
  return token;
}

async function listQuarkFolder(share, stoken, folderId, credentials, fetchValue, cfg = QUARK_CFG) {
  const files = [];
  for (let page = 1; page <= 20; page += 1) {
    const url = new URL(`share/sharepage/detail?${cfg.query}`, cfg.apiBase);
    for (const [name, value] of Object.entries({
      pwd_id: share.shareId,
      stoken,
      pdir_fid: String(folderId),
      force: "0",
      _page: String(page),
      _size: "200",
      _sort: "file_type:asc,file_name:asc"
    })) url.searchParams.set(name, value);
    const body = await quarkJSON(url, { credentials, fetchValue, cfg });
    const pageFiles = Array.isArray(body?.data?.list) ? body.data.list : [];
    files.push(...pageFiles);
    const total = Number(body?.metadata?._total ?? body?.data?.metadata?._total ?? pageFiles.length);
    if (pageFiles.length === 0 || page * 200 >= total) break;
  }
  return files;
}

async function collectQuarkVideos(share, stoken, credentials, fetchValue, targetFileId, cfg = QUARK_CFG) {
  const videos = [];
  const queue = [{ id: "0", prefix: "" }];
  const visited = new Set();
  while (queue.length > 0 && visited.size < 100 && videos.length < 200) {
    const folder = queue.shift();
    if (visited.has(String(folder.id))) continue;
    visited.add(String(folder.id));
    const files = await listQuarkFolder(share, stoken, folder.id, credentials, fetchValue, cfg);
    for (const file of files) {
      if (file?.dir === true || Number(file?.dir) === 1) {
        queue.push({ id: file.fid, prefix: `${folder.prefix}${cleanText(file.file_name)}/` });
      } else if (
        file?.obj_category === "video" || file?.obj_category === "audio"
        || VIDEO_EXTENSIONS.has(String(file?.file_name || "").split(".").pop()?.toLowerCase())
        || AUDIO_EXTENSIONS.has(String(file?.file_name || "").split(".").pop()?.toLowerCase())
      ) {
        // The 5MB floor filters video detail listings; audio
        // shares (FLAC albums) and a source-chosen target episode
        // must survive regardless of that floor.
        const isAudio = file?.obj_category === "audio"
          || AUDIO_EXTENSIONS.has(String(file?.file_name || "").split(".").pop()?.toLowerCase());
        if (!isAudio && Number(file?.size || 0) < 5 * 1024 * 1024
            && file.fid !== targetFileId) continue;
        videos.push({
          displayName: `${folder.prefix}${cleanText(file.file_name)}`,
          fileId: file.fid,
          fileToken: file.share_fid_token || "",
          fileName: String(file.file_name || ""),
          size: Number(file.size || 0)
        });
        if (targetFileId && file.fid === targetFileId) return videos;
      }
    }
  }
  return videos;
}

const sourcePlaybackQueues = new WeakMap();

export async function playQuarkSourceEpisode(file, credentials, fetchValue, originalFile) {
  const owner = credentials.quarkCookie.match(/(?:^|;\s*)__pus=([^;]+)/)?.[1] || credentials.quarkCookie;
  const resource = createHash("sha256").update(owner).update("\0").update(file.shareId)
    .update("\0").update(file.fileId).digest("hex");
  let queues = sourcePlaybackQueues.get(credentials);
  if (!queues) { queues = new Map(); sourcePlaybackQueues.set(credentials, queues); }
  const operation = (queues.get(resource) || Promise.resolve()).then(async () => {
    const files = await collectQuarkVideos({ shareId: file.shareId }, file.stoken,
      credentials, fetchValue, file.fileId);
    const metadata = files.find(item => item.fileId === file.fileId);
    if (!metadata) throw new Error("夸克分享中没有找到该剧集，请重新打开资源详情");
    const verifiedFile = { ...file, ...metadata };
    const savedFileId = await cachedQuarkSourceFile(verifiedFile, resource, credentials, fetchValue);
    if (!originalFile) return quarkPlaybackForSavedFile(savedFileId, credentials, fetchValue);
    try {
      const body = await quarkJSON(`file/download?${QUARK_QUERY}`, {
        body: { fids: [savedFileId] }, credentials, fetchValue
      });
      const entries = Array.isArray(body?.data) ? body.data : [];
      const entry = entries.find(item => item?.fid === savedFileId)
        || (entries.length === 1 && !entries[0]?.fid ? entries[0] : undefined);
      const url = new URL(entry?.download_url);
      if (url.protocol !== "https:" || url.username || url.password) {
        throw new Error("夸克原画地址无效");
      }
      return { parse: 0, jx: 0, url: url.toString(),
        header: quarkPlaybackHeaders(url.toString(), credentials.quarkCookie) };
    } catch (error) {
      if (error?.code !== "CLOUD_ORIGINAL_SIZE_LIMIT") throw error;
      return { ...await quarkPlaybackForSavedFile(savedFileId, credentials, fetchValue),
        playbackNotice: "quark-original-size-limit" };
    }
  });
  const tail = operation.then(() => {}, () => {});
  queues.set(resource, tail);
  tail.then(() => { if (queues.get(resource) === tail) queues.delete(resource); });
  return operation;
}

async function cachedQuarkSourceFile(file, resource, credentials, fetchValue) {
  const name = `.TVBox源播放-${resource.slice(0, 24)}`;
  let directoryId;
  for (let page = 1; page <= 100; page += 1) {
    const listing = await quarkJSON(`file/sort?${QUARK_QUERY}&pdir_fid=0&_page=${page}&_size=200&_sort=file_type:asc,updated_at:desc`, {
      credentials, fetchValue
    });
    const entries = listing?.data?.list || [];
    directoryId = entries.find(item => Number(item?.dir) === 1 && item.file_name === name)?.fid;
    if (directoryId) break;
    const total = Number(listing?.metadata?._total ?? listing?.data?.metadata?._total);
    if (entries.length < 200 || (Number.isFinite(total) && page * 200 >= total)) break;
    if (page === 100) throw new Error("夸克目录过多，无法安全定位播放缓存");
  }
  if (!directoryId) {
    const created = await quarkJSON(`file?${QUARK_QUERY}`, {
      body: { pdir_fid: "0", file_name: name, dir_path: "", dir_init_lock: false }, credentials, fetchValue
    });
    directoryId = created?.data?.fid;
  }
  if (!directoryId) throw new Error("无法创建夸克播放缓存目录");
  const contents = await quarkJSON(`file/sort?${QUARK_QUERY}&pdir_fid=${encodeURIComponent(directoryId)}&_page=1&_size=200`, {
    credentials, fetchValue
  });
  const files = contents?.data?.list || [];
  if (files.length === 0) return saveQuarkShareFile(file, credentials, fetchValue, directoryId);
  if (files.length === 1 && Number(files[0].dir || 0) === 0 && files[0].fid
      && files[0].file_name === file.fileName && Number(files[0].size) === file.size) {
    return files[0].fid;
  }
  // Never delete or overwrite files added by the user to this resource's folder.
  throw new Error("夸克播放缓存内容与原文件不一致");
}

async function detailQuark(payload, credentials, fetchValue, cfg = QUARK_CFG) {
  if (credentials?.[cfg.cookieKey]) {
    credentials[cfg.cookieKey] = normalizeCloudCookie(credentials[cfg.cookieKey]);
  }
  const share = parseQuarkShare(payload, cfg);
  const stoken = await quarkShareToken(share, credentials, fetchValue, cfg);
  const videos = await collectQuarkVideos(share, stoken, credentials, fetchValue, undefined, cfg);
  if (videos.length === 0) throw new Error(`${cfg.label}网盘分享中没有找到可播放视频`);
  const episodes = videos.map((file) => {
    const id = encodePayload({
      provider: cfg.provider,
      shareId: share.shareId,
      stoken,
      fileId: file.fileId,
      fileToken: file.fileToken
    });
    return `${cleanText(file.displayName)}$${id}`;
  }).join("#");
  return {
    list: [{
      vod_id: encodePayload(payload),
      vod_name: payload.note,
      vod_pic: payload.image || "",
      vod_content: `${cfg.label}网盘分享`,
      vod_play_from: cfg.playFrom,
      vod_play_url: episodes
    }]
  };
}

function shouldRetryQuarkShare(error) {
  return /HTTP 404|分享链接已失效|提取码不正确/u.test(String(error?.message || error));
}

async function detailQuarkWithFallback(payload, credentials, fetchValue, searchEndpoint) {
  try {
    return await detailQuark(payload, credentials, fetchValue);
  } catch (initialError) {
    if (!shouldRetryQuarkShare(initialError)) throw initialError;
    let alternatives;
    try {
      alternatives = await searchCloudResources(payload.note, fetchValue, searchEndpoint);
    } catch {
      throw initialError;
    }
    const originalURL = normalizeShareURL(payload.url, payload.password);
    for (const item of alternatives) {
      const candidate = tryDecodePayload(item?.vod_id);
      if (candidate?.provider !== "quark") continue;
      let candidateURL;
      try {
        candidateURL = normalizeShareURL(candidate.url, candidate.password);
      } catch {
        continue;
      }
      if (candidateURL === originalURL) continue;
      try {
        return await detailQuark(
          { ...candidate, note: payload.note, image: payload.image || candidate.image || "" },
          credentials,
          fetchValue
        );
      } catch {
        // Search indexes can contain multiple expired shares; try the next one.
      }
    }
    throw initialError;
  }
}

function quarkCacheDirectoryName(cookie) {
  const owner = createHash("sha256").update(cookie).digest("hex").slice(0, 10);
  return `.TVBox播放缓存-${owner}`;
}

async function ensureQuarkCacheDirectory(credentials, fetchValue, cfg = QUARK_CFG) {
  const name = quarkCacheDirectoryName(credentials[cfg.cookieKey]);
  const listing = await quarkJSON(`file/sort?${cfg.query}&pdir_fid=0&_page=1&_size=200&_sort=file_type:asc,updated_at:desc`, {
    credentials,
    fetchValue,
    cfg
  });
  const existing = listing?.data?.list?.find((file) => Number(file?.dir) === 1 && file?.file_name === name);
  if (existing?.fid) return existing.fid;
  const created = await quarkJSON(`file?${cfg.query}`, {
    body: { pdir_fid: "0", file_name: name, dir_path: "", dir_init_lock: false },
    credentials,
    fetchValue,
    cfg
  });
  if (!created?.data?.fid) throw new Error(`无法创建${cfg.label}播放缓存目录`);
  return created.data.fid;
}

async function clearQuarkCacheDirectory(directoryId, credentials, fetchValue, cfg = QUARK_CFG) {
  const listing = await quarkJSON(`file/sort?${cfg.query}&pdir_fid=${encodeURIComponent(directoryId)}&_page=1&_size=200&_sort=file_type:asc,updated_at:desc`, {
    credentials,
    fetchValue,
    cfg
  });
  const fileIds = (listing?.data?.list || []).map((file) => file?.fid).filter(Boolean);
  if (fileIds.length === 0) return;
  await quarkJSON(`file/delete?${cfg.query}`, {
    body: { action_type: 2, filelist: fileIds, exclude_fids: [] },
    credentials,
    fetchValue,
    cfg
  });
}

async function saveQuarkShareFile(file, credentials, fetchValue, targetDirectoryId, cfg = QUARK_CFG) {
  const directoryId = targetDirectoryId || await ensureQuarkCacheDirectory(credentials, fetchValue, cfg);
  if (!targetDirectoryId) await clearQuarkCacheDirectory(directoryId, credentials, fetchValue, cfg);
  const saved = await quarkJSON(`share/sharepage/save?${cfg.query}`, {
    body: {
      fid_list: [file.fileId],
      fid_token_list: [file.fileToken],
      to_pdir_fid: directoryId,
      pwd_id: file.shareId,
      stoken: file.stoken,
      pdir_fid: "0",
      scene: "link"
    },
    credentials,
    fetchValue,
    cfg
  });
  const taskId = saved?.data?.task_id;
  if (!taskId) throw new Error(`${cfg.label}网盘无法保存分享文件，请检查账号空间`);
  // Reference spider polls ~1s × 6; 300ms × 6 (1.8s) expired before
  // large transfers finished registering.
  for (let retry = 0; retry < 12; retry += 1) {
    const task = await quarkJSON(`task?${cfg.query}&task_id=${encodeURIComponent(taskId)}&retry_index=${retry}`, {
      credentials,
      fetchValue,
      cfg
    });
    const fileId = task?.data?.save_as?.save_as_top_fids?.[0];
    if (fileId) return fileId;
    await new Promise((resolve) => setTimeout(resolve, 500));
  }
  throw new Error(`${cfg.label}网盘保存文件超时（task 轮询 12 次未完成），请稍后重试`);
}

async function playQuark(episodeID, credentials, fetchValue, cfg = QUARK_CFG) {
  if (credentials?.[cfg.cookieKey]) {
    credentials[cfg.cookieKey] = normalizeCloudCookie(credentials[cfg.cookieKey]);
  }
  if (!credentials?.[cfg.cookieKey]) {
    throw new Error(`请先在“设置 → 网盘账号”中扫码登录${cfg.label}网盘`);
  }
  const file = decodePayload(episodeID);
  const savedFileId = await saveQuarkShareFile(file, credentials, fetchValue, undefined, cfg);
  return quarkPlaybackForSavedFile(savedFileId, credentials, fetchValue, cfg);
}

async function quarkPlaybackForSavedFile(savedFileId, credentials, fetchValue, cfg = QUARK_CFG) {
  const body = await quarkJSON(`file/v2/play?${cfg.query}`, {
    body: {
      fid: savedFileId,
      resolutions: "normal,low,high,super,2k,4k",
      supports: "fmp4"
    },
    credentials,
    fetchValue,
    cfg
  });
  const videos = Array.isArray(body?.data?.video_list) ? body.data.video_list : [];
  const qualityNames = new Map([
    ["4k", "4K"],
    ["2k", "2K"],
    ["super", "超清"],
    ["high", "高清"],
    ["normal", "标清"],
    ["low", "流畅"]
  ]);
  const qualityVideos = [...qualityNames.keys()]
    .map((resolution) => videos.find(
      (video) => String(video?.resolution || "").toLowerCase() === resolution
        && video?.video_info?.url
    ))
    .filter(Boolean);
  const knownURLs = new Set(qualityVideos.map((video) => video.video_info.url));
  qualityVideos.push(...videos.filter(
    (video) => video?.video_info?.url && !knownURLs.has(video.video_info.url)
  ));
  const selected = qualityVideos[0];
  const playbackURL = selected?.video_info?.url;
  if (!playbackURL) {
    // Audio shares have no transcode list; play the saved
    // original file instead of failing after listing episodes.
    const download = await quarkJSON(`file/download?${cfg.query}`, {
      body: { fids: [savedFileId] }, credentials, fetchValue, cfg
    });
    const entries = Array.isArray(download?.data) ? download.data : [];
    const entry = entries.find((item) => item?.fid === savedFileId)
      || (entries.length === 1 ? entries[0] : undefined);
    const url = new URL(entry?.download_url || "");
    if (url.protocol !== "https:" || url.username || url.password) {
      throw new Error(`${cfg.label}网盘没有返回可播放地址（请求被拒或文件不可用）`);
    }
    return {
      parse: 0, jx: 0, url: url.toString(),
      header: quarkPlaybackHeaders(url.toString(), credentials[cfg.cookieKey], cfg)
    };
  }
  return {
    parse: 0,
    jx: 0,
    url: playbackURL,
    header: quarkPlaybackHeaders(playbackURL, credentials[cfg.cookieKey], cfg),
    qualityOptions: qualityVideos.map((video, index) => {
      const resolution = String(video?.resolution || "").toLowerCase();
      return {
        name: qualityNames.get(resolution) || `线路${index + 1}`,
        url: video.video_info.url
      };
    })
  };
}

let crcTable;
function crc32(value) {
  crcTable ||= Array.from({ length: 256 }, (_, index) => {
    let current = index;
    for (let bit = 0; bit < 8; bit += 1) current = (current & 1) ? 0xedb88320 ^ (current >>> 1) : current >>> 1;
    return current >>> 0;
  });
  let current = 0xffffffff;
  for (const byte of Buffer.from(value)) current = crcTable[(current ^ byte) & 0xff] ^ (current >>> 8);
  return (current ^ 0xffffffff) >>> 0;
}

function signed123URL(rawURL, now = new Date(), randomValue = Math.random()) {
  const url = new URL(rawURL);
  const chinaTime = new Date(now.getTime() + 8 * 60 * 60 * 1000);
  const pad = (value) => String(value).padStart(2, "0");
  const digits = `${chinaTime.getUTCFullYear()}${pad(chinaTime.getUTCMonth() + 1)}${pad(chinaTime.getUTCDate())}${pad(chinaTime.getUTCHours())}${pad(chinaTime.getUTCMinutes())}`;
  const table = "adefghlmyijnopkqrstubcvwsz";
  const timeSign = String(crc32([...digits].map((digit) => table[Number(digit)]).join("")));
  const timestamp = String(Math.floor(now.getTime() / 1000));
  const random = String(Math.round(10_000_000 * randomValue));
  const dataSign = String(crc32([timestamp, random, url.pathname, "web", "3", timeSign].join("|")));
  url.searchParams.set(timeSign, `${timestamp}-${random}-${dataSign}`);
  return url;
}

function parse123Share(payload) {
  const url = new URL(payload.url);
  if (!PAN123_DOMAINS.has(url.hostname.toLowerCase())) throw new Error("不支持的 123 网盘分享域名");
  const match = url.pathname.match(/^\/s\/([^/?#]+)/);
  if (!match) throw new Error("123 网盘分享地址无效");
  return { shareKey: match[1], password: payload.password || url.searchParams.get("pwd") || "" };
}

function pan123Headers() {
  return {
    origin: "https://yun.123pan.com",
    referer: "https://yun.123pan.com/",
    platform: "web",
    "app-version": "3",
    "user-agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) TVBox"
  };
}

async function pan123JSON(url, options, fetchValue) {
  const response = await fetchValue(url, options);
  if (!response.ok) throw new Error(`123 网盘返回 HTTP ${response.status}`);
  const body = await readBoundedJSON(response);
  if (body?.code !== 0) throw new Error(body?.message || "123 网盘请求失败");
  return body;
}

async function list123Folder(share, parentFileId, fetchValue) {
  const files = [];
  for (let page = 1; page <= 20; page += 1) {
    const url = signed123URL("https://yun.123pan.com/b/api/share/get");
    for (const [name, value] of Object.entries({
      limit: "100", next: "0", orderBy: "file_id", orderDirection: "desc",
      parentFileId: String(parentFileId), Page: String(page), shareKey: share.shareKey, SharePwd: share.password
    })) url.searchParams.set(name, value);
    const body = await pan123JSON(url, { headers: pan123Headers() }, fetchValue);
    const pageFiles = Array.isArray(body?.data?.InfoList) ? body.data.InfoList : [];
    files.push(...pageFiles);
    if (pageFiles.length === 0 || body?.data?.Next === "-1") break;
  }
  return files;
}

function isVideoFile(file) {
  if (Number(file.Type) === 1) return false;
  const extension = String(file.FileName || "").split(".").pop()?.toLowerCase() || "";
  return VIDEO_EXTENSIONS.has(extension) || Number(file.Size || 0) >= 50 * 1024 * 1024;
}

async function collect123Videos(share, fetchValue) {
  const videos = [];
  const queue = [{ id: 0, prefix: "" }];
  const visited = new Set();
  while (queue.length > 0 && visited.size < 100 && videos.length < 200) {
    const folder = queue.shift();
    if (visited.has(String(folder.id))) continue;
    visited.add(String(folder.id));
    const files = await list123Folder(share, folder.id, fetchValue);
    for (const file of files) {
      if (Number(file.Type) === 1) {
        queue.push({ id: file.FileId, prefix: `${folder.prefix}${cleanText(file.FileName)}/` });
      } else if (isVideoFile(file)) {
        videos.push({ ...file, displayName: `${folder.prefix}${cleanText(file.FileName)}` });
      }
    }
  }
  return videos;
}

async function detail123(payload, fetchValue) {
  const share = parse123Share(payload);
  const videos = await collect123Videos(share, fetchValue);
  if (videos.length === 0) throw new Error("123 网盘分享中没有找到可播放视频");
  const episodes = videos.map((file) => {
    const id = encodePayload({
      provider: "123", shareKey: share.shareKey, password: share.password,
      fileId: file.FileId, etag: file.Etag || "", s3KeyFlag: file.S3KeyFlag || "", size: Number(file.Size || 0)
    });
    return `${cleanText(file.displayName)}$${id}`;
  });
  return {
    list: [{
      vod_id: encodePayload(payload), vod_name: payload.note, vod_pic: payload.image || "",
      vod_content: "123 网盘分享", vod_play_from: "123网盘", vod_play_url: episodes.join("#")
    }]
  };
}

async function play123(episodeID, fetchValue) {
  const file = decodePayload(episodeID);
  const url = signed123URL("https://yun.123pan.com/b/api/share/download/info");
  const body = await pan123JSON(url, {
    method: "POST",
    headers: { ...pan123Headers(), "content-type": "application/json" },
    body: JSON.stringify({
      shareKey: file.shareKey, SharePwd: file.password || "", etag: file.etag || "",
      fileId: file.fileId, s3keyFlag: file.s3KeyFlag || "", size: file.size || 0
    })
  }, fetchValue);
  let playbackURL = body?.data?.DownloadURL || "";
  if (!playbackURL) throw new Error("123 网盘没有返回播放地址");
  const wrapped = new URL(playbackURL);
  const params = wrapped.searchParams.get("params");
  if (params) {
    try { playbackURL = Buffer.from(params, "base64").toString("utf8"); } catch { /* Keep original URL. */ }
  }
  const redirect = await fetchValue(playbackURL, { redirect: "manual", headers: { referer: "https://yun.123pan.com/" } });
  if (redirect.status >= 300 && redirect.status < 400 && redirect.headers.get("location")) {
    playbackURL = new URL(redirect.headers.get("location"), playbackURL).toString();
  } else if (redirect.ok && (redirect.headers.get("content-type") || "").includes("application/json")) {
    const value = await readBoundedJSON(redirect);
    playbackURL = value?.data?.redirect_url || playbackURL;
  }
  return { parse: 0, jx: 0, url: playbackURL, header: { Referer: "https://yun.123pan.com/" } };
}

// --- 百度网盘 ---
// Share listing shape from the TV DriveCheckService reference:
// POST /share/verify?surl= (pwd) -> randsk/BDCLND, then
// GET /share/list?shorturl=&root=1 for the root and
// ?shareid=&uk=&dir= for subfolders. Playback reuses the
// CatVod-episode resolver in catvod-cloud-player.mjs
// (sharedownload + transfer fallback), which needs
// surl/shareId/uk/fsId/pwd — all captured here.
const BAIDU_UA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36";

function parseBaiduShare(payload) {
  const url = new URL(payload.url);
  if (url.hostname.toLowerCase() !== "pan.baidu.com") {
    throw new Error("不支持的百度网盘分享域名");
  }
  const match = url.pathname.match(/^\/s\/1?([A-Za-z0-9_-]+)/);
  const surl = match?.[1] || url.searchParams.get("surl") || "";
  if (!surl) throw new Error("百度网盘分享地址无效");
  return {
    surl,
    password: payload.password || url.searchParams.get("pwd") || ""
  };
}

async function baiduJSON(url, options, fetchValue) {
  const response = await fetchValue(url, {
    ...options,
    signal: AbortSignal.timeout(15_000)
  });
  if (!response.ok) throw new Error(`百度网盘返回 HTTP ${response.status}`);
  const body = await readBoundedJSON(response);
  const errno = body?.errno;
  if (errno !== undefined && errno !== 0) {
    if ([-9, -12].includes(errno)) {
      throw new Error("百度分享需要提取码，或提取码不正确");
    }
    if (errno === -6) {
      throw new GatewayError("CLOUD_AUTH_REQUIRED",
        "百度请求被拒（登录态失效），请在配置中心重新登录百度网盘", 401);
    }
    throw new Error(`百度网盘请求失败（errno ${errno}）`);
  }
  return { body, response };
}

async function detailBaidu(payload, credentials, fetchValue) {
  const share = parseBaiduShare(payload);
  let cookie = credentials?.baiduCookie
    ? normalizeCloudCookie(credentials.baiduCookie) : "";
  const headers = () => ({
    accept: "application/json, text/plain, */*",
    referer: `https://pan.baidu.com/s/1${share.surl}`,
    "user-agent": BAIDU_UA,
    ...(cookie ? { cookie } : {})
  });
  if (share.password) {
    const { body } = await baiduJSON(
      `https://pan.baidu.com/share/verify?surl=${encodeURIComponent(share.surl)}`
        + `&t=${Date.now()}&channel=chunlei&web=1&app_id=250528&clienttype=0`,
      {
        method: "POST",
        headers: { ...headers(), "content-type": "application/x-www-form-urlencoded" },
        body: new URLSearchParams({ pwd: share.password, vcode: "", vcode_str: "" })
      },
      fetchValue
    );
    const randsk = body?.randsk || "";
    if (randsk) {
      cookie = cookie
        ? `${cookie.replace(/(?:^|;\s*)BDCLND=[^;]*/g, "").replace(/^;\s*/, "")}; BDCLND=${randsk}`
        : `BDCLND=${randsk}`;
    }
  }
  const listFolder = async (dir, shareid, uk) => {
    const files = [];
    for (let page = 1; page <= 20; page += 1) {
      const url = new URL("https://pan.baidu.com/share/list");
      const params = dir === null
        ? { web: "1", page: String(page), num: "100", order: "time", desc: "1",
            showempty: "0", shorturl: share.surl, root: "1", clienttype: "0" }
        : { web: "1", page: String(page), num: "100", order: "time", desc: "1",
            showempty: "0", shareid: String(shareid), uk: String(uk),
            dir, root: "0", clienttype: "0" };
      for (const [name, value] of Object.entries(params)) url.searchParams.set(name, value);
      const { body } = await baiduJSON(url, { headers: headers() }, fetchValue);
      const pageFiles = Array.isArray(body?.list) ? body.list : [];
      files.push(...pageFiles);
      if (pageFiles.length < 100) return { files, body };
    }
    return { files, body: null };
  };
  const root = await listFolder(null);
  const shareid = root.body?.shareid ?? root.body?.share_id
    ?? root.body?.data?.shareid ?? "";
  const uk = root.body?.uk ?? root.body?.data?.uk ?? "";
  const videos = [];
  const queue = [{ files: root.files, prefix: "" }];
  let folders = 0;
  while (queue.length > 0 && folders < 100 && videos.length < 200) {
    const { files, prefix } = queue.shift();
    for (const file of files) {
      const name = String(file?.server_filename || "");
      if (Number(file?.isdir) === 1) {
        if (!shareid || !uk || !file?.path) continue;
        folders += 1;
        const sub = await listFolder(file.path, shareid, uk);
        queue.push({ files: sub.files, prefix: `${prefix}${cleanText(name)}/` });
      } else if (
        Number(file?.category) === 1
        || VIDEO_EXTENSIONS.has(name.split(".").pop()?.toLowerCase())
      ) {
        if (Number(file?.size || 0) < 5 * 1024 * 1024) continue;
        videos.push({ displayName: `${prefix}${cleanText(name)}`, fsId: String(file.fs_id || "") });
      }
    }
  }
  if (videos.length === 0) throw new Error("百度网盘分享中没有找到可播放视频");
  const episodes = videos.map((file) => {
    const id = encodePayload({
      provider: "baidu",
      surl: share.surl,
      shareId: String(shareid || ""),
      uk: String(uk || ""),
      fsId: file.fsId,
      pwd: share.password
    });
    return `${cleanText(file.displayName)}$${id}`;
  }).join("#");
  return {
    list: [{
      vod_id: encodePayload(payload),
      vod_name: payload.note,
      vod_pic: payload.image || "",
      vod_content: "百度网盘分享",
      vod_play_from: "百度网盘",
      vod_play_url: episodes
    }]
  };
}

export async function handleCloudPanAction({
  action,
  argumentsValue,
  cloud,
  credentials = {},
  initializeCloud = async () => {},
  fetchValue = fetch,
  searchEndpoint
}) {
  switch (action) {
    case "home": return { class: [], list: [] };
    case "homeVod": return { list: [] };
    case "category": return { page: 1, pagecount: 1, limit: 0, total: 0, list: [] };
    case "search": return { list: await searchCloudResources(argumentsValue.keyword, fetchValue, searchEndpoint) };
    case "detail": {
      const payload = decodePayload(Array.isArray(argumentsValue.ids) ? argumentsValue.ids[0] : argumentsValue.ids);
      if (payload.provider === "quark") {
        // A resource check must describe this share, not an automatically substituted one.
        if (argumentsValue.verifyResource === true) return detailQuark(payload, credentials, fetchValue);
        return detailQuarkWithFallback(payload, credentials, fetchValue, searchEndpoint);
      }
      if (payload.provider === "123") return detail123(payload, fetchValue);
      if (payload.provider === "uc") return detailQuark(payload, credentials, fetchValue, UC_CFG);
      if (payload.provider === "baidu") return detailBaidu(payload, credentials, fetchValue);
      await initializeCloud();
      if (!cloud?.detail) throw new Error("当前 CatVod 包没有提供云盘解析器");
      return cloudDetail(payload, await cloud.detail([payload.url], payload.note));
    }
    case "player": {
      const payload = tryDecodePayload(argumentsValue.id);
      if (payload?.provider === "quark") {
        const result = await playQuark(argumentsValue.id, credentials, fetchValue);
        if (credentials.__cloudPanSteps?.length) {
          result.diagnostic = `网盘推送步骤 ${credentials.__cloudPanSteps.join(" | ")}`;
        }
        return result;
      }
      if (payload?.provider === "uc") return playQuark(argumentsValue.id, credentials, fetchValue, UC_CFG);
      if (payload?.provider === "baidu") {
        // Dynamic import: catvod-cloud-player imports this module.
        const { playBaiduEpisode } = await import("./catvod-cloud-player.mjs");
        return playBaiduEpisode(payload, credentials, fetchValue);
      }
      if (argumentsValue.flag === "123网盘") return play123(argumentsValue.id, fetchValue);
      await initializeCloud();
      if (!cloud?.play) throw new Error("当前 CatVod 包没有提供云盘播放解析器");
      const url = await cloud.play(argumentsValue.flag, argumentsValue.id, argumentsValue.vipFlags || []);
      if (!url) throw new Error("云盘没有返回播放地址，请检查 Cookie 或 Token");
      return { parse: 0, jx: 0, url, header: cloud.headers?.(argumentsValue.flag) || {} };
    }
    default: throw new Error(`Unsupported action: ${action}`);
  }
}

export const cloudPanTestSupport = {
  decodePayload,
  encodePayload,
  normalizeCloudCookie,
  credentialShapeFingerprint,
  normalizeShareURL,
  quarkCacheDirectoryName,
  quarkPlaybackHeaders,
  signed123URL
};
