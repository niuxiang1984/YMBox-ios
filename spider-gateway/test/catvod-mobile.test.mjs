import assert from 'node:assert/strict';
import { EventEmitter } from 'node:events';
import { PassThrough, Writable } from 'node:stream';
import { mkdir, mkdtemp, readdir, readFile, rm } from 'node:fs/promises';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import test from 'node:test';
import { CatVodManager } from '../src/catvod-manager.mjs';
import { createCatVodEngine } from '../src/catvod-runner.mjs';

const artifact = {
  path: fileURLToPath(new URL('../fixtures/fake-catvod-mobile.js', import.meta.url)),
  digest: 'mobile-fixture'
};
const site = { key: 'mobile-fixture', api: '/spider/mobile/3', ext: 'first' };

async function setup(t, timeout = 3000) {
  const staging = fileURLToPath(new URL('../../build/DerivedData/Tests/MobileSpider/', import.meta.url));
  await mkdir(staging, { recursive: true });
  const root = await mkdtemp(path.join(staging, 'session-'));
  const manager = new CatVodManager({
    nodeBundleRuntimeDir: root, workerTimeoutMs: timeout, catVodIdleMs: 60000,
    catVodMaxSessions: 1, workerMaxLineBytes: 1024 * 1024,
    createEngine: ({ bundlePath, runtimeDir, disableListen }) =>
      createCatVodEngine(bundlePath, { runtimeDir, disableListen })
  });
  t.after(async () => {
    manager.close();
    await new Promise(resolve => setTimeout(resolve, 100));
    await rm(root, { recursive: true, force: true });
  });
  return { manager, root };
}

test('in-process engine executes catalog, home, category, detail, search and player without a gateway process', async t => {
  const { manager, root } = await setup(t);
  assert.equal((await manager.catalog(artifact)).sites[0].key, site.key);
  const home = await manager.invoke(artifact, site, 'home', { filter: true });
  assert.equal(home.class[0].type_id, 'movie');
  assert.equal(home.list[0].vod_id, 'one');
  const category = await manager.invoke(artifact, site, 'category', { tid: 'movie', page: '2' });
  assert.equal(category.list[0].vod_id, 'movie2');
  const detail = await manager.invoke(artifact, site, 'detail', { ids: ['one'] });
  assert.equal(detail.list[0].vod_play_from, 'direct');
  const search = await manager.invoke(artifact, site, 'search', { keyword: 'query' });
  assert.equal(search.list[0].vod_id, 'query');
  const player = await manager.invoke(artifact, site, 'player', { id: 'https://media.example.test/fixture.mp4' });
  assert.equal(player.parse, 0);
  assert.equal(player.url, 'https://media.example.test/fixture.mp4');
  assert.equal(player.header.Referer, 'https://media.example.test/');
  const [session] = await readdir(root);
  assert.deepEqual(JSON.parse(await readFile(path.join(root, session, 'db.json'))), { ext: 'first' });
  assert.equal((await manager.invoke(artifact, { ...site, ext: 'second' }, 'search', { keyword: 'query' })).list[0].vod_name, 'second');
});

test('in-process bundle shares gateway isolate (no worker isolation)', async t => {
  const { manager } = await setup(t);
  const value = await manager.invoke(artifact, site, 'search', { keyword: 'same-isolate' });
  assert.equal(value.list[0].vod_id, 'same-isolate');
});

test('a provider exception cannot stop later in-process requests', async t => {
  const { manager } = await setup(t, 500);
  await assert.rejects(manager.invoke(artifact, site, 'search', { keyword: 'throw' }));
  const value = await manager.invoke(artifact, site, 'search', { keyword: 'recovered' });
  assert.equal(value.list[0].vod_id, 'recovered');
});

test('ensureListen restarts a degraded session with listening enabled', async t => {
  const { manager } = await setup(t);
  manager.persistentRuntime = true;
  let closed = false;
  manager.sessions.set(artifact.digest, {
    closed: false, degraded: true,
    degradedReason: 'ERR_ACCESS_DENIED: mkdir runtime',
    lastUsedAt: Date.now(), pending: new Map(),
    close() { closed = true; this.closed = true; }
  });
  const status = await manager.ensureListen(artifact);
  assert.equal(closed, true);
  assert.equal(status.degraded, false);
  assert.equal(status.listening, true);
  assert.equal(status.port, 9988);
  assert.match(status.recoveredFrom, /ERR_ACCESS_DENIED/);
  // Catalog still works on the recovered session.
  assert.equal((await manager.catalog(artifact)).sites[0].key, site.key);
});

