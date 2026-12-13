import assert from "node:assert/strict";
import test from "node:test";
import { parseCatVodQuarkEpisode, resolveCatVodCloudPlayer } from "../src/catvod-cloud-player.mjs";

function descriptor(overrides = {}) {
  return { providerId: "quark", shareId: "fixture-share", fileId: "fixture-file", name: "movie.mp4",
    playToken: JSON.stringify({ fid: "fixture-file", shareFidToken: "fixture-file-token",
      shareId: "fixture-share", stoken: "fixture-share-token", fileName: "movie.mp4" }),
    mode: "original", quality: "original", ...overrides };
}
const encode = (value, encoding = "base64") => Buffer.from(JSON.stringify(value)).toString(encoding);

test("CatVod Quark contract accepts both base64 variants and preserves playback mode", () => {
  for (const encoding of ["base64", "base64url"]) {
    for (const mode of ["original", "speed"]) {
      const parsed = parseCatVodQuarkEpisode(encode(descriptor({ mode, quality: mode }), encoding));
      assert.equal(parsed.mode, mode);
      assert.deepEqual(parsed.file, { provider: "quark", shareId: "fixture-share", fileId: "fixture-file",
        fileToken: "fixture-file-token", stoken: "fixture-share-token", fileName: "movie.mp4" });
    }
  }
});

test("CatVod Quark contract does not intercept ordinary media or other cloud providers", async () => {
  for (const id of ["https://media.example.test/movie.mp4", "opaque-episode", encode([]),
    encode(null), encode(descriptor({ providerId: "uc" })), encode({ provider: "quark" }),
    encode(descriptor()) + "\n", encode(descriptor()) + " "] ) {
    assert.equal(parseCatVodQuarkEpisode(id), null);
    assert.equal(await resolveCatVodCloudPlayer({ id }, {}, () => assert.fail("Unexpected fetch")), null);
  }
});

test("CatVod Quark contract rejects malformed and inconsistent episodes before network access", async () => {
  const original = descriptor();
  const token = JSON.parse(original.playToken);
  for (const value of [descriptor({ playToken: "invalid" }), descriptor({ playToken: "null" }),
    descriptor({ playToken: "[]" }), descriptor({ fileId: "other" }), descriptor({ shareId: "other" }),
    descriptor({ mode: "unknown" }), descriptor({ playToken: JSON.stringify({ ...token, stoken: "" }) }),
    descriptor({ playToken: JSON.stringify({ ...token, fileName: "movie\r\n.mp4" }) }),
    descriptor({ playToken: JSON.stringify({ ...token, fid: "x".repeat(257) }) })]) {
    const id = encode(value);
    assert.throws(() => parseCatVodQuarkEpisode(id), { code: "INVALID_CLOUD_EPISODE" });
    await assert.rejects(resolveCatVodCloudPlayer({ id }, { quarkCookie: "__pus=fixture-cookie-value" },
      () => assert.fail("Unexpected fetch")), { code: "INVALID_CLOUD_EPISODE" });
  }
});

test("Missing Quark Cookie produces an actionable authentication error without executing a bundle", async () => {
  await assert.rejects(resolveCatVodCloudPlayer({ id: encode(descriptor()) }, {},
    () => assert.fail("Unexpected fetch")), { code: "CLOUD_AUTH_REQUIRED", status: 401 });
});

test("Expired Quark Cookie is distinguished from missing credentials", async () => {
  await assert.rejects(resolveCatVodCloudPlayer({ id: encode(descriptor()) },
    { quarkCookie: "__pus=fixture-expired-value" }, async (url, options) => {
      assert.equal(new URL(url).hostname, "drive-pc.quark.cn");
      assert.equal(options.headers.cookie, "__pus=fixture-expired-value");
      return new Response(null, { status: 401 });
    }), { code: "CLOUD_AUTH_REQUIRED", message: /夸克登录已失效，请在 TVBox 网盘设置中更新 Cookie/ });
});

test("Quark playback failures do not return upstream private diagnostics", async () => {
  await assert.rejects(resolveCatVodCloudPlayer({ id: encode(descriptor()) },
    { quarkCookie: "__pus=fixture-cookie-value" }, async () => {
      throw new Error("https://private.example.test/?token=fixture-private Cookie=fixture-secret");
    }), (error) => {
      assert.equal(error.code, "CLOUD_PLAYBACK_FAILED");
      assert.doesNotMatch(error.message, /private\.example|fixture-private|fixture-secret/);
      return true;
    });
});

