import { randomUUID } from "node:crypto";
import { spawn } from "node:child_process";
import { copyFile, mkdir, mkdtemp, readdir, readFile, rename, rm, stat, writeFile } from "node:fs/promises";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { attachBoundedLineReader } from "./bounded-lines.mjs";
import { GatewayError } from "./errors.mjs";
import { CatVodResponseCache, responseCacheKey } from "./catvod-response-cache.mjs";
import { recordStage } from "./startup-stage.mjs";

const runnerPath = fileURLToPath(new URL("./catvod-runner.mjs", import.meta.url));

// The persistent runtime dir is keyed by bundle digest, so an interface
// update (new JS bundle) starts the engine in a fresh directory and the
// /website config center (netdisk logins in db.json) looks wiped even
// though the old digest dir still holds it. Before spawning, migrate the
// newest valid db.json from sibling digest dirs / the rolling backup
// into the current dir when it has none, and keep a rolling backup of
// the current db so a later digest change or truncation can recover.
const CONFIG_BACKUP_DIR = ".config-backup";

async function validConfigDB(file) {
  try {
    const info = await stat(file);
    if (!info.isFile() || info.size <= 2 || info.size > 64 * 1024 * 1024) return null;
    const parsed = JSON.parse(await readFile(file, "utf8"));
    if (!parsed || typeof parsed !== "object" || !Object.keys(parsed).length) return null;
    // 内容分：凭据/WebDAV 都在 db.json 里，空壳 db
    // （新包崩溃会话刚建、只有默认键）分数低，不能
    // 覆盖好备份、也不能挡住迁移（用户 2026-12-16
    // 网盘 cookie+WebDAV 全没）。
    const text = JSON.stringify(parsed);
    const score = text.length;
    return { file, size: info.size, mtimeMs: info.mtimeMs, score };
  } catch { return null; }
}

export async function migrateEngineConfig(runtimeRoot, runtimeDir, scope = {}) {
  const configId = /^[a-f0-9]{8,64}$/.test(scope.configId || "")
    ? scope.configId : "";
  const target = path.join(runtimeDir, "db.json");
  const backupDir = configId
    ? path.join(runtimeRoot, CONFIG_BACKUP_DIR, configId)
    : path.join(runtimeRoot, CONFIG_BACKUP_DIR);
  const current = await validConfigDB(target);
  const candidates = [];
  const claimFiles = [];
  const entries = await readdir(runtimeRoot, { withFileTypes: true }).catch(() => []);
  for (const entry of entries) {
    if (!entry.isDirectory() || entry.name === CONFIG_BACKUP_DIR) continue;
    const dir = path.join(runtimeRoot, entry.name);
    if (configId) {
      // 接口隔离：只认同接口子目录（接口更新换 digest 时
      // 同 configId 的旧 db 可迁），别的接口 db 绝不合并。
      const scoped = path.join(dir, configId, "db.json");
      if (scoped === target) continue;
      const candidate = await validConfigDB(scoped);
      if (candidate) candidates.push(candidate);
    } else {
      if (dir === runtimeDir) continue;
      const candidate = await validConfigDB(path.join(dir, "db.json"));
      if (candidate) candidates.push(candidate);
    }
  }
  if (configId) {
    // 旧版无接口子目录的 db.json 归首个接口会话一次性
    // 认领并改名封存：目标已有 db 也合并缺项后封存，
    // 否则旧文件留着会被之后无 db 的接口认领走。
    const legacyFiles = [
      path.join(path.dirname(runtimeDir), "db.json"),
      path.join(runtimeRoot, CONFIG_BACKUP_DIR, "db.json")
    ];
    for (const file of legacyFiles) {
      const candidate = await validConfigDB(file);
      if (candidate) { candidates.push(candidate); claimFiles.push(file); }
    }
  }
  // 候选按内容分优先、时间次之：空壳新 db 不能赢
  // 过有凭据的旧 db。
  candidates.sort((a, b) => b.score - a.score || b.mtimeMs - a.mtimeMs);
  const source = candidates[0];
  if (!source) {
    // 无候选但当前 db 有效：滚动备份当前 db（按接口分仓）。
    if (current) {
      await mkdir(backupDir, { recursive: true, mode: 0o700 }).catch(() => {});
      await copyFile(target, path.join(backupDir, "db.json")).catch(() => {});
    }
    return { migrated: false, backedUp: Boolean(current) };
  }
  const tmp = `${target}.migrate-${process.pid}`;
  // 无条件深合并所有候选：当前 db 可能比候选大
  // （默认键+历史）但缺凭据键，分数门槛挡住
  // 迁移、配置还是没回来（用户 2026-12-16）。
  // 当前非空值优先，缺/空从候选递归补。
  const fillMissing = (dst, src) => {
    for (const [k, v] of Object.entries(src)) {
      const cur = dst[k];
      if (v && typeof v === "object" && !Array.isArray(v)
          && cur && typeof cur === "object"
          && !Array.isArray(cur)) {
        fillMissing(cur, v);
      } else if (cur === undefined || cur === null
                 || cur === ""
                 || (Array.isArray(cur) && !cur.length)) {
        dst[k] = v;
      }
    }
    return dst;
  };
  try {
    const merged = current
      ? JSON.parse(await readFile(target, "utf8")) : {};
    const before = JSON.stringify(merged);
    for (const candidate of candidates) {
      fillMissing(merged,
        JSON.parse(await readFile(candidate.file, "utf8")));
    }
    if (current && JSON.stringify(merged) === before) {
      // 合并无新增：不算迁移，只滚动备份当前 db。
      await mkdir(backupDir, { recursive: true, mode: 0o700 })
        .catch(() => {});
      await copyFile(target, path.join(backupDir, "db.json"))
        .catch(() => {});
      return { migrated: false, backedUp: true };
    }
    await writeFile(tmp, JSON.stringify(merged));
    await mkdir(backupDir, { recursive: true, mode: 0o700 })
      .catch(() => {});
    await copyFile(tmp, path.join(backupDir, "db.json"))
      .catch(() => {});
  } catch {
    await copyFile(source.file, tmp);
  }
  await rename(tmp, target);
  // 认领封存：旧全局 db 改名保留备份，不再被别的接口迁走。
  for (const file of claimFiles) {
    await rename(file, `${file}.legacy-claimed`).catch(() => {});
  }
  console.error(`CatVod config migrated from ${path.basename(path.dirname(source.file))} (${source.size} bytes)`);
  return { migrated: true, from: source.file, size: source.size };
}

export function safeProxyEnvironment(environment = process.env) {
  const result = {};
  for (const name of ["HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY"]) {
    const value = environment[name];
    if (!value) continue;
    try {
      const url = new URL(value);
      if (!["http:", "https:", "socks:", "socks5:"].includes(url.protocol) || url.username || url.password) continue;
      result[name] = url.toString();
    } catch {
      // Ignore malformed or credential-bearing proxy settings.
    }
  }
  return result;
}

