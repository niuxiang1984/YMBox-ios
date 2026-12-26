import path from 'node:path';
import { loadConfig } from './config.mjs';
import { createGateway } from './server.mjs';
import { CatVodManager } from './catvod-manager.mjs';
import { NodeBundleCache } from './node-bundle-cache.mjs';
import { createCatVodEngine } from './catvod-runner.mjs';
import { recordStage, setStartupStageFile } from './startup-stage.mjs';

// This binding is available only on the native engine thread. Credentials never
// enter argv, environment variables, bootstrap files or provider workers.
export async function startMobileGateway(bridge, dependencies = {}) {
  const initial = JSON.parse(bridge.configuration());
  setStartupStageFile(path.join(initial.cacheRoot, 'startup-stage.log'));
  recordStage('网关启动');
  const config = loadConfig(initial);
  Object.assign(config, {
    host: '127.0.0.1', port: 0, workerCommand: '',
    cacheDir: path.join(initial.cacheRoot, 'jars'),
    nodeBundleCacheDir: path.join(initial.cacheRoot, 'bundles'),
    nodeBundleRuntimeDir: path.join(initial.configRoot || initial.cacheRoot, 'runtime'),
    localBundleDir: path.join(initial.configRoot || initial.cacheRoot, 'LocalBundles'),
    nodeBundleAllowHTTP: initial.nodeBundleAllowedURLs.some(url => url.startsWith('http://')),
    // Resident session: the engine's own /website config center listens
    // on 9988 and must stay reachable (browser/WebView) while the app is
    // foreground; its config database persists under configRoot.
    catVodMaxSessions: 1, catVodIdleMs: 0, catVodPersistentRuntime: true,
    // 蜘蛛真身 cwd 根（绕 scopedFS 的状态文件落点）：仅真机
    // 入口显式传，桌面/测试不扫 process.cwd() 防误读本地配置。
    spiderCwdRoot: process.cwd()
  });
  const nodeBundleCache = new NodeBundleCache(config);
  // Same-isolate CatVod (Arcane-style model, our own implementation):
  // bundle evaluated in this gateway process, no per-interface worker.
  // Bundle errors must never kill the gateway: global handlers log and
  // swallow; per-request errors still surface through invoke results.
  if (!globalThis.__catvodGlobalHandlers) {
    globalThis.__catvodGlobalHandlers = true;
    process.on('uncaughtException', error =>
      console.error('CatVod uncaughtException swallowed:',
        error?.message || error));
    process.on('unhandledRejection', error =>
      console.error('CatVod unhandledRejection swallowed:',
        error?.message || error));
  }
  const catVod = new CatVodManager({ ...config,
    createEngine: ({ bundlePath, configPath, runtimeDir, disableListen }) =>
      createCatVodEngine(bundlePath, { configPath, runtimeDir, disableListen }) });
  const gateway = createGateway(config, {
    nodeBundleCache, catVod, ...dependencies,
    beforeRequest() {
      const current = JSON.parse(bridge.configuration());
      nodeBundleCache.setAllowedURLs(current.nodeBundleAllowedURLs);
      nodeBundleCache.allowHTTP = current.nodeBundleAllowedURLs.some(url => url.startsWith('http://'));
      config.cloudConfig = current.cloudConfig || {};
      config.token = current.token;
    }
  });
  let address = await gateway.listen();
  recordStage('网关监听就绪');
  bridge.ready(`http://127.0.0.1:${address.port}`);
  // Lifecycle commands from native (background suspend /
  // foreground resume / listener repair) arrive through the
  // bridge because the HTTP channel itself may be the thing
  // that is down. Poll cheaply; commands serialize so a fast
  // background->foreground flip cannot interleave suspend and
  // resume halfway. Timers freeze while iOS suspends the
  // process, so an overdue poll fires right after resume.
  let lifecycleTail = Promise.resolve();
  let desiredLifecycle = "resume";
  const enqueueLifecycle = (command) => {
    desiredLifecycle = command;
    lifecycleTail = lifecycleTail.catch(() => {}).then(async () => {
      if (command === "suspend") {
        // Let in-flight invokes (search/detail the user just
        // backgrounded) finish delivering before closing the
        // gateway socket; a foreground flip meanwhile cancels
        // the suspend instead of tearing down then rebuilding.
        const deadline = Date.now() + 8_000;
        while (desiredLifecycle === "suspend"
            && Date.now() < deadline) {
          const status = gateway.status().catVod;
          if (!status || ((status.activeInvokes || 0) === 0
              && (status.pending || 0) === 0)) break;
          await new Promise(resolve => setTimeout(resolve, 250));
        }
        if (desiredLifecycle !== "suspend") return;
        const status = gateway.status().catVod;
        if (status && ((status.activeInvokes || 0) > 0
            || (status.pending || 0) > 0)) {
          // Still busy after the grace window (e.g. a cold
          // catalog load): tearing the listeners down now kills
          // that request and the next foreground shows the
          // interface-load timeout. iOS freezes the process
          // anyway; skip this suspend, the next background
          // retries it.
          console.error("CatVod suspend skipped: requests still in flight");
          return;
        }
        recordStage("网关停服开始");
        await gateway.suspend();
        // Reclaim same-isolate residue before iOS freezes the
        // process: a bloated heap is the standing SIGABRT/
        // jetsam suspect on wake (2026-12-19 paused screen-off
        // wake crash), and suspend is the last cheap moment.
        try { globalThis.gc?.(); } catch {}
        recordStage("网关停服完成");
      } else if (command === "resume") {
        recordStage("网关恢复开始");
        address = await gateway.resume();
        bridge.ready(`http://127.0.0.1:${address.port}`);
        recordStage("网关恢复完成");
      } else if (command === "repair") {
        recordStage("网关修复开始");
        address = await gateway.relisten();
        bridge.ready(`http://127.0.0.1:${address.port}`);
        recordStage("网关修复完成");
      }
    }).catch(error =>
      console.error("CatVod lifecycle", command, "failed:",
        error?.message || error));
    return lifecycleTail;
  };
  const lifecyclePoll = setInterval(() => {
    let command = "";
    try { command = bridge.lifecyclePending?.() || ""; } catch {}
    if (!command) {
      // Legacy native signal: repair listeners only, no reset.
      try {
        if (bridge.restartPending?.() === true) command = "repair";
      } catch {}
    }
    if (command) void enqueueLifecycle(command);
  }, 500);
  lifecyclePoll.unref?.();
  // Suspension watchdog: after overnight backgrounding the
  // listening socket may be dead but this event loop resumes,
  // so a timer can still self-heal by rebuilding only the
  // listeners (sessions/state resident). Skipped while
  // intentionally suspended for idle background — health
  // failing then is the design, not a fault.
  let relistening = false;
  let lastRelistenAt = 0;
  let healthFailures = 0;
  const watchdog = setInterval(async () => {
    if (relistening || gateway.suspended) return;
    let needed = false;
    try {
      const response = await fetch(`http://127.0.0.1:${address.port}/health`,
        { signal: AbortSignal.timeout(1_500) });
      needed = !response.ok;
      healthFailures = needed ? healthFailures + 1 : 0;
      needed = healthFailures >= 2;
    } catch {
      healthFailures += 1;
      needed = healthFailures >= 2;
    }
    if (!needed || Date.now() - lastRelistenAt < 10_000) return;
    relistening = true;
    lastRelistenAt = Date.now();
    healthFailures = 0;
    try {
      await enqueueLifecycle("repair");
    } finally {
      relistening = false;
    }
  }, 15_000);
  watchdog.unref?.();
  return gateway;
}

if (process.argv[1]?.endsWith('/mobile-entry.mjs')) {
  const bridge = process._linkedBinding('tvbox_mobile');
  startMobileGateway(bridge).catch(() => bridge.failed());
}
