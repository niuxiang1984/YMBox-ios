import path from 'node:path';
import { loadConfig } from './config.mjs';
import { createGateway } from './server.mjs';
import { CatVodManager } from './catvod-manager.mjs';
import { NodeBundleCache } from './node-bundle-cache.mjs';
import { createMobileCatVodProcess } from './mobile-catvod-process.mjs';

// This binding is available only on the native engine thread. Credentials never
// enter argv, environment variables, bootstrap files or provider workers.
export async function startMobileGateway(bridge, dependencies = {}) {
  const initial = JSON.parse(bridge.configuration());
  const config = loadConfig(initial);
  Object.assign(config, {
    host: '127.0.0.1', port: 0, workerCommand: '',
    cacheDir: path.join(initial.cacheRoot, 'jars'),
    nodeBundleCacheDir: path.join(initial.cacheRoot, 'bundles'),
    nodeBundleRuntimeDir: path.join(initial.configRoot || initial.cacheRoot, 'runtime'),
    nodeBundleAllowHTTP: initial.nodeBundleAllowedURLs.some(url => url.startsWith('http://')),
    // Resident session: the engine's own /website config center listens
    // on 9988 and must stay reachable (browser/WebView) while the app is
    // foreground; its config database persists under configRoot.
    catVodMaxSessions: 1, catVodIdleMs: 0, catVodPersistentRuntime: true
  });
  const nodeBundleCache = new NodeBundleCache(config);
  const catVod = new CatVodManager({ ...config, createProcess: createMobileCatVodProcess });
  const gateway = createGateway(config, {
    nodeBundleCache, catVod, ...dependencies,
    beforeRequest() {
      const current = JSON.parse(bridge.configuration());
      nodeBundleCache.allowedURLs = current.nodeBundleAllowedURLs;
      nodeBundleCache.allowHTTP = current.nodeBundleAllowedURLs.some(url => url.startsWith('http://'));
      config.cloudConfig = current.cloudConfig || {};
      config.token = current.token;
    }
  });
  let address = await gateway.listen();
  bridge.ready(`http://127.0.0.1:${address.port}`);
  // Suspension watchdog: after overnight backgrounding the
  // listening socket is dead but this event loop resumes, so a
  // timer can still self-heal. Native side also flags
  // restartPending() when its health check cannot connect
  // (the HTTP restart endpoint is unreachable in that state).
  let relistening = false;
  let lastRelistenAt = 0;
  let healthFailures = 0;
  const watchdog = setInterval(async () => {
    if (relistening) return;
    let needed = false;
    try { needed = bridge.restartPending?.() === true; } catch {}
    if (!needed) {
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
    }
    if (!needed || Date.now() - lastRelistenAt < 10_000) return;
    relistening = true;
    lastRelistenAt = Date.now();
    healthFailures = 0;
    try {
      address = await gateway.relisten();
      bridge.ready(`http://127.0.0.1:${address.port}`);
    } catch {
      try {
        address = await gateway.relisten();
        bridge.ready(`http://127.0.0.1:${address.port}`);
      } catch {}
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