// Official CatPawOpen-style hosting: no --permission model. Heap
// capped at 1024MB instead of MiraPlay's unlimited 163840: with an
// effectively infinite limit V8 GC turns lazy, same-isolate bundle
// residue balloons, and the process dies by SIGABRT/jetsam instead
// of collecting (device SIGABRT x2, 2026-12-17). 1024MB is 2x the
// largest bundle need seen (smdl 512MB) and forces timely GC.
export function catVodNodeArguments() {
  return ["--max-old-space-size=1024", "--expose-gc"];
}

// 搜索并发随堆压力收缩：config 喂全后聚合站真发上游并在
// 内部扇出（玩偶一站搜 11 个二级站），8 路叠加 + 旧接口
// 同 isolate 残留可把 1024MB 堆顶到 V8 abort（2026-12-20
// luyett 35 站搜索 SIGABRT，崩在任一单站回包面包屑之前）。
// 堆健康时不降速，只在逼近上限时逐档收窄到串行。
export function searchInvokeCapForHeap(heapUsedBytes, baseCap) {
  const heapMB = heapUsedBytes / 1048576;
  if (heapMB > 500) return 1;
  if (heapMB > 350) return Math.min(baseCap, 2);
  // 中间档：8 路基线下堆一过 280MB 先收窄到 4 路，
  // 不等冲到 350MB 才急刹——2026-12-20 顶爆正是首波
  // 8 路全放行后扇出叠加残留。放行时查堆，堆已高
  // 的首波只放 4 路，其余排队等堆回落再补。
  if (heapMB > 280) return Math.min(baseCap, 4);
  return baseCap;
}

// 基线取 8 路（用户 2026-12-22 拍板）：真机视频实证
// UZN 约 6 站/秒、约 12 秒基本搜完，反推有效并发
// 8–10 路；我们 3 路整轮 45 秒+，6 路估算仍约 23 秒。
// 8 路风险有前科：config 成对拉取后聚合站真扇出
// （玩偶一站 11 二级），2026-12-20 luyett 首波 8 路
// 全放行后在任一单站回包前顶爆同 isolate 堆
// SIGABRT。对策是堆看护加中间档（searchInvokeCapForHeap：
// >280MB 降 4 路、>350MB 降 2 路、>500MB 降 1 路），
// 放行时查堆，堆已高时首波只放 4 路。97 站 8 路约
// 13 波（3 路约 33 波）；与 Swift Spider 车道同为 8 路
// 对齐，Swift 放行的站进网关即执行、不在网关排队吃
// Swift 单站 40 秒预算（排队超时与执行超时本就分开计：
// 队列 timer 见 #acquireInvoke，执行 timer 在放行后
// session.request 才起算）。降档期新站才会在网关排队。
// 详情/播放车道不变，maxConcurrentInvokes 10 路给
// 它们留 2 路（#searchInvokeCap 取 min(8, 10-2)=8）。
export const SEARCH_INVOKE_BASE_CAP = 8;

export function isCatVodSessionIdle(session, now, idleMs) {
  return session.closed || (session.pending.size === 0 && now - session.lastUsedAt >= idleMs);
}

class CatVodSession {
  constructor(processValue, options) {
    this.process = processValue;
    this.options = options;
    this.pending = new Map();
    this.lastUsedAt = Date.now();
    this.closed = false;
    this.degraded = false;
    this.consecutiveTimeouts = 0;
    this.degradedReason = "";
    this.listenStatus = null;
    // Resolves when the worker/process has really exited. Switching
    // interfaces must wait on this, not a fixed delay: terminating a
    // 9-10MB bundle worker can outlast any guessed sleep, and the
    // overlap of old+new workers is the memory peak that gets the
    // app killed on device (切 douer/smdl 崩，2026-12-16).
    this.exited = new Promise(resolve => { this.resolveExited = resolve; });
    this.lines = attachBoundedLineReader(processValue.stdio[3], {
      maximumBytes: options.maxLineBytes,
      onLine: (line) => this.#receive(line),
      onOverflow: () => {
        this.#fail(new GatewayError("CATVOD_RESPONSE_TOO_LARGE", "CatVod response is too large", 502));
        this.close();
      },
      onError: (error) => {
        this.#fail(new GatewayError("CATVOD_EXITED", "CatVod control channel failed", 502, { cause: error }));
        this.close();
      }
    });
    processValue.once("error", (error) => {
      this.closed = true;
      // Do NOT resolveExited here: a worker 'error' (uncaught
      // exception in the bundle) does not mean the thread stopped.
      // Treating it as exited let a switch spawn the new 9-10MB
      // bundle worker while the old isolate was still resident —
      // the double-worker memory peak that jetsams the app
      // (切 JS 接口闪退无崩溃信号，2026-12-16). Only exit/close
      // proves the worker is gone; close() still terminate()s it
      // because closeRequested is tracked separately from closed.
      this.#fail(new GatewayError("CATVOD_START_FAILED", "Unable to start CatVod", 503, { cause: error }));
    });
    processValue.once("close", () => {
      this.closed = true;
      this.resolveExited();
    });
    processValue.once("exit", () => {
      this.closed = true;
      this.resolveExited();
      const tail = typeof processValue.stderrTail === "function"
        ? processValue.stderrTail() : "";
      this.#fail(new GatewayError("CATVOD_EXITED",
        tail ? `CatVod exited unexpectedly: ${tail.slice(0, 300)}`
          : "CatVod exited unexpectedly", 502));
    });
  }

  request(payload, options = {}) {
    if (this.closed) return Promise.reject(new GatewayError("CATVOD_EXITED", "CatVod is unavailable", 502));
    this.lastUsedAt = Date.now();
    const id = randomUUID();
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        this.lastUsedAt = Date.now();
        this.pending.delete(id);
        reject(new GatewayError("CATVOD_TIMEOUT", "CatVod execution timed out", 504));
        // Catalog timeouts never kill the session: /config can hang
        // on dead post-background sockets inside the bundle while
        // invokes still work, and closing here forced a full bundle
        // re-evaluation whose catalog timed out again — the repeat
        // interface-load error after backgrounding (2026-12-18).
        if (payload.type === "catalog") return;
        this.consecutiveTimeouts += 1;
        // One slow provider must not kill the shared session and fail
        // every other in-flight search/detail (93-site search died at
        // ~40/93 this way). Only restart when this was the sole pending
        // request (worker truly hung) or timeouts keep repeating.
        if (this.pending.size === 0 || this.consecutiveTimeouts >= 3) this.close();
      }, options.timeoutMs ?? this.options.timeoutMs);
      this.pending.set(id, { resolve, reject, timer });
      this.process.stdin.write(`${JSON.stringify({ id, ...payload })}\n`, (error) => {
        if (!error) return;
        clearTimeout(timer);
        this.pending.delete(id);
        reject(new GatewayError("CATVOD_WRITE_FAILED", "Unable to communicate with CatVod", 502, { cause: error }));
      });
    });
  }

  #receive(line) {
    let message;
    try { message = JSON.parse(line); } catch {
      this.#fail(new GatewayError("INVALID_CATVOD_RESPONSE", "CatVod returned invalid JSON", 502));
      return this.close();
    }
    const pending = this.pending.get(message.id);
    if (!pending) return;
    this.consecutiveTimeouts = 0;
    this.lastUsedAt = Date.now();
    clearTimeout(pending.timer);
    this.pending.delete(message.id);
    if (message.ok === true) pending.resolve(message.result ?? null);
    else pending.reject(new GatewayError(message.code || "CATVOD_ERROR", message.message || "CatVod execution failed", 502));
  }

  #fail(error) {
    for (const pending of this.pending.values()) {
      clearTimeout(pending.timer);
      pending.reject(error);
    }
    this.pending.clear();
  }

  async lifecycle(type) {
    const result = await this.request({ type });
    if (result?.listen) this.listenStatus = result.listen;
    return this.listenStatus;
  }

  close() {
    if (this.closeRequested) return this.exited;
    this.closeRequested = true;
    this.closed = true;
    // Let the manager register this session as closing so EVERY
    // later creation path (switch, restart, degraded retry,
    // ensureListen, reset recovery) waits for the real exit
    // before spawning another worker, not just #create.
    try { this.onClose?.(this); } catch {}
    this.#fail(new GatewayError("CATVOD_STOPPED", "CatVod stopped", 502));
    this.lines.close();
    const child = this.process;
    try { child.stdin.end(); } catch {}
    // Mobile kill() is worker.terminate() and returns a promise;
    // swallow its rejection so it cannot surface as an unhandled
    // rejection in the gateway process.
    const kill = (signal) => {
      try { Promise.resolve(child.kill(signal)).catch(() => {}); } catch {}
    };
    kill("SIGTERM");
    const forceKill = setTimeout(() => {
      if (child.exitCode == null && child.signalCode == null) kill("SIGKILL");
    }, 1_000);
    forceKill.unref();
    return this.exited;
  }
}

