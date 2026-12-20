import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import { NodeBundleCache } from "../src/node-bundle-cache.mjs";
import {
  compatStartConfig,
  loadBundleStartConfig,
  siblingConfigPath
} from "../src/catvod-runner.mjs";

const bundle = "globalThis.fixture = true;";
const configSource = "module.exports = { default: {"
  + " wogg: { urls: [\"https://wogg.example\"] },"
  + " tgsou: { url: \"https://tg.example\" } } };";
const entry = "https://source.example/luyett/index.js.md5";

function makeCache(directory, fetchValue) {
  return new NodeBundleCache({
    nodeBundleCacheDir: directory,
    nodeBundleAllowedURLs: [entry, entry.slice(0, -4)],
    nodeBundleAllowHTTP: false,
    nodeBundleAllowPrivateNetwork: true,
    nodeBundleMaxBytes: 1024 * 1024,
    nodeBundleDownloadTimeoutMs: 1000,
    fetchValue
  });
}

test("sibling index.config.js loads as start config sections", async (t) => {
  const directory = await mkdtemp(path.join(os.tmpdir(), "sibling-config-"));
  t.after(() => rm(directory, { recursive: true, force: true }));
  const configPath = path.join(directory, "index.config.js");
  await writeFile(configPath, configSource);
  const loaded = await loadBundleStartConfig(configPath);
  assert.deepEqual(loaded.wogg.urls, ["https://wogg.example"]);
  const merged = compatStartConfig({ pans: { list: [] }, ...loaded });
  assert.deepEqual(merged.wogg.urls, ["https://wogg.example"]);
  assert.deepEqual(merged.muou, {});
  assert.equal(structuredClone(merged).tgsou.url, "https://tg.example");
  assert.equal(siblingConfigPath("/x/index.js"), "/x/index.config.js");
  assert.equal(await loadBundleStartConfig("/x/missing.config.js"), null);
});

test("remote bundle resolve pairs sibling config with md5 check", async (t) => {
  const directory = await mkdtemp(path.join(os.tmpdir(), "sibling-config-"));
  t.after(() => rm(directory, { recursive: true, force: true }));
  const bundleMD5 = createHash("md5").update(bundle).digest("hex");
  const configMD5 = createHash("md5").update(configSource).digest("hex");
  const cache = makeCache(directory, async (url) => {
    if (url.pathname.endsWith("/index.js.md5")) return new Response(bundleMD5);
    if (url.pathname.endsWith("/index.config.js.md5")) {
      return new Response(configMD5);
    }
    if (url.pathname.endsWith("/index.config.js")) {
      return new Response(configSource);
    }
    if (url.pathname.endsWith("/index.js")) return new Response(bundle);
    return new Response(null, { status: 404 });
  });
  const artifact = await cache.resolve(entry);
  assert.ok(artifact.configPath?.endsWith(".config.js"));
  assert.equal(await readFile(artifact.configPath, "utf8"), configSource);
  const loaded = await loadBundleStartConfig(artifact.configPath);
  assert.deepEqual(loaded.wogg.urls, ["https://wogg.example"]);
});

test("missing sibling config degrades to bundle only", async (t) => {
  const directory = await mkdtemp(path.join(os.tmpdir(), "sibling-config-"));
  t.after(() => rm(directory, { recursive: true, force: true }));
  const bundleMD5 = createHash("md5").update(bundle).digest("hex");
  const cache = makeCache(directory, async (url) => {
    if (url.pathname.endsWith("/index.js.md5")) return new Response(bundleMD5);
    if (url.pathname.endsWith("/index.js")) return new Response(bundle);
    return new Response(null, { status: 404 });
  });
  const artifact = await cache.resolve(entry);
  assert.equal(artifact.configPath, undefined);
  assert.equal(await readFile(artifact.path, "utf8"), bundle);
});