test('switching interfaces waits for the old worker to really exit, not a fixed delay', async t => {
  const events = [];
  let spawned = 0;
  const createProcess = () => {
    spawned += 1;
    const id = spawned;
    const proc = new EventEmitter();
    const control = new PassThrough();
    proc.exitCode = null;
    proc.signalCode = null;
    proc.stdin = new Writable({
      write(chunk, encoding, callback) {
        const { id: requestId } = JSON.parse(chunk.toString());
        control.write(`${JSON.stringify({ id: requestId, ok: true, result: { sites: [] } })}\n`);
        callback();
      }
    });
    proc.stdio = [proc.stdin, null, null, control];
    proc.kill = () => {
      events.push(`kill-${id}`);
      // Old worker takes 900ms to terminate: longer than the old
      // fixed 600ms sleep that let both workers overlap on device.
      setTimeout(() => {
        proc.exitCode = 0;
        events.push(`exit-${id}`);
        proc.emit('exit', 0);
      }, 900);
    };
    events.push(`spawn-${id}`);
    return proc;
  };
  const staging = fileURLToPath(new URL('../../build/DerivedData/Tests/MobileSpider/', import.meta.url));
  await mkdir(staging, { recursive: true });
  const root = await mkdtemp(path.join(staging, 'switch-'));
  const manager = new CatVodManager({
    nodeBundleRuntimeDir: root, workerTimeoutMs: 3000, catVodIdleMs: 60000,
    catVodMaxSessions: 1, workerMaxLineBytes: 1024 * 1024,
    createProcess
  });
  t.after(async () => {
    manager.close();
    await new Promise(resolve => setTimeout(resolve, 1000));
    await rm(root, { recursive: true, force: true });
  });
  await manager.catalog({ path: artifact.path, digest: 'first' });
  const started = Date.now();
  await manager.catalog({ path: artifact.path, digest: 'second' });
  assert.ok(Date.now() - started >= 900, 'switch waited for old worker exit');
  assert.deepEqual(events, ['spawn-1', 'kill-1', 'exit-1', 'spawn-2']);
});

test('stale invoke for previous interface does not resurrect its worker; restart waits for exit', async t => {
  const events = [];
  let spawned = 0;
  const createProcess = () => {
    spawned += 1;
    const id = spawned;
    const proc = new EventEmitter();
    const control = new PassThrough();
    proc.exitCode = null;
    proc.signalCode = null;
    proc.stdin = new Writable({
      write(chunk, encoding, callback) {
        const { id: requestId, type } = JSON.parse(chunk.toString());
        const result = type === 'catalog' ? { sites: [] } : {};
        control.write(`${JSON.stringify({ id: requestId, ok: true, result })}\n`);
        callback();
      }
    });
    proc.stdio = [proc.stdin, null, null, control];
    proc.kill = () => {
      events.push(`kill-${id}`);
      setTimeout(() => {
        proc.exitCode = 0;
        events.push(`exit-${id}`);
        proc.emit('exit', 0);
        proc.emit('close', 0);
      }, 300);
    };
    events.push(`spawn-${id}`);
    return proc;
  };
  const staging = fileURLToPath(new URL('../../build/DerivedData/Tests/MobileSpider/', import.meta.url));
  await mkdir(staging, { recursive: true });
  const root = await mkdtemp(path.join(staging, 'stale-'));
  const manager = new CatVodManager({
    nodeBundleRuntimeDir: root, workerTimeoutMs: 3000, catVodIdleMs: 60000,
    catVodMaxSessions: 1, workerMaxLineBytes: 1024 * 1024,
    createProcess
  });
  t.after(async () => {
    manager.close();
    await new Promise(resolve => setTimeout(resolve, 1000));
    await rm(root, { recursive: true, force: true });
  });
  const first = { path: artifact.path, digest: 'first' };
  const second = { path: artifact.path, digest: 'second' };
  await manager.catalog(first);
  await manager.catalog(second);
  // Search/verification invoke still holding the old interface
  // must fail fast, not close the new session and respawn.
  await assert.rejects(manager.invoke(first, site, 'search', { keyword: 'x' }),
    { code: 'CATVOD_STOPPED' });
  assert.equal(spawned, 2);
  await manager.restart(second);
  assert.deepEqual(events, [
    'spawn-1', 'kill-1', 'exit-1', 'spawn-2',
    'kill-2', 'exit-2', 'spawn-3'
  ]);
});