// Same-isolate session: bundle runs in the gateway process (Arcane-style
// model). No worker spawn/terminate, so switching has no overlap peak;
// close() force-closes the bundle's tracked resources and races its
// stop() at 1s inside the engine.
class InProcessCatVodSession {
  constructor(engine, options) {
    this.engine = engine;
    this.options = options;
    this.pending = new Map();
    this.lastUsedAt = Date.now();
    this.closed = false;
    this.degraded = false;
    this.consecutiveTimeouts = 0;
    this.degradedReason = "";
    this.listenStatus = engine.listenStatus || null;
    this.exited = new Promise(resolve => { this.resolveExited = resolve; });
  }

  async request(payload, options = {}) {
    if (this.closed) {
      throw new GatewayError("CATVOD_EXITED", "CatVod is unavailable", 502);
    }
    if (options.signal?.aborted) {
      throw new GatewayError("CLIENT_ABORTED", "Client disconnected", 499);
    }
    this.lastUsedAt = Date.now();
    const id = randomUUID();
    // True cancellation: timeout / client abort aborts the
    // per-invoke resource context in the runner (its sockets,
    // requests and timers are force-closed), instead of merely
    // abandoning the promise while hung spider work keeps
    // occupying the isolate and upstream (搜索 1/93 假死).
    const controller = new AbortController();
    const onExternalAbort = () => controller.abort();
    options.signal?.addEventListener("abort", onExternalAbort,
      { once: true });
    let rejectPending;
    this.pending.set(id, {
      reject: error => { controller.abort(); rejectPending?.(error); }
    });
    let timer;
    try {
      const result = await Promise.race([
        this.engine.handle(payload, { signal: controller.signal }),
        new Promise((_, reject) => { rejectPending = reject; }),
        new Promise((_, reject) => {
          const onAbort = () => reject(new GatewayError(
            "CLIENT_ABORTED", "Client disconnected", 499));
          if (options.signal) {
            options.signal.addEventListener("abort", onAbort,
              { once: true });
          }
          timer = setTimeout(() => {
            controller.abort();
            reject(new GatewayError("CATVOD_TIMEOUT",
              "CatVod execution timed out", 504));
            if (payload.type === "catalog") return;
            this.consecutiveTimeouts += 1;
            // Invoke resources are truly cancelled above, so a
            // sole hung search no longer forces a session close;
            // only repeated timeouts (engine itself wedged) do.
            if (this.consecutiveTimeouts >= 3) void this.close();
          }, options.timeoutMs ?? this.options.timeoutMs);
          timer.unref?.();
        })
      ]);
      this.consecutiveTimeouts = 0;
      this.lastUsedAt = Date.now();
      if (result?.listen) this.listenStatus = result.listen;
      return result;
    } finally {
      clearTimeout(timer);
      options.signal?.removeEventListener("abort", onExternalAbort);
      this.pending.delete(id);
    }
  }

  async lifecycle(type) {
    const method = {
      suspendListen: "suspendListen",
      resumeListen: "resumeListen",
      repairListen: "repairListen"
    }[type];
    this.listenStatus = await this.engine[method]();
    return this.listenStatus;
  }

  close() {
    if (this.closeRequested) return this.exited;
    this.closeRequested = true;
    this.closed = true;
    try { this.onClose?.(this); } catch {}
    // Reject in-flight requests immediately: switching interfaces
    // must free the manager's invoke slots now, not when each old
    // search hits its 40s timeout and the new interface's invokes
    // queue behind dead work (切换后新接口全失效/慢，2026-12-19).
    for (const pending of this.pending.values()) {
      pending.reject(new GatewayError("CATVOD_STOPPED",
        "CatVod stopped", 502));
    }
    this.pending.clear();
    // Engine stop force-closes tracked sockets/timers, races bundle
    // stop() at 1s and clears require cache. Never rejects.
    Promise.resolve()
      .then(() => this.engine.stop())
      .catch(() => {})
      .finally(() => this.resolveExited());
    return this.exited;
  }
}

