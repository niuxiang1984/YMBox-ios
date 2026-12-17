import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { mkdir, mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import { NodeBundleCache } from "../src/node-bundle-cache.mjs";

function makeCache(localBundleDir) {
  return new NodeBundleCache({
    nodeBundleCacheDir: path.join(localBundleDir, "bundles"),
    nodeBundleAllowedURLs: [],
    nodeBundleMaxBytes: 1024 * 1024,
    nodeBundleDownloadTimeoutMs: 1000,
    localBundleDir
  });
}

const sha256 = (text) =>
  createHash("sha256").update(text).digest("hex");

test("local-bundle identifier resolves in current container and seeds SHA copy", async (t) => {
  const dir = await mkdtemp(path.join(os.tmpdir(), "local-bundle-test-"));
  t.after(() => rm(dir, { recursive: true, force: true }));
  const bundle = "globalThis.fixture = 'music';";
  await writeFile(path.join(dir, "聚合音乐.js"), bundle);
  const digest = sha256(bundle);
  const reference =
    `local-bundle://${encodeURIComponent("聚合音乐.js")}?sha256=${digest}`;

  const artifact = await makeCache(dir).resolve(reference);
  assert.equal(artifact.path, path.join(dir, "聚合音乐.js"));
  assert.equal(artifact.digest, digest);
  assert.equal(
    await readFile(path.join(dir, ".sha256", `${digest}.js`), "utf8"),
    bundle);
});

test("missing named file is restored from SHA copy", async (t) => {
  const dir = await mkdtemp(path.join(os.tmpdir(), "local-bundle-test-"));
  t.after(() => rm(dir, { recursive: true, force: true }));
  const bundle = "globalThis.fixture = 'saved';";
  const digest = sha256(bundle);
  await mkdir(path.join(dir, ".sha256"), { recursive: true });
  await writeFile(path.join(dir, ".sha256", `${digest}.js`), bundle);

  const artifact = await makeCache(dir).resolve(
    `local-bundle://${encodeURIComponent("喜马拉雅听书.js")}?sha256=${digest}`);
  assert.equal(artifact.path, path.join(dir, "喜马拉雅听书.js"));
  assert.equal(await readFile(artifact.path, "utf8"), bundle);
});

test("overwritten named file falls back to saved SHA version", async (t) => {
  const dir = await mkdtemp(path.join(os.tmpdir(), "local-bundle-test-"));
  t.after(() => rm(dir, { recursive: true, force: true }));
  const saved = "globalThis.fixture = 'old';";
  const digest = sha256(saved);
  await mkdir(path.join(dir, ".sha256"), { recursive: true });
  await writeFile(path.join(dir, ".sha256", `${digest}.js`), saved);
  await writeFile(path.join(dir, "聚合音乐.js"), "globalThis.fixture = 'new';");

  const artifact = await makeCache(dir).resolve(
    `local-bundle://${encodeURIComponent("聚合音乐.js")}?sha256=${digest}`);
  assert.equal(artifact.digest, digest);
  assert.equal(await readFile(artifact.path, "utf8"), saved);
});

test("legacy absolute path falls back to current container by file name", async (t) => {
  const dir = await mkdtemp(path.join(os.tmpdir(), "local-bundle-test-"));
  t.after(() => rm(dir, { recursive: true, force: true }));
  const bundle = "globalThis.fixture = 'legacy';";
  await writeFile(path.join(dir, "聚合音乐.js"), bundle);
  const legacy = "file:///var/mobile/Containers/Data/Application/"
    + "OLD-UUID/Library/Application%20Support/TVBox/"
    + "MobileSpiderConfig/LocalBundles/"
    + encodeURIComponent("聚合音乐.js");

  const artifact = await makeCache(dir).resolve(legacy);
  assert.equal(artifact.path, path.join(dir, "聚合音乐.js"));
  assert.equal(artifact.digest, sha256(bundle));
});

test("missing local bundle reports re-import remedy", async (t) => {
  const dir = await mkdtemp(path.join(os.tmpdir(), "local-bundle-test-"));
  t.after(() => rm(dir, { recursive: true, force: true }));
  await assert.rejects(
    makeCache(dir).resolve(
      `local-bundle://${encodeURIComponent("聚合音乐.js")}?sha256=${"0".repeat(64)}`),
    (error) => error?.code === "LOCAL_BUNDLE_MISSING");
});
