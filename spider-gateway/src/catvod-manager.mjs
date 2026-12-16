import { randomUUID } from "node:crypto";
import { spawn } from "node:child_process";
import { copyFile, mkdir, mkdtemp, readdir, readFile, rename, rm, stat, writeFile } from "node:fs/promises";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { attachBoundedLineReader } from "./bounded-lines.mjs";
import { GatewayError } from "./errors.mjs";
import { CatVodResponseCache, responseCacheKey } from "./catvod-response-cache.mjs";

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

export async function migrateEngineConfig(runtimeRoot, runtimeDir) {
  const target = path.join(runtimeDir, "db.json");
  const backupDir = path.join(runtimeRoot, CONFIG_BACKUP_DIR);
  const current = await validConfigDB(target);
  const candidates = [];
  const entries = await readdir(runtimeRoot, { withFileTypes: true }).catch(() => []);
  for (const entry of entries) {
    if (!entry.isDirectory()) continue;
    const dir = path.join(runtimeRoot, entry.name);
    if (dir === runtimeDir) continue;
    const candidate = await validConfigDB(path.join(dir, "db.json"));
    if (candidate) candidates.push(candidate);
  }
  // 候选按内容分优先、时间次之：空壳新 db 不能赢
  // 过有凭据的旧 db。
  candidates.sort((a, b) => b.score - a.score || b.mtimeMs - a.mtimeMs);
  const source = candidates[0];
  if (!source) return { migrated: false, backedUp: false };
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
    for (const candidate of candidates) {
      fillMissing(merged,
        JSON.parse(await readFile(candidate.file, "utf8")));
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

export function catVodPermissionArguments(flags = process.allowedNodeEnvironmentFlags) {
  const argumentsValue = ["--permission"];
  if (flags.has("--allow-net")) argumentsValue.push("--allow-net");
  return argumentsValue;
}

export function catVodFilePermissionArguments(artifactPath, runtimeDir) {
  return [
    // qist's database adapter opens "./db.json". Node 22 checks that relative
    // resource separately even when the resolved runtime directory is allowed.
    // The child cwd is runtimeDir, so "." remains scoped to this one session.
    "--allow-fs-read=.",
    "--allow-fs-write=.",
    `--allow-fs-read=${path.dirname(runnerPath)}`,
    `--allow-fs-read=${artifactPath}`,
    `--allow-fs-read=${runtimeDir}`,
    `--allow-fs-write=${runtimeDir}`
  ];
}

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
      this.resolveExited();
      this.#fail(new GatewayError("CATVOD_START_FAILED", "Unable to start CatVod", 503, { cause: error }));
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

  request(payload) {
    if (this.closed) return Promise.reject(new GatewayError("CATVOD_EXITED", "CatVod is unavailable", 502));
    this.lastUsedAt = Date.now();
    const id = randomUUID();
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        this.lastUsedAt = Date.now();
        this.pending.delete(id);
        this.consecutiveTimeouts += 1;
        reject(new GatewayError("CATVOD_TIMEOUT", "CatVod execution timed out", 504));
        // One slow provider must not kill the shared session and fail
        // every other in-flight search/detail (93-site search died at
        // ~40/93 this way). Only restart when this was the sole pending
        // request (worker truly hung) or timeouts keep repeating.
        if (this.pending.size === 0 || this.consecutiveTimeouts >= 3) this.close();
      }, this.options.timeoutMs);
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

  close() {
    if (this.closed) return this.exited;
    this.closed = true;
    this.#fail(new GatewayError("CATVOD_STOPPED", "CatVod stopped", 502));
    this.lines.close();
    const child = this.process;
    child.stdin.end();
    child.kill("SIGTERM");
    const forceKill = setTimeout(() => {
      if (child.exitCode == null && child.signalCode == null) child.kill("SIGKILL");
    }, 1_000);
    forceKill.unref();
    return this.exited;
  }
}

export class CatVodManager {
  constructor(options) {
    this.runtimeRoot = options.nodeBundleRuntimeDir;
    this.timeoutMs = options.workerTimeoutMs;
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
    this.closed = false;
    this.responseCaches = new WeakMap();
    this.responseCacheOptions = options.responseCacheOptions;
    this.createProcess = options.createProcess;
    // Single resident worker serves every site: cap in-flight invokes
    // so a 93-site search cannot flood it (memory/event-loop overload),
    // and let detail/player jump queued searches.
    this.maxConcurrentInvokes = options.catVodMaxConcurrentInvokes ?? 3;
    this.activeInvokes = 0;
    this.invokeWaiters = [];
    this.persistentRuntime = options.catVodPersistentRuntime === true;
    // idleMs <= 0: resident session (engine /website config center must
    // stay reachable at 127.0.0.1:9988 while the app is foreground).
    this.sweeper = this.idleMs > 0
      ? setInterval(() => this.sweep(), Math.min(this.idleMs, 5_000))
      : null;
    this.sweeper?.unref();
  }