export class CatVodManager {
  constructor(options) {
    this.runtimeRoot = options.nodeBundleRuntimeDir;
    this.timeoutMs = options.workerTimeoutMs;
    // Catalog gets its own longer budget: cold bundle /config may
    // await remote site lists and netdisk checks, and after
    // backgrounding its sockets are dead until they time out
    // inside the bundle. The generic 20s invoke budget made
    // interface load fail repeatedly after background switches
    // (2026-12-18); invokes keep the tight budget.
    this.catalogTimeoutMs = options.catVodCatalogTimeoutMs
      ?? Math.max(45_000, this.timeoutMs);
    this.lifecycleTail = Promise.resolve();
    this.idleMs = options.catVodIdleMs;
    this.maxSessions = options.catVodMaxSessions;
    this.maxLineBytes = options.workerMaxLineBytes;
    this.sessions = new Map();
    this.creating = new Map();
    this.startingSessions = new Set();
    // Interface creations are serialized across digests and each new
    // creation supersedes the previous one, so a switch during a
    // slow/hung start aborts that start instead of running two
    // bundle workers at once.
    this.creationTail = Promise.resolve();
    this.creationGeneration = 0;
    // Sessions whose worker is terminating but has not exited yet.
    // A 512MB-heap bundle worker can take seconds to tear down;
    // spawning the next interface before this set drains is the
    // overlap peak behind switch crashes. Every spawn gates on it.
    this.closingSessions = new Set();
    // All spawn attempts (including ensureListen/degraded paths
    // that bypass #session) serialize through this tail.
    this.attemptTail = Promise.resolve();
    // activeDigest: bundle whose session is resident.
    // catalogDigest: bundle the user last explicitly selected via
    // catalog/ensureListen/restart. They differ after switching to
    // an online JSON interface: JSON configs never call catalog,
    // their sites invoke with the config's spider jar, so invoke
    // must be allowed to switch the resident session (invoke-led
    // switch). The old guard rejected every such invoke as stale,
    // so after adding a CatVod interface (luyett) every other
    // online JSON interface failed wholesale (2026-12-19). Stale
    // invokes for the catalog interface after an invoke-led switch
    // away still fail fast; stale JSON invokes are suppressed on
    // the Swift side by current-config source membership.
    this.activeDigest = null;
    this.catalogDigest = null;
    // Builtin cloudpan/kk sites invoke with their own bundle jar
    // inside another interface; switching to it and back is legit,
    // not a stale catalog invoke.
    this.builtinDigest = null;
    // Digest of an in-flight catalog/ensureListen/restart: invoke-led
    // switches for other digests must not fight it.
    this.explicitInFlightDigest = null;
    this.activeInvokeDigests = new Map();
    this.closed = false;
    // Background light-suspend: bundle listeners are down but
    // sessions/module state stay resident (Arcane-style). Demand
    // (catalog/invoke/ensureListen) resumes the same objects.
    this.suspended = false;
    this.responseCaches = new WeakMap();
    this.responseCacheOptions = options.responseCacheOptions;
    this.createProcess = options.createProcess;
    this.createEngine = options.createEngine;
    // Single resident worker serves every site: cap in-flight invokes
    // so a 93-site search cannot flood it (memory/event-loop overload),
    // and let detail/player jump queued searches.
    // 总 invoke 上限 10 路：搜索基线 8 路（与 Swift Spider
    // 车道对齐，见 SEARCH_INVOKE_BASE_CAP），其余给详情/
    // 播放留位并靠 priority 插队。队列上限与排队超时不变兜底。
    this.maxConcurrentInvokes = options.catVodMaxConcurrentInvokes ?? 10;
    this.memoryUsage = options.memoryUsage || (() => process.memoryUsage());
    this.lastMemoryStageAt = 0;
    this.activeInvokes = 0;
    this.activeSearchInvokes = 0;
    this.invokeSeq = 0;
    this.invokeWaiters = [];
    this.persistentRuntime = options.catVodPersistentRuntime === true;
    // idleMs <= 0: resident session (engine /website config center must
    // stay reachable at 127.0.0.1:9988 while the app is foreground).
    this.sweeper = this.idleMs > 0
      ? setInterval(() => this.sweep(), Math.min(this.idleMs, 5_000))
      : null;
    this.sweeper?.unref();
  }

