import { builtinModules, createRequire } from "node:module";
import { writeSync } from "node:fs";
import { readFile } from "node:fs/promises";
import readline from "node:readline";
import { pathToFileURL } from "node:url";
import { createConnection } from "node:net";
import { readBoundedText } from "./bounded-response.mjs";
import { createInvokeResourceContext, createResourceContext, forceCloseInvokeResources, forceCloseResources, installResourceTracking, wrapTrackedModule } from "./catvod-resources.mjs";
import fs from "node:fs";
import path from "node:path";
import { startParentWatchdog } from "./process-lifecycle.mjs";
import { recordStage } from "./startup-stage.mjs";

function escapeRegex(value) {
  return value.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
}

export function patchBundle(source, options = {}) {
  const listen = options.listen !== false;
  const legacyLifecycle = source.match(
    /var ([A-Za-z_$][\w$]*)=null,[\s\S]{0,1000}?;async function ([A-Za-z_$][\w$]*)\(t\)\{\1=/
  );
  const modernLifecycle = legacyLifecycle ? null : source.match(
    /var ([A-Za-z_$][\w$]*)=null;async function ([A-Za-z_$][\w$]*)\([^)]*\)\{\1&&await ([A-Za-z_$][\w$]*)\(\);/
  );
  // CatPaw 新版（douer.me，2026-12-15 用户接口）：
  // var vs=null,...;async function Tps(t){...vs=fastify();
  // ...let o=(c,u=!0)=>{...vs.listen({port:l,host:"0.0.0.0"},cb)};
  // o(2333)}async function Rps(){...vs.close()...vs=null}
  // 导出 0&&(module.exports={...,start,stop});
  const catpawListen = (!legacyLifecycle && !modernLifecycle)
    ? source.match(
        /let ([A-Za-z_$][\w$]*)=\(([A-Za-z_$][\w$]*),([A-Za-z_$][\w$]*)=!0\)=>\{let ([A-Za-z_$][\w$]*)=\3&&process\.env\.DEV_HTTP_PORT\?process\.env\.DEV_HTTP_PORT:\2;([A-Za-z_$][\w$]*)\.listen\(\{port:\4,host:"0\.0\.0\.0"\},[\s\S]{0,400}?\};\1\(\d+\)/
      )
    : null;
  // mini 混淆版（xiaosage 接口，2026-12-15）：明文
  // async function start/stop + let server=null，自监听
  // （DEV_HTTP_PORT 优先），module.exports={start,stop}。
  const miniLifecycle = (!legacyLifecycle && !modernLifecycle
    && !catpawListen
    && /async function start\(/.test(source)
    && /async function stop\(/.test(source)
    && /let server=null/.test(source)
    && /server=[A-Za-z_$][\w$]*;let /.test(source));
  // CatPaw 变体（lmentor 接口，2026-12-15）：自监听
  // p(9988)，server 变量 Tn=r,Tn.isReady=!1，导出标记
  // 0&&(module.exports={...,start,stop})，start/stop
  // 标识符在作用域内。
  const catpawSelfListen = (!legacyLifecycle && !modernLifecycle
    && !catpawListen && !miniLifecycle
    && /serverFactory:catServerFactory/.test(source)
    && (/([A-Za-z_$][\w$]*)=([A-Za-z_$][\w$]*),\1\.isReady=!1/
      .test(source)
      || /[A-Za-z_$][\w$]*=\(0,[A-Za-z_$][\w$]*\.default\)\(\{serverFactory:catServerFactory/
        .test(source))
    && /0&&\(module\.exports=\{[^}]*\bstart\b[^}]*\bstop\b/
      .test(source));
  if (!legacyLifecycle && !modernLifecycle && !catpawListen
      && !miniLifecycle && !catpawSelfListen) {
    throw new Error("Unsupported CatVod bundle lifecycle");
  }

  let serverName;
  let startName;
  let stopName;
  let startExport;
  let patched = source;
  if (catpawSelfListen) {
    const m = source.match(
      /([A-Za-z_$][\w$]*)=([A-Za-z_$][\w$]*),\1\.isReady=!1/);
    if (m) {
      serverName = m[1];
      patched = source.replace(
        m[0],
        `${m[1]}=globalThis.__catvodServer=${m[2]},${m[1]}.isReady=!1`);
    } else {
      // smdl 变体：Ct=(0,Bxr.default)({serverFactory:...})
      const m2 = source.match(
        /([A-Za-z_$][\w$]*)=(\(0,[A-Za-z_$][\w$]*\.default\)\(\{serverFactory:catServerFactory)/);
      serverName = m2[1];
      patched = source.replace(
        m2[0],
        `${m2[1]}=globalThis.__catvodServer=${m2[2]}`);
    }
    startName = "start";
    stopName = "stop";
    // 真导出在 esbuild St() 表里：start:()=>Gti,stop:()=>Wti
    const table = source.match(
      /\bstart:\(\)=>([A-Za-z_$][\w$]*),stop:\(\)=>([A-Za-z_$][\w$]*)\}/);
    if (!table) {
      throw new Error("Unsupported CatVod bundle exports");
    }
    startName = table[1];
    stopName = table[2];
    startExport = table[1];
  } else if (miniLifecycle) {
    serverName = "server";
    startName = "start";
    stopName = "stop";
    patched = source.replace(
      /server=([A-Za-z_$][\w$]*);let /,
      "server=globalThis.__catvodServer=$1;let ");
    startExport = "start";
  } else if (catpawListen) {
    serverName = catpawListen[5];
    const before = source.slice(0, catpawListen.index);
    const startMatches = [...before.matchAll(
      /async function ([A-Za-z_$][\w$]*)\(/g)];
    startName = startMatches[startMatches.length - 1]?.[1];
    const after = source.slice(catpawListen.index);
    const stopMatch = after.match(
      new RegExp(
        `async function ([A-Za-z_$][\\w$]*)\\(\\)\\{[\\s\\S]{0,300}?${escapeRegex(serverName)}&&[\\s\\S]{0,200}?${escapeRegex(serverName)}\\.close\\(\\)`));
    if (!startName || !stopMatch) {
      throw new Error("Unsupported CatVod bundle lifecycle");
    }
    stopName = stopMatch[1];
    patched = source.replace(
      catpawListen[0],
      listen
        ? `await globalThis.__catvodListen(${serverName},Number(process.env.DEV_HTTP_PORT||9988),["0.0.0.0","127.0.0.1"]),globalThis.__catvodServer=${serverName}`
        : `await ${serverName}.ready(),globalThis.__catvodServer=${serverName}`
    );
    startExport = startName;
  } else if (legacyLifecycle) {
    [, serverName, startName] = legacyLifecycle;
    const stopMatch = source.match(
      new RegExp(`async function ([A-Za-z_$][\\w$]*)\\(\\)\\{${escapeRegex(serverName)}&&`)
    );
    if (!stopMatch) throw new Error("Unsupported CatVod bundle stop lifecycle");
    stopName = stopMatch[1];
    const listenPattern = new RegExp(
      `(${escapeRegex(serverName)}\\.register\\([A-Za-z_$][\\w$]*\\)),${escapeRegex(serverName)}\\.listen\\(\\{port:process\\.env\\.DEV_HTTP_PORT\\|\\|0,host:"127\\.0\\.0\\.1"\\}\\)`
    );
    if (!listenPattern.test(source)) throw new Error("Unsupported CatVod bundle listener");
    // Keep the engine's own HTTP listener (config center /website on
    // 9988); injection and listening coexist on the same Fastify server.
    // Listening is best-effort: a bind failure (iOS local-network policy,
    // port conflicts) must never take down site injection/catalog.
    patched = source.replace(
      listenPattern,
      listen
        ? `$1,await globalThis.__catvodListen(${serverName},Number(process.env.DEV_HTTP_PORT||9988),["0.0.0.0","127.0.0.1"]),globalThis.__catvodServer=${serverName}`
        : `$1,await ${serverName}.ready(),globalThis.__catvodServer=${serverName}`
    );
    startExport = startName;
  } else {
    [, serverName, startName, stopName] = modernLifecycle;
    const stopPattern = new RegExp(
      `async function ${escapeRegex(stopName)}\\(\\)\\{${escapeRegex(serverName)}&&`
    );
    if (!stopPattern.test(source)) throw new Error("Unsupported CatVod bundle stop lifecycle");
    const listenerPattern = new RegExp(
      `,await ([A-Za-z_$][\\w$]*)\\((Number\\(process\\.env\\.DEV_HTTP_PORT\\|\\|process\\.env\\.PORT\\|\\|9988\\))\\)\\}async function ${escapeRegex(stopName)}`
    );
    const listenerMatch = source.match(listenerPattern);
    if (!listenerMatch) throw new Error("Unsupported CatVod bundle listener");
    // Keep the engine's own HTTP listener (/website config center; the
    // QR card image and config URL come from the engine itself), but do
    // not call the bundle's listen helper: it may swallow bind errors
    // (only incrementing on EADDRINUSE), which left 9988 silently dead
    // on iOS. Listen directly instead: wildcard first for LAN/QR, then
    // loopback (exempt from iOS local-network policy), EADDRINUSE
    // increments. Listening is best-effort and never throws, so a bind
    // failure cannot take down injection/catalog; the outcome is kept
    // in __catvodListenStatus for the config page to display/retry.
    const [, , portExpression] = listenerMatch;
    patched = source.replace(
      listenerPattern,
      listen
        ? `,await globalThis.__catvodListen(${serverName},${portExpression},["0.0.0.0","127.0.0.1"]),globalThis.__catvodServer=${serverName}}async function ${stopName}`
        : `,await ${serverName}.ready(),globalThis.__catvodServer=${serverName}}async function ${stopName}`
    );
    // Newer bundles take a large internal default config. Passing the legacy
    // cloud credential object would replace that config instead of extending it.
    startExport = `()=>${startName}()`;
  }

  const addressPattern = new RegExp(
    `${escapeRegex(serverName)}\\.address=function\\(\\)\\{let ([A-Za-z_$][\\w$]*)=this\\.server\\.address\\(\\);`
  );
  const addressMatch = patched.match(addressPattern);
  if (addressMatch) {
    patched = patched.replace(
      addressPattern,
      `${serverName}.address=function(){let ${addressMatch[1]}=this.server.address()||{address:"127.0.0.1",port:9988};`
    );
  }
  const exportMarker = patched.match(
    /0&&\(module\.exports=\{[^}]*\bstart\b[^}]*\bstop\b[^}]*\}\);/);
  if (!exportMarker && miniLifecycle) {
    return patched
      + "\nglobalThis.__catvodExports={start,stop};\n";
  }
  if (!exportMarker) throw new Error("Unsupported CatVod bundle exports");
  patched = patched.replace(
    exportMarker[0],
    `globalThis.__catvodExports={start:${startExport},stop:${stopName}};`
  );
  return patched;
}

// Best-effort config-center listener. Never throws: returns (and stores
// on globalThis) { listening, host, port, error } so the host app can
// show the concrete bind failure and retry when entering the config
// page instead of a bare "not ready".
export async function listenCatVodServer(server, basePort = 9988, hosts = ["0.0.0.0", "127.0.0.1"]) {
  globalThis.__catvodListenHosts = hosts;
  const base = Number.isFinite(basePort) && basePort > 0 ? Math.trunc(basePort) : 9988;
  const current = server?.server?.listening ? server.server.address() : null;
  if (current && typeof current === "object") {
    return (globalThis.__catvodListenStatus = {
      listening: true, host: current.address, port: current.port, error: ""
    });
  }
  let lastError = null;
  for (let port = base; port < base + 10; port += 1) {
    for (const host of hosts) {
      // A just-evicted session's worker releases 9988 asynchronously;
      // give the base port a few short retries before incrementing.
      for (let attempt = 0; attempt < 4; attempt += 1) {
        try {
          await server.listen({ port, host });
          const address = server.server?.address?.();
          return (globalThis.__catvodListenStatus = {
            listening: true,
            host: typeof address === "object" && address ? address.address : host,
            port: typeof address === "object" && address ? address.port : port,
            error: ""
          });
        } catch (error) {
          lastError = error;
          if (error?.code === "EADDRINUSE" && port === base && attempt < 3) {
            await new Promise((resolve) => setTimeout(resolve, 150));
            continue;
          }
          break;
        }
      }
      // EADDRINUSE: next port. Other errors (e.g. iOS local-network
      // EPERM on the wildcard): try the next host on the same port.
      if (lastError?.code === "EADDRINUSE") break;
    }
    if (lastError?.code !== "EADDRINUSE") break;
  }
  const detail = lastError
    ? `${lastError.code ? `${lastError.code}: ` : ""}${lastError.message || lastError}`
    : "unknown listen error";
  console.error("CatVod listen failed", detail);
  return (globalThis.__catvodListenStatus = {
    listening: false, host: "", port: base, error: detail.slice(0, 300)
  });
}

// 引擎网盘（UC 等）播放地址是本机代理形态
// http://localhost:9988/proxy/<uuid>?pst=...，端口写死在
// 引擎生成的地址里。监听因占用递增（9989+）或降级未监听
// 时地址必连不上（探活 -1004），播放器只报 avformat 打不开。
// 返回前按实际监听端口归一；未监听则先重试绑定，仍失败
// 明确报错而不是把死地址喂给播放器。
export function normalizeLocalProxyURL(value, listenStatus) {
  if (typeof value !== "string") return value;
  let url;
  try { url = new URL(value); } catch { return value; }
  if (!["localhost", "127.0.0.1", "::1"].includes(url.hostname)) return value;
  if (!listenStatus?.listening || !listenStatus.port) return value;
  url.hostname = "127.0.0.1";
  url.port = String(listenStatus.port);
  return url.toString();
}

export function hasLocalProxyURL(result) {
  const values = Array.isArray(result?.url) ? result.url : [result?.url];
  return values.some((value) => {
    if (typeof value !== "string") return false;
    try {
      return ["localhost", "127.0.0.1", "::1"]
        .includes(new URL(value).hostname);
    } catch { return false; }
  });
}

export function normalizePlayerLocalProxy(result, listenStatus) {
  if (!result || typeof result !== "object") return result;
  const url = Array.isArray(result.url)
    ? result.url.map((value) => normalizeLocalProxyURL(value, listenStatus))
    : normalizeLocalProxyURL(result.url, listenStatus);
  return url === result.url ? result : { ...result, url };
}

export function actionRequest(site, action, args) {
  const base = site.api.replace(/\/$/, "");
  switch (action) {
    case "home": return { path: `${base}/home`, payload: { filter: args.filter } };
    // homeVideoContent：homeContent 只回 class/filters 的蜘蛛
    // 靠这条回首页列表，其它壳 home 后必调，我们此前从不调，
    // 首页列表恒空（2026-12-20 网盘聚合站分类空排查）。
    case "homeVod": return { path: `${base}/homeVod`, payload: {} };
    // page 数值型：与 search 同病，categoryContent(tid, pg, ...)
    // 部分蜘蛛 pg===1 严格比较，字符串 "1" 落分页分支回空；
    // 其它壳传数字。tid 保持字符串（class type_id 原生形态）。
    case "category": return { path: `${base}/category`, payload: { id: args.tid, page: Number(args.page) || 1, filter: args.filter, filters: args.extend } };
    case "detail": return { path: `${base}/detail`, payload: { id: args.ids } };
    // page 数值型：部分蜘蛛 pg===1 严格比较，字符串 "1" 会落进
    // 分页分支回空；其它壳传数字。
    case "search": return { path: `${base}/search`, payload: { wd: args.keyword, quick: args.quick, page: Number(args.page) || 1 } };
    case "player": return { path: `${base}/play`, payload: { flag: args.flag, id: args.id, flags: args.vipFlags } };
    default: throw new Error(`Unsupported action: ${action}`);
  }
}

// 站点 ext 原样透传：/config 里 ext 可能是对象/数组（如网盘
// 聚合站的盘类型配置），Swift 侧 SourceBean.ext 只存字符串，
// 对象被 JSON 序列化成字符串后 init 收到字符串，蜘蛛读
// ext.xxx 全 undefined，category/search 直接回空（detail/play
// 不依赖 ext 照常，2026-12-20 玩偶首页空+搜索少站）。
// init 前把 JSON 对象/数组字符串还原成原类型；普通字符串
// （URL/令牌）原样。其它壳把 /config 的 ext 原样喂 init。
// 搜索结果列表封顶：config 喂全后聚合站（玩偶/聚影/TG搜）
// 真发上游，一站可回上千条；Swift 单站只收 500 条
// （searchPerSourceResultLimit），多余条目在网关内先截断，
// 不再整表 structuredClone/序列化/过桥（2026-12-20 luyett
// 35 站搜索 SIGABRT，崩在任一单站面包屑之前）。
export const SEARCH_RESULT_LIMIT = 500;
export function truncateSearchResult(result, limit = SEARCH_RESULT_LIMIT) {
  if (!result || typeof result !== "object") return result;
  const cap = (holder, key) => {
    try {
      if (Array.isArray(holder?.[key]) && holder[key].length > limit) {
        holder[key] = holder[key].slice(0, limit);
      }
    } catch {}
  };
  for (const key of ["list", "vod_list", "results", "data"]) cap(result, key);
  if (result.data && typeof result.data === "object" && !Array.isArray(result.data)) {
    cap(result.data, "list");
    cap(result.data, "vod_list");
  }
  return result;
}

export function parseInitExt(ext) {
  if (typeof ext !== "string") return ext ?? "";
  const trimmed = ext.trim();
  if (!trimmed.startsWith("{") && !trimmed.startsWith("[")) return ext;
  try {
    const parsed = JSON.parse(trimmed);
    return parsed && typeof parsed === "object" ? parsed : ext;
  } catch { return ext; }
}

// start 配置空段兜底：写死的段名表漏了 wogg/muou 等站的段，
// 蜘蛛读 config.<段>.<字段> 无可选链即抛错回空/失败。不能用
// Proxy 兜未知段：bundle 内部 structuredClone(config) 直接抛
// "Object could not be cloned"，luyett 添加即失败（2026-12-20
// 真机）。改为普通对象预填已知段名（含网盘聚合各站段），
// 可克隆、可序列化，蜘蛛走自身默认/配置中心 db。
const COMPAT_SECTION_NAMES = [
  "wogg", "muou", "erxiao", "zhizhen", "ouge", "labi", "huban",
  "duoduo", "kuaiying", "huajuan", "shandian", "wanou", "juying",
  "pansou", "tgchannel", "tgsou", "panlian", "filejin", "wouniu",
  "wanoujuhe", "jying", "dongpian", "duse", "gyweb", "lxyy",
  "bilibili_all", "danmu", "quark", "uc", "baidu", "ali", "pan123",
  "tianyi", "y115", "xunlei", "pikpak", "sharemount", "mycloud",
  "dudb", "live", "cms", "sites", "pans", "t4", "catpaw"
];
export function compatStartConfig(sections) {
  const config = { ...sections };
  for (const name of COMPAT_SECTION_NAMES) {
    if (!(name in config)) config[name] = {};
  }
  return config;
}

// bundle 同目录 index.config.js 是 start(config) 的正式入参：
// 各站上游 urls（wogg/muou/...）、tgsou/pansou 参数都在里面，
// 凭据段只是空占位（真值走配置中心 db，bundle 自行合并）。
// 此前只喂空段兼容配置，玩偶聚合 category/search 秒回空、
// 搜索少站（2026-12-20 luyett 真机：ext 本就是 null，
// ext 还原/Proxy 两轮都没碰到根因；本地实测 category
// 1-14ms 回空、根本没发网络）。其它壳添加接口时把
// index.js 与 index.config.js 成对拉取喂 start。
export function siblingConfigPath(bundlePath) {
  return bundlePath.endsWith(".js")
    ? `${bundlePath.slice(0, -3)}.config.js` : null;
}

export async function loadBundleStartConfig(configPath, routedRequire) {
  if (!configPath) return null;
  let source;
  try {
    source = await readFile(configPath, "utf8");
  } catch {
    return null;
  }
  if (!source.trim() || source.length > 4 * 1024 * 1024) return null;
  try {
    const moduleObject = { exports: {} };
    // config 文件与 bundle 同源不可信：require 走宿主
    // routed（fs scoped），不给原生 createRequire。
    const localRequire = routedRequire
      || createRequire(pathToFileURL(configPath));
    new Function("require", "module", "exports", "__filename", "__dirname",
      rewriteDynamicFSImport(source))(localRequire, moduleObject,
        moduleObject.exports, configPath, path.dirname(configPath));
    const exported = moduleObject.exports?.default ?? moduleObject.exports;
    if (!exported || typeof exported !== "object"
        || Array.isArray(exported)) return null;
    // 必须可克隆：bundle 内部 structuredClone(config)。
    return structuredClone(exported);
  } catch {
    return null;
  }
}

export function normalizePlayerResult(result, episodeID) {
  const currentURL = Array.isArray(result?.url) ? result.url.find(Boolean) : result?.url;
  if (currentURL) return result;
  try {
    const directURL = new URL(episodeID);
    if (!["http:", "https:"].includes(directURL.protocol)) return result;
    return { ...result, parse: 0, jx: 0, url: episodeID };
  } catch {
    return result;
  }
}

function htmlAttribute(value) {
  return value
    .replaceAll("&amp;", "&")
    .replaceAll("&#39;", "'")
    .replaceAll("&quot;", '"');
}

export async function resolvePlayerResult(site, result, episodeID, fetchValue = fetch) {
  const normalized = normalizePlayerResult(result, episodeID);
  if (site?.api !== "/spider/xb6v/3") return normalized;

  try {
    const configuredBase = typeof site.ext === "string" && /^https?:\/\//i.test(site.ext)
      ? site.ext
      : "https://www.xb6v.com/";
    const episodeURL = new URL(episodeID, configuredBase);
    const pageResponse = await fetchValue(episodeURL, {
      headers: { "user-agent": "Mozilla/5.0" }
    });
    if (!pageResponse.ok) return normalized;
    const page = await readBoundedText(pageResponse);
    const frameMatch = page.match(/<iframe\b[^>]*\bsrc=["']([^"']+)["']/i);
    if (!frameMatch) return normalized;

    const frameURL = new URL(htmlAttribute(frameMatch[1]), episodeURL);
    const frameResponse = await fetchValue(frameURL, {
      headers: { "user-agent": "Mozilla/5.0", referer: episodeURL.href }
    });
    if (!frameResponse.ok) return normalized;
    const frame = await readBoundedText(frameResponse);
    const mediaMatch = frame.match(/\bconst\s+url\s*=\s*(["'])(.*?)\1\s*;/s);
    if (!mediaMatch) return normalized;

    const mediaURL = new URL(htmlAttribute(mediaMatch[2]), frameURL);
    if (!["http:", "https:"].includes(mediaURL.protocol)) return normalized;
    return { ...normalized, parse: 0, jx: 0, url: mediaURL.href };
  } catch {
    return normalized;
  }
}

// A route can hold mutable parser state shared by its category/detail handlers.
// Keep requests to that route ordered while allowing different sites to overlap.
// Per-site serial queue with priority + abort slimming: a queued
// detail/player jumps queued searches for the same route, and an
// aborted/timed-out waiter is dropped instead of later running
// stale work behind (or ahead of) live requests.
export function invokePriority(action) {
  if (action === "player" || action === "detail") return 3;
  if (action === "search") return 0;
  return 1;
}
export function createSiteRequestQueue() {
  const lanes = new Map();
  let seq = 0;
  return function enqueue(siteAPI, operation, options = {}) {
    const signal = options.signal;
    if (signal?.aborted) {
      return Promise.reject(Object.assign(
        new Error("Client disconnected"), { code: "CLIENT_ABORTED" }));
    }
    let lane = lanes.get(siteAPI);
    if (!lane) { lane = { running: false, waiters: [] }; lanes.set(siteAPI, lane); }
    return new Promise((resolve, reject) => {
      const waiter = { operation, resolve, reject,
        priority: options.priority ?? 1, seq: seq++, signal, onAbort: null };
      waiter.drop = () => {
        const i = lane.waiters.indexOf(waiter);
        if (i >= 0) lane.waiters.splice(i, 1);
        reject(Object.assign(new Error("Client disconnected"),
          { code: "CLIENT_ABORTED" }));
      };
      if (signal) {
        waiter.onAbort = () => waiter.drop();
        signal.addEventListener("abort", waiter.onAbort, { once: true });
      }
      lane.waiters.push(waiter);
      lane.waiters.sort((a, b) =>
        b.priority - a.priority || a.seq - b.seq);
      const pump = () => {
        if (lane.running) return;
        const next = lane.waiters.shift();
        if (!next) { lanes.delete(siteAPI); return; }
        if (next.signal?.aborted) { next.drop(); pump(); return; }
        lane.running = true;
        if (next.onAbort) {
          next.signal?.removeEventListener("abort", next.onAbort);
        }
        Promise.resolve().then(next.operation).then(
          value => { lane.running = false; next.resolve(value); pump(); },
          error => { lane.running = false; next.reject(error); pump(); });
      };
      pump();
    });
  };
}

// Same-isolate residue guard: a bundle can add/overwrite globals
// (fetch, timers, its own caches), patch prototypes/console, mutate
// process.env or chdir. Without restoring the pre-bundle state on
// stop, the next interface evaluates on top of the previous bundle's
// leftovers and can fail wholesale (添加 luyett 后切换其它在线接口
// 都失效，2026-12-19). Snapshot descriptors before host injection
// and restore them when the engine stops or fails to start.
function snapshotHostState() {
  const targets = [globalThis, console, Object.prototype,
    Array.prototype, Function.prototype];
  return {
    targets: targets.map(target => [target, new Map(
      Reflect.ownKeys(target).map(key => [
        key, Object.getOwnPropertyDescriptor(target, key)]))]),
    env: { ...process.env },
    cwd: process.cwd()
  };
}

function restoreHostState(snapshot) {
  if (!snapshot) return;
  for (const [target, descriptors] of snapshot.targets) {
    for (const key of Reflect.ownKeys(target)) {
      if (!descriptors.has(key)) {
        try { delete target[key]; } catch {}
      }
    }
    for (const [key, descriptor] of descriptors) {
      const current = Object.getOwnPropertyDescriptor(target, key);
      if (current?.value === descriptor.value
          && current?.get === descriptor.get
          && current?.set === descriptor.set) continue;
      try { Object.defineProperty(target, key, descriptor); } catch {}
    }
  }
  for (const key of Object.keys(process.env)) {
    if (!(key in snapshot.env)) delete process.env[key];
  }
  for (const [key, value] of Object.entries(snapshot.env)) {
    if (process.env[key] !== value) process.env[key] = value;
  }
  try {
    if (process.cwd() !== snapshot.cwd) process.chdir(snapshot.cwd);
  } catch {}
}

// scopedFS 绕过根修（2026-12-23 cookie 脱钩批）：此前只
// 重定向相对路径，bundle 硬编码 ./db.json 经绝对路径
// （path.join(process.cwd())、path.resolve、__dirname）或
// 动态 import('node:fs')/createRequire 拿真 fs 时直落
// cwd 根（Caches/TVBox/MobileSpider/db.json），配置中心
// 与 runtime 仓脱钩。现口径：
// - 相对路径 -> runtimeDir（原有）。
// - 绝对 db.json（任意落点，凭据库只认 runtimeDir 一份，
//   隔离口径下 bundle 无理由读写别处 db.json）->
//   runtimeDir/db.json。db.json.* 变体在 cwd/bundle 根下
//   同样重定向保 basename。
// - cwd 根下绝对路径：直属文件（path.join(process.cwd(),
//   x) 形态）与任意深度 db/config/json 状态文件重定向
//   到 runtimeDir 对应相对层级；bundles/jars 包体目录内
//   非 db.json 文件不碰（包体资产照常读）。
// - __dirname 下 db/config/json 同样进 runtimeDir。
// - 动态 import('fs'/'node:fs'/'fs/promises') 在求值前
//   改写到宿主注入的 scoped 命名空间；createRequire 经
//   engineRequire('module') 拦截，返回的 require 对
//   builtin 回到 engineRequire（fs 必 scoped）。
// 残余绕过（记录不假装全堵）：import(变量)、import(文件
// 路径) 后其内部 require、require(相对 JS) 内部 require、
// child_process/worker 另起进程写文件。
const SCOPED_TWO_PATHS = new Set(
  ["copyFile", "cp", "link", "rename", "symlink"]);
const SCOPED_ONE_PATH = new Set(["access", "appendFile", "chmod",
  "chown", "exists", "glob", "lchmod", "lchown", "lstat",
  "lutimes", "mkdir", "mkdtemp", "open", "openAsBlob", "opendir",
  "readFile", "readdir", "readlink", "realpath", "rm", "rmdir",
  "stat", "statfs", "truncate", "unlink", "utimes", "watch",
  "watchFile", "unwatchFile", "writeFile", "createReadStream",
  "createWriteStream"]);

function isUnderPath(file, dir) {
  if (!dir) return false;
  const rel = path.relative(dir, file);
  return rel === "" || (!rel.startsWith("..") && !path.isAbsolute(rel));
}

function isCredentialStateName(name) {
  const lower = name.toLowerCase();
  return lower.startsWith("db.json") || lower.endsWith(".db")
    || lower.endsWith(".db.json") || isAuthStateName(lower)
    || (lower.includes("config") && lower.endsWith(".json"))
    || lower.endsWith(".json");
}

// bundle 自有状态文件不止 db.json：wexfnwconfig.json
// （*config.json 已含）、default.db.json、.guazi-auth
// 都是配置中心真身，落 cwd 根即与 runtime 仓脱钩。
function isAuthStateName(lower) {
  return /(^|[._-])auth($|[._-])/.test(lower)
    || lower.endsWith("-auth") || lower.endsWith(".auth")
    || lower.endsWith("_auth");
}

// __dirname 下只认强形态（db/config/auth 状态），普通
// .json 可能是包体资产，照常读。
function isStrongStateName(name) {
  const lower = name.toLowerCase();
  return lower.startsWith("db.json") || lower.endsWith(".db")
    || lower.endsWith(".db.json") || isAuthStateName(lower)
    || (lower.includes("config") && lower.endsWith(".json"));
}

export function createScopedPath({ runtimeDir, cwdRoot, bundleDir }) {
  const roots = [cwdRoot, bundleDir].filter(Boolean);
  return value => {
    if (value instanceof URL) {
      if (value.protocol !== "file:") return value;
      try {
        value = decodeURIComponent(value.pathname);
      } catch {
        return value;
      }
    }
    if (typeof value !== "string") return value;
    if (!path.isAbsolute(value)) return path.resolve(runtimeDir, value);
    const normalized = path.normalize(value);
    if (isUnderPath(normalized, runtimeDir)) return normalized;
    const name = path.basename(normalized);
    if (name === "db.json") return path.join(runtimeDir, "db.json");
    if (name.startsWith("db.json.")
        && roots.some(root => isUnderPath(normalized, root))) {
      return path.join(runtimeDir, name);
    }
    // __dirname 在 cwd/bundles 之下时先判 bundle 强形态，
    // 否则包体资产排除会把 __dirname/config.json 一并放行。
    if (bundleDir && isUnderPath(normalized, bundleDir)
        && isStrongStateName(name)) {
      return path.join(runtimeDir, name);
    }
    if (cwdRoot && isUnderPath(normalized, cwdRoot)) {
      const rel = path.relative(cwdRoot, normalized);
      const segments = rel.split(path.sep);
      const inBundleAssets = segments[0] === "bundles"
        || segments[0] === "jars";
      if (!inBundleAssets
          && (segments.length === 1 || isCredentialStateName(name))) {
        return path.join(runtimeDir, rel);
      }
      return normalized;
    }
    return normalized;
  };
}

export function createScopedFS(scopedPath) {
  const scopedFS = target => new Proxy(target, {
    get(object, property) {
      if (property === "promises") return scopedFS(fs.promises);
      const value = object[property];
      const name = String(property).replace(/Sync$/, "");
      if (typeof value !== "function"
          || (!SCOPED_ONE_PATH.has(name)
            && !SCOPED_TWO_PATHS.has(name))) return value;
      return (...args) => {
        args[0] = scopedPath(args[0]);
        if (SCOPED_TWO_PATHS.has(name)) args[1] = scopedPath(args[1]);
        return Reflect.apply(value, object, args);
      };
    }
  });
  return scopedFS;
}

// 动态 import 的 ESM 命名空间：逐键经 scoped proxy 取，
// 不能 spread proxy（会枚举出未 scoped 的原方法）。
export function scopedFSNamespace(scopedFS, promises = false) {
  const target = promises ? fs.promises : fs;
  const scoped = scopedFS(target);
  const namespace = { default: scoped };
  for (const key of Object.keys(target)) {
    try { namespace[key] = scoped[key]; } catch {}
  }
  return namespace;
}

// 求值前改写静态形态动态 import('fs'...) 到宿主 scoped
// 入口。只认字面量 builtin 名；字符串字面量里恰好同形
// 的文本会被误改（概率低且只影响该字符串内容）。
export function rewriteDynamicFSImport(source) {
  return source.replace(
    /\bimport\s*\(\s*(['"`])(node:)?(fs(?:\/promises)?)\1\s*\)/g,
    'globalThis.__catvodImportFs("$3")');
}

// In-process engine (Arcane-style model, our own implementation): the
// bundle is evaluated in the gateway's own isolate, no worker. Switching
// interfaces is then stop-old -> clear require cache -> evaluate new,
// with no two-engine overlap peak. Resource ownership tracking lets the
// manager force-close the old bundle's timers/sockets on switch.
export async function createCatVodEngine(bundlePath, options = {}) {
  if (!bundlePath) throw new Error("Bundle path is required");
  installResourceTracking();
  const resourceContext = options.resourceContext
    || createResourceContext(bundlePath);
  const runtimeDir = options.runtimeDir || process.cwd();
  return resourceContext.run(async () => {
  const hostSnapshot = snapshotHostState();
  try {
  globalThis.__catvodListen = listenCatVodServer;
  globalThis.__catvodListenStatus = options.disableListen
    ? { listening: false, host: "", port: 9988, error: "listener disabled (degraded session)" }
    : { listening: false, host: "", port: 9988, error: "listener not started yet" };
  // CatPaw 新版 bundle 把宿主注入的 catServerFactory 当
  // Fastify serverFactory 用（douer.me 接口，2026-12-15
  // 添加闪退）：给它真 http.createServer。旧版 bundle
  // 不引用，无副作用。
  const { createServer } = await import("node:http");
  globalThis.catServerFactory = (handler) => createServer(handler);
  globalThis.catDartServerPort = () => 0;
  globalThis.messageToDart = async () => null;
  // CatPawOpen host contract (Arcane host.js injects the same names):
  // DB_NAME is the bundle's config database. Point it at the session
  // runtimeDir so netdisk logins keep landing in the credential
  // runtimeDir/db.json the manager migrates and backs up.
  globalThis.DB_NAME = path.join(runtimeDir, "db.json");

  const source = await readFile(bundlePath, "utf8");
  recordStage(`bundle已读 ${Math.round(source.length / 1024)}KB`);
  const baseRequire = createRequire(pathToFileURL(bundlePath));
  const bundleDir = bundlePath.replace(/\/[^/]*$/, "");
  const scopedPath = createScopedPath({
    runtimeDir, cwdRoot: process.cwd(), bundleDir });
  const scopedFS = createScopedFS(scopedPath);
  // 动态 import('node:fs') 改写入口（见 rewriteDynamicFSImport）：
  // 每会话刷新，与 builtin 全局同口径，防旧会话 scoped 残留。
  globalThis.__catvodImportFs = name => Promise.resolve(
    scopedFSNamespace(scopedFS, name.endsWith("/promises")));
  const engineRequire = name => {
    if (name === "fs" || name === "node:fs") return scopedFS(fs);
    if (name === "fs/promises" || name === "node:fs/promises") {
      return scopedFS(fs.promises);
    }
    if (name === "module" || name === "node:module") {
      // createRequire 拦截：返回的 require 对 builtin 回到
      // engineRequire（fs 必 scoped、net/http 必 tracked），
      // 文件 require 仍走原生（其内部 require 是残余绕过）。
      const realModule = baseRequire(name);
      return new Proxy(realModule, {
        get(object, property) {
          if (property === "createRequire") {
            return filename => {
              const realRequire = createRequire(filename);
              const routed = request =>
                builtinModules.includes(request)
                  || builtinModules.includes(`node:${request}`)
                  ? engineRequire(request) : realRequire(request);
              routed.resolve = realRequire.resolve;
              routed.cache = realRequire.cache;
              routed.extensions = realRequire.extensions;
              routed.main = realRequire.main;
              return routed;
            };
          }
          const value = object[property];
          return typeof value === "function"
            ? value.bind(object) : value;
        }
      });
    }
    return wrapTrackedModule(name, baseRequire(name), resourceContext);
  };
  const localRequire = options.wrapRequire
    ? options.wrapRequire(engineRequire) : engineRequire;
  // MiraPlay-style host environment: every Node builtin is reachable
  // as a global (bare `fs`/`http`/`crypto`/... in bundle code), routed
  // through engineRequire so fs relative paths stay scoped to the
  // credential runtimeDir and net/http/timers stay resource-tracked
  // for force-close on interface switch. Refresh them on EVERY
  // engine creation: the first bundle's bare fs/http globals are
  // scoped/tracked to its runtimeDir and resource context, and
  // keeping them made later interfaces read/write the first
  // interface's runtime dir (切换接口残留，2026-12-19). Native
  // globals that share a builtin name (process) stay untouched;
  // crypto is replaced because the WebCrypto global has no
  // createHash and node:crypto is a superset.
  for (const name of builtinModules) {
    const bare = name.replace(/^node:/, "");
    if (!/^[a-z][a-z0-9_]*$/.test(bare)) continue;
    // Requiring these has host side effects; bundles can still
    // require() them explicitly like any other builtin.
    if (["test", "repl", "cluster", "domain", "process"].includes(bare)) continue;
    try {
      Object.defineProperty(globalThis, bare, {
        value: engineRequire(bare), writable: true, configurable: true
      });
    } catch {}
  }
  const evaluate = (code, moduleObject) => new Function(
    "require", "module", "exports", "__filename", "__dirname",
    rewriteDynamicFSImport(code)
  )(localRequire, moduleObject, moduleObject.exports,
    bundlePath, bundleDir);
  try {
    const patched = patchBundle(source, { listen: !options.disableListen });
    recordStage("bundle patch完成 开始求值");
    evaluate(patched, { exports: {} });
    recordStage("bundle求值完成");
  } catch (error) {
    // 通用兜底（参考 ReelFlow 跑法，用户 2026-12-15）：
    // 不 patch 结构，原样 eval，拿 module.exports.start
    // 自监听，之后用 HTTP 调它。catServerFactory 已注入。
    if (!String(error?.message || "").startsWith("Unsupported CatVod")) {
      throw error;
    }
    const moduleObject = { exports: {} };
    evaluate(source, moduleObject);
    const exportsObject = moduleObject.exports;
    if (typeof exportsObject?.start !== "function") throw error;
    globalThis.__catvodExports = {
      start: exportsObject.start,
      stop: exportsObject.stop
    };
    globalThis.__catvodGenericHTTP = true;
  }
  if (!globalThis.__catvodExports?.start) throw new Error("CatVod start export is unavailable");
  // start 入参 = bundle 同目录 index.config.js（各站 urls/
  // tgsou/pansou 参数，凭据段为空占位、真值走 db 合并）；
  // 无 config 文件时退回空段兼容。段名必须存在：蜘蛛读
  // config.<段>.<字段> 无可选链即抛错（luyett TG搜）。
  const bundleConfig = await loadBundleStartConfig(
    options.configPath || siblingConfigPath(bundlePath), localRequire);
  recordStage(bundleConfig
    ? `bundle start调用 带同目录config ${Object.keys(bundleConfig).length}段`
    : "bundle start调用 无同目录config空段兼容");
  const emptySection = () => ({});
  const startPromise = globalThis.__catvodExports.start(compatStartConfig({
    biliCookie: "",
    pans: { list: [] },
    cms: { list: [] },
    sites: { list: [] },
    tgsou: emptySection(),
    tgchannel: emptySection(),
    pansou: emptySection(),
    panlian: emptySection(),
    filejin: emptySection(),
    wouniu: emptySection(),
    wanoujuhe: emptySection(),
    jying: emptySection(),
    dongpian: emptySection(),
    duse: emptySection(),
    gyweb: emptySection(),
    lxyy: emptySection(),
    bilibili_all: emptySection(),
    danmu: emptySection(),
    t4: { list: [] },
    catpaw: { list: [] },
    quark: emptySection(),
    uc: emptySection(),
    baidu: emptySection(),
    ali: emptySection(),
    pan123: emptySection(),
    tianyi: emptySection(),
    y115: emptySection(),
    xunlei: emptySection(),
    pikpak: emptySection(),
    sharemount: emptySection(),
    mycloud: emptySection(),
    dudb: emptySection(),
    live: emptySection(),
    ...(bundleConfig || {})
  }));
  // 有些 bundle start() 里等网络自检永不 resolve，但服务
  // 已监听（smdl 接口本地实测）。监听就绪即继续，不等
  // start 返回（参考 ReelFlow 不阻塞目录加载）。
  const startPort = Number(process.env.DEV_HTTP_PORT || 9988);
  await Promise.race([
    startPromise,
    (async () => {
      for (let i = 0; i < 90; i += 1) {
        await new Promise((r) => setTimeout(r, 500));
        if (globalThis.__catvodServer?.server?.listening) return;
        try {
          await fetch(`http://127.0.0.1:${startPort}/website/`,
            { signal: AbortSignal.timeout(1000) });
          return;
        } catch {}
      }
      await startPromise;
    })()
  ]);
  startPromise.catch(() => {});
  let server = globalThis.__catvodServer;
  if (!server?.inject && globalThis.__catvodGenericHTTP) {
    // 通用兜底：bundle 自监听，用 HTTP 冒充 inject。
    const port = Number(process.env.DEV_HTTP_PORT || 9988);
    server = {
      inject: () => {
        let method = "GET";
        let route = "/";
        let payload;
        const chain = {
          get: (r) => { method = "GET"; route = r; return chain; },
          post: (r) => { method = "POST"; route = r; return chain; },
          payload: (p) => { payload = p; return chain; },
          then: (resolve, reject) => (async () => {
            // Bound the self-fetch: a suspended/half-rebuilt
            // 9988 listener otherwise hangs connect for the
            // OS timeout (~18s ETIMEDOUT in diagnostics)
            // before catalog retry/repair can engage.
            const response = await fetch(
              `http://127.0.0.1:${port}${route}`, {
                method,
                signal: AbortSignal.timeout(8_000),
                headers: payload !== undefined
                  ? { "content-type": "application/json" } : undefined,
                body: payload !== undefined
                  ? JSON.stringify(payload) : undefined
              });
            const body = await response.text();
            return {
              statusCode: response.status,
              body,
              json: () => JSON.parse(body)
            };
          })().then(resolve, reject)
        };
        return chain;
      }
    };
    globalThis.__catvodListenStatus = {
      listening: true, host: "127.0.0.1", port, error: ""
    };
  }
  recordStage(`bundle start已过 监听=${globalThis.__catvodListenStatus?.listening === true}`);
  if (!server?.inject) throw new Error("CatVod injection server is unavailable");
  // 自监听 bundle（mini 版）不走 __catvodListen：按实际
  // 绑定地址回填状态，配置页/代理地址归一才有数。
  if (!globalThis.__catvodListenStatus?.listening) {
    const address = server.server?.address?.();
    if (address && typeof address === "object") {
      globalThis.__catvodListenStatus = {
        listening: true, host: address.address,
        port: address.port, error: ""
      };
    }
  }
  const initialized = new Map();

  async function inject(method, route, payload) {
    let request = server.inject()[method.toLowerCase()](route);
    if (payload !== undefined) request = request.payload(payload);
    const response = await request;
    let value;
    if (!response.body || response.body.trim() === "") value = {};
    else {
      try { value = response.json(); } catch {
        // A non-JSON error body (plain-text 404 from a bundle
        // without the route) must keep its status code for the
        // caller instead of masking it as invalid JSON.
        if (response.statusCode < 400) {
          throw new Error(`CatVod returned invalid JSON for ${route}`);
        }
        value = {};
      }
    }
    if (response.statusCode >= 400) {
      const error = new Error(value?.message || value?.error
        || `CatVod returned HTTP ${response.statusCode}`);
      error.statusCode = response.statusCode;
      throw error;
    }
    return value;
  }

  async function handle(message) {
    if (message.type === "suspendListen") return { listen: await suspendListen() };
    if (message.type === "resumeListen") return { listen: await resumeListen() };
    if (message.type === "repairListen") return { listen: await repairListen() };
    if (suspended && globalThis.__catvodGenericHTTP) {
      // Generic bundles are reached over real HTTP, so a demand
      // arriving while suspended must bring the listener back
      // first. Fastify-style bundles answer via inject with the
      // listener down and stay suspended until resume/proxy need.
      await resumeListen();
    }
    if (message.type === "catalog") {
      recordStage("目录inject /config开始");
      const config = await inject("get", "/config");
      recordStage("目录inject /config完成");
      const sites = Array.isArray(config?.video?.sites) ? config.video.sites : [];
      // flags (vipParseFlags) and parses ride along: playerContent
      // needs the config flags to decide VIP-line parsing; dropping
      // them left iOS passing an empty vipFlags array.
      const flags = Array.isArray(config?.video?.flags)
        ? config.video.flags.filter((flag) => typeof flag === "string")
        : [];
      const parses = Array.isArray(config?.video?.parses) ? config.video.parses : [];
      // danmaku API declared by the bundle config (top-level or
      // under video) must ride along like flags/parses: dropping
      // it left iOS with no config danmaku API for CatVod bundles,
      // so only the hand-filled API ever loaded.
      // Some bundles (9280 cat shell real bundle, 2026-12-18)
      // declare no danmaku field at all: config.video carries
      // danmuSearchUrl ("<base>/danmusearch", manual search page)
      // and auto danmaku is pushed via messageToDart danmuPush
      // to "<base>/danmu/auto?name=&episode=". Our messageToDart
      // is a null stub, so that push never lands; derive the
      // same auto endpoint as a {name}/{episode} template the
      // iOS loader already knows how to fill and parse.
      const danmuSearchUrl = typeof config?.video?.danmuSearchUrl === "string"
        ? config.video.danmuSearchUrl.trim().replace(/\/+$/, "")
        : "";
      const danmaku = typeof config?.danmaku === "string" && config.danmaku
        ? config.danmaku
        : (typeof config?.video?.danmaku === "string" && config.video.danmaku
          ? config.video.danmaku
          : (danmuSearchUrl.endsWith("/danmusearch")
            ? `${danmuSearchUrl.slice(0, -"/danmusearch".length)}/danmu/auto?name={name}&episode={episode}`
            : ""));
      return { sites, flags, parses, danmaku, listen: globalThis.__catvodListenStatus };
    }
    if (message.type === "listenStatus") {
      // Entering the config page: retry the bind in place (local-network
      // permission may have been granted, or the port freed) instead of
      // leaving a once-failed listener dead for the whole session.
      if (message.ensure === true && !options.disableListen
          && !globalThis.__catvodListenStatus?.listening) {
        await resumeListen();
      }
      return { listen: globalThis.__catvodListenStatus };
    }
    if (message.type === "ping") return { pong: true };
    if (message.type !== "invoke") throw new Error("Unsupported runner request");
    const site = message.site;
    const initKey = `${site.api}\0${site.ext || ""}`;
    // The queue serializes each route, whose provider owns one mutable state.
    // Remember only its active configuration; A -> B -> A must initialize A again.
    if (initialized.get(site.api) !== initKey) {
      // A failed init may already have changed provider state.
      initialized.delete(site.api);
      try {
        const initResult = await inject("post", `${site.api.replace(/\/$/, "")}/init`, { ext: parseInitExt(site.ext || "") });
        if (typeof initResult?.error === "string"
            && initResult.error.includes("站点或接口不存在")) {
          recordStage("init 404 跳过");
        }
      } catch (error) {
        // Some sites have no init route at all (mini engine:
        // 7 of 69 sites): a 404, or an error saying the site /
        // interface does not exist, means "no init needed", not
        // a dead site. Mark it initialized below and continue
        // with the action; every other init error still throws.
        if (error?.statusCode !== 404
            && !String(error?.message || error).includes("站点或接口不存在")) {
          throw error;
        }
        recordStage("init 404 跳过");
      }
      initialized.set(site.api, initKey);
    }
    const request = actionRequest(site, message.action, message.arguments);
    const result = await inject("post", request.path, request.payload);
    if (message.action === "search") return truncateSearchResult(result);
    if (message.action !== "player") return result;
    const resolved = await resolvePlayerResult(site, result, message.arguments.id);
    if (!hasLocalProxyURL(resolved)) return resolved;
    if (!options.disableListen && !globalThis.__catvodListenStatus?.listening) {
      // A local-proxy play URL is real demand for the listener,
      // even in the background: resume the same server object.
      await resumeListen();
    }
    const status = globalThis.__catvodListenStatus;
    if (!status?.listening) {
      throw new Error("引擎本地代理未监听，网盘地址无法播放"
        + `（${status?.error || "未知原因"}），请进配置页重试或重启 App`);
    }
    return normalizePlayerLocalProxy(resolved, status);
  }

  const enqueueSiteRequest = createSiteRequestQueue();
  const exportsObject = globalThis.__catvodExports;
  let stopped = false;

  // Background lifecycle (Arcane-style light suspend + ReelFlow-style
  // listener repair, our own implementation): suspend closes only
  // the bundle's HTTP listener socket. The module object, provider
  // state, initialized routes and config db all stay in memory;
  // resume re-listens the same server object on the same port
  // instead of re-evaluating the bundle. inject() keeps working
  // while suspended, so catalog/invoke never need the socket.
  let suspended = false;
  let savedListen = null;
  const httpServerOf = () => {
    // Fastify-style: server.server is the http.Server. Generic
    // self-listen bundles: `server` here is our fetch-inject
    // shim and the real listener is globalThis.__catvodServer.
    const candidates = [server.server,
      globalThis.__catvodServer?.server,
      globalThis.__catvodServer, server];
    return candidates.find(candidate => candidate
      && typeof candidate.listen === "function"
      && typeof candidate.close === "function"
      && !candidate.inject) || null;
  };
  const syncListenStatus = (status) => {
    globalThis.__catvodListenStatus = status;
    return status;
  };
  async function closeListener(force) {
    const httpServer = httpServerOf();
    if (!httpServer?.listening) return;
    const address = httpServer.address?.();
    if (address && typeof address === "object") {
      savedListen = { host: address.address, port: address.port };
    }
    try { httpServer.closeIdleConnections?.(); } catch {}
    if (force) {
      try { httpServer.closeAllConnections?.(); } catch {}
    }
    await Promise.race([
      new Promise(resolve => {
        try { httpServer.close(() => resolve()); }
        catch { resolve(); }
      }),
      new Promise(resolve => setTimeout(resolve, 1_000))
    ]);
    if (httpServer.listening) {
      try { httpServer.closeAllConnections?.(); } catch {}
      await Promise.race([
        new Promise(resolve => {
          try { httpServer.close(() => resolve()); }
          catch { resolve(); }
        }),
        new Promise(resolve => setTimeout(resolve, 500))
      ]);
    }
  }
  async function suspendListen() {
    if (stopped) return globalThis.__catvodListenStatus;
    const status = globalThis.__catvodListenStatus;
    if (status?.listening && status.port) {
      savedListen = { host: status.host || "0.0.0.0", port: status.port };
    }
    suspended = true;
    // Never bundle stop()/fastify close(): both are terminal for
    // the module/server object we want to resume as-is.
    await closeListener(false);
    return syncListenStatus({
      listening: false, host: "",
      port: savedListen?.port || status?.port || 9988,
      error: "suspended (background)"
    });
  }
  async function resumeListen() {
    if (options.disableListen) {
      suspended = false;
      return globalThis.__catvodListenStatus;
    }
    if (!suspended && globalThis.__catvodListenStatus?.listening) {
      return globalThis.__catvodListenStatus;
    }
    suspended = false;
    const port = savedListen?.port
      || globalThis.__catvodListenStatus?.port || 9988;
    const hosts = [...new Set([
      savedListen?.host,
      ...(globalThis.__catvodListenHosts || ["0.0.0.0", "127.0.0.1"])
    ].filter(Boolean))];
    const httpServer = httpServerOf();
    if (httpServer && (httpServer === server
        || globalThis.__catvodGenericHTTP)) {
      // Raw http.Server bundle (generic self-listen): re-listen
      // the same object directly; listenCatVodServer speaks the
      // Fastify listen({port, host}) shape.
      let lastError = null;
      for (let candidate = port; candidate < port + 10; candidate += 1) {
        for (const host of hosts) {
          try {
            await new Promise((resolve, reject) => {
              const onError = error => reject(error);
              httpServer.once("error", onError);
              httpServer.listen(candidate, host, () => {
                httpServer.off("error", onError);
                resolve();
              });
            });
            const address = httpServer.address?.();
            return syncListenStatus({
              listening: true,
              host: typeof address === "object" && address
                ? address.address : host,
              port: typeof address === "object" && address
                ? address.port : candidate,
              error: ""
            });
          } catch (error) {
            lastError = error;
            if (error?.code === "EADDRINUSE") break;
          }
        }
        if (lastError?.code !== "EADDRINUSE") break;
      }
      return syncListenStatus({
        listening: false, host: "", port,
        error: String(lastError?.message || lastError || "resume failed")
          .slice(0, 300)
      });
    }
    return listenCatVodServer(server, port, hosts);
  }
  async function repairListen() {
    if (options.disableListen || stopped) {
      return globalThis.__catvodListenStatus;
    }
    if (suspended || !globalThis.__catvodListenStatus?.listening) {
      return resumeListen();
    }
    // Status claims listening, but iOS suspension can kill the
    // socket underneath a surviving process (ReelFlow's repair
    // case): probe with a real loopback connect, and only
    // rebuild the listener — module/state untouched — if dead.
    const port = globalThis.__catvodListenStatus.port || 9988;
    const alive = await new Promise(resolve => {
      const socket = createConnection({ host: "127.0.0.1", port });
      const done = value => { socket.destroy(); resolve(value); };
      socket.setTimeout(800, () => done(false));
      socket.once("connect", () => done(true));
      socket.once("error", () => done(false));
    });
    if (alive) return globalThis.__catvodListenStatus;
    savedListen = {
      host: globalThis.__catvodListenStatus.host || "0.0.0.0", port
    };
    await closeListener(true);
    syncListenStatus({
      listening: false, host: "", port, error: "listener dead, repairing"
    });
    return resumeListen();
  }
  return {
    resourceContext,
    get listenStatus() { return globalThis.__catvodListenStatus; },
    get suspended() { return suspended; },
    suspendListen,
    resumeListen,
    repairListen,
    handle(message, options = {}) {
      const signal = options.signal;
      const invokeCtx = createInvokeResourceContext(resourceContext);
      const onAbort = () => forceCloseInvokeResources(invokeCtx);
      if (signal && !signal.aborted) {
        signal.addEventListener("abort", onAbort, { once: true });
      }
      const work = invokeCtx.run(() => enqueueSiteRequest(
        message.site?.api || "__catalog__",
        () => invokeCtx.run(() => handle(message)),
        { signal, priority: invokePriority(message.action) }));
      return work.finally(() => {
        if (signal) signal.removeEventListener("abort", onAbort);
      });
    },
    // Switch path: force-close owned sockets/timers first, then give
    // bundle stop() a 1s race, then clear require cache entries the
    // bundle loaded so the next interface evaluates fresh.
    async stop() {
      if (stopped) return;
      stopped = true;
      forceCloseResources(resourceContext);
      try {
        await Promise.race([
          Promise.resolve().then(() => exportsObject?.stop?.()),
          new Promise(resolve => setTimeout(resolve, 1_000))
        ]);
      } catch {}
      forceCloseResources(resourceContext);
      const bundleDir = bundlePath.replace(/\/[^/]*$/, "");
      for (const key of Object.keys(baseRequire.cache || {})) {
        if (key.startsWith(bundleDir) || key.startsWith(runtimeDir)) {
          delete baseRequire.cache[key];
        }
      }
      if (globalThis.__catvodExports === exportsObject) {
        delete globalThis.__catvodExports;
        delete globalThis.__catvodServer;
        delete globalThis.__catvodGenericHTTP;
      }
      // Restore pre-bundle globals/prototypes/env/cwd so the next
      // interface does not evaluate on this bundle's leftovers.
      restoreHostState(hostSnapshot);
      // Same-isolate residue only dies by GC; collect on switch
      // instead of letting it balloon toward SIGABRT/jetsam.
      try { globalThis.gc?.(); } catch {}
    }
  };
  } catch (error) {
    // A bundle that fails to evaluate/start must not leave its
    // globals behind for the degraded retry or the next interface.
    forceCloseResources(resourceContext);
    restoreHostState(hostSnapshot);
    throw error;
  }
  });
}

// Child-process entry (desktop gateway): same engine, JSON-lines protocol.
export async function runCatVod(bundlePath, options = {}) {
  const writeLine = options.writeLine || ((value) => writeSync(3, value));
  const log = (...values) =>
    process.stderr.write(`${values.map(String).join(" ").slice(0, 2048)}\n`);
  console.log = log;
  console.info = log;
  console.warn = log;
  console.error = log;
  const engine = await createCatVodEngine(bundlePath, options);
  const lines = readline.createInterface({
    input: options.input || process.stdin, crlfDelay: Infinity });
  const active = new Set();
  for await (const line of lines) {
    const task = (async () => {
      let message;
      try {
        message = JSON.parse(line);
        const result = await engine.handle(message);
        writeLine(`${JSON.stringify({ id: message.id, ok: true, result })}\n`);
      } catch (error) {
        writeLine(`${JSON.stringify({ id: message?.id, ok: false,
          code: "CATVOD_ERROR",
          message: error.message || "CatVod execution failed" })}\n`);
      }
    })();
    active.add(task);
    task.finally(() => active.delete(task));
    if (active.size >= 3) await Promise.race(active);
  }
  await Promise.allSettled(active);
  await engine.stop();
}

if (import.meta.url === pathToFileURL(process.argv[1] || "").href) {
  startParentWatchdog(async () => {
    await globalThis.__catvodExports?.stop?.();
  });
  runCatVod(process.argv[2], {
    configPath: process.argv[3] || undefined,
    disableListen: process.env.CATVOD_DISABLE_LISTEN === "1"
  }).catch((error) => {
    process.stderr.write(`${error.stack || error}\n`);
    process.exitCode = 1;
  });
}
