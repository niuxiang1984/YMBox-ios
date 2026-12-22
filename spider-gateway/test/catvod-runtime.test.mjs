import assert from 'node:assert/strict';
import { once } from 'node:events';
import { mkdtemp, mkdir, readFile, readdir, rm, writeFile } from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import test from 'node:test';
import { setTimeout as delay } from 'node:timers/promises';
import { CatVodManager, migrateEngineConfig } from '../src/catvod-manager.mjs';

const artifact = {
  path: fileURLToPath(new URL('../fixtures/fake-catvod-home-cache.js', import.meta.url)),
  digest: 'cache-fixture'
};
const site = { key: 'cache-fixture', api: '/spider/cache/3', ext: '' };

async function setup(t) {
  const root = await mkdtemp(path.join(os.tmpdir(), 'catvod-runtime-test-'));
  const managers = [];
  t.after(async () => {
    const exited = managers.flatMap(manager => [...manager.sessions.values()])
      .filter(session => !session.closed)
      .map(session => once(session.process, 'close'));
    managers.forEach(manager => manager.close());
    await Promise.all(exited);
    await rm(root, { recursive: true, force: true });
  });
  return { root, create() {
    const manager = new CatVodManager({
      nodeBundleRuntimeDir: root, workerTimeoutMs: 2000, catVodIdleMs: 60000,
      catVodMaxSessions: 1, workerMaxLineBytes: 1024 * 1024
    });
    managers.push(manager);
    return manager;
  }};
}

test('home ignores a truncated database left by a previous session', async (t) => {
  const { root, create } = await setup(t);
  const legacy = path.join(root, artifact.digest);
  await mkdir(legacy);
  await writeFile(path.join(legacy, 'db.json'), '');
  const result = await create().invoke(artifact, site, 'home', { filter: true });
  assert.equal(result.list.length, 1);
  assert.equal(result.class.length, 1);
  assert.equal(await readFile(path.join(legacy, 'db.json'), 'utf8'), '');
});

test('simultaneous managers never share a writable provider database', async (t) => {
  const { root, create } = await setup(t);
  const first = create();
  await first.invoke(artifact, site, 'home', { filter: true });
  const [firstDirectory] = await readdir(root);
  await writeFile(path.join(root, firstDirectory, 'db.json'), '');
  const second = create();
  const result = await second.invoke(artifact, site, 'home', { filter: true });
  assert.equal(result.list.length, 1);
  assert.equal((await readdir(root)).length, 2);
});

test('stopping a session removes its disposable database', async (t) => {
  const { root, create } = await setup(t);
  const manager = create();
  await manager.invoke(artifact, site, 'home', { filter: true });
  assert.equal((await readdir(root)).length, 1);
  const exited = once(manager.sessions.get(artifact.digest).process, 'close');
  manager.close();
  await exited;
  for (let attempt = 0; attempt < 100 && (await readdir(root)).length; attempt++) {
    await delay(10);
  }
  assert.deepEqual(await readdir(root), []);
});

test('config migrates across bundle digest change', async (t) => {
  const root = await mkdtemp(path.join(os.tmpdir(), 'catvod-migrate-test-'));
  t.after(() => rm(root, { recursive: true, force: true }));
  const oldDir = path.join(root, 'old-digest');
  const newDir = path.join(root, 'new-digest');
  await mkdir(oldDir); await mkdir(newDir);
  await writeFile(path.join(oldDir, 'db.json'), JSON.stringify({ quark: 'login' }));
  const result = await migrateEngineConfig(root, newDir);
  assert.equal(result.migrated, true);
  assert.deepEqual(JSON.parse(await readFile(path.join(newDir, 'db.json'), 'utf8')), { quark: 'login' });
  // Existing valid db is backed up, never overwritten by migration.
  await writeFile(path.join(newDir, 'db.json'), JSON.stringify({ quark: 'newer' }));
  const again = await migrateEngineConfig(root, newDir);
  assert.equal(again.migrated, false);
  assert.deepEqual(JSON.parse(await readFile(path.join(root, '.config-backup', 'db.json'), 'utf8')), { quark: 'newer' });
});

test('config isolation: legacy db claimed by first interface only', async (t) => {
  const root = await mkdtemp(path.join(os.tmpdir(), 'catvod-isolate-test-'));
  t.after(() => rm(root, { recursive: true, force: true }));
  const digestDir = path.join(root, 'digest1');
  const aDir = path.join(digestDir, 'aaaa1111');
  const bDir = path.join(digestDir, 'bbbb2222');
  await mkdir(aDir, { recursive: true });
  await mkdir(bDir, { recursive: true });
  await writeFile(path.join(digestDir, 'db.json'),
    JSON.stringify({ quarkCookie: 'legacy-login' }));
  const first = await migrateEngineConfig(root, aDir, { configId: 'aaaa1111' });
  assert.equal(first.migrated, true);
  assert.deepEqual(JSON.parse(await readFile(path.join(aDir, 'db.json'), 'utf8')),
    { quarkCookie: 'legacy-login' });
  // Second interface same bundle must not inherit the legacy cookie.
  const second = await migrateEngineConfig(root, bDir, { configId: 'bbbb2222' });
  assert.equal(second.migrated, false);
  await assert.rejects(readFile(path.join(bDir, 'db.json'), 'utf8'));
});

test('config isolation: other interface db never merges, same interface migrates across digest', async (t) => {
  const root = await mkdtemp(path.join(os.tmpdir(), 'catvod-isolate2-test-'));
  t.after(() => rm(root, { recursive: true, force: true }));
  const oldA = path.join(root, 'old-digest', 'aaaa1111');
  const newA = path.join(root, 'new-digest', 'aaaa1111');
  const newB = path.join(root, 'new-digest', 'bbbb2222');
  await mkdir(oldA, { recursive: true });
  await mkdir(newA, { recursive: true });
  await mkdir(newB, { recursive: true });
  await writeFile(path.join(oldA, 'db.json'),
    JSON.stringify({ quarkCookie: 'a-login' }));
  const forB = await migrateEngineConfig(root, newB, { configId: 'bbbb2222' });
  assert.equal(forB.migrated, false);
  const forA = await migrateEngineConfig(root, newA, { configId: 'aaaa1111' });
  assert.equal(forA.migrated, true);
  assert.deepEqual(JSON.parse(await readFile(path.join(newA, 'db.json'), 'utf8')),
    { quarkCookie: 'a-login' });
});
