import assert from "node:assert/strict";
import test from "node:test";
import { loadConfig } from "../src/config.mjs";
import { createGateway } from "../src/server.mjs";
import { readRawWarehouseCredentials } from "../src/catvod-manager.mjs";
import { mkdtemp, mkdir, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";

function episode(mode = "original") {
  return Buffer.from(JSON.stringify({ providerId: "quark", shareId: "fixture-share", fileId: "fixture-file",
    mode, playToken: JSON.stringify({ shareId: "fixture-share", fid: "fixture-file", stoken: "fixture-token",
      shareFidToken: "fixture-file-token", fileName: "movie.mp4" }) })).toString("base64");
}

async function setup(t, options = {}) {
  const observed = { requests: [], sourceCalls: 0, saves: 0, folders: 0, rootPages: [], folderName: null, savedFiles: [] };
  const gateway = createGateway(loadConfig({ token: "fixture-gateway", cloudConfig: {
    quarkCookie: options.missingCookie ? "" : "__pus=fixture-cookie-value"
  } }), {
    nodeBundleCache: { resolve: async () => ({ path: "fixture", digest: "fixture" }) },
    catVod: { invoke: async () => { observed.sourceCalls += 1;
      if (options.sourceError) throw new Error(options.sourceError);
      return options.sourceResult || { url: "", message: "source has no cookie" }; }, close() {} },
    fetchValue: async (rawURL, request) => {
      const url = new URL(rawURL);
      assert.ok(["drive-pc.quark.cn", "drive.quark.cn"].includes(url.hostname),
        "Only Quark receives account credentials");
      assert.equal(request.headers.cookie, observed.expectedCookie
        || "__pus=fixture-cookie-value");
      observed.requests.push(url.pathname);
      if (options.expired) return new Response(null, { status: 401 });
      if (url.pathname.endsWith("/share/sharepage/detail")) {
        if (options.rotatePuus) {
          observed.expectedCookie =
            "__pus=fixture-cookie-value; __puus=fixture-rotated-puus";
          return new Response(JSON.stringify({ data: { list: [{
            fid: "fixture-file", share_fid_token: "fixture-fresh-file-token",
            file_name: "movie.mp4", size: 10 * 1024 * 1024 }] } }),
            { headers: { "content-type": "application/json",
              "set-cookie": "__puus=fixture-rotated-puus; Path=/; HttpOnly" } });
        }
        return Response.json({ data: { list: options.missingFile ? [] : [{
          fid: "fixture-file", share_fid_token: "fixture-fresh-file-token", file_name: "movie.mp4", size: 10 * 1024 * 1024
        }] } });
      }
      if (url.pathname.endsWith("/file/sort")) {
        if (url.searchParams.get("pdir_fid") !== "0") return Response.json({ data: { list: observed.savedFiles } });
        const page = Number(url.searchParams.get("_page"));
        observed.rootPages.push(page);
        if ((options.cacheSecondPage && observed.folderName && page === 1) || options.fullRoot) {
          return Response.json({ metadata: { _total: options.fullRoot ? 100000 : 201 }, data: { list:
            Array.from({ length: 200 }, (_, i) => ({ dir: 1, fid: `fixture-other-${i}`, file_name: `other-${i}` }))
          } });
        }
        return Response.json({ data: { list: observed.folderName ? [{ dir: 1, fid: "fixture-cache", file_name: observed.folderName }] : [] } });
      }
      if (url.pathname.endsWith("/file")) {
        observed.folders += 1;
        observed.folderName = JSON.parse(request.body).file_name;
        assert.doesNotMatch(observed.folderName, /fixture-cookie/);
        return Response.json({ data: { fid: "fixture-cache" } });
      }
      if (url.pathname.endsWith("/share/sharepage/save")) {
        observed.saves += 1;
        assert.deepEqual(JSON.parse(request.body).fid_token_list, ["fixture-fresh-file-token"]);
        return Response.json({ data: { task_id: "fixture-task" } });
      }
      if (url.pathname.endsWith("/task")) {
        observed.savedFiles = [{ fid: "fixture-saved-file", file_name: "movie.mp4", size: 10 * 1024 * 1024 }];
        return Response.json({ data: { save_as: { save_as_top_fids: ["fixture-saved-file"] } } });
      }
      if (url.pathname.endsWith("/file/download")) {
        if (options.sizeLimit) return Response.json({ code: 23018, message: "upstream diagnostic must be hidden" }, { status: options.sizeLimit });
        return Response.json({ data: [{ fid: "fixture-saved-file", download_url: "https://media.quark.cn/original.mp4" }] });
      }
      if (url.pathname.endsWith("/file/v2/play")) return Response.json({ data: { video_list: [{
        resolution: "high", video_info: { url: "https://video.example.test/transcode.m3u8" }
      }] } });
      assert.fail("Unexpected fixture operation");
    }
  });
  await new Promise(resolve => gateway.server.listen(0, "127.0.0.1", resolve));
  t.after(() => gateway.close());
  return { observed, play: async (mode = "original", verifyResource = false, id = episode(mode)) => {
    const response = await fetch(`http://127.0.0.1:${gateway.server.address().port}/v1/spider/invoke`, {
      method: "POST", headers: { "content-type": "application/json", authorization: "Bearer fixture-gateway" },
      body: JSON.stringify({ version: 1, action: "player", site: {
        key: "fixture", api: "/spider/wogg/3", jar: "https://example.test/index.js.md5", ext: ""
      }, arguments: { flag: "fixture", id, vipFlags: [], verifyResource } })
    });
    return { status: response.status, body: await response.json() };
  } };
}

test("CatVod Quark playback falls back to saved credentials only when the source returns no URL", async t => {
  const { play, observed } = await setup(t);
  const result = await play();
  assert.equal(result.status, 200);
  assert.equal(result.body.url, "https://media.quark.cn/original.mp4");
  assert.equal(result.body.header.cookie, "__pus=fixture-cookie-value");
  assert.equal(observed.sourceCalls, 1);
  assert.equal(observed.saves, 1);
});

test("availability checks do not transfer cloud files or send account credentials", async t => {
  const { play, observed } = await setup(t);
  const result = await play("original", true);
  assert.equal(result.status, 200);
  assert.equal(result.body.verification, "needs-playback");
  assert.equal(observed.sourceCalls, 0);
  assert.equal(observed.saves, 0);
  assert.deepEqual(observed.requests, []);
});

test("CatVod speed mode uses transcode quality options without leaking Cookie to another media host", async t => {
  const { play, observed } = await setup(t);
  const result = await play("speed");
  assert.equal(result.status, 200);
  assert.equal(result.body.url, "https://video.example.test/transcode.m3u8");
  assert.equal(result.body.header.cookie, undefined);
  assert.equal(result.body.qualityOptions[0].name, "高清");
  assert.equal(observed.requests.some(p => p.endsWith("/file/download")), false);
  assert.equal(observed.sourceCalls, 1);
});

for (const status of [400, 200]) {
  test(`Quark size restriction over HTTP ${status} falls back without saving a second copy`, async t => {
    const { play, observed } = await setup(t, { sizeLimit: status });
    const result = await play();
    assert.equal(result.status, 200);
    assert.equal(result.body.url, "https://video.example.test/transcode.m3u8");
    assert.equal(result.body.playbackNotice, "quark-original-size-limit");
    assert.equal(observed.saves, 1);
    assert.equal(observed.sourceCalls, 1);
  });
}

test("A missing credential or rejected Quark request is reported after source and fallback both fail", async t => {
  for (const options of [{ missingCookie: true }, { expired: true }]) {
    const { play, observed } = await setup(t, options);
    const result = await play();
    assert.equal(result.status, 401);
    assert.equal(result.body.code, "CLOUD_AUTH_REQUIRED");
    assert.equal(observed.sourceCalls, 1);
    assert.equal(observed.saves, 0);
  }
});

test("A file no longer in the share never starts an account write or leaks diagnostics", async t => {
  const { play, observed } = await setup(t, { missingFile: true });
  const result = await play();
  assert.equal(result.status, 502);
  assert.equal(result.body.code, "CLOUD_PLAYBACK_FAILED");
  assert.equal(observed.saves, 0);
  assert.equal(observed.sourceCalls, 1);
  assert.doesNotMatch(JSON.stringify(result.body), /fixture-cookie|fixture-token/);
});

test("Concurrent playback of one CatVod file reuses its isolated copy without deletion", async t => {
  const { play, observed } = await setup(t);
  const results = await Promise.all([play("speed"), play("speed")]);
  assert.equal(results.every(result => result.status === 200), true);
  assert.equal(observed.saves, 1);
  assert.equal(observed.requests.some(p => p.endsWith("/file/delete")), false);
});

test("User changes in a CatVod cache folder are preserved and cannot play a different file", async t => {
  const { play, observed } = await setup(t);
  assert.equal((await play("speed")).status, 200);
  observed.savedFiles[0].file_name = "unrelated.mp4";
  const second = await play("speed");
  assert.equal(second.status, 502);
  assert.equal(second.body.code, "CLOUD_PLAYBACK_FAILED");
  assert.equal(observed.saves, 1);
  assert.equal(observed.savedFiles[0].file_name, "unrelated.mp4");
  assert.equal(observed.requests.some(p => p.endsWith("/file/delete")), false);
});

test("A cache folder beyond the first root page is reused instead of duplicated", async t => {
  const { play, observed } = await setup(t, { cacheSecondPage: true });
  assert.equal((await play("speed")).status, 200);
  assert.equal((await play("speed")).status, 200);
  assert.deepEqual(observed.rootPages, [1, 1, 2]);
  assert.equal(observed.folders, 1);
  assert.equal(observed.saves, 1);
});

test("An exhausted cache search fails without creating another account folder", async t => {
  const { play, observed } = await setup(t, { fullRoot: true });
  assert.equal((await play("speed")).status, 502);
  assert.equal(observed.rootPages.length, 100);
  assert.equal(observed.folders, 0);
  assert.equal(observed.saves, 0);
});

test("Quark __puus rotation via Set-Cookie persists instead of throwing on read-only credentials", async t => {
  const { play, observed } = await setup(t, { rotatePuus: true });
  const result = await play();
  assert.equal(result.status, 200);
  assert.equal(result.body.url, "https://media.quark.cn/original.mp4");
  assert.equal(result.body.header.cookie,
    "__pus=fixture-cookie-value; __puus=fixture-rotated-puus");
  assert.equal(observed.saves, 1);
  // Second invoke reuses the rotated cookie without a fresh rotation.
  const second = await play();
  assert.equal(second.status, 200);
});

test("Cat source cloud playback is returned untouched without gateway requests", async t => {
  const sourceResult = { parse: 0, jx: 0,
    url: "http://127.0.0.1:9988/proxy/fixture?pst=fixture",
    header: { "User-Agent": "source-ua", Cookie: "source-cookie" } };
  const { play, observed } = await setup(t, { sourceResult });
  const result = await play();
  assert.equal(result.status, 200);
  assert.deepEqual(result.body, sourceResult);
  assert.equal(observed.sourceCalls, 1);
  assert.deepEqual(observed.requests, []);
  assert.equal(observed.saves, 0);
});

test("Cat source failure falls back and both diagnostics are reported on rejection", async t => {
  const { play, observed } = await setup(t, {
    sourceError: "夸克转存失败 https://private.example.test/?token=fixture-secret",
    expired: true
  });
  const result = await play();
  assert.equal(result.status, 401);
  assert.equal(result.body.code, "CLOUD_AUTH_REQUIRED");
  assert.match(result.body.message, /夸克请求被拒/);
  assert.match(result.body.message, /猫源原样解析：夸克转存失败 \[链接\]/);
  assert.doesNotMatch(result.body.message, /fixture-secret|重新登录|登录已失效/);
  assert.equal(observed.sourceCalls, 1);
});

test("Cat source Baidu playback is returned untouched without gateway requests", async t => {
  const sourceResult = { parse: 0, jx: 0,
    url: "http://127.0.0.1:9988/proxy/baidu-fixture",
    header: { "User-Agent": "pan.baidu.com" } };
  const { play, observed } = await setup(t, { sourceResult });
  const baiduID = Buffer.from(JSON.stringify({ providerId: "baidu",
    shareId: "fixture-share", fileId: "42",
    playToken: JSON.stringify({ fsId: "42", surl: "abcXYZ", uk: "7" }) })).toString("base64");
  const result = await play("original", false, baiduID);
  assert.equal(result.status, 200);
  assert.deepEqual(result.body, sourceResult);
  assert.equal(observed.sourceCalls, 1);
  assert.deepEqual(observed.requests, []);
});

test("Raw warehouse read takes db.json quarkCookie verbatim, not longest candidate", async () => {
  const root = await mkdtemp(path.join(os.tmpdir(), "ym-raw-warehouse-"));
  const digest = "a".repeat(64);
  const configId = "b".repeat(32);
  const dir = path.join(root, digest, configId);
  await mkdir(dir, { recursive: true });
  const rawPair = "__pus=raw-pus-value; __puus=raw-puus-value";
  await writeFile(path.join(dir, "db.json"), JSON.stringify({
    quarkCookie: rawPair,
    nested: { quarkCookie: "__pus=nested-longer-pus-value; __puus=nested-longer-puus; ctoken=x" },
    pan: { baidu: { config: JSON.stringify({ cookie: "BDUSS=raw-bduss-value" }) } }
  }));
  const raw = await readRawWarehouseCredentials(root, digest, configId);
  assert.equal(raw.values.quarkCookie, rawPair);
  assert.equal(raw.sources.quarkCookie, "quarkCookie");
  assert.equal(raw.values.baiduCookie, "BDUSS=raw-bduss-value");
  assert.equal(await readRawWarehouseCredentials(root, digest, "c".repeat(32)), null);
  assert.equal(await readRawWarehouseCredentials(root, "../etc", configId), null);
});

test("Raw warehouse read prefers spider rotated store keyed by md5(cookie)", async () => {
  // Spider init loads {"/quark/<md5(config cookie)>": rotated}
  // and keeps splicing fresh __puus there; the config original
  // never updates and its __puus expires in ~3h (push 31004).
  const { createHash } = await import("node:crypto");
  const root = await mkdtemp(path.join(os.tmpdir(), "ym-raw-rotated-"));
  const digest = "f".repeat(64);
  const configId = "1".repeat(32);
  const dir = path.join(root, digest, configId);
  await mkdir(dir, { recursive: true });
  const base = "_UP_X=1; __pus=base-pus-value; __puus=stale-puus-value";
  const rotated = "_UP_X=1; __pus=base-pus-value; __puus=fresh-puus-value";
  const ckey = createHash("md5").update(base).digest("hex");
  await writeFile(path.join(dir, "db.json"), JSON.stringify({
    quarkCookie: base,
    [`/quark/${ckey}`]: rotated,
    // Another account's rotated store must never be borrowed.
    [`/quark/${"0".repeat(32)}`]: "__pus=other-pus; __puus=other-puus",
    ucCookie: "__pus=uc-base-pus; __puus=uc-stale-puus",
    uc: { cookie: JSON.stringify({
      [createHash("md5").update("__pus=uc-base-pus; __puus=uc-stale-puus")
        .digest("hex")]: "__pus=uc-base-pus; __puus=uc-fresh-puus"
    }) }
  }));
  const raw = await readRawWarehouseCredentials(root, digest, configId);
  assert.equal(raw.values.quarkCookie, rotated);
  assert.equal(raw.sources.quarkCookie, "quarkCookie+轮换仓");
  assert.equal(raw.values.ucCookie, "__pus=uc-base-pus; __puus=uc-fresh-puus");
  assert.equal(raw.sources.ucCookie, "ucCookie+轮换仓");
});

test("Rotated store found in sibling state file via normalized md5 variant", async () => {
  // 2026-12-26 device: direct read same value, no +轮换仓 —
  // rotation may live outside db.json and/or keyed by the
  // spider-normalized cookie md5, not the raw string md5.
  const { createHash } = await import("node:crypto");
  const root = await mkdtemp(path.join(os.tmpdir(), "ym-raw-rotated-sibling-"));
  const digest = "a".repeat(64);
  const configId = "2".repeat(32);
  const dir = path.join(root, digest, configId);
  await mkdir(dir, { recursive: true });
  const base = "__pus=sib-pus;__puus=stale-puus;ctoken=x";
  const normalized = "__pus=sib-pus; __puus=stale-puus; ctoken=x";
  const rotated = "__pus=sib-pus; __puus=fresh-puus; ctoken=x";
  const ckey = createHash("md5").update(normalized).digest("hex");
  await writeFile(path.join(dir, "db.json"),
    JSON.stringify({ quarkCookie: base }));
  await writeFile(path.join(dir, "wexfnwconfig.json"), JSON.stringify({
    [`/quark/${ckey}`]: rotated,
    // Same key shape, different __pus: never borrow.
    [`/quark/${"3".repeat(32)}`]: "__pus=other; __puus=other-fresh"
  }));
  const raw = await readRawWarehouseCredentials(root, digest, configId);
  assert.equal(raw.values.quarkCookie, rotated);
  assert.equal(raw.sources.quarkCookie, "quarkCookie+轮换仓");
});

test("Push credentials come from current warehouse db.json raw value over host cloudConfig", async t => {
  const root = await mkdtemp(path.join(os.tmpdir(), "ym-raw-push-"));
  const digest = "d".repeat(64);
  const configId = "e".repeat(32);
  const dir = path.join(root, digest, configId);
  await mkdir(dir, { recursive: true });
  const rawPair = "__pus=warehouse-raw-pus; __puus=warehouse-raw-puus";
  await writeFile(path.join(dir, "db.json"),
    JSON.stringify({ quarkCookie: rawPair }));
  const seenCookies = [];
  const gateway = createGateway(loadConfig({
    token: "fixture-gateway",
    nodeBundleRuntimeDir: root,
    cloudConfig: { quarkCookie: "_UP_X=1; ctoken=host-ctoken; __pus=host-pus-value; __puus=host-puus-value" }
  }), {
    nodeBundleCache: { resolve: async () => ({ path: "fixture", digest }) },
    catVod: { invoke: async () => ({ url: "" }), close() {} },
    fetchValue: async (rawURL, request) => {
      const url = new URL(rawURL);
      seenCookies.push(request.headers.cookie || "");
      if (url.pathname.endsWith("/share/sharepage/detail")) {
        return Response.json({ data: { list: [{
          fid: "fixture-file", share_fid_token: "fixture-fresh-file-token",
          file_name: "movie.mp4", size: 10 * 1024 * 1024 }] } });
      }
      if (url.pathname.endsWith("/file/sort")) {
        return Response.json({ data: { list: [] } });
      }
      if (url.pathname.endsWith("/file")) {
        return Response.json({ data: { fid: "fixture-cache" } });
      }
      if (url.pathname.endsWith("/share/sharepage/save")) {
        return Response.json({ data: { task_id: "fixture-task" } });
      }
      if (url.pathname.endsWith("/task")) {
        return Response.json({ data: { save_as: { save_as_top_fids: ["saved-file"] } } });
      }
      if (url.pathname.endsWith("/file/download")) {
        return Response.json({ data: [{ fid: "saved-file",
          download_url: "https://media.quark.cn/original.mp4" }] });
      }
      assert.fail(`Unexpected ${url}`);
    }
  });
  await new Promise(resolve => gateway.server.listen(0, "127.0.0.1", resolve));
  t.after(() => gateway.close());
  const response = await fetch(
    `http://127.0.0.1:${gateway.server.address().port}/v1/spider/invoke`, {
      method: "POST",
      headers: { "content-type": "application/json",
        authorization: "Bearer fixture-gateway" },
      body: JSON.stringify({ version: 1, action: "player", configId,
        site: { key: "fixture", api: "/spider/wogg/3",
          jar: "https://example.test/index.js.md5", ext: "" },
        arguments: { flag: "fixture", id: episode(), vipFlags: [] } })
    });
  const body = await response.json();
  assert.equal(response.status, 200);
  assert.ok(seenCookies.length > 0);
  assert.ok(seenCookies.every(cookie => cookie === rawPair),
    `sent cookies must be the warehouse raw value, got ${seenCookies[0]}`);
  // Source comparison is lengths/key names only, never values.
  assert.match(body.diagnostic || "", /直读仓db\.json quarkCookie\(quarkCookie\)原始长\d+键2\[__pus,__puus\] 主机长\d+键4\[_UP_X,ctoken,__pus,__puus\] 异值/);
  assert.doesNotMatch(body.diagnostic || "", /warehouse-raw|host-pus/);
});
