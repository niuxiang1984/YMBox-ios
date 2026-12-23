import assert from 'node:assert/strict';
import { once } from 'node:events';
import { mkdtemp, mkdir, readFile, readdir, rm, writeFile } from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import test from 'node:test';
import { setTimeout as delay } from 'node:timers/promises';
import { CatVodManager, migrateEngineConfig, sealLegacyEngineConfig } from '../src/catvod-manager.mjs';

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
  const first = await migrateEngineConfig(root, aDir, { configId: 'aaaa1111', claimConfirmed: true });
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


test('claim: legacy db in old digest dir migrates across digest and seals', async (t) => {
  const root = await mkdtemp(path.join(os.tmpdir(), 'catvod-claim-xdigest-'));
  t.after(() => rm(root, { recursive: true, force: true }));
  const oldDigest = path.join(root, 'old-digest');
  const aDir = path.join(root, 'new-digest', 'aaaa1111');
  const bDir = path.join(root, 'new-digest', 'bbbb2222');
  await mkdir(oldDigest, { recursive: true });
  await mkdir(aDir, { recursive: true });
  await mkdir(bDir, { recursive: true });
  // 接口 JS 更新换 digest 后旧无子目录 db 搁浅在旧目录。
  await writeFile(path.join(oldDigest, 'db.json'),
    JSON.stringify({ quarkCookie: 'legacy-login', nested: { webdav: 'dav' } }));
  const result = await migrateEngineConfig(root, aDir,
    { configId: 'aaaa1111', claimConfirmed: true });
  assert.equal(result.migrated, true);
  assert.equal(result.sealed, 1);
  assert.deepEqual(JSON.parse(await readFile(path.join(aDir, 'db.json'), 'utf8')),
    { quarkCookie: 'legacy-login', nested: { webdav: 'dav' } });
  // 封存带归属后缀，旧池不再被别的接口扫到。
  await assert.rejects(readFile(path.join(oldDigest, 'db.json'), 'utf8'));
  assert.ok(await readFile(
    path.join(oldDigest, 'db.json.legacy-claimed-aaaa1111'), 'utf8'));
  const forB = await migrateEngineConfig(root, bDir,
    { configId: 'bbbb2222', claimConfirmed: true });
  assert.equal(forB.migrated, false);
  await assert.rejects(readFile(path.join(bDir, 'db.json'), 'utf8'));
  // 幂等：重复认领无新增。
  const again = await migrateEngineConfig(root, aDir,
    { configId: 'aaaa1111', claimConfirmed: true });
  assert.equal(again.migrated, false);
  assert.equal(again.sealed, 0);
});

test('claim: old .legacy-claimed seal recovers missing keys, then terminal', async (t) => {
  const root = await mkdtemp(path.join(os.tmpdir(), 'catvod-claim-sealed-'));
  t.after(() => rm(root, { recursive: true, force: true }));
  const digestDir = path.join(root, 'digest1');
  const aDir = path.join(digestDir, 'aaaa1111');
  const cDir = path.join(digestDir, 'cccc3333');
  await mkdir(aDir, { recursive: true });
  await mkdir(cDir, { recursive: true });
  // 旧版合并丢键后封存：目标仓只有部分键。
  await writeFile(path.join(aDir, 'db.json'),
    JSON.stringify({ quarkCookie: 'kept' }));
  await writeFile(path.join(digestDir, 'db.json.legacy-claimed'),
    JSON.stringify({ quarkCookie: 'kept', baiduCookie: 'lost-key' }));
  const result = await migrateEngineConfig(root, aDir,
    { configId: 'aaaa1111', claimConfirmed: true });
  assert.equal(result.migrated, true);
  assert.deepEqual(JSON.parse(await readFile(path.join(aDir, 'db.json'), 'utf8')),
    { quarkCookie: 'kept', baiduCookie: 'lost-key' });
  // 恢复后终局封存，第三个接口扫不到。
  await assert.rejects(readFile(
    path.join(digestDir, 'db.json.legacy-claimed'), 'utf8'));
  const forC = await migrateEngineConfig(root, cDir,
    { configId: 'cccc3333', claimConfirmed: true });
  assert.equal(forC.migrated, false);
  await assert.rejects(readFile(path.join(cDir, 'db.json'), 'utf8'));
});

