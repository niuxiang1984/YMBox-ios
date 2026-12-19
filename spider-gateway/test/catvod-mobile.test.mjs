import assert from 'node:assert/strict';
import { EventEmitter } from 'node:events';
import { PassThrough, Writable } from 'node:stream';
import { mkdir, mkdtemp, readdir, readFile, rm, writeFile } from 'node:fs/promises';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import test from 'node:test';
import { CatVodManager } from '../src/catvod-manager.mjs';
import { createCatVodEngine } from '../src/catvod-runner.mjs';
import { NodeBundleCache } from '../src/node-bundle-cache.mjs';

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

test('invoke-led switch to a JSON interface jar works; stale catalog invoke does not resurrect; restart waits for exit', async t => {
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
  // Online JSON interfaces never call catalog: their sites invoke
  // with the config spider jar, and that invoke IS the switch.
  // Rejecting it made every other online interface fail after
  // adding a CatVod interface (luyett, 2026-12-19).
  await manager.invoke(second, site, 'search', { keyword: 'x' });
  assert.equal(spawned, 2);
  // A stale invoke still holding the catalog interface must fail
  // fast, not close the new session and respawn.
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

test('switching away restores globals/prototypes/env/cwd and re-scopes bare fs', async t => {
  const { manager, root } = await setup(t);
  manager.persistentRuntime = true;
  const bundle = pollute => `
${pollute ? `globalThis.__polluted='x';
globalThis.fetch=async()=>{throw new Error('polluted fetch');};
Object.prototype.__polluted='x';
process.env.CATVOD_POLLUTED='x';
console.warn=()=>{};
try{process.chdir('/tmp');}catch{}` : ''}
var A=null,B=1,D={},activeExt="";async function C(t){A={register(){},async ready(){},async listen(){},async close(){},inject(){
const response=value=>({body:JSON.stringify(value),statusCode:200,json(){return value;}});
return {get:async()=>response({video:{sites:[{key:'mobile-fixture',name:'Fixture',api:'/spider/mobile/3'}]}}),
post(route){return {payload:async payload=>{
if(route.endsWith('/search')){
  globalThis.fs.writeFileSync('bare.txt',
    globalThis.path.basename(globalThis.path.dirname(globalThis.DB_NAME)));
  return response({list:[{vod_id:payload.wd,vod_name:'ok'}]});
}
return response({});}};}};}},A.register(D),A.listen({port:process.env.DEV_HTTP_PORT||0,host:"127.0.0.1"})}
async function E(){A&&(await A.close()),A=null}0&&(module.exports={start,stop});
`;
  const polluterPath = path.join(root, 'polluter.js');
  const cleanPath = path.join(root, 'clean.js');
  await writeFile(polluterPath, bundle(true));
  await writeFile(cleanPath, bundle(false));
  const polluter = { path: polluterPath, digest: 'polluter' };
  const clean = { path: cleanPath, digest: 'clean' };
  const originalFetch = globalThis.fetch;
  const originalWarn = console.warn;
  const originalCwd = process.cwd();
  await manager.catalog(polluter);
  await manager.invoke(polluter, site, 'search', { keyword: 'x' });
  assert.equal(await readFile(path.join(root, 'polluter', 'bare.txt'), 'utf8'), 'polluter');
  await manager.catalog(clean);
  // The polluter's leftovers must be gone before the next bundle runs.
  assert.equal(globalThis.__polluted, undefined);
  assert.equal({}.__polluted, undefined);
  assert.equal(process.env.CATVOD_POLLUTED, undefined);
  assert.equal(console.warn, originalWarn);
  assert.equal(process.cwd(), originalCwd);
  await manager.invoke(clean, site, 'search', { keyword: 'x' });
  // Bare fs follows the current interface's runtime dir, not the first.
  assert.equal(await readFile(path.join(root, 'clean', 'bare.txt'), 'utf8'), 'clean');
  assert.equal(await readFile(path.join(root, 'polluter', 'bare.txt'), 'utf8'), 'polluter');
  manager.close();
  await new Promise(resolve => setTimeout(resolve, 100));
  assert.equal(globalThis.fetch, originalFetch);
});

test('switching interfaces rejects pending and queued old invokes immediately', async t => {
  const staging = fileURLToPath(new URL('../../build/DerivedData/Tests/MobileSpider/', import.meta.url));
  await mkdir(staging, { recursive: true });
  const root = await mkdtemp(path.join(staging, 'pending-'));
  const manager = new CatVodManager({
    nodeBundleRuntimeDir: root, workerTimeoutMs: 30000, catVodIdleMs: 60000,
    catVodMaxSessions: 1, workerMaxLineBytes: 1024 * 1024,
    catVodMaxConcurrentInvokes: 1,
    createEngine: async ({ bundlePath }) => ({
      listenStatus: { listening: true, host: '127.0.0.1', port: 9988, error: '' },
      async handle(message) {
        if (message.type === 'catalog') return { sites: [{ key: site.key }] };
        if (bundlePath.endsWith('hang.js')) return new Promise(() => {});
        return { list: [] };
      },
      async suspendListen() { return this.listenStatus; },
      async resumeListen() { return this.listenStatus; },
      async repairListen() { return this.listenStatus; },
      async stop() {}
    })
  });
  t.after(async () => {
    manager.close();
    await new Promise(resolve => setTimeout(resolve, 100));
    await rm(root, { recursive: true, force: true });
  });
  const hang = { path: path.join(root, 'hang.js'), digest: 'hang' };
  const next = { path: path.join(root, 'next.js'), digest: 'next' };
  await manager.catalog(hang);
  const active = manager.invoke(hang, site, 'search', { keyword: 'x' });
  const queued = manager.invoke(hang, site, 'search', { keyword: 'y' });
  const activeRejects = assert.rejects(active, { code: 'CATVOD_STOPPED' });
  const queuedRejects = assert.rejects(queued, { code: 'CATVOD_STOPPED' });
  const started = Date.now();
  await manager.catalog(next);
  await activeRejects;
  await queuedRejects;
  assert.ok(Date.now() - started < 5000, 'old invokes freed slots immediately');
  const result = await manager.invoke(next, site, 'search', { keyword: 'x' });
  assert.deepEqual(result.list, []);
});

test('runtime allowlist updates are normalized like construction', async t => {
  const { root } = await setup(t);
  const cache = new NodeBundleCache({
    nodeBundleCacheDir: root,
    nodeBundleAllowedURLs: [],
    nodeBundleMaxBytes: 1024 * 1024,
    nodeBundleDownloadTimeoutMs: 1000
  });
  cache.setAllowedURLs([
    'https://EXAMPLE.com:443/a%20b/index.js.md5',
    'local-bundle://fixture.js?sha256=abc',
    'not a url'
  ]);
  assert.deepEqual(cache.allowedURLs, ['https://example.com/a%20b/index.js.md5']);
});