  #trackSession(session) {
    session.onClose = (closing) => {
      this.closingSessions.add(closing);
      closing.exited.then(() => this.closingSessions.delete(closing));
    };
    return session;
  }

  #setActiveDigest(digest, { explicit = false } = {}) {
    if (explicit) this.catalogDigest = digest;
    if (this.activeDigest === digest) return;
    this.activeDigest = digest;
    // Queued invokes for the previous interface are stale by
    // construction; reject them now instead of letting them occupy
    // slots ahead of the new interface's invokes.
    const waiters = this.invokeWaiters;
    this.invokeWaiters = [];
    for (const waiter of waiters) {
      if (waiter.digest === digest) {
        this.invokeWaiters.push(waiter);
      } else {
        waiter.reject(new GatewayError("CATVOD_STOPPED",
          "CatVod stopped", 502));
      }
    }
  }

  // Gate every worker spawn on all terminating workers having
  // really exited. If one refuses to die, fail the switch with a
  // retryable error instead of overlapping two 512MB-heap workers
  // and letting jetsam kill the whole app (no crash signal).
  async #awaitWorkersGone() {
    const closing = [...this.closingSessions];
    if (!closing.length) return;
    let timer;
    const timedOut = await Promise.race([
      Promise.all(closing.map(session => session.exited)).then(() => false),
      new Promise(resolve => { timer = setTimeout(() => resolve(true), 10_000); })
    ]);
    clearTimeout(timer);
    if (timedOut) {
      console.error("CatVod old worker did not exit within 10s; refusing to overlap workers");
      throw new GatewayError("CATVOD_STOPPED",
        "CatVod stopped: previous interface still shutting down, retry", 502);
    }
    // Brief settle so the old isolate's pages return to the
    // allocator before the new bundle evaluation peak.
    await new Promise(resolve => setTimeout(resolve, 250));
  }

  async #explicit(artifact, operation) {
    this.explicitInFlightDigest = artifact.digest;
    try {
      return await operation();
    } finally {
      if (this.explicitInFlightDigest === artifact.digest) {
        this.explicitInFlightDigest = null;
      }
    }
  }

  async catalog(artifact) {
    return this.#explicit(artifact, () => this.#catalogInner(artifact));
  }

  async #catalogInner(artifact) {
    recordStage("目录取会话");
    if (this.suspended) await this.resume();
    this.#setActiveDigest(artifact.digest, { explicit: true });
    try {
      const session = await this.#session(artifact);
      const result = await session.request({ type: "catalog" },
        { timeoutMs: this.catalogTimeoutMs });
      if (result?.listen) session.listenStatus = result.listen;
      return result;
    } catch (error) {
      // Connect errors to the bundle's own 9988 listener are
      // the same post-background dead-socket family as a
      // catalog timeout: generic-HTTP bundles answer /config
      // via a real fetch to 127.0.0.1:9988, and a suspended/
      // half-rebuilt listener surfaces as connect ETIMEDOUT
      // instead of CATVOD_TIMEOUT, so interface load failed
      // outright with no retry (2026-12-19 diagnostic).
      const connectDead = /connect (ETIMEDOUT|ECONNREFUSED) 127\.0\.0\.1:9988|aborted due to timeout/
        .test(String(error?.message || error || ""));
      if (error?.code !== "CATVOD_TIMEOUT" && !connectDead) {
        throw error;
      }
      // One automatic retry on the preserved warm session: the
      // first /config usually spent its budget waiting out dead
      // post-background sockets; by the retry the bundle has
      // finished initializing and answers from its own cache.
      // The retry inject queues behind the still-running first
      // one on the catalog queue, so it cannot stampede /config.
      console.error("CatVod catalog timed out, retrying once on warm session");
      if (connectDead) {
        // Listener itself is dead: repair it on the same
        // session objects before re-injecting /config.
        try { await this.repair(); } catch {}
      }
      const session = await this.#session(artifact);
      const result = await session.request({ type: "catalog" },
        { timeoutMs: this.catalogTimeoutMs });
      if (result?.listen) session.listenStatus = result.listen;
      return result;
    }
  }

  // Config-center entry point: make sure the engine /website listener
  // is really bound, recovering a degraded (listener-disabled) session
  // by restarting it with listening enabled. A failed recovery falls
  // back to a degraded session again so catalog/site calls stay alive,
  // and the concrete error is returned for display.
  async ensureListen(artifact) {
    return this.#explicit(artifact, () => this.#ensureListenInner(artifact));
  }

  async #ensureListenInner(artifact) {
    if (this.suspended) await this.resume();
    this.#setActiveDigest(artifact.digest, { explicit: true });
    let session = await this.#session(artifact);
    if (!session.degraded) {
      const result = await session.request({ type: "listenStatus", ensure: true });
      session.listenStatus = result?.listen || session.listenStatus;
      return { ...(session.listenStatus || { listening: false, error: "unknown" }),
        degraded: false };
    }
    const reason = session.degradedReason;
    // Await the real exit: this path used to spawn the recovery
    // worker immediately, overlapping the terminating one.
    await session.close();
    this.sessions.delete(artifact.digest);
    try {
      session = await this.#createAttempt(artifact, {
        persistent: this.persistentRuntime, disableListen: false
      });
      this.sessions.set(artifact.digest, session);
      return { ...(session.listenStatus || { listening: false, error: "unknown" }),
        degraded: false, recoveredFrom: reason };
    } catch (error) {
      console.error("CatVod listen recovery failed, restoring degraded session:",
        error?.message || error);
      session = await this.#createAttempt(artifact, {
        persistent: false, disableListen: true, ephemeralRoot: true
      });
      session.degraded = true;
      session.degradedReason = error?.message || String(error);
      this.sessions.set(artifact.digest, session);
      return { listening: false, host: "", port: 9988,
        error: session.degradedReason, degraded: true };
    }
  }

  status() {
    return {
      sessions: this.sessions.size,
      activeInvokes: this.activeInvokes,
      queuedInvokes: this.invokeWaiters.length,
      activeSearchInvokes: this.activeSearchInvokes,
      searchInvokeCap: this.#searchInvokeCap(),
      // Starting sessions count too: lifecycle suspend waits on
      // pending==0, and a cold catalog creation not yet in the
      // sessions map used to look idle, so background suspend
      // tore down its listener mid-start.
      pending: [...new Set([...this.sessions.values(),
        ...this.startingSessions])]
        .reduce((sum, s) => sum + s.pending.size, 0),
      suspended: this.suspended,
      memory: process.memoryUsage()
    };
  }

  async restart(artifact) {
    return this.#explicit(artifact, () => this.#restartInner(artifact));
  }

  async #restartInner(artifact) {
    this.#setActiveDigest(artifact.digest, { explicit: true });
    // Flush queued invokes: they belong to the dead/stale session
    // generation (often already abandoned by the client) and would
    // otherwise occupy the fresh worker ahead of new detail/search.
    const waiters = this.invokeWaiters;
    this.invokeWaiters = [];
    for (const waiter of waiters) waiter.reject(
      new GatewayError("CATVOD_STOPPED", "CatVod stopped", 502));
    const existing = this.sessions.get(artifact.digest);
    // Deleting before awaiting used to hide this session from
    // #create's closing wait, so restart overlapped workers.
    if (existing) { this.sessions.delete(artifact.digest); await existing.close(); }
    const session = await this.#session(artifact);
    return { restarted: true, degraded: session.degraded === true };
  }

  // Priority tiers: player/detail > home/category > search.
  // Search is capped at max-2 active so detail/player always
  // have reserved lanes even mid 93-site search; queued
  // searches are slimmed (evicted) before a live detail/player
  // is ever rejected for a full queue.
  #invokePriority(action) {
    if (action === "player" || action === "detail") return 3;
    if (action === "search") return 0;
    return 1;
  }

  #searchInvokeCap() {
    const baseCap = Math.min(SEARCH_INVOKE_BASE_CAP, Math.max(1, this.maxConcurrentInvokes - 2));
    let heapUsed = 0;
    try { heapUsed = this.memoryUsage().heapUsed || 0; } catch {}
    return searchInvokeCapForHeap(heapUsed, baseCap);
  }

  #canRunInvoke(action) {
    if (this.activeInvokes >= this.maxConcurrentInvokes) return false;
    if (action === "search"
        && this.activeSearchInvokes >= this.#searchInvokeCap()) {
      this.#noteMemoryPressure();
      return false;
    }
    return true;
  }

  // 限流定性进诊断阶段日志（10 秒节流）：下次搜索崩/慢时
  // 能区分堆压力限流与上游慢。堆 >500MB 顺手 gc 一次。
  #noteMemoryPressure() {
    const now = Date.now();
    if (now - this.lastMemoryStageAt < 10_000) return;
    let heapMB = 0;
    try { heapMB = Math.round((this.memoryUsage().heapUsed || 0) / 1048576); } catch {}
    if (heapMB <= 280) return;
    this.lastMemoryStageAt = now;
    recordStage(`搜索内存限流 heap${heapMB}MB 活跃搜索${this.activeSearchInvokes} 上限${this.#searchInvokeCap()}`);
    if (heapMB > 500) { try { globalThis.gc?.(); } catch {} }
  }

  #grantInvoke(action) {
    this.activeInvokes += 1;
    if (action === "search") {
      if (this.activeSearchInvokes === 0) {
        // 首波放行前清旧接口残留，堆高先 gc 再扇出。
        let heapMB = 0;
        try { heapMB = (this.memoryUsage().heapUsed || 0) / 1048576; } catch {}
        if (heapMB > 300) { try { globalThis.gc?.(); } catch {} }
        recordStage(`搜索开始 heap${Math.round(heapMB)}MB 上限${this.#searchInvokeCap()}`);
        this.#startSearchHeapWatchdog();
      }
      this.activeSearchInvokes += 1;
    }
  }

  // 搜索期堆看护：2 秒采样落阶段日志（同步落盘，崩后
  // 可读峰值定性），>500MB 主动 gc。搜索结束自停。
  #startSearchHeapWatchdog() {
    if (this.searchHeapTimer) return;
    this.searchHeapTimer = setInterval(() => {
      if (this.activeSearchInvokes === 0) {
        clearInterval(this.searchHeapTimer);
        this.searchHeapTimer = null;
        return;
      }
      let heapMB = 0;
      try { heapMB = Math.round((this.memoryUsage().heapUsed || 0) / 1048576); } catch {}
      recordStage(`搜索堆 heap${heapMB}MB 活跃搜索${this.activeSearchInvokes}`);
      if (heapMB > 500) { try { globalThis.gc?.(); } catch {} }
    }, 2000);
    this.searchHeapTimer.unref?.();
  }

  #pumpInvokeWaiters() {
    this.invokeWaiters.sort((a, b) =>
      b.priority - a.priority || a.seq - b.seq);
    for (let i = 0; i < this.invokeWaiters.length;) {
      const waiter = this.invokeWaiters[i];
      if (waiter.signal?.aborted) {
        this.invokeWaiters.splice(i, 1);
        waiter.reject(new GatewayError(
          "CLIENT_ABORTED", "Client disconnected", 499));
        continue;
      }
      if (!this.#canRunInvoke(waiter.action)) { i += 1; continue; }
      this.invokeWaiters.splice(i, 1);
      this.#grantInvoke(waiter.action);
      waiter.settle();
    }
  }

  async #acquireInvoke(action, signal, digest) {
    if (signal?.aborted) {
      throw new GatewayError("CLIENT_ABORTED", "Client disconnected", 499);
    }
    if (this.#canRunInvoke(action)
        && !this.invokeWaiters.some(w => w.priority
          > this.#invokePriority(action))) {
      this.#grantInvoke(action);
      return;
    }
    if (this.invokeWaiters.length >= 32) {
      // Queue slimming: evict oldest queued searches to make
      // room for detail/player; search itself fails fast.
      if (action === "search") {
        throw new GatewayError("CATVOD_BUSY", "CatVod queue is full", 503);
      }
      const searches = this.invokeWaiters
        .filter(w => w.action === "search")
        .sort((a, b) => a.seq - b.seq);
      for (const stale of searches.slice(0, 8)) {
        stale.reject(new GatewayError(
          "CATVOD_BUSY", "CatVod queue slimmed for detail/player", 503));
      }
      if (this.invokeWaiters.length >= 32) {
        throw new GatewayError("CATVOD_BUSY", "CatVod queue is full", 503);
      }
    }
    await new Promise((resolve, reject) => {
      const waiter = { action, priority: this.#invokePriority(action),
        seq: this.invokeSeq++, digest, signal,
        resolve, reject, timer: null, onAbort: null };
      const remove = () => {
        const index = this.invokeWaiters.indexOf(waiter);
        if (index >= 0) this.invokeWaiters.splice(index, 1);
        clearTimeout(waiter.timer);
        if (waiter.onAbort) signal?.removeEventListener("abort", waiter.onAbort);
      };
      waiter.settle = () => { remove(); resolve(); };
      waiter.reject = (error) => { remove(); reject(error); };
      waiter.timer = setTimeout(() => waiter.reject(
        new GatewayError("CATVOD_QUEUE_TIMEOUT", "CatVod queue wait timed out", 504)
      ), action === "search" ? Math.max(this.timeoutMs, 40_000) : this.timeoutMs);
      waiter.timer.unref?.();
      if (signal) {
        waiter.onAbort = () => waiter.reject(
          new GatewayError("CLIENT_ABORTED", "Client disconnected", 499));
        signal.addEventListener("abort", waiter.onAbort, { once: true });
      }
      this.invokeWaiters.push(waiter);
      this.#pumpInvokeWaiters();
    });
  }

  #releaseInvoke(action) {
    this.activeInvokes = Math.max(0, this.activeInvokes - 1);
    if (action === "search") {
      this.activeSearchInvokes = Math.max(0, this.activeSearchInvokes - 1);
    }
    this.#pumpInvokeWaiters();
  }

  async invoke(artifact, site, action, argumentsValue, options = {}) {
    if (this.suspended) await this.resume();
    if (site.key === "builtin_cloudpan" || site.key === "builtin_kkpans") {
      this.builtinDigest = artifact.digest;
    }
    if (this.maxSessions <= 1 && this.catalogDigest
        && artifact.digest === this.catalogDigest
        && this.activeDigest && this.activeDigest !== this.catalogDigest
        && this.activeDigest !== this.builtinDigest) {
      // Stale invoke from the catalog interface after the user
      // switched away to a JSON interface (invoke-led switch).
      // Recreating its session would close the new interface's
      // session and ping-pong bundle evaluations. Switching back
      // from the builtin cloudpan bundle is legit same-interface
      // traffic; stale sources are suppressed Swift-side.
      throw new GatewayError("CATVOD_STOPPED", "CatVod stopped", 502);
    }
    await this.#acquireInvoke(action, options.signal, artifact.digest);
    this.activeInvokeDigests.set(artifact.digest,
      (this.activeInvokeDigests.get(artifact.digest) || 0) + 1);
    try {
      return await this.#invokeInner(artifact, site, action, argumentsValue, options.signal);
    } finally {
      const remaining = (this.activeInvokeDigests.get(artifact.digest) || 1) - 1;
      if (remaining > 0) this.activeInvokeDigests.set(artifact.digest, remaining);
      else this.activeInvokeDigests.delete(artifact.digest);
      this.#releaseInvoke(action);
    }
  }

  async #invokeInner(artifact, site, action, argumentsValue, signal) {
    // The parent resolves site.jar; it may contain private bundle credentials.
    // Remote code needs only the provider route and its initialization value.
    const runnerSite = { key: site.key, api: site.api, ext: site.ext || "" };
    // Invoke-led switch: online JSON interfaces never call catalog,
    // so a site invoke with a different spider jar IS the interface
    // switch. #session closes the previous resident session.
    if (this.maxSessions <= 1 && this.activeDigest
        && artifact.digest !== this.activeDigest) {
      if (this.explicitInFlightDigest
          && artifact.digest !== this.explicitInFlightDigest) {
        throw new GatewayError("CATVOD_STOPPED", "CatVod stopped", 502);
      }
      // Multi-jar configs (builtin cloudpan + interface spider)
      // invoke both jars concurrently; switching mid-flight would
      // close the session under the other jar's active invokes.
      // Drain other-digest invokes first (bounded: a hung old
      // invoke times out at 40s, then the switch proceeds and
      // close() rejects its pending request).
      const deadline = Date.now() + 50_000;
      while ([...this.activeInvokeDigests.keys()]
          .some(digest => digest !== artifact.digest)
          && Date.now() < deadline) {
        await new Promise(resolve => setTimeout(resolve, 50));
        if (this.explicitInFlightDigest
            && artifact.digest !== this.explicitInFlightDigest) {
          throw new GatewayError("CATVOD_STOPPED", "CatVod stopped", 502);
        }
        if (this.activeDigest === artifact.digest) break;
      }
    }
    this.#setActiveDigest(artifact.digest);
    const session = await this.#session(artifact);
    let cache = this.responseCaches.get(session);
    if (!cache) {
      cache = new CatVodResponseCache(this.responseCacheOptions);
      this.responseCaches.set(session, cache);
    }
    session.lastUsedAt = Date.now();
    return cache.load(responseCacheKey(runnerSite, action, argumentsValue), action, async () => {
      // 搜索执行预算下限 40 秒：通用 worker 超时 20 秒会先于 Swift
      // 单站预算掐断慢上游（TG搜/网盘聚合单请求常十几到几十秒）。
      const result = await session.request(
        { type: "invoke", site: runnerSite, action, arguments: argumentsValue },
        action === "search"
          ? { timeoutMs: Math.max(this.timeoutMs, 40_000), signal }
          : { signal });
      if (!result || typeof result !== "object" || Array.isArray(result)) {
        throw new GatewayError("INVALID_CATVOD_RESPONSE", "CatVod result must be a JSON object", 502);
      }
      return result;
    }, argumentsValue.verifyResource === true);
  }

  async #session(artifact) {
    if (this.closed) {
      throw new GatewayError("CATVOD_STOPPED", "CatVod manager is stopped", 503);
    }
    const existing = this.sessions.get(artifact.digest);
    if (existing && !existing.closed) {
      // 接口隔离：同 bundle 被两个接口引用时会话内存里的
      // db/cookie 属于旧接口，必须关掉按新接口 runtime
      // 重建，不能复用。configId 缺失（旧客户端）不触发。
      if (existing.configId === (artifact.configId || "")) {
        return existing;
      }
      this.sessions.delete(artifact.digest);
      await existing.close();
    }
    const creatingKey = `${artifact.digest}|${artifact.configId || ""}`;
    const inflight = this.creating.get(creatingKey);
    if (inflight) return inflight;
    const generation = ++this.creationGeneration;
    // Abort a still-starting previous interface right away so the
    // serialized chain below does not wait out its catalog timeout;
    // its generation is superseded, so it will not retry degraded
    // and resurrect the interface the user just switched away from.
    for (const session of this.startingSessions) session.close();
    const creation = this.creationTail
      .catch(() => {})
      .then(() => this.#create(artifact, generation))
      .finally(() => this.creating.delete(creatingKey));
    this.creationTail = creation.catch(() => {});
    this.creating.set(creatingKey, creation);
    return creation;
  }

  async #create(artifact, generation) {
    // 切换接口：先关全部旧 session（含还在启动、
    // 没进 sessions 表的）并等 worker 真退出再起
    // 新，防双 worker 内存峰值被杀（用户
    // 2026-12-16 切 douer/smdl 崩）。固定 sleep
    // 猜不准 terminate 时长，改等 exit 信号，
    // 3 秒兜底防个别 worker 退不干净卡死切换。
    for (const [key, session] of this.sessions) {
      if (key !== artifact.digest) {
        session.close();
        this.sessions.delete(key);
      }
    }
    for (const session of this.startingSessions) session.close();
    // The spawn gate in #createAttemptInner waits for every
    // closing worker's real exit. The old 3s race started the
    // new interface anyway on timeout — exactly the overlap
    // that still crashed switching on device.
    if (this.sessions.size >= this.maxSessions) this.#evictOldest();
    try {
      return await this.#createAttempt(artifact, {
        persistent: this.persistentRuntime, disableListen: false
      });
    } catch (error) {
      if (this.closed) throw error;
      if (error?.code === "CATVOD_TIMEOUT") {
        // Degraded retry re-evaluates the whole bundle and its
        // catalog times out again; the warm session is preserved
        // in the sessions map for catalog()'s retry instead.
        throw error;
      }
      if (generation !== undefined && generation !== this.creationGeneration) {
        // Superseded by a newer interface switch while starting:
        // do not retry degraded and bring the old interface back.
        throw new GatewayError("CATVOD_STOPPED", "CatVod stopped", 502);
      }
      // Never ship a dead catalog because of the config-center listener
      // or the persistent runtime directory: retry once with an
      // ephemeral runtime and no HTTP listener (injection only).
      console.error("CatVod session start failed, retrying degraded:",
        error?.message || error);
      const session = await this.#createAttempt(artifact, {
        persistent: false, disableListen: true, ephemeralRoot: true
      });
      session.degraded = true;
      session.degradedReason = error?.message || String(error);
      return session;
    }
  }

  #createAttempt(artifact, options) {
    const attempt = this.attemptTail
      .catch(() => {})
      .then(() => this.#createAttemptInner(artifact, options));
    this.attemptTail = attempt.catch(() => {});
    return attempt;
  }

  async #createAttemptInner(artifact, { persistent, disableListen, ephemeralRoot = false }) {
    await this.#awaitWorkersGone();
    const runtimeRoot = ephemeralRoot
      ? path.join(path.dirname(artifact.path), "runtime")
      : this.runtimeRoot;
    await mkdir(runtimeRoot, { recursive: true, mode: 0o700 });
    // Provider databases are disposable session state by default. On
    // mobile the runtime dir is persistent per bundle: the engine's
    // /website config center stores netdisk credentials in its local
    // config file there, which must survive session restarts.
    // 接口隔离：持久 runtime 按接口分子目录，同 bundle
    // 两接口各一份 db.json，配置中心 cookie 不共享。
    const runtimeDir = persistent
      ? (artifact.configId
          ? path.join(runtimeRoot, artifact.digest, artifact.configId)
          : path.join(runtimeRoot, artifact.digest))
      : await mkdtemp(path.join(runtimeRoot, `${artifact.digest}-`));
    if (persistent) {
      await mkdir(runtimeDir, { recursive: true, mode: 0o700 });
      // Interface update = new digest = new dir: carry the netdisk
      // logins (db.json) over instead of starting with an empty
      // config center.
      await migrateEngineConfig(runtimeRoot, runtimeDir,
        { configId: artifact.configId || "" }).catch(error =>
        console.error("CatVod config migration failed:", error?.message || error));
    }
    if (this.closed) {
      // Never delete a persistent runtime dir: it holds db.json.
      if (!persistent) await rm(runtimeDir, { recursive: true, force: true });
      throw new GatewayError("CATVOD_STOPPED", "CatVod manager is stopped", 503);
    }
    // Node 26 also gates network access. CatVod providers inherently need
    // outbound HTTP, while older supported Node releases do not expose this flag.
    if (this.createEngine) {
      recordStage("目录建引擎求值bundle");
      const engine = await this.createEngine({
        bundlePath: artifact.path, configPath: artifact.configPath,
        runtimeDir,
        maxLineBytes: this.maxLineBytes, disableListen });
      const session = this.#trackSession(new InProcessCatVodSession(engine,
        { timeoutMs: this.timeoutMs, maxLineBytes: this.maxLineBytes }));
      session.artifact = artifact;
      session.configId = artifact.configId || "";
      this.startingSessions.add(session);
      // Register before catalog: a catalog timeout must leave
      // the warm session resident for the retry, not destroy it.
      this.sessions.set(artifact.digest, session);
      try {
        const catalog = await session.request({ type: "catalog" },
          { timeoutMs: this.catalogTimeoutMs });
        if (catalog?.listen) session.listenStatus = catalog.listen;
        if (this.closed) {
          throw new GatewayError("CATVOD_STOPPED",
            "CatVod manager is stopped", 503);
        }
        return session;
      } catch (error) {
        if (error?.code === "CATVOD_TIMEOUT" && !this.closed) {
          if (disableListen) {
            session.degraded = true;
            session.degradedReason = error.message;
          }
          throw error;
        }
        if (this.sessions.get(artifact.digest) === session) {
          this.sessions.delete(artifact.digest);
        }
        await session.close();
        throw error;
      } finally {
        this.startingSessions.delete(session);
      }
    }
    const child = this.createProcess
      ? this.createProcess({ bundlePath: artifact.path,
          configPath: artifact.configPath, runtimeDir, runnerPath,
          maxLineBytes: this.maxLineBytes, disableListen })
      : spawn(process.execPath, [
      ...catVodNodeArguments(),
      runnerPath,
      artifact.path,
      ...(artifact.configPath ? [artifact.configPath] : [])
    ], {
      cwd: runtimeDir,
      stdio: ["pipe", "ignore", "ignore", "pipe"],
      // qist bundle uses NODE_ENV to enable Fastify's stdout logger. Keep it off
      // because stdout is reserved for the JSON-lines control protocol.
      env: {
        PATH: process.env.PATH || "",
        LANG: "C.UTF-8",
        NODE_ENV: "development",
        NODE_PATH: runtimeDir,
        ...(disableListen ? { CATVOD_DISABLE_LISTEN: "1" } : {}),
        ...safeProxyEnvironment()
      }
    });
    // Wait for the process and its streams to close before removing its
    // files. Persistent runtime dirs keep the engine config database.
    if (!persistent) {
      child.once("close", () => {
        void rm(runtimeDir, { recursive: true, force: true }).catch(() => {});
      });
    }
    const session = this.#trackSession(new CatVodSession(child,
      { timeoutMs: this.timeoutMs, maxLineBytes: this.maxLineBytes }));
    session.artifact = artifact;
    session.configId = artifact.configId || "";
    this.startingSessions.add(session);
    this.sessions.set(artifact.digest, session);
    try {
      const catalog = await session.request({ type: "catalog" },
        { timeoutMs: this.catalogTimeoutMs });
      if (catalog?.listen) session.listenStatus = catalog.listen;
      if (this.closed) {
        throw new GatewayError("CATVOD_STOPPED", "CatVod manager is stopped", 503);
      }
      return session;
    } catch (error) {
      if (error?.code === "CATVOD_TIMEOUT" && !this.closed) {
        if (disableListen) {
          session.degraded = true;
          session.degradedReason = error.message;
        }
        throw error;
      }
      if (this.sessions.get(artifact.digest) === session) {
        this.sessions.delete(artifact.digest);
      }
      session.close();
      throw error;
    } finally {
      this.startingSessions.delete(session);
    }
  }

  #evictOldest() {
    const oldest = [...this.sessions.entries()].sort((a, b) => a[1].lastUsedAt - b[1].lastUsedAt)[0];
    if (!oldest) return;
    oldest[1].close();
    this.sessions.delete(oldest[0]);
  }

  sweep(now = Date.now()) {
    for (const [key, session] of this.sessions) {
      if (isCatVodSessionIdle(session, now, this.idleMs)) {
        session.close();
        this.sessions.delete(key);
      }
    }
  }

  // Background light-suspend (Arcane-style): close only bundle
  // HTTP listeners; sessions, module objects and provider state
  // stay resident. Native only calls this when idle — no
  // keepalive task (preload/verification) and not playing — so
  // an in-flight proxy stream is never torn down here.
  #enqueueLifecycle(operation) {
    const run = this.lifecycleTail.catch(() => {}).then(operation);
    this.lifecycleTail = run.catch(() => {});
    return run;
  }

  async suspend() {
    if (this.closed) return;
    // Flag synchronously so a catalog arriving mid-suspend
    // queues its resume behind this suspend instead of racing
    // the listener close (repeated background switches).
    this.suspended = true;
    return this.#enqueueLifecycle(async () => {
      for (const session of this.sessions.values()) {
        if (session.closed) continue;
        try { await session.lifecycle("suspendListen"); } catch {}
      }
    });
  }

  // Foreground resume / listener repair (ReelFlow-style): rebuild
  // only the listening sockets on the same session/engine objects.
  // Bundle re-evaluation (session restart) is the fallback solely
  // when same-object resume cannot bind again.
  async resume() {
    return this.#enqueueLifecycle(() => this.#restore("resumeListen"));
  }
  async repair() {
    return this.#enqueueLifecycle(() => this.#restore("repairListen"));
  }

  async #restore(type) {
    this.suspended = false;
    for (const session of [...this.sessions.values()]) {
      if (session.closed) continue;
      let status = null;
      try { status = await session.lifecycle(type); } catch {}
      if (status?.listening || session.degraded || !session.artifact) {
        continue;
      }
      console.error("CatVod same-object listener restore failed, restarting session:",
        status?.error || "unknown");
      try { await this.restart(session.artifact); } catch {}
    }
  }

  // Full session reset for overnight-suspension recovery: the
  // worker/session sockets die with the suspended process while
  // the manager object survives; close() is terminal, reset()
  // drops every session/queue and lets the next invoke rebuild.
  reset() {
    const waiters = this.invokeWaiters;
    this.invokeWaiters = [];
    for (const waiter of waiters) waiter.reject(
      new GatewayError("CATVOD_STOPPED", "CatVod stopped", 502));
    for (const session of this.startingSessions) session.close();
    this.startingSessions.clear();
    for (const session of this.sessions.values()) session.close();
    this.sessions.clear();
    this.creating.clear();
    this.activeDigest = null;
    this.catalogDigest = null;
    this.builtinDigest = null;
    this.explicitInFlightDigest = null;
    this.activeInvokeDigests.clear();
    this.activeInvokes = 0;
    // 搜索计数同清：reset 时在途搜索的 finally 靠 max(0)
    // 兜底，不清则陈旧计数（8 路下至多 8）会假限流新搜索。
    this.activeSearchInvokes = 0;
    this.suspended = false;
    this.closed = false;
  }

  close() {
    if (this.closed) return;
    this.closed = true;
    if (this.sweeper) clearInterval(this.sweeper);
    for (const session of this.startingSessions) session.close();
    this.startingSessions.clear();
    for (const session of this.sessions.values()) session.close();
    this.sessions.clear();
  }
}