test('claim: wrong-warehouse claim then switch back recovers owner', async (t) => {
  const root = await mkdtemp(path.join(os.tmpdir(), 'catvod-claim-wrong-'));
  t.after(() => rm(root, { recursive: true, force: true }));
  const digestDir = path.join(root, 'digest1');
  const aDir = path.join(digestDir, 'aaaa1111');
  const bDir = path.join(digestDir, 'bbbb2222');
  await mkdir(aDir, { recursive: true });
  await mkdir(bDir, { recursive: true });
  // 交付批已发生的错仓：B 仓拿到了 cookie，旧池被无后缀封存，
  // A 仓为空。切回 A（已确认）应从封存恢复。
  await writeFile(path.join(bDir, 'db.json'),
    JSON.stringify({ quarkCookie: 'a-login' }));
  await writeFile(path.join(digestDir, 'db.json.legacy-claimed'),
    JSON.stringify({ quarkCookie: 'a-login' }));
  const back = await migrateEngineConfig(root, aDir,
    { configId: 'aaaa1111', claimConfirmed: true });
  assert.equal(back.migrated, true);
  assert.deepEqual(JSON.parse(await readFile(path.join(aDir, 'db.json'), 'utf8')),
    { quarkCookie: 'a-login' });
  assert.equal(back.sealed, 1);
});

test('claim: unconfirmed interface merges read-only, catalog seal after', async (t) => {
  const root = await mkdtemp(path.join(os.tmpdir(), 'catvod-claim-gate-'));
  t.after(() => rm(root, { recursive: true, force: true }));
  const digestDir = path.join(root, 'digest1');
  const aDir = path.join(digestDir, 'aaaa1111');
  await mkdir(aDir, { recursive: true });
  await writeFile(path.join(digestDir, 'db.json'),
    JSON.stringify({ quarkCookie: 'legacy-login' }));
  // 未确认（路过/加载未成功）：合并读取可用，但不封存。
  const unconfirmed = await migrateEngineConfig(root, aDir,
    { configId: 'aaaa1111' });
  assert.equal(unconfirmed.migrated, true);
  assert.equal(unconfirmed.sealed, 0);
  assert.ok(await readFile(path.join(digestDir, 'db.json'), 'utf8'));
  // catalog 成功确认后补封存。
  const sealed = await sealLegacyEngineConfig(root, aDir,
    { configId: 'aaaa1111' });
  assert.equal(sealed.sealed, 1);
  await assert.rejects(readFile(path.join(digestDir, 'db.json'), 'utf8'));
  assert.ok(await readFile(
    path.join(digestDir, 'db.json.legacy-claimed-aaaa1111'), 'utf8'));
});

test('claim: no-added merge seals when confirmed, not when unconfirmed', async (t) => {
  const root = await mkdtemp(path.join(os.tmpdir(), 'catvod-claim-noadd-'));
  t.after(() => rm(root, { recursive: true, force: true }));
  const digestDir = path.join(root, 'digest1');
  const aDir = path.join(digestDir, 'aaaa1111');
  await mkdir(aDir, { recursive: true });
  await writeFile(path.join(aDir, 'db.json'),
    JSON.stringify({ quarkCookie: 'same' }));
  await writeFile(path.join(digestDir, 'db.json'),
    JSON.stringify({ quarkCookie: 'same' }));
  const unconfirmed = await migrateEngineConfig(root, aDir,
    { configId: 'aaaa1111' });
  assert.equal(unconfirmed.migrated, false);
  assert.equal(unconfirmed.sealed, 0);
  assert.ok(await readFile(path.join(digestDir, 'db.json'), 'utf8'));
  // 已确认且键已全在目标仓：封存防之后接口串号认领。
  const confirmed = await migrateEngineConfig(root, aDir,
    { configId: 'aaaa1111', claimConfirmed: true });
  assert.equal(confirmed.migrated, false);
  assert.equal(confirmed.sealed, 1);
  await assert.rejects(readFile(path.join(digestDir, 'db.json'), 'utf8'));
});

test('claim: merge write failure seals nothing and keeps legacy pool', async (t) => {
  const root = await mkdtemp(path.join(os.tmpdir(), 'catvod-claim-fail-'));
  t.after(() => rm(root, { recursive: true, force: true }));
  const digestDir = path.join(root, 'digest1');
  const aDir = path.join(digestDir, 'aaaa1111');
  await mkdir(path.join(aDir, 'db.json'), { recursive: true });
  await writeFile(path.join(digestDir, 'db.json'),
    JSON.stringify({ quarkCookie: 'legacy-login' }));
  await writeFile(path.join(root, '.config-backup', 'db.json'),
    JSON.stringify({ baiduCookie: 'backup-login' })).catch(async () => {
    await mkdir(path.join(root, '.config-backup'), { recursive: true });
    await writeFile(path.join(root, '.config-backup', 'db.json'),
      JSON.stringify({ baiduCookie: 'backup-login' }));
  });
  // 目标 db.json 是目录，rename 必失败：旧版会只复制最高分
  // 候选却封存全部；现口径失败不封存任何旧池文件。
  const result = await migrateEngineConfig(root, aDir,
    { configId: 'aaaa1111', claimConfirmed: true });
  assert.equal(result.migrated, false);
  assert.ok(result.failure);
  assert.equal(result.sealed, 0);
  assert.ok(await readFile(path.join(digestDir, 'db.json'), 'utf8'));
  assert.ok(await readFile(
    path.join(root, '.config-backup', 'db.json'), 'utf8'));
});