  async catalog(artifact) {
    const session = await this.#session(artifact);
    const result = await session.request({ type: "catalog" });
    if (result?.listen) session.listenStatus = result.listen;
    return result;
  }

  // Config-center entry point: make sure the engine /website listener
  // is really bound, recovering a degraded (listener-disabled) session
  // by restarting it with listening enabled. A failed recovery falls
  // back to a degraded session again so catalog/site calls stay alive,
  // and the concrete error is returned for display.
  async ensureListen(artifact) {
    let session = await this.#session(artifact);
    if (!session.degraded) {
      const result = await session.request({ type: "listenStatus", ensure: true });
      session.listenStatus = result?.listen || session.listenStatus;
      return { ...(session.listenStatus || { listening: false, error: "unknown" }),
        degraded: false };
    }
    const reason = session.degradedReason;
    session.close();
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
      pending: [...this.sessions.values()].reduce((sum, s) => sum + s.pending.size, 0),
      memory: process.memoryUsage()
    };
  }

  async restart(artifact) {
    // Flush queued invokes: they belong to the dead/stale session
    // generation (often already abandoned by the client) and would
    // otherwise occupy the fresh worker ahead of new detail/search.
    const waiters = this.invokeWaiters;
    this.invokeWaiters = [];
    for (const waiter of waiters) waiter.reject(
      new GatewayError("CATVOD_STOPPED", "CatVod stopped", 502));
    const existing = this.sessions.get(artifact.digest);
    if (existing) { existing.close(); this.sessions.delete(artifact.digest); }
    const session = await this.#session(artifact);
    return { restarted: true, degraded: session.degraded === true };
  }

  async #acquireInvoke(action, signal) {
    if (signal?.aborted) {
      throw new GatewayError("CLIENT_ABORTED", "Client disconnected", 499);
    }
    if (this.activeInvokes < this.maxConcurrentInvokes) {
      this.activeInvokes += 1;
      return;
    }
    // Bounded queue: unbounded waiters were the slow-death mode —
    // Swift-side search/detail timeouts abandon the HTTP request,
    // but the queued invoke stayed and later ran stale work on the
    // single worker, so after a while every new search/detail
    // queued behind dozens of dead invokes and timed out (heal
    // never fired: the error was timedOut, not cannotConnect).
    if (this.invokeWaiters.length >= 32) {
      throw new GatewayError("CATVOD_BUSY", "CatVod queue is full", 503);
    }
    const priority = action === "search" ? 0 : 1;
    // Slot is handed over by #releaseInvoke (active count unchanged).
    await new Promise((resolve, reject) => {
      const waiter = { priority, resolve, reject, timer: null, onAbort: null };
      const remove = () => {
        const index = this.invokeWaiters.indexOf(waiter);
        if (index >= 0) this.invokeWaiters.splice(index, 1);
        clearTimeout(waiter.timer);
        if (waiter.onAbort) signal?.removeEventListener("abort", waiter.onAbort);
      };
      waiter.settle = () => { remove(); resolve(); };
      waiter.reject = (error) => { remove(); reject(error); };
      // Queue wait cap: a waiter older than one worker timeout is
      // stale by construction; fail it instead of running it late.
      waiter.timer = setTimeout(() => waiter.reject(
        new GatewayError("CATVOD_QUEUE_TIMEOUT", "CatVod queue wait timed out", 504)
      ), this.timeoutMs);
      waiter.timer.unref?.();
      if (signal) {
        waiter.onAbort = () => waiter.reject(
          new GatewayError("CLIENT_ABORTED", "Client disconnected", 499));
        signal.addEventListener("abort", waiter.onAbort, { once: true });
      }
      this.invokeWaiters.push(waiter);
      this.invokeWaiters.sort((a, b) => b.priority - a.priority);
    });
  }

  #releaseInvoke() {
    const next = this.invokeWaiters.shift();
    if (next) { next.settle(); return; }
    this.activeInvokes = Math.max(0, this.activeInvokes - 1);
  }

  async invoke(artifact, site, action, argumentsValue, options = {}) {
    await this.#acquireInvoke(action, options.signal);
    try {
      return await this.#invokeInner(artifact, site, action, argumentsValue);
    } finally {
      this.#releaseInvoke();
    }
  }

  async #invokeInner(artifact, site, action, argumentsValue) {
    // The parent resolves site.jar; it may contain private bundle credentials.
    // Remote code needs only the provider route and its initialization value.
    const runnerSite = { key: site.key, api: site.api, ext: site.ext || "" };
    const session = await this.#session(artifact);
    let cache = this.responseCaches.get(session);
    if (!cache) {
      cache = new CatVodResponseCache(this.responseCacheOptions);
      this.responseCaches.set(session, cache);
    }
    session.lastUsedAt = Date.now();
    return cache.load(responseCacheKey(runnerSite, action, argumentsValue), action, async () => {
      const result = await session.request({ type: "invoke", site: runnerSite, action, arguments: argumentsValue });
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
    if (existing && !existing.closed) return existing;
    const inflight = this.creating.get(artifact.digest);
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
      .finally(() => this.creating.delete(artifact.digest));
    this.creationTail = creation.catch(() => {});
    this.creating.set(artifact.digest, creation);
    return creation;
  }

  async #create(artifact, generation) {
    // 切换接口：先关全部旧 session（含还在启动、
    // 没进 sessions 表的）并等 worker 真退出再起
    // 新，防双 worker 内存峰值被杀（用户
    // 2026-12-16 切 douer/smdl 崩）。固定 sleep
    // 猜不准 terminate 时长，改等 exit 信号，
    // 3 秒兜底防个别 worker 退不干净卡死切换。
    const closing = [];
    for (const [key, session] of this.sessions) {
      if (key !== artifact.digest) {
        closing.push(session.close());
        this.sessions.delete(key);
      }
    }
    for (const session of this.startingSessions) closing.push(session.close());
    if (closing.length) {
      let timer;
      const timedOut = await Promise.race([
        Promise.all(closing).then(() => false),
        new Promise(resolve => { timer = setTimeout(() => resolve(true), 3_000); })
      ]);
      clearTimeout(timer);
      if (timedOut) console.error("CatVod old worker did not exit within 3s; starting new interface anyway");
    }
    if (this.sessions.size >= this.maxSessions) this.#evictOldest();
    try {
      return await this.#createAttempt(artifact, {
        persistent: this.persistentRuntime, disableListen: false
      });
    } catch (error) {
      if (this.closed) throw error;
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

  async #createAttempt(artifact, { persistent, disableListen, ephemeralRoot = false }) {
    const runtimeRoot = ephemeralRoot
      ? path.join(path.dirname(artifact.path), "runtime")
      : this.runtimeRoot;
    await mkdir(runtimeRoot, { recursive: true, mode: 0o700 });
    // Provider databases are disposable session state by default. On
    // mobile the runtime dir is persistent per bundle: the engine's
    // /website config center stores netdisk credentials in its local
    // config file there, which must survive session restarts.
    const runtimeDir = persistent
      ? path.join(runtimeRoot, artifact.digest)
      : await mkdtemp(path.join(runtimeRoot, `${artifact.digest}-`));
    if (persistent) {
      await mkdir(runtimeDir, { recursive: true, mode: 0o700 });
      // Interface update = new digest = new dir: carry the netdisk
      // logins (db.json) over instead of starting with an empty
      // config center.
      await migrateEngineConfig(runtimeRoot, runtimeDir).catch(error =>
        console.error("CatVod config migration failed:", error?.message || error));
    }
    if (this.closed) {
      // Never delete a persistent runtime dir: it holds db.json.
      if (!persistent) await rm(runtimeDir, { recursive: true, force: true });
      throw new GatewayError("CATVOD_STOPPED", "CatVod manager is stopped", 503);
    }
    // Node 26 also gates network access. CatVod providers inherently need
    // outbound HTTP, while older supported Node releases do not expose this flag.
    const child = this.createProcess
      ? this.createProcess({ bundlePath: artifact.path, runtimeDir, runnerPath,
          maxLineBytes: this.maxLineBytes, disableListen })
      : spawn(process.execPath, [
      "--max-old-space-size=256",
      ...catVodPermissionArguments(),
      // The runner imports built-in source modules from the same bundled directory.
      ...catVodFilePermissionArguments(artifact.path, runtimeDir),
      runnerPath,
      artifact.path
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
    const session = new CatVodSession(child, { timeoutMs: this.timeoutMs, maxLineBytes: this.maxLineBytes });
    this.startingSessions.add(session);
    try {
      const catalog = await session.request({ type: "catalog" });
      if (catalog?.listen) session.listenStatus = catalog.listen;
      if (this.closed) {
        throw new GatewayError("CATVOD_STOPPED", "CatVod manager is stopped", 503);
      }
      this.sessions.set(artifact.digest, session);
      return session;
    } catch (error) {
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
    this.activeInvokes = 0;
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
