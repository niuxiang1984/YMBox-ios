import assert from "node:assert/strict";
import { once } from "node:events";
import { mkdtemp, rm } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import test from "node:test";
import { CatVodManager } from "../src/catvod-manager.mjs";

async function setup(t) {
  const root = await mkdtemp(path.join(os.tmpdir(), "catvod-config-test-"));
  const manager = new CatVodManager({
    nodeBundleRuntimeDir: root,
    workerTimeoutMs: 2000,
    catVodIdleMs: 60000,
    catVodMaxSessions: 1,
    workerMaxLineBytes: 1024 * 1024,
  });
  t.after(async () => {
    const exited = [...manager.sessions.values()]
      .filter(session => !session.closed)
      .map(session => once(session.process, "close"));
    manager.close();
    await Promise.all(exited);
    await rm(root, { recursive: true, force: true });
  });
  const artifact = {
    path: fileURLToPath(new URL("../fixtures/fake-catvod-config.js", import.meta.url)),
    digest: "config",
  };
  return ext => manager.invoke(artifact, { key: "config", api: "/spider/config/3", ext }, "home", { filter: true });
}

test("legacy provider initialization supplies an empty guest cookie", async t => {
  const invoke = await setup(t);
  assert.equal((await invoke("guest")).list[0].vod_id, "guest");
});

test("switching route extension A to B to A restores A initialization", async t => {
  const invoke = await setup(t);
  assert.equal((await invoke("A")).list[0].vod_id, "A");
  assert.equal((await invoke("B")).list[0].vod_id, "B");
  assert.equal((await invoke("A")).list[0].vod_id, "A");
});

test("failed initialization invalidates the previous route configuration", async t => {
  const invoke = await setup(t);
  assert.equal((await invoke("A")).list[0].vod_id, "A");
  await assert.rejects(invoke("fail"), /fixture init failed/);
  assert.equal((await invoke("A")).list[0].vod_id, "A");
});

test("init 404 is treated as no init and marked initialized", async t => {
  const invoke = await setup(t);
  // Continues to the action instead of failing the site, and
  // the init count staying at 1 proves the second invoke did
  // not retry init.
  assert.equal((await invoke("noinit404")).list[0].vod_id, "noinit404:1");
  assert.equal((await invoke("noinit404")).list[0].vod_id, "noinit404:1");
});

test("init 站点或接口不存在 error is treated as no init", async t => {
  const invoke = await setup(t);
  // Both shapes: an HTTP error body carrying the phrase in
  // `error`, and a thrown error carrying it in the message.
  assert.equal((await invoke("noinitmsg")).list[0].vod_id, "noinitmsg:1");
  assert.equal((await invoke("noinitmsg")).list[0].vod_id, "noinitmsg:1");
  assert.equal((await invoke("noinitthrow")).list[0].vod_id, "noinitthrow:2");
});

test("other init HTTP errors still throw and stay uninitialized", async t => {
  const invoke = await setup(t);
  await assert.rejects(invoke("fail500"), /HTTP 500/);
  // Not marked initialized: the retry runs init and fails again
  // instead of slipping through to the action.
  await assert.rejects(invoke("fail500"), /HTTP 500/);
});