test('claim: rejected legacy files reported with reason', async (t) => {
  const root = await mkdtemp(path.join(os.tmpdir(), 'catvod-claim-reject-'));
  t.after(() => rm(root, { recursive: true, force: true }));
  const digestDir = path.join(root, 'digest1');
  const aDir = path.join(digestDir, 'aaaa1111');
  await mkdir(aDir, { recursive: true });
  await writeFile(path.join(digestDir, 'db.json'), '{broken json');
  const result = await migrateEngineConfig(root, aDir,
    { configId: 'aaaa1111', claimConfirmed: true });
  assert.equal(result.migrated, false);
  assert.ok(result.rejected.some(r => r.includes('parse-failed')));
});

test('rescue: same-interface backup warehouse restores missing db', async (t) => {
  const root = await mkdtemp(path.join(os.tmpdir(), 'catvod-rescue-backup-'));
  t.after(() => rm(root, { recursive: true, force: true }));
  const aDir = path.join(root, 'digest1', 'aaaa1111');
  await mkdir(aDir, { recursive: true });
  // 目标仓空壳，cookie 只在备份分仓（此前只写不读）。
  await writeFile(path.join(aDir, 'db.json'),
    JSON.stringify({ defaults: true }));
  const backupDir = path.join(root, '.config-backup', 'aaaa1111');
  await mkdir(backupDir, { recursive: true });
  await writeFile(path.join(backupDir, 'db.json'),
    JSON.stringify({ quarkCookie: 'backup-login' }));
  // 别仓备份不许串进来。
  const otherBackup = path.join(root, '.config-backup', 'bbbb2222');
  await mkdir(otherBackup, { recursive: true });
  await writeFile(path.join(otherBackup, 'db.json'),
    JSON.stringify({ baiduCookie: 'other-login' }));
  const result = await migrateEngineConfig(root, aDir,
    { configId: 'aaaa1111', claimConfirmed: true });
  assert.equal(result.migrated, true);
  assert.deepEqual(JSON.parse(await readFile(path.join(aDir, 'db.json'), 'utf8')),
    { defaults: true, quarkCookie: 'backup-login' });
  // 备份源文件原样保留（不封存不删除）。
  assert.ok(await readFile(path.join(backupDir, 'db.json'), 'utf8'));
  assert.equal(result.inventory.buckets.backupCurrent.keys, 1);
  assert.equal(result.inventory.buckets.backupOther.keys, 1);
});

test('rescue: sealed-current copy restores after target loss', async (t) => {
  const root = await mkdtemp(path.join(os.tmpdir(), 'catvod-rescue-sealed-'));
  t.after(() => rm(root, { recursive: true, force: true }));
  const digestDir = path.join(root, 'digest1');
  const aDir = path.join(digestDir, 'aaaa1111');
  await mkdir(aDir, { recursive: true });
  await writeFile(path.join(digestDir, 'db.json.legacy-claimed-aaaa1111'),
    JSON.stringify({ quarkCookie: 'sealed-login' }));
  const result = await migrateEngineConfig(root, aDir,
    { configId: 'aaaa1111', claimConfirmed: true });
  assert.equal(result.migrated, true);
  assert.deepEqual(JSON.parse(await readFile(path.join(aDir, 'db.json'), 'utf8')),
    { quarkCookie: 'sealed-login' });
  assert.ok(await readFile(
    path.join(digestDir, 'db.json.legacy-claimed-aaaa1111'), 'utf8'));
  assert.equal(result.inventory.buckets.sealedCurrent.keys, 1);
});

