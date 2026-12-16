import assert from 'node:assert/strict';
import { mkdtemp, rm, writeFile } from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import { loadConfig } from '../src/config.mjs';
import { createGateway } from '../src/server.mjs';
import { createCatVodEngine } from '../src/catvod-runner.mjs';
import { startMobileGateway } from '../src/mobile-entry.mjs';

async function waitFor(predicate, timeoutMs = 4_000) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (await predicate()) return true;
    await new Promise(resolve => setTimeout(resolve, 100));
  }
  return false;
}

test('gateway suspend/resume/repair rebuilds only listeners, never resets CatVod', async t => {
  const calls = [];
  const catVod = {
    status: () => ({ sessions: 1, suspended: calls.includes('suspend') }),
    suspend: async () => { calls.push('suspend'); },
    resume: async () => { calls.push('resume'); },
    repair: async () => { calls.push('repair'); },
    reset: () => { calls.push('reset'); },
    close() {}
  };
  const gateway = createGateway(
    loadConfig({ token: 'fixture', cloudConfig: {}, port: 0 }),
    { catVod, workers: { close() {} } });
  const address = await gateway.listen();
  t.after(() => gateway.close());
  const health = () => fetch(`http://127.0.0.1:${address.port}/health`)
    .then(response => response.ok).catch(() => false);
  assert.equal(await health(), true);

  await gateway.suspend();
  assert.equal(gateway.suspended, true);
  assert.equal(await health(), false);

  const resumed = await gateway.resume();
  assert.equal(resumed.port, address.port);
  assert.equal(gateway.suspended, false);
  assert.equal(await health(), true);

  const repaired = await gateway.relisten();
  assert.equal(repaired.port, address.port);
  assert.equal(await health(), true);
  assert.deepEqual(calls, ['suspend', 'resume', 'repair']);
});

test('engine suspend keeps module state, resume re-listens same server/port, repair rebuilds dead listener', async t => {
  const directory = await mkdtemp(path.join(os.tmpdir(), 'catvod-lifecycle-'));
  const bundlePath = path.join(directory, 'index.js');
  const port = 19988;
  await writeFile(bundlePath, `
    const http = require('node:http');
    let homes = 0;
    const server = http.createServer((request, response) => {
      let body = '';
      request.on('data', chunk => { body += chunk; });
      request.on('end', () => {
        response.setHeader('content-type', 'application/json');
        if (request.url === '/config') {
          response.end(JSON.stringify({ video: { sites: [
            { key: 'life', name: 'Life', api: '/spider/life/3' }] } }));
        } else if (request.url.endsWith('/init')) {
          response.end('{}');
        } else if (request.url.endsWith('/home')) {
          homes += 1;
          response.end(JSON.stringify({ list: [
            { vod_id: String(homes), vod_name: 'home-' + homes }] }));
        } else {
          response.end('{}');
        }
      });
    });
    globalThis.__catvodServer = server;
    module.exports = {
      start: async () => {
        await new Promise(resolve =>
          server.listen(${port}, '127.0.0.1', resolve));
      },
      stop: async () => { server.close(); }
    };
  `);
  process.env.DEV_HTTP_PORT = String(port);
  t.after(async () => {
    delete process.env.DEV_HTTP_PORT;
    await rm(directory, { recursive: true, force: true });
  });
  const engine = await createCatVodEngine(bundlePath,
    { runtimeDir: directory });
  t.after(() => engine.stop());
  const site = { key: 'life', api: '/spider/life/3', ext: '' };
  const home = () => engine.handle(
    { type: 'invoke', site, action: 'home', arguments: {} });

  assert.equal(engine.listenStatus.listening, true);
  assert.equal(engine.listenStatus.port, port);
  assert.equal((await home()).list[0].vod_name, 'home-1');

  const suspended = await engine.suspendListen();
  assert.equal(suspended.listening, false);
  assert.equal(engine.suspended, true);
  await assert.rejects(fetch(`http://127.0.0.1:${port}/config`,
    { signal: AbortSignal.timeout(1_000) }));

  const resumed = await engine.resumeListen();
  assert.equal(resumed.listening, true);
  assert.equal(resumed.port, port);
  // Same module object: the counter kept counting, no re-evaluate.
  assert.equal((await home()).list[0].vod_name, 'home-2');

  // Simulate iOS killing the socket under a surviving process:
  // status still claims listening, repair must rebuild it.
  await new Promise(resolve =>
    globalThis.__catvodServer.close(() => resolve()));
  assert.equal(engine.listenStatus.listening, true);
  const repaired = await engine.repairListen();
  assert.equal(repaired.listening, true);
  assert.equal(repaired.port, port);
  assert.equal((await home()).list[0].vod_name, 'home-3');
});

test('mobile gateway lifecycle commands suspend and resume without session reset', async t => {
  const directory = await mkdtemp(path.join(os.tmpdir(), 'mobile-lifecycle-'));
  const calls = [];
  const commands = [];
  let readyURL = '';
  const bridge = {
    configuration: () => JSON.stringify({
      token: 'fixture', cloudConfig: {},
      cacheRoot: directory, configRoot: directory,
      nodeBundleAllowedURLs: []
    }),
    ready: url => { readyURL = url; },
    failed: () => { throw new Error('gateway failed'); },
    lifecyclePending: () => commands.shift() || '',
    restartPending: () => false
  };
  const gateway = await startMobileGateway(bridge, {
    catVod: {
      status: () => ({ sessions: 1 }),
      suspend: async () => { calls.push('suspend'); },
      resume: async () => { calls.push('resume'); },
      repair: async () => { calls.push('repair'); },
      reset: () => { calls.push('reset'); },
      close() {}
    },
    workers: { close() {} }
  });
  t.after(async () => {
    await gateway.close();
    await rm(directory, { recursive: true, force: true });
  });
  const health = () => fetch(`${readyURL}/health`)
    .then(response => response.ok).catch(() => false);
  assert.equal(await health(), true);
  const firstURL = readyURL;

  commands.push('suspend');
  assert.equal(await waitFor(async () =>
    gateway.suspended && !(await health())), true);
  // Watchdog must not resurrect an intentional suspend.
  await new Promise(resolve => setTimeout(resolve, 700));
  assert.equal(await health(), false);

  commands.push('resume');
  assert.equal(await waitFor(health), true);
  assert.equal(readyURL, firstURL);
  assert.deepEqual(calls, ['suspend', 'resume']);
});
