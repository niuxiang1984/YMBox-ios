import { timingSafeEqual } from "node:crypto";
import http from "node:http";
import { asGatewayError, GatewayError } from "./errors.mjs";
import { JarCache } from "./jar-cache.mjs";
import { CatVodManager, readRawWarehouseCredentials } from "./catvod-manager.mjs";
import { NodeBundleCache } from "./node-bundle-cache.mjs";
import { validateCatalogRequest, validateInvokeRequest } from "./request.mjs";
import { WorkerManager } from "./worker-manager.mjs";
import { cloudPanSite, handleCloudPanAction, isCloudPanSite } from "./cloud-pan.mjs";
import { handlePanSearchAction, isPanSearchSite } from "./pan-search.mjs";
import { isCatVodCloudEpisode, resolveCatVodCloudPlayer } from "./catvod-cloud-player.mjs";
import { requiresPlaybackConfirmation } from "./readonly-player.mjs";
import { fetchQuarkSegment } from "./quark-seg-proxy.mjs";
import { recordStage } from "./startup-stage.mjs";

function sendJSON(response, status, value) {
  if (response.destroyed || response.writableEnded) return;
  const body = JSON.stringify(value);
  response.writeHead(status, {
    "content-type": "application/json; charset=utf-8",
    "content-length": Buffer.byteLength(body),
    "cache-control": "no-store",
    "x-content-type-options": "nosniff"
  });
  response.end(body);
}

function tokenMatches(header, expected) {
  if (!expected) return true;
  const prefix = "Bearer ";
  if (typeof header !== "string" || !header.startsWith(prefix)) return false;
  const actualBuffer = Buffer.from(header.slice(prefix.length));
  const expectedBuffer = Buffer.from(expected);
  return actualBuffer.length === expectedBuffer.length && timingSafeEqual(actualBuffer, expectedBuffer);
}

async function readJSON(request, maximumBytes) {
  const contentType = request.headers["content-type"] || "";
  if (!contentType.toLowerCase().startsWith("application/json")) {
    throw new GatewayError("UNSUPPORTED_MEDIA_TYPE", "Content-Type must be application/json", 415);
  }
  const declared = Number.parseInt(request.headers["content-length"] || "0", 10);
  if (declared > maximumBytes) throw new GatewayError("REQUEST_TOO_LARGE", "Request body is too large", 413);
  const chunks = [];
  let total = 0;
  for await (const chunk of request) {
    total += chunk.length;
    if (total > maximumBytes) throw new GatewayError("REQUEST_TOO_LARGE", "Request body is too large", 413);
    chunks.push(chunk);
  }
  try {
    return JSON.parse(Buffer.concat(chunks).toString("utf8"));
  } catch {
    throw new GatewayError("INVALID_JSON", "Request body contains invalid JSON", 400);
  }
}