test('switching in-process interfaces force-closes old bundle resources and races stop at 1s', async t => {
  const { manager } = await setup(t);
  const first = { path: artifact.path, digest: 'switch-first' };
  const second = { path: artifact.path, digest: 'switch-second' };
  await manager.catalog(first);
  const oldSession = manager.sessions.get('switch-first');
  let timerFired = false;
  oldSession.engine.resourceContext.run(() => {
    setInterval(() => { timerFired = true; }, 50);
  });
  const started = Date.now();
  await manager.catalog(second);
  assert.ok(Date.now() - started < 2000, 'switch did not wait on worker terminate');
  assert.equal(oldSession.closed, true);
  assert.equal(oldSession.engine.resourceContext.timers.size, 0);
  await new Promise(resolve => setTimeout(resolve, 150));
  assert.equal(timerFired, false, 'old bundle interval was force-closed');
  assert.equal((await manager.catalog(second)).sites[0].key, site.key);
});

test('host globals follow CatPawOpen contract with builtins exposed', async t => {
  const { manager } = await setup(t);
  const result = await manager.invoke(artifact, site, 'search', { keyword: 'host-globals' });
  const globals = JSON.parse(result.list[0].vod_name);
  assert.equal(globals.dbName, 'db.json');
  for (const key of ['catServerFactory', 'catDartServerPort', 'messageToDart',
    'fs', 'http', 'crypto', 'path', 'childProcess', 'workerThreads']) {
    assert.equal(globals[key], 'function', key);
  }
});

test('tracked http module keeps ServerResponse class identity for light-my-request inject', async () => {
  const http = (await import('node:http')).default;
  const { wrapTrackedModule, createResourceContext } =
    await import('../src/catvod-resources.mjs');
  const wrapped = wrapTrackedModule('http', http, createResourceContext('t'));
  assert.equal(wrapped.ServerResponse, http.ServerResponse);
  // light-my-request pattern: ServerResponse.call(this, req) then
  // setHeader('foo','bar') — bound class broke this (kstore bundle).
  function MockResponse(req) {
    wrapped.ServerResponse.call(this, req);
    this.setHeader('foo', 'bar');
    this.removeHeader('foo');
  }
  MockResponse.prototype = Object.create(wrapped.ServerResponse.prototype);
  assert.doesNotThrow(() => new MockResponse({ method: 'GET' }));
});

test('catalog timeout preserves warm session and retries once instead of re-evaluating bundle', async t => {
  const staging = fileURLToPath(new URL('../../build/DerivedData/Tests/MobileSpider/', import.meta.url));
  await mkdir(staging, { recursive: true });
  const root = await mkdtemp(path.join(staging, 'catalog-timeout-'));
  let enginesCreated = 0;
  let catalogCalls = 0;
  const manager = new CatVodManager({
    nodeBundleRuntimeDir: root, workerTimeoutMs: 100,
    catVodCatalogTimeoutMs: 100, catVodIdleMs: 60000,
    catVodMaxSessions: 1, workerMaxLineBytes: 1024 * 1024,
    createEngine: async () => {
      enginesCreated += 1;
      return {
        listenStatus: { listening: true, host: '127.0.0.1', port: 9988, error: '' },
        async handle(message) {
          if (message.type !== 'catalog') return {};
          catalogCalls += 1;
          // First /config hangs past the budget (dead
          // post-background sockets); the retry answers.
          if (catalogCalls === 1) {
            await new Promise(resolve => setTimeout(resolve, 400));
          }
          return { sites: [{ key: site.key }],
            listen: { listening: true, host: '127.0.0.1', port: 9988, error: '' } };
        },
        async suspendListen() { return this.listenStatus; },
        async resumeListen() { return this.listenStatus; },
        async repairListen() { return this.listenStatus; },
        async stop() {}
      };
    }
  });
  t.after(async () => {
    manager.close();
    await new Promise(resolve => setTimeout(resolve, 100));
    await rm(root, { recursive: true, force: true });
  });
  const result = await manager.catalog(artifact);
  assert.equal(result.sites[0].key, site.key);
  assert.equal(enginesCreated, 1, 'bundle evaluated once, no degraded re-evaluation');
  assert.equal(catalogCalls, 2, 'one automatic catalog retry');
  assert.equal(manager.sessions.get(artifact.digest).closed, false);
});
