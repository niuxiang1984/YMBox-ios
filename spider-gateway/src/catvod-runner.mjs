import { createRequire } from "node:module";
import { writeSync } from "node:fs";
import { readFile } from "node:fs/promises";
import readline from "node:readline";
import { pathToFileURL } from "node:url";
import { readBoundedText } from "./bounded-response.mjs";
import { startParentWatchdog } from "./process-lifecycle.mjs";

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
  if (!legacyLifecycle && !modernLifecycle && !catpawListen) {
    throw new Error("Unsupported CatVod bundle lifecycle");
  }

  let serverName;
  let startName;
  let stopName;
  let startExport;
  let patched = source;
  if (catpawListen) {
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
    case "category": return { path: `${base}/category`, payload: { id: args.tid, page: args.page, filter: args.filter, filters: args.extend } };
    case "detail": return { path: `${base}/detail`, payload: { id: args.ids } };
    case "search": return { path: `${base}/search`, payload: { wd: args.keyword, quick: args.quick, page: args.page } };
    case "player": return { path: `${base}/play`, payload: { flag: args.flag, id: args.id, flags: args.vipFlags } };
    default: throw new Error(`Unsupported action: ${action}`);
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
export function createSiteRequestQueue() {
  const tails = new Map();
  return function enqueue(siteAPI, operation) {
    const previous = tails.get(siteAPI) || Promise.resolve();
    const result = previous.then(operation);
    const tail = result.then(() => {}, () => {});
    tails.set(siteAPI, tail);
    tail.then(() => {
      if (tails.get(siteAPI) === tail) tails.delete(siteAPI);
    });
    return result;
  };
}

export async function runCatVod(bundlePath, options = {}) {
  if (!bundlePath) throw new Error("Bundle path is required");
  // fd 3 is a dedicated control channel. Third-party bundles may write logs to
  // stdout even after console is replaced, so stdout cannot carry protocol data.
  const writeLine = options.writeLine || ((value) => writeSync(3, value));
  const log = (...values) => process.stderr.write(`${values.map(String).join(" ").slice(0, 2048)}\n`);
  console.log = log;
  console.info = log;
  console.warn = log;
  console.error = log;
  globalThis.__catvodListen = listenCatVodServer;
  globalThis.__catvodListenStatus = options.disableListen
    ? { listening: false, host: "", port: 9988, error: "listener disabled (degraded session)" }
    : { listening: false, host: "", port: 9988, error: "listener not started yet" };
  globalThis.catServerFactory = undefined;
  globalThis.catDartServerPort = () => 0;

  const source = await readFile(bundlePath, "utf8");
  const patched = patchBundle(source, { listen: !options.disableListen });
  const baseRequire = createRequire(pathToFileURL(bundlePath));
  const localRequire = options.wrapRequire ? options.wrapRequire(baseRequire) : baseRequire;
  new Function("require", "module", "exports", patched)(localRequire, { exports: {} }, {});
  if (!globalThis.__catvodExports?.start) throw new Error("CatVod start export is unavailable");
  // Account credentials remain in the trusted Gateway parent process. Remote
  // CatVod bundles receive only an empty compatibility configuration.
  await globalThis.__catvodExports.start({
    biliCookie: "",
    pans: { list: [] },
    cms: { list: [] },
    sites: { list: [] }
  });
  const server = globalThis.__catvodServer;
  if (!server?.inject) throw new Error("CatVod injection server is unavailable");
  const initialized = new Map();

  async function inject(method, route, payload) {
    let request = server.inject()[method.toLowerCase()](route);
    if (payload !== undefined) request = request.payload(payload);
    const response = await request;
    let value;
    if (!response.body || response.body.trim() === "") value = {};
    else {
      try { value = response.json(); } catch { throw new Error(`CatVod returned invalid JSON for ${route}`); }
    }
    if (response.statusCode >= 400) throw new Error(value?.message || `CatVod returned HTTP ${response.statusCode}`);
    return value;
  }

  async function handle(message) {
    if (message.type === "catalog") {
      const config = await inject("get", "/config");
      const sites = Array.isArray(config?.video?.sites) ? config.video.sites : [];
      // flags (vipParseFlags) and parses ride along: playerContent
      // needs the config flags to decide VIP-line parsing; dropping
      // them left iOS passing an empty vipFlags array.
      const flags = Array.isArray(config?.video?.flags)
        ? config.video.flags.filter((flag) => typeof flag === "string")
        : [];
      const parses = Array.isArray(config?.video?.parses) ? config.video.parses : [];
      return { sites, flags, parses, listen: globalThis.__catvodListenStatus };
    }
    if (message.type === "listenStatus") {
      // Entering the config page: retry the bind in place (local-network
      // permission may have been granted, or the port freed) instead of
      // leaving a once-failed listener dead for the whole session.
      if (message.ensure === true && !options.disableListen
          && !globalThis.__catvodListenStatus?.listening) {
        const hosts = globalThis.__catvodListenHosts || ["0.0.0.0", "127.0.0.1"];
        await listenCatVodServer(server, 9988, hosts);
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
      await inject("post", `${site.api.replace(/\/$/, "")}/init`, { ext: site.ext || "" });
      initialized.set(site.api, initKey);
    }
    const request = actionRequest(site, message.action, message.arguments);
    const result = await inject("post", request.path, request.payload);
    if (message.action !== "player") return result;
    const resolved = await resolvePlayerResult(site, result, message.arguments.id);
    if (!hasLocalProxyURL(resolved)) return resolved;
    if (!options.disableListen && !globalThis.__catvodListenStatus?.listening) {
      const hosts = globalThis.__catvodListenHosts || ["0.0.0.0", "127.0.0.1"];
      await listenCatVodServer(server, 9988, hosts);
    }
    const status = globalThis.__catvodListenStatus;
    if (!status?.listening) {
      throw new Error("引擎本地代理未监听，网盘地址无法播放"
        + `（${status?.error || "未知原因"}），请进配置页重试或重启 App`);
    }
    return normalizePlayerLocalProxy(resolved, status);
  }

  const lines = readline.createInterface({ input: options.input || process.stdin, crlfDelay: Infinity });
  const active = new Set();
  const enqueueSiteRequest = createSiteRequestQueue();
  const maximumConcurrentRequests = 3;
  for await (const line of lines) {
    const task = (async () => {
      let message;
      try {
        message = JSON.parse(line);
        const result = await enqueueSiteRequest(
          message.site?.api || "__catalog__",
          () => handle(message)
        );
        writeLine(`${JSON.stringify({ id: message.id, ok: true, result })}\n`);
      } catch (error) {
        writeLine(`${JSON.stringify({ id: message?.id, ok: false, code: "CATVOD_ERROR", message: error.message || "CatVod execution failed" })}\n`);
      }
    })();
    active.add(task);
    task.finally(() => active.delete(task));
    if (active.size >= maximumConcurrentRequests) await Promise.race(active);
  }
  await Promise.allSettled(active);
  await globalThis.__catvodExports.stop?.();
}

if (import.meta.url === pathToFileURL(process.argv[1] || "").href) {
  startParentWatchdog(async () => {
    await globalThis.__catvodExports?.stop?.();
  });
  runCatVod(process.argv[2], {
    disableListen: process.env.CATVOD_DISABLE_LISTEN === "1"
  }).catch((error) => {
    process.stderr.write(`${error.stack || error}\n`);
    process.exitCode = 1;
  });
}
