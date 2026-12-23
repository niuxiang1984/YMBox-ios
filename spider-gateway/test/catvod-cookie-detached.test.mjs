import assert from 'node:assert/strict';
import { mkdir, mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';
import {
  inventoryEngineConfig, migrateEngineConfig, sealLegacyEngineConfig
} from '../src/catvod-manager.mjs';
import {
  createCatVodEngine, createScopedPath, rewriteDynamicFSImport
} from '../src/catvod-runner.mjs';

// cookie 脱钩批（2026-12-23）：cwd 根 db.json 落点盘点/
// 救援/封存 + scopedFS 绕过根修。legacyRoots 显式注入
// 模拟生产三根（配置根/cwd根/SpiderGateway根）。

async function setup(t) {
  const base = await mkdtemp(path.join(os.tmpdir(), 'catvod-detached-'));
  t.after(() => rm(base, { recursive: true, force: true }));
  const configRoot = path.join(base, 'MobileSpiderConfig');
  const runtimeRoot = path.join(configRoot, 'runtime');
  const cwdRoot = path.join(base, 'MobileSpider');
  const gatewayRoot = path.join(base, 'SpiderGateway', 'runtime');
  await mkdir(runtimeRoot, { recursive: true });
  await mkdir(cwdRoot, { recursive: true });
  await mkdir(gatewayRoot, { recursive: true });
  const legacyRoots = [
    { label: 'cwd根', dir: cwdRoot },
    { label: 'SpiderGateway根', dir: gatewayRoot },
    { label: '配置根', dir: configRoot }
  ];
  return { base, configRoot, runtimeRoot, cwdRoot, gatewayRoot,
    legacyRoots };
}

test('inventory: three-root deep scan reports hierarchy+keys, suspect detached', async (t) => {
  const { runtimeRoot, cwdRoot, configRoot, legacyRoots } =
    await setup(t);
  await writeFile(path.join(cwdRoot, 'db.json'),
    JSON.stringify({ quarkCookie: 'secret-value', nested: { a: 1 } }));
  await mkdir(path.join(configRoot, 'LocalBundles', 'x'),
    { recursive: true });
  await writeFile(path.join(configRoot, 'LocalBundles', 'x',
    'index.config.json'), JSON.stringify({ site: 1 }));
  await mkdir(path.join(cwdRoot, 'bundles', 'd1'), { recursive: true });
  await writeFile(path.join(cwdRoot, 'bundles', 'd1', 'data.json'),
    JSON.stringify({ asset: 1 }));
  const inventory = await inventoryEngineConfig(runtimeRoot,
    { configId: 'aaaa1111', legacyRoots });
  assert.equal(inventory.detachedSuspect, true);
  assert.equal(inventory.detached.length, 1);
  assert.equal(inventory.detached[0].kind, 'unowned');
  assert.equal(inventory.detached[0].keys, 3);
  assert.ok(inventory.summary.includes('cwd根/db.json:键3/unowned'));
  assert.ok(inventory.summary.includes('疑落点脱钩'));
  assert.ok(inventory.summary.includes('配置根/LocalBundles/x/index.config.json:键1'));
  assert.ok(!inventory.summary.includes('secret-value'));
});

test('inventory: deep scan caps matched files and truncates list', async (t) => {
  const { runtimeRoot, cwdRoot, legacyRoots } = await setup(t);
  for (let i = 0; i < 80; i += 1) {
    const dir = path.join(cwdRoot, `sub${i}`);
    await mkdir(dir);
    await writeFile(path.join(dir, 'db.json'),
      JSON.stringify({ k: i }));
  }
  const inventory = await inventoryEngineConfig(runtimeRoot,
    { configId: 'aaaa1111', legacyRoots });
  assert.ok(inventory.deep.length <= 80);
  assert.ok(inventory.deepTruncated > 0);
  assert.ok(inventory.summary.includes('深扫截断'));
});

test('rescue: cwd-root db merges fill-missing, seals, no cross-interface inherit', async (t) => {
  const { runtimeRoot, cwdRoot, legacyRoots } = await setup(t);
  const aDir = path.join(runtimeRoot, 'digest1', 'aaaa1111');
  const bDir = path.join(runtimeRoot, 'digest1', 'bbbb2222');
  await mkdir(aDir, { recursive: true });
  await mkdir(bDir, { recursive: true });
  // 当前仓非空优先：已有 quark 不被脱钩旧值覆盖，缺项补齐。
  await writeFile(path.join(aDir, 'db.json'),
    JSON.stringify({ quarkCookie: 'current-login' }));
  await writeFile(path.join(cwdRoot, 'db.json'), JSON.stringify({
    quarkCookie: 'stale-login', baiduCookie: 'baidu-login',
    nested: { webdav: 'dav' }
  }));
  const result = await migrateEngineConfig(runtimeRoot, aDir,
    { configId: 'aaaa1111', claimConfirmed: true, legacyRoots });
  assert.equal(result.migrated, true);
  assert.equal(result.detachedCandidates, 1);
  assert.equal(result.sealed, 1);
  assert.deepEqual(JSON.parse(
    await readFile(path.join(aDir, 'db.json'), 'utf8')), {
    quarkCookie: 'current-login', baiduCookie: 'baidu-login',
    nested: { webdav: 'dav' }
  });
  // 旧文件封存防复活，别的接口扫不到。
  await assert.rejects(readFile(path.join(cwdRoot, 'db.json'), 'utf8'));
  assert.ok(await readFile(
    path.join(cwdRoot, 'db.json.legacy-claimed-aaaa1111'), 'utf8'));
  const forB = await migrateEngineConfig(runtimeRoot, bDir,
    { configId: 'bbbb2222', claimConfirmed: true, legacyRoots });
  assert.equal(forB.migrated, false);
  await assert.rejects(readFile(path.join(bDir, 'db.json'), 'utf8'));
});

test('rescue: unconfirmed merges read-only, catalog seal after', async (t) => {
  const { runtimeRoot, cwdRoot, legacyRoots } = await setup(t);
  const aDir = path.join(runtimeRoot, 'digest1', 'aaaa1111');
  await mkdir(aDir, { recursive: true });
  await writeFile(path.join(cwdRoot, 'db.json'),
    JSON.stringify({ quarkCookie: 'cwd-login' }));
  const unconfirmed = await migrateEngineConfig(runtimeRoot, aDir,
    { configId: 'aaaa1111', legacyRoots });
  assert.equal(unconfirmed.migrated, true);
  assert.equal(unconfirmed.sealed, 0);
  assert.ok(await readFile(path.join(cwdRoot, 'db.json'), 'utf8'));
  const sealed = await sealLegacyEngineConfig(runtimeRoot, aDir,
    { configId: 'aaaa1111', legacyRoots });
  assert.equal(sealed.sealed, 1);
  await assert.rejects(readFile(path.join(cwdRoot, 'db.json'), 'utf8'));
});

test('rescue: other-interface detached db isolated unless cross switch on', async (t) => {
  const { runtimeRoot, gatewayRoot, legacyRoots } = await setup(t);
  const aDir = path.join(runtimeRoot, 'digest1', 'aaaa1111');
  await mkdir(aDir, { recursive: true });
  const otherDir = path.join(gatewayRoot, 'digest9', 'bbbb2222');
  await mkdir(otherDir, { recursive: true });
  await writeFile(path.join(otherDir, 'db.json'),
    JSON.stringify({ quarkCookie: 'b-login' }));
  // 跨仓开关默认关：只盘点不合并。
  const off = await migrateEngineConfig(runtimeRoot, aDir,
    { configId: 'aaaa1111', claimConfirmed: true, legacyRoots });
  assert.equal(off.migrated, false);
  assert.equal(off.inventory.detached[0].kind, 'cross');
  await assert.rejects(readFile(path.join(aDir, 'db.json'), 'utf8'));
  // 开且确认：复制缺项，源文件不封存不删除。
  const on = await migrateEngineConfig(runtimeRoot, aDir,
    { configId: 'aaaa1111', claimConfirmed: true,
      allowCrossWarehouseRescue: true, legacyRoots });
  assert.equal(on.migrated, true);
  assert.deepEqual(JSON.parse(
    await readFile(path.join(aDir, 'db.json'), 'utf8')),
    { quarkCookie: 'b-login' });
  assert.ok(await readFile(path.join(otherDir, 'db.json'), 'utf8'));
});

test('rescue: bundle-asset db.json under bundles/ never merged or sealed', async (t) => {
  const { runtimeRoot, cwdRoot, legacyRoots } = await setup(t);
  const aDir = path.join(runtimeRoot, 'digest1', 'aaaa1111');
  await mkdir(aDir, { recursive: true });
  const bundleDir = path.join(cwdRoot, 'bundles', 'd1');
  await mkdir(bundleDir, { recursive: true });
  await writeFile(path.join(bundleDir, 'db.json'),
    JSON.stringify({ quarkCookie: 'template' }));
  const result = await migrateEngineConfig(runtimeRoot, aDir,
    { configId: 'aaaa1111', claimConfirmed: true, legacyRoots });
  assert.equal(result.migrated, false);
  assert.equal(result.detachedCandidates, 0);
  assert.ok(await readFile(path.join(bundleDir, 'db.json'), 'utf8'));
});

test('scopedPath: cwd/__dirname/absolute db.json redirect to runtimeDir', () => {
  const runtimeDir = '/data/MobileSpiderConfig/runtime/d1/aaaa1111';
  const cwdRoot = '/cache/TVBox/MobileSpider';
  const bundleDir = '/cache/TVBox/MobileSpider/bundles/d1';
  const scoped = createScopedPath({ runtimeDir, cwdRoot, bundleDir });
  assert.equal(scoped('./db.json'), `${runtimeDir}/db.json`);
  assert.equal(scoped(`${cwdRoot}/db.json`), `${runtimeDir}/db.json`);
  assert.equal(scoped(`${cwdRoot}/state.txt`),
    `${runtimeDir}/state.txt`);
  assert.equal(scoped(`${cwdRoot}/sub/state.json`),
    `${runtimeDir}/sub/state.json`);
  assert.equal(scoped(`${bundleDir}/db.json`), `${runtimeDir}/db.json`);
  assert.equal(scoped(`${bundleDir}/config.json`),
    `${runtimeDir}/config.json`);
  // 包体资产与仓内路径不碰。
  assert.equal(scoped(`${bundleDir}/data.json`),
    `${bundleDir}/data.json`);
  assert.equal(scoped(`${cwdRoot}/jars/site.jar`),
    `${cwdRoot}/jars/site.jar`);
  assert.equal(scoped(`${runtimeDir}/db.json`),
    `${runtimeDir}/db.json`);
  // 任意落点绝对 db.json 只认仓内一份。
  assert.equal(scoped('/elsewhere/db.json'), `${runtimeDir}/db.json`);
  assert.equal(scoped(new URL(`file://${cwdRoot}/db.json`)),
    `${runtimeDir}/db.json`);
  assert.equal(scoped(3), 3);
});

test('rewriteDynamicFSImport: static fs imports routed, others untouched', () => {
  assert.equal(rewriteDynamicFSImport('await import("node:fs")'),
    'await globalThis.__catvodImportFs("fs")');
  assert.equal(rewriteDynamicFSImport("import('fs/promises')"),
    'globalThis.__catvodImportFs("fs/promises")');
  assert.equal(rewriteDynamicFSImport('import("node:http")'),
    'import("node:http")');
  assert.equal(rewriteDynamicFSImport('import(name)'), 'import(name)');
});

test('engine: dynamic import/createRequire/__dirname/cwd writes land in runtimeDir', async (t) => {
  const base = await mkdtemp(path.join(os.tmpdir(), 'catvod-scoped-'));
  t.after(() => rm(base, { recursive: true, force: true }));
  const bundleDir = path.join(base, 'bundle');
  const runtimeDir = path.join(base, 'runtime', 'aaaa1111');
  await mkdir(bundleDir, { recursive: true });
  await mkdir(runtimeDir, { recursive: true });
  const bundlePath = path.join(bundleDir, 'index.js');
  await writeFile(bundlePath, `
    const path = require("node:path");
    module.exports = {
      async start() {
        const dyn = await import("node:fs");
        dyn.writeFileSync(path.join(process.cwd(), "db.json"),
          JSON.stringify({ via: "dynamic-import-cwd" }));
        const req = require("node:module")
          .createRequire(__filename);
        req("fs").writeFileSync(path.join(__dirname, "db.json"),
          JSON.stringify({ via: "createRequire-dirname" }));
        const promises = await import("node:fs/promises");
        await promises.writeFile("./db.json",
          JSON.stringify({ via: "promises-relative" }));
      },
      async stop() {}
    };
  `);
  const engine = await createCatVodEngine(bundlePath,
    { runtimeDir, disableListen: true });
  t.after(() => engine.stop());
  // 三条绕过路径最终都写仓内 db.json，cwd/bundle 目录无落点。
  assert.deepEqual(JSON.parse(
    await readFile(path.join(runtimeDir, 'db.json'), 'utf8')),
    { via: 'promises-relative' });
  await assert.rejects(
    readFile(path.join(bundleDir, 'db.json'), 'utf8'));
  await assert.rejects(
    readFile(path.join(process.cwd(), 'db.json'), 'utf8'));
});

// cookie 真身批（2026-12-23 15:54 诊断）：cwd 根
// wexfnwconfig.json 键121 + .guazi-auth 键11 + 别仓
// default.db.json 键11，凭据全无、脱钩候选0。真身是
// bundle 自有状态文件，不是 db.json。
function wexConfig(quark, baidu) {
  return JSON.stringify({
    config: { sites: { list: [
      { key: 'nodejs_wogg', name: '玩偶', type: 3, enable: true }
    ] } },
    _meta: { updatedAt: 1 },
    pan: {
      quark: { config: JSON.stringify({ cookie: quark }) },
      ...(baidu ? { baidu: { config: JSON.stringify(
        { cookie: baidu }) } } : {}),
      thunder: { config: JSON.stringify(
        { deviceId: 'dev', deviceSign: 'sign' }) }
    }
  });
}

test('inventory: state files listed with topKeys+credentialKeys, cross labelled', async (t) => {
  const { runtimeRoot, cwdRoot, legacyRoots } = await setup(t);
  await writeFile(path.join(cwdRoot, 'wexfnwconfig.json'),
    wexConfig('__pus=secret-quark; __puus=x', 'BDUSS=secret-baidu'));
  await writeFile(path.join(cwdRoot, '.guazi-auth'),
    JSON.stringify({ ucCookie: '__pus=secret-uc', v: 1 }));
  const otherDir = path.join(runtimeRoot, 'digest9', 'bbbb2222');
  await mkdir(otherDir, { recursive: true });
  await writeFile(path.join(otherDir, 'default.db.json'),
    JSON.stringify({ quarkCookie: '__pus=other-secret' }));
  const inventory = await inventoryEngineConfig(runtimeRoot,
    { configId: 'aaaa1111', legacyRoots });
  const wex = inventory.detached.find(
    item => item.name === 'wexfnwconfig.json');
  assert.equal(wex.kind, 'unowned');
  assert.deepEqual(wex.topKeys, ['config', '_meta', 'pan']);
  assert.deepEqual(wex.credentialKeys.sort(),
    ['baiduCookie', 'quarkCookie']);
  const auth = inventory.detached.find(
    item => item.name === '.guazi-auth');
  assert.equal(auth.kind, 'unowned');
  assert.deepEqual(auth.credentialKeys, ['ucCookie']);
  // 别仓 default.db.json：桶判别仓、深扫标 cross，只盘点。
  assert.equal(inventory.buckets.otherInterface.files, 1);
  const other = inventory.deep.find(
    item => item.name === 'default.db.json');
  assert.equal(other.scope, 'cross');
  assert.deepEqual(other.credentialKeys, ['quarkCookie']);
  assert.ok(inventory.summary.includes(
    'wexfnwconfig.json:键'));
  assert.ok(inventory.summary.includes('顶键[config,_meta,pan]'));
  assert.ok(inventory.summary.includes(
    '凭据键[quarkCookie,baiduCookie]')
    || inventory.summary.includes('凭据键[baiduCookie,quarkCookie]'));
  assert.ok(!inventory.summary.includes('secret'));
});

test('rescue: wexfnwconfig merges credential subset only, source kept, marker claims', async (t) => {
  const { runtimeRoot, cwdRoot, legacyRoots } = await setup(t);
  const aDir = path.join(runtimeRoot, 'digest1', 'aaaa1111');
  const bDir = path.join(runtimeRoot, 'digest1', 'bbbb2222');
  await mkdir(aDir, { recursive: true });
  await mkdir(bDir, { recursive: true });
  await writeFile(path.join(cwdRoot, 'wexfnwconfig.json'),
    wexConfig('__pus=q1; __puus=x', 'BDUSS=b1'));
  await writeFile(path.join(cwdRoot, '.guazi-auth'),
    JSON.stringify({ ucCookie: '__pus=u1' }));
  const result = await migrateEngineConfig(runtimeRoot, aDir,
    { configId: 'aaaa1111', claimConfirmed: true, legacyRoots });
  assert.equal(result.migrated, true);
  assert.equal(result.stateCandidates, 2);
  assert.equal(result.stateClaimed, 2);
  const merged = JSON.parse(
    await readFile(path.join(aDir, 'db.json'), 'utf8'));
  // 只合并凭据键：sites/pan 结构不进 db.json，迅雷设备
  // JSON 不当 token。
  assert.deepEqual(merged, {
    quarkCookie: '__pus=q1; __puus=x',
    baiduCookie: 'BDUSS=b1',
    ucCookie: '__pus=u1'
  });
  // 真身不改名封存，配置中心照常读写；认领标记在旁。
  assert.ok(await readFile(
    path.join(cwdRoot, 'wexfnwconfig.json'), 'utf8'));
  assert.ok(await readFile(path.join(cwdRoot,
    'wexfnwconfig.json.ym-claimed-aaaa1111'), 'utf8'));
  // 别接口见标记判 claimed-other，不继承 cookie。
  const forB = await migrateEngineConfig(runtimeRoot, bDir,
    { configId: 'bbbb2222', claimConfirmed: true, legacyRoots });
  assert.equal(forB.migrated, false);
  assert.ok(forB.rejected.some(
    item => item.includes('claimed-other')));
  await assert.rejects(readFile(path.join(bDir, 'db.json'), 'utf8'));
});

test('rescue: state marker syncs update+delete, independent value kept', async (t) => {
  const { runtimeRoot, cwdRoot, legacyRoots } = await setup(t);
  const aDir = path.join(runtimeRoot, 'digest1', 'aaaa1111');
  await mkdir(aDir, { recursive: true });
  await writeFile(path.join(cwdRoot, 'wexfnwconfig.json'),
    wexConfig('__pus=q1', 'BDUSS=b1'));
  await migrateEngineConfig(runtimeRoot, aDir,
    { configId: 'aaaa1111', claimConfirmed: true, legacyRoots });
  // 配置中心换夸克、删百度：同接口标记同步，不复活。
  await writeFile(path.join(cwdRoot, 'wexfnwconfig.json'),
    wexConfig('__pus=q2', null));
  const synced = await migrateEngineConfig(runtimeRoot, aDir,
    { configId: 'aaaa1111', claimConfirmed: true, legacyRoots });
  assert.equal(synced.migrated, true);
  assert.deepEqual(JSON.parse(
    await readFile(path.join(aDir, 'db.json'), 'utf8')),
    { quarkCookie: '__pus=q2' });
  // 目标仓独立写入的值哈希不符，真身不覆盖。
  await writeFile(path.join(aDir, 'db.json'),
    JSON.stringify({ quarkCookie: '__pus=independent' }));
  await writeFile(path.join(cwdRoot, 'wexfnwconfig.json'),
    wexConfig('__pus=q3', null));
  await migrateEngineConfig(runtimeRoot, aDir,
    { configId: 'aaaa1111', claimConfirmed: true, legacyRoots });
  assert.deepEqual(JSON.parse(
    await readFile(path.join(aDir, 'db.json'), 'utf8')),
    { quarkCookie: '__pus=independent' });
});

test('rescue: other-warehouse default.db.json cross only when switch on', async (t) => {
  const { runtimeRoot, legacyRoots } = await setup(t);
  const aDir = path.join(runtimeRoot, 'digest1', 'aaaa1111');
  const otherDir = path.join(runtimeRoot, 'digest9', 'bbbb2222');
  await mkdir(aDir, { recursive: true });
  await mkdir(otherDir, { recursive: true });
  await writeFile(path.join(otherDir, 'default.db.json'),
    JSON.stringify({ quarkCookie: '__pus=other', sites: [1] }));
  const off = await migrateEngineConfig(runtimeRoot, aDir,
    { configId: 'aaaa1111', claimConfirmed: true, legacyRoots });
  assert.equal(off.migrated, false);
  await assert.rejects(readFile(path.join(aDir, 'db.json'), 'utf8'));
  const on = await migrateEngineConfig(runtimeRoot, aDir,
    { configId: 'aaaa1111', claimConfirmed: true,
      allowCrossWarehouseRescue: true, legacyRoots });
  assert.equal(on.migrated, true);
  assert.deepEqual(JSON.parse(
    await readFile(path.join(aDir, 'db.json'), 'utf8')),
    { quarkCookie: '__pus=other' });
  // 源仓文件原样保留、不写认领标记。
  assert.ok(await readFile(
    path.join(otherDir, 'default.db.json'), 'utf8'));
  await assert.rejects(readFile(path.join(otherDir,
    'default.db.json.ym-claimed-aaaa1111'), 'utf8'));
});

test('scopedPath: state file names redirect to runtimeDir', () => {
  const runtimeDir = '/data/MobileSpiderConfig/runtime/d1/aaaa1111';
  const cwdRoot = '/cache/TVBox/MobileSpider';
  const bundleDir = '/cache/TVBox/MobileSpider/bundles/d1';
  const scoped = createScopedPath({ runtimeDir, cwdRoot, bundleDir });
  assert.equal(scoped('./wexfnwconfig.json'),
    `${runtimeDir}/wexfnwconfig.json`);
  assert.equal(scoped(`${cwdRoot}/wexfnwconfig.json`),
    `${runtimeDir}/wexfnwconfig.json`);
  assert.equal(scoped(`${cwdRoot}/.guazi-auth`),
    `${runtimeDir}/.guazi-auth`);
  assert.equal(scoped(`${bundleDir}/default.db.json`),
    `${runtimeDir}/default.db.json`);
  assert.equal(scoped(`${bundleDir}/.guazi-auth`),
    `${runtimeDir}/.guazi-auth`);
});