test("Baidu episodes require Baidu cookie and resolve via sharedownload", async () => {
  const id = encode({ providerId: "baidu", shareId: "fixture-share", fileId: "123",
    playToken: JSON.stringify({ fsId: "123", uk: "fixture-owner", pwd: "" }),
    mode: "original" });
  await assert.rejects(resolveCatVodCloudPlayer({ id }, { quarkCookie: "q" },
    () => assert.fail("no fetch without baidu cookie")),
    { code: "CLOUD_AUTH_REQUIRED", status: 401 });
  const calls = [];
  const result = await resolveCatVodCloudPlayer({ id },
    { baiduCookie: "BDUSS=fixture-value-long" }, async (url, options) => {
      calls.push(String(url));
      assert.equal(options.headers.cookie, "BDUSS=fixture-value-long");
      if (String(url).includes("tplconfig")) {
        return Response.json({ data: { sign: "s", timestamp: 1, shareid: 9, uk: 8 } });
      }
      return Response.json({ list: [{ dlink: "https://d.pcs.baidu.com/file/x" }] });
    });
  assert.equal(result.url, "https://d.pcs.baidu.com/file/x");
  assert.equal(result.header.Cookie, "BDUSS=fixture-value-long");
  assert.equal(calls.length, 2);
});

test("Baidu tplconfig uses surl from token, not numeric shareId, and reports errno", async () => {
  const id = encode({ providerId: "baidu", shareId: "123456789", fileId: "42",
    playToken: JSON.stringify({ fsId: "42", surl: "abcXYZ", uk: "7", pwd: "" }) });
  const calls = [];
  await assert.rejects(resolveCatVodCloudPlayer({ id },
    { baiduCookie: "BDUSS=fixture-value-long" }, async (url) => {
      calls.push(String(url));
      return Response.json({ errno: -9, data: {} });
    }), { code: "CLOUD_PLAYBACK_FAILED",
      message: /分享签名未取到）（tplconfig HTTP 200，errno -9，凭据长 \d+，键 1（BDUSS）/ });
  assert.match(calls[0], /tplconfig\?surl=abcXYZ&/);
});

test("Baidu missing fsId is not misreported as missing signature", async () => {
  const id = encode({ providerId: "baidu", shareId: "s", fileId: "",
    playToken: JSON.stringify({ surl: "abc" }) });
  await assert.rejects(resolveCatVodCloudPlayer({ id },
    { baiduCookie: "BDUSS=fixture-value-long" },
    () => assert.fail("no fetch without fsId")),
    { message: /缺少文件 id/ });
});

test("Quark cookie wrapped by engine scan (<md5>=__pus=...) is unwrapped before use", async () => {
  const wrapped = `${"a".repeat(32)}=__pus=fixture-cookie-value; __puus=fixture-puus-value`;
  await assert.rejects(resolveCatVodCloudPlayer({ id: encode(descriptor()) },
    { quarkCookie: wrapped }, async (url, options) => {
      assert.equal(options.headers.cookie,
        "__pus=fixture-cookie-value; __puus=fixture-puus-value");
      return new Response(null, { status: 401 });
    }), { code: "CLOUD_AUTH_REQUIRED",
      message: /share\/sharepage\/detail HTTP 401，凭据长 \d+，键 2（__pus,__puus）/ });
});

test("Baidu verify runs despite stale BDCLND, errno 112 refetches sign, dlink uses client UA", async () => {
  const id = encode({ providerId: "baidu", shareId: "123456789", fileId: "42",
    playToken: JSON.stringify({ fsId: "42", surl: "abcXYZ", uk: "7", pwd: "wxyz" }) });
  const calls = [];
  let downloads = 0;
  const result = await resolveCatVodCloudPlayer({ id },
    { baiduCookie: "BDUSS=fixture-value-long; BDCLND=stale-sekey" },
    async (url, options) => {
      const text = String(url);
      calls.push(text);
      if (text.includes("/share/verify")) {
        assert.match(String(options.body), /pwd=wxyz/);
        return new Response(JSON.stringify({ errno: 0 }),
          { headers: { "content-type": "application/json",
                       "set-cookie": "BDCLND=fresh-sekey; Path=/" } });
      }
      if (text.includes("tplconfig")) {
        return Response.json({ data: { sign: "s", timestamp: 1, shareid: 9, uk: 8 } });
      }
      downloads += 1;
      assert.match(String(options.body), /fresh-sekey/);
      if (downloads === 1) return Response.json({ errno: 112 });
      return Response.json({ list: [{ dlink: "https://d.pcs.baidu.com/file/y" }] });
    });
  assert.equal(result.url, "https://d.pcs.baidu.com/file/y");
  assert.equal(result.header["User-Agent"], "pan.baidu.com");
  assert.equal(calls.filter(c => c.includes("/share/verify")).length, 1);
  assert.equal(calls.filter(c => c.includes("tplconfig")).length, 2);
  assert.equal(downloads, 2);
});