export function createGateway(config, dependencies = {}) {
  const jarCache = dependencies.jarCache || new JarCache(config);
  const workers = dependencies.workers || new WorkerManager(config);
  const nodeBundleCache = dependencies.nodeBundleCache || new NodeBundleCache(config);
  // Third-party CatVod code runs in a separate process that never receives
  // account cookies or refresh tokens. Built-in cloud actions stay here in the
  // trusted parent process.
  const catVod = dependencies.catVod || new CatVodManager({ ...config, cloudConfig: {} });
  const trustedFetch = dependencies.fetchValue || fetch;
  // 接口隔离：凭据按请求快照，不再用全局可变 cloudConfig
  // （并发两接口请求会串 cookie）。旋转 override 按
  // configId+key 分仓，base 变化即失效。
  const rotationOverrides = new Map();
  function credentialsSnapshot(configId, cloudConfig) {
    const base = cloudConfig || {};
    const snapshot = {};
    for (const key of ["quarkCookie", "baiduCookie", "ucCookie", "pan115Cookie",
                       "tianyiCookie", "xunleiToken", "aliToken", "pan123Cookie"]) {
      const baseValue = String(base[key] || "");
      const overrideKey = `${configId || ""}|${key}`;
      Object.defineProperty(snapshot, key, {
        get() {
          const override = rotationOverrides.get(overrideKey);
          return override && override.base === baseValue
            ? override.value : baseValue;
        },
        set(value) {
          rotationOverrides.set(overrideKey,
            { base: baseValue, value: String(value || "") });
        }
      });
    }
    return snapshot;
  }
  const server = http.createServer(async (request, response) => {
    // Client disconnect (Swift watchdog/search cancel/background
    // socket teardown) must drop queued invokes, not leave them
    // to run stale on the single worker.
    const abort = new AbortController();
    response.once("close", () => {
      if (!response.writableEnded) abort.abort();
    });
    try {
      await dependencies.beforeRequest?.();
      const url = new URL(request.url || "/", "http://gateway.local");
      if (request.method === "GET" && url.pathname === "/health") {
        sendJSON(response, 200, {
          status: "ok",
          protocol: 1,
          workerConfigured: Boolean(config.workerCommand),
          catVodConfigured: true,
          catVod: typeof catVod.status === "function" ? catVod.status() : null
        });
        return;
      }
      if (request.method !== "POST" || !["/v1/spider/invoke", "/v1/catvod/catalog", "/v1/catvod/config-center", "/v1/catvod/restart", "/v1/quark-seg/fetch"].includes(url.pathname)) {
        throw new GatewayError("NOT_FOUND", "Route not found", 404);
      }
      if (!tokenMatches(request.headers.authorization, config.token)) {
        throw new GatewayError("UNAUTHORIZED", "Invalid or missing Gateway token", 401);
      }

      const body = await readJSON(request, config.requestBodyMaxBytes);
      if (url.pathname === "/v1/quark-seg/fetch") {
        // 极速分片蜘蛛代理拉取实验：Node fetch 单拉
        // 原头，上游状态经响应头回宿主判读，体原样。
        const seg = await fetchQuarkSegment(body, trustedFetch);
        if (!response.destroyed && !response.writableEnded) {
          response.writeHead(200, {
            "content-type": seg.contentType,
            "content-length": seg.body.length,
            "cache-control": "no-store",
            "x-upstream-status": String(seg.status)
          });
          response.end(seg.body);
        }
        return;
      }
      if (url.pathname === "/v1/catvod/config-center") {
        const catalog = validateCatalogRequest(body);
        const artifact = { ...await nodeBundleCache.resolve(catalog.bundle),
          configId: catalog.configId,
          committedConfigId: catalog.committedConfigId,
          allowCrossWarehouseRescue: catalog.allowCrossWarehouseRescue };
        sendJSON(response, 200, await catVod.ensureListen(artifact));
        return;
      }
      if (url.pathname === "/v1/catvod/restart") {
        const catalog = validateCatalogRequest(body);
        const artifact = { ...await nodeBundleCache.resolve(catalog.bundle),
          configId: catalog.configId,
          committedConfigId: catalog.committedConfigId,
          allowCrossWarehouseRescue: catalog.allowCrossWarehouseRescue };
        sendJSON(response, 200, await catVod.restart(artifact));
        return;
      }
      if (url.pathname === "/v1/catvod/catalog") {
        recordStage("目录请求到达网关");
        const catalog = validateCatalogRequest(body);
        const artifact = { ...await nodeBundleCache.resolve(catalog.bundle),
          configId: catalog.configId,
          committedConfigId: catalog.committedConfigId,
          allowCrossWarehouseRescue: catalog.allowCrossWarehouseRescue };
        recordStage("目录bundle已解析");
        const result = await catVod.catalog(artifact);
        recordStage(`目录完成 站数${Array.isArray(result?.sites) ? result.sites.length : 0}`);
        let sites = Array.isArray(result?.sites)
          ? result.sites.map((site) => ({ ...site, type: 3, jar: catalog.bundle }))
          : [];
        // 去重按自有 key：接口包自带 /spider/cloudpan/3 站
        // （同 api 不同 key）不得顶掉内置网盘聚合/推送站，
        // 否则详情 getSource(builtin_cloudpan) 落空或串站。
        if (!sites.some((site) => site.key === cloudPanSite.key)) {
          sites = [...sites, { ...cloudPanSite, jar: catalog.bundle }];
        }
        sendJSON(response, 200, {
          sites,
          flags: Array.isArray(result?.flags) ? result.flags : [],
          parses: Array.isArray(result?.parses) ? result.parses : [],
          danmaku: typeof result?.danmaku === "string" ? result.danmaku : ""
        });
        return;
      }

      const invoke = validateInvokeRequest(body);
      // 解析路由面包屑（2026-12-26 用户洞察来源显示网盘聚合）：
      // 错误尾标明走 cloud-pan 自有解析还是接口蜘蛛站，
      // 不再靠来源名猜。只报 key/api，不报参数。
      request.__routeNote = `解析路由 ${isCloudPanSite(invoke.site)
        ? "cloud-pan自有" : isPanSearchSite(invoke.site)
          ? "pan-search自有" : "接口蜘蛛站"}`
        + `(key=${invoke.site.key || "?"} api=${invoke.site.api || "?"} action=${invoke.action})`;
      // 接口隔离：cloudConfig 随请求刷新为当前接口凭据，
      // 换接口后内置网盘不再吃上一接口的 cookie。invoke
      // 未带 cloudConfig 时回退 bridge 刷新的 config 值。
      const hostCloudConfig = invoke.cloudConfig ?? config.cloudConfig ?? {};
      // 网盘推送直读当前接口仓（用户 2026-12-26）：凭据直接
      // 读 runtime/<digest>/<configId>/db.json 原始值原样用，
      // 绕过认领副本/Swift 扫描评分/多层归一。直读不到才
      // 用主机 cloudConfig。对照只报长度/键名，绝不报值。
      let rawWarehouse = null;
      if (invoke.configId && invoke.site.jar
          && ["player", "detail"].includes(invoke.action)) {
        try {
          const { digest } = await nodeBundleCache.resolve(invoke.site.jar);
          rawWarehouse = await readRawWarehouseCredentials(
            config.nodeBundleRuntimeDir, digest, invoke.configId,
            { cwdRoot: config.spiderCwdRoot });
        } catch { /* 直读失败回退主机凭据 */ }
      }
      const requestCredentials = credentialsSnapshot(
        invoke.configId,
        rawWarehouse ? { ...hostCloudConfig, ...rawWarehouse.values }
          : hostCloudConfig);
      if (rawWarehouse) {
        // 来源注记压缩（2026-12-26 诊断 1000 字截断把
        // 轮换/config 步骤尾挤掉）：只记形态/长/键数+
        // 轮换命中与否+仓结构盘点，不记键名清单/值。
        const shape = (value) => {
          const text = String(value || "");
          const keys = text.split(";")
            .map(part => part.split("=")[0].trim()).filter(Boolean);
          return `长${text.length}/键${keys.length}`;
        };
        requestCredentials.__credentialSource = "直读仓 "
          + Object.entries(rawWarehouse.values).map(([key, value]) =>
            `${key}:${rawWarehouse.sources[key]}`
            + `(${rawWarehouse.rotation?.[key] || "?"})`
            + ` ${shape(value)} 主机${shape(hostCloudConfig[key])}`
            + (value === hostCloudConfig[key] ? "同值" : "异值")
          ).join(";")
          + (rawWarehouse.inventory
            ? ` 盘点[${rawWarehouse.inventory}]` : "");
      }
      if (invoke.action === "player" && invoke.arguments.verifyResource === true
        && requiresPlaybackConfirmation(invoke.site, invoke.arguments)) {
        sendJSON(response, 200, { verification: "needs-playback", parse: 1, url: "" });
        return;
      }
      if (invoke.site.api.startsWith("/spider/")) {
        if (isCloudPanSite(invoke.site) || isPanSearchSite(invoke.site)) {
          const options = {
            action: invoke.action,
            argumentsValue: invoke.arguments,
            site: invoke.site,
            credentials: requestCredentials,
            fetchValue: trustedFetch,
            searchEndpoint: config.panSouEndpoint
          };
          const result = isPanSearchSite(invoke.site)
            ? await handlePanSearchAction(options)
            : await handleCloudPanAction(options);
          sendJSON(response, 200, result);
          return;
        }
        const artifact = { ...await nodeBundleCache.resolve(invoke.site.jar),
          configId: invoke.configId,
          committedConfigId: invoke.committedConfigId,
          allowCrossWarehouseRescue: invoke.allowCrossWarehouseRescue };
        if (invoke.action === "player" && isCatVodCloudEpisode(invoke.arguments.id)) {
          // The cat source parses cloud episodes itself, exactly as
          // in Arcane/ReelFlow: same interface, its own stored
          // credentials (engine config db), its own request shape.
          // Intercepting player here and substituting our resolver
          // was the breakage (Quark file/sort 401/31004, Baidu dlink
          // 403 with freshly updated cookies). Only when the source
          // throws or returns no usable URL do we fall back to the
          // gateway resolver with the host-supplied credentials
          // (native-settings-only cookies the engine db may lack).
          let sourceResult = null;
          let sourceError = null;
          try {
            sourceResult = await catVod.invoke(artifact, invoke.site, invoke.action, invoke.arguments, { signal: abort.signal });
          } catch (error) {
            sourceError = error;
          }
          const sourceURLs = Array.isArray(sourceResult?.url)
            ? sourceResult.url : [sourceResult?.url];
          if (sourceURLs.some((value) => typeof value === "string" && value.trim())) {
            sendJSON(response, 200, sourceResult);
            return;
          }
          const sourceNote = sourceError
            ? String(sourceError.message || "解析失败")
              .replace(/https?:\/\/\S+/gi, "[链接]")
              .replace(/(cookie|token|stoken|authorization|password|pwd)\s*[:=]\s*[^\s,;"'}]+/gi, "$1=***")
              .slice(0, 160)
            : "未返回播放地址";
          try {
            const cloudPlayer = await resolveCatVodCloudPlayer(invoke.arguments, requestCredentials, trustedFetch);
            if (cloudPlayer) {
              sendJSON(response, 200, {
                ...cloudPlayer,
                diagnostic: [cloudPlayer.diagnostic,
                  `猫源原样解析${sourceNote}，网关兜底解析`].filter(Boolean).join("｜")
              });
              return;
            }
          } catch (fallbackError) {
            const failure = asGatewayError(fallbackError);
            throw new GatewayError(failure.code,
              `${failure.message}（猫源原样解析：${sourceNote}）`, failure.status);
          }
          if (sourceError) throw sourceError;
          sendJSON(response, 200, sourceResult);
          return;
        }
        sendJSON(response, 200, await catVod.invoke(artifact, invoke.site, invoke.action, invoke.arguments, { signal: abort.signal }));
      } else {
        const artifact = await jarCache.resolve(invoke.site.jar);
        sendJSON(response, 200, await workers.invoke(artifact, invoke.site, invoke.action, invoke.arguments));
      }
    } catch (error) {
      const gatewayError = asGatewayError(error);
      const routeNote = request.__routeNote
        && !gatewayError.message.includes("解析路由")
        ? `（${request.__routeNote}）` : "";
      sendJSON(response, gatewayError.status, { code: gatewayError.code, message: gatewayError.message + routeNote });
    }
  });
  server.requestTimeout = Math.max(
    config.workerTimeoutMs + Math.max(config.jarDownloadTimeoutMs, config.nodeBundleDownloadTimeoutMs) + 5_000,
    30_000
  );
  server.headersTimeout = 10_000;
  server.keepAliveTimeout = 5_000;

  // Background lifecycle state. Suspended = listeners down on
  // purpose (idle background), sessions/state resident; the
  // watchdog must not "heal" it back up.
  let suspended = false;
  let boundPort = 0;
  async function closeListener(force) {
    if (!server.listening) return;
    try { server.closeIdleConnections?.(); } catch {}
    if (force) {
      try { server.closeAllConnections?.(); } catch {}
    }
    await Promise.race([
      new Promise(resolve => server.close(() => resolve())),
      new Promise(resolve => setTimeout(resolve, 1_000))
    ]);
    if (server.listening) {
      try { server.closeAllConnections?.(); } catch {}
      await Promise.race([
        new Promise(resolve => server.close(() => resolve())),
        new Promise(resolve => setTimeout(resolve, 500))
      ]);
    }
  }
  async function listenOn(port) {
    config.port = port;
    await new Promise((resolve, reject) => {
      server.once("error", reject);
      server.listen(config.port, config.host, () => {
        server.off("error", reject);
        resolve();
      });
    });
    boundPort = server.address()?.port || port;
    return server.address();
  }

  return {
    server,
    get suspended() { return suspended; },
    status() {
      return {
        suspended,
        catVod: typeof catVod.status === "function" ? catVod.status() : null
      };
    },
    async listen() {
      suspended = false;
      return listenOn(config.port);
    },
    // Idle-background light suspend (Arcane-style): stop taking
    // new gateway requests and close bundle listeners, but keep
    // every session/module/state object for same-object resume.
    // In-flight requests are not force-killed (native only calls
    // this when no keepalive task is running and not playing).
    async suspend() {
      if (suspended) return;
      suspended = true;
      await closeListener(false);
      if (typeof catVod.suspend === "function") await catVod.suspend();
    },
    // Foreground resume: same gateway port when possible, same
    // CatVod sessions; no bundle re-evaluation.
    async resume() {
      suspended = false;
      let address = server.address();
      if (!server.listening) {
        try {
          address = await listenOn(boundPort || config.port || 0);
        } catch {
          address = await listenOn(0);
        }
      }
      if (typeof catVod.resume === "function") await catVod.resume();
      return address;
    },
    // Listener repair (ReelFlow-style): iOS suspension can kill
    // loopback sockets under a surviving process. Rebuild only
    // the listening sockets — gateway + bundle — on the same
    // objects. The old relisten() also reset every CatVod
    // session, forcing a full bundle reload after backgrounding.
    async relisten() {
      suspended = false;
      const previousPort = server.address()?.port || boundPort
        || config.port || 0;
      await closeListener(true);
      let address;
      try {
        address = await listenOn(previousPort);
      } catch {
        address = await listenOn(0);
      }
      if (typeof catVod.repair === "function") await catVod.repair();
      return address;
    },
    async close() {
      suspended = false;
      workers.close();
      catVod.close();
      if (!server.listening) return;
      await new Promise((resolve, reject) => server.close((error) => error ? reject(error) : resolve()));
    }
  };
}
