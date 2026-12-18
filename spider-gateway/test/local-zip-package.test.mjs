import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { mkdir, mkdtemp, readFile, rm, stat, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import { deflateRawSync } from "node:zlib";
import { NodeBundleCache } from "../src/node-bundle-cache.mjs";
import { crc32 } from "../src/local-zip-package.mjs";

// 手写最小 zip（store/deflate），不引第三方库，与解压器同口径。
function makeZip(files) {
  const locals = [];
  const centrals = [];
  let offset = 0;
  for (const [name, content] of Object.entries(files)) {
    const nameBuffer = Buffer.from(name, "utf8");
    const data = Buffer.from(content, "utf8");
    const compressed = deflateRawSync(data);
    const crc = crc32(data);
    const local = Buffer.alloc(30);
    local.writeUInt32LE(0x04034b50, 0);
    local.writeUInt16LE(20, 4);
    local.writeUInt16LE(0x0800, 6); // UTF-8 文件名
    local.writeUInt16LE(8, 8); // deflate
    local.writeUInt32LE(crc, 14);
    local.writeUInt32LE(compressed.length, 18);
    local.writeUInt32LE(data.length, 22);
    local.writeUInt16LE(nameBuffer.length, 26);
    locals.push(local, nameBuffer, compressed);

    const central = Buffer.alloc(46);
    central.writeUInt32LE(0x02014b50, 0);
    central.writeUInt16LE(20, 4);
    central.writeUInt16LE(20, 6);
    central.writeUInt16LE(0x0800, 8);
    central.writeUInt16LE(8, 10);
    central.writeUInt32LE(crc, 16);
    central.writeUInt32LE(compressed.length, 20);
    central.writeUInt32LE(data.length, 24);
    central.writeUInt16LE(nameBuffer.length, 28);
    central.writeUInt32LE(offset, 42);
    centrals.push(central, nameBuffer);
    offset += local.length + nameBuffer.length + compressed.length;
  }
  const directory = Buffer.concat(centrals);
  const eocd = Buffer.alloc(22);
  eocd.writeUInt32LE(0x06054b50, 0);
  eocd.writeUInt16LE(Object.keys(files).length, 8);
  eocd.writeUInt16LE(Object.keys(files).length, 10);
  eocd.writeUInt32LE(directory.length, 12);
  eocd.writeUInt32LE(offset, 16);
  return Buffer.concat([...locals, directory, eocd]);
}

function makeCache(localBundleDir) {
  return new NodeBundleCache({
    nodeBundleCacheDir: path.join(localBundleDir, "bundles"),
    nodeBundleAllowedURLs: [],
    nodeBundleMaxBytes: 1024 * 1024,
    nodeBundleDownloadTimeoutMs: 1000,
    localBundleDir
  });
}

const sha256 = (buffer) =>
  createHash("sha256").update(buffer).digest("hex");

async function setup(t) {
  const dir = await mkdtemp(path.join(os.tmpdir(), "local-zip-test-"));
  t.after(() => rm(dir, { recursive: true, force: true }));
  return dir;
}

test("zip package extracts engine dir and resolves entry index.js", async (t) => {
  const dir = await setup(t);
  const zip = makeZip({
    "猫源包/index.js": "const config = require('./index.config.js');",
    "猫源包/index.config.js": "module.exports = {};",
    "猫源包/lib/util.js": "module.exports = 1;",
    "__MACOSX/._index.js": "junk"
  });
  await writeFile(path.join(dir, "猫源包.zip"), zip);
  const digest = sha256(zip);
  const reference =
    `local-bundle://${encodeURIComponent("猫源包.zip")}?sha256=${digest}`;

  const artifact = await makeCache(dir).resolve(reference);
  assert.equal(artifact.digest, digest);
  assert.equal(artifact.path,
    path.join(dir, ".packages", digest, "index.js"));
  assert.equal(await readFile(artifact.path, "utf8"),
    "const config = require('./index.config.js');");
  assert.equal(
    await readFile(path.join(dir, ".packages", digest, "lib/util.js"),
      "utf8"),
    "module.exports = 1;");
  // 缺 package.json 补 commonjs；SHA 副本按 .zip 保管。
  assert.deepEqual(
    JSON.parse(await readFile(
      path.join(dir, ".packages", digest, "package.json"), "utf8")),
    { type: "commonjs" });
  assert.deepEqual(
    await readFile(path.join(dir, ".sha256", `${digest}.zip`)), zip);

  // 再次解析复用已解压目录（清单齐全不重解）。
  const again = await makeCache(dir).resolve(reference);
  assert.equal(again.path, artifact.path);
});

test("zip without engine dir is rejected with remedy", async (t) => {
  const dir = await setup(t);
  const zip = makeZip({ "index.js": "module.exports = {};" });
  await writeFile(path.join(dir, "bad.zip"), zip);
  await assert.rejects(
    makeCache(dir).resolve(
      `local-bundle://bad.zip?sha256=${sha256(zip)}`),
    (error) => error?.code === "LOCAL_ZIP_INVALID"
      && /index\.config\.js/.test(error.message));
});

test("zip path traversal entry is rejected", async (t) => {
  const dir = await setup(t);
  const zip = makeZip({
    "index.js": "x",
    "index.config.js": "y",
    "../escape.js": "z"
  });
  await writeFile(path.join(dir, "evil.zip"), zip);
  await assert.rejects(
    makeCache(dir).resolve(
      `local-bundle://evil.zip?sha256=${sha256(zip)}`),
    (error) => error?.code === "LOCAL_ZIP_INVALID");
  await assert.rejects(stat(path.join(dir, "..", "escape.js")));
});

test("corrupt zip entry fails CRC check", async (t) => {
  const dir = await setup(t);
  const zip = makeZip({
    "index.js": "globalThis.fixture = 'ok';",
    "index.config.js": "module.exports = {};"
  });
  const corrupt = Buffer.from(zip);
  // 中央目录首条目 CRC 字段改坏。
  const central = corrupt.indexOf(Buffer.from([0x50, 0x4b, 0x01, 0x02]));
  corrupt[central + 16] ^= 0xff;
  await writeFile(path.join(dir, "corrupt.zip"), corrupt);
  await assert.rejects(
    makeCache(dir).resolve(
      `local-bundle://corrupt.zip?sha256=${sha256(corrupt)}`),
    (error) => error?.code === "LOCAL_ZIP_INVALID"
      && /校验失败/.test(error.message));
});

test("missing named zip is restored from SHA copy", async (t) => {
  const dir = await setup(t);
  const zip = makeZip({
    "index.js": "globalThis.fixture = 'saved';",
    "index.config.js": "module.exports = {};"
  });
  const digest = sha256(zip);
  await mkdir(path.join(dir, ".sha256"), { recursive: true });
  await writeFile(path.join(dir, ".sha256", `${digest}.zip`), zip);

  const artifact = await makeCache(dir).resolve(
    `local-bundle://${encodeURIComponent("本地包.zip")}?sha256=${digest}`);
  assert.equal(artifact.digest, digest);
  assert.deepEqual(
    await readFile(path.join(dir, "本地包.zip")), zip);
  assert.equal(await readFile(artifact.path, "utf8"),
    "globalThis.fixture = 'saved';");
});