test('inventory: counts keys per bucket, never leaks values', async (t) => {
  const root = await mkdtemp(path.join(os.tmpdir(), 'catvod-inventory-'));
  t.after(() => rm(root, { recursive: true, force: true }));
  const digestDir = path.join(root, 'digest1');
  await mkdir(path.join(digestDir, 'aaaa1111'), { recursive: true });
  await mkdir(path.join(digestDir, 'bbbb2222'), { recursive: true });
  await writeFile(path.join(digestDir, 'aaaa1111', 'db.json'),
    JSON.stringify({ nested: { a: 1, b: 2 } }));
  await writeFile(path.join(digestDir, 'bbbb2222', 'db.json'),
    JSON.stringify({ quarkCookie: 'secret-value' }));
  await writeFile(path.join(digestDir, 'db.json'),
    JSON.stringify({ legacy: 1 }));
  await mkdir(path.join(root, '.config-backup', 'aaaa1111'),
    { recursive: true });
  await writeFile(path.join(root, '.config-backup', 'aaaa1111', 'db.json'),
    JSON.stringify({ quarkCookie: 'secret-value' }));
  const { inventoryEngineConfig } = await import('../src/catvod-manager.mjs');
  const inventory = await inventoryEngineConfig(root,
    { configId: 'aaaa1111' });
  assert.equal(inventory.buckets.current.keys, 3);
  assert.equal(inventory.buckets.otherInterface.keys, 1);
  assert.equal(inventory.buckets.legacyPool.keys, 1);
  assert.equal(inventory.buckets.backupCurrent.keys, 1);
  assert.ok(!inventory.summary.includes('secret-value'));
  assert.ok(inventory.summary.includes('别仓1文件/键1'));
});

test('cross-warehouse rescue: off by default, copy-only when confirmed on', async (t) => {
  const root = await mkdtemp(path.join(os.tmpdir(), 'catvod-cross-'));
  t.after(() => rm(root, { recursive: true, force: true }));
  const digestDir = path.join(root, 'digest1');
  const aDir = path.join(digestDir, 'aaaa1111');
  const bDir = path.join(digestDir, 'bbbb2222');
  await mkdir(aDir, { recursive: true });
  await mkdir(bDir, { recursive: true });
  await writeFile(path.join(bDir, 'db.json'),
    JSON.stringify({ quarkCookie: 'b-login' }));
  // 默认关：别仓只盘点不合并。
  const off = await migrateEngineConfig(root, aDir,
    { configId: 'aaaa1111', claimConfirmed: true });
  assert.equal(off.migrated, false);
  assert.equal(off.crossWarehouse.executed, false);
  assert.equal(off.inventory.buckets.otherInterface.keys, 1);
  await assert.rejects(readFile(path.join(aDir, 'db.json'), 'utf8'));
  // 开关开但未确认：不执行。
  const unconfirmed = await migrateEngineConfig(root, aDir,
    { configId: 'aaaa1111', allowCrossWarehouseRescue: true });
  assert.equal(unconfirmed.migrated, false);
  assert.equal(unconfirmed.crossWarehouse.executed, false);
  // 开关开且已确认：复制缺项，源仓原样保留。
  const on = await migrateEngineConfig(root, aDir,
    { configId: 'aaaa1111', claimConfirmed: true,
      allowCrossWarehouseRescue: true });
  assert.equal(on.migrated, true);
  assert.equal(on.crossWarehouse.candidates, 1);
  assert.deepEqual(JSON.parse(await readFile(path.join(aDir, 'db.json'), 'utf8')),
    { quarkCookie: 'b-login' });
  assert.deepEqual(JSON.parse(await readFile(path.join(bDir, 'db.json'), 'utf8')),
    { quarkCookie: 'b-login' });
});

test('rescue: newer target wins, deleted cookie not resurrected', async (t) => {
  const root = await mkdtemp(path.join(os.tmpdir(), 'catvod-rescue-mtime-'));
  t.after(() => rm(root, { recursive: true, force: true }));
  const aDir = path.join(root, 'digest1', 'aaaa1111');
  await mkdir(aDir, { recursive: true });
  const backupDir = path.join(root, '.config-backup', 'aaaa1111');
  await mkdir(backupDir, { recursive: true });
  await writeFile(path.join(backupDir, 'db.json'),
    JSON.stringify({ quarkCookie: 'deleted-login' }));
  // 用户在配置中心删除后引擎落盘：目标仓更新且无 cookie。
  await new Promise(resolve => setTimeout(resolve, 20));
  await writeFile(path.join(aDir, 'db.json'),
    JSON.stringify({ defaults: true }));
  const result = await migrateEngineConfig(root, aDir,
    { configId: 'aaaa1111', claimConfirmed: true });
  assert.equal(result.migrated, false);
  assert.deepEqual(JSON.parse(await readFile(path.join(aDir, 'db.json'), 'utf8')),
    { defaults: true });
  assert.ok(result.rejected.some(r => r.includes('older-than-target')));
});
