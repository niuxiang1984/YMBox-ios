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
      assert.ok(["drive-pc.quark.cn", "drive.quark.cn"]
        .includes(new URL(url).hostname));
      assert.equal(options.headers.cookie, "__pus=fixture-expired-value");
      return Response.json({ code: 31004 }, { status: 401 });
    }), { code: "CLOUD_AUTH_REQUIRED",
      message: /夸克请求被拒（share\/sharepage\/detail HTTP 401，code 31004，已试drive-pc·全量 HTTP 401 code 31004，凭据长/ });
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
      if (String(url).includes("d.pcs.baidu.com")) {
        // 并行探活：多形态同时发（含无 Range 形态），任一 206 即胜出。
        assert.ok(options.headers.Range === undefined
          || options.headers.Range === "bytes=0-1023");
        return new Response("x", { status: 206,
          headers: { "content-type": "video/mp4" } });
      }
      assert.equal(options.headers.cookie, "BDUSS=fixture-value-long");
      if (String(url).includes("tplconfig")) {
        return Response.json({ data: { sign: "s", timestamp: 1, shareid: 9, uk: 8 } });
      }
      return Response.json({ list: [{ dlink: "https://d.pcs.baidu.com/file/x" }] });
    });
  assert.equal(result.url, "https://d.pcs.baidu.com/file/x");
  assert.equal(result.localProxy, false);
  assert.match(result.diagnostic,
    /分享直链 百度直链探活 胜出=\S+ 探活耗时\d+ms（并行\d+形态）｜.*206@d\.pcs\.baidu\.com video\/mp4 胜出/);
  // tplconfig + sharedownload + 并行探活（胜出即返回，不等其余形态）。
  assert.ok(calls.length >= 3);
});

test("Baidu dlink probe races shapes in parallel, slow first shape does not block", async () => {
  const id = encode({ providerId: "baidu", shareId: "123456789", fileId: "42",
    playToken: JSON.stringify({ fsId: "42", surl: "abcXYZ", uk: "7", pwd: "" }) });
  const startedAt = Date.now();
  const result = await resolveCatVodCloudPlayer({ id },
    { baiduCookie: "BDUSS=fixture-value-long; STOKEN=fixture-stoken" },
    async (url, options) => {
      const text = String(url);
      if (text.includes("tplconfig")) {
        return Response.json({ data: { sign: "s", timestamp: 1, shareid: 9, uk: 8 } });
      }
      if (text.includes("sharedownload")) {
        return Response.json({ list: [{ dlink: "https://d.pcs.baidu.com/file/slow" }] });
      }
      // 首形态（netdisk+BDUSS）慢拒，其余形态立即 206：
      // 串行探活要等满首形态，并行应立即以快形态胜出。
      if (options.headers.Cookie === "BDUSS=fixture-value-long"
          && /^netdisk;/.test(options.headers["User-Agent"])) {
        await new Promise(resolve => setTimeout(resolve, 600));
        return new Response(null, { status: 403,
          headers: { "content-type": "application/json" } });
      }
      return new Response("x", { status: 206,
        headers: { "content-type": "video/mp4" } });
    });
  assert.equal(result.localProxy, false);
  assert.doesNotMatch(result.diagnostic, /胜出=netdisk\+BDUSS/);
  assert.ok(Date.now() - startedAt < 500,
    `parallel probe took ${Date.now() - startedAt}ms`);
});

test("Baidu dlink probe all-rejected reports every shape and asks for local proxy", async () => {
  const id = encode({ providerId: "baidu", shareId: "123456789", fileId: "42",
    playToken: JSON.stringify({ fsId: "42", surl: "abcXYZ", uk: "7", pwd: "" }) });
  const result = await resolveCatVodCloudPlayer({ id },
    { baiduCookie: "BDUSS=fixture-value-long; STOKEN=fixture-stoken" },
    async (url, options) => {
      const text = String(url);
      if (text.includes("tplconfig")) {
        return Response.json({ data: { sign: "s", timestamp: 1, shareid: 9, uk: 8 } });
      }
      if (text.includes("sharedownload")) {
        return Response.json({ list: [{ dlink: "https://d.pcs.baidu.com/file/y?sign=fixture-sign" }] });
      }
      // 探活：首形态先 302 到 CDN 再 403，其余形态网络错误。
      assert.equal(options.redirect, "manual");
      if (text.includes("d.pcs.baidu.com")
          && options.headers.Cookie === "BDUSS=fixture-value-long") {
        return new Response(null, { status: 302,
          headers: { location: "https://cdn.example.test/y?token=fixture-secret" } });
      }
      if (text.includes("cdn.example.test")) {
        return Response.json({ errno: -6 }, { status: 403 });
      }
      throw Object.assign(new TypeError("fetch failed"),
        { cause: { code: "CERT_HAS_EXPIRED" } });
    });
  // 全拒仍回默认头（本地代理转发时用），并标记走本地代理。
  assert.equal(result.localProxy, true);
  assert.match(result.header["User-Agent"], /^netdisk;/);
  assert.equal(result.header.Cookie, "BDUSS=fixture-value-long");
  assert.match(result.diagnostic, /胜出=无（全拒，走本地代理）/);
  assert.match(result.diagnostic,
    /netdisk\+BDUSS 302@d\.pcs\.baidu\.com→403@cdn\.example\.test application\/json/);
  assert.match(result.diagnostic, /pan\+全量Cookie 错误 TypeError\/CERT_HAS_EXPIRED/);
  assert.match(result.diagnostic, /netdisk无Cookie 错误/);
  // 诊断不夹带 dlink 签名/重定向 token/Cookie 值。
  assert.doesNotMatch(result.diagnostic, /fixture-sign|fixture-secret|fixture-value|fixture-stoken/);
});

test("Baidu sharedownload errno 118 falls back to transfer + filemetas", async () => {
  const id = encode({ providerId: "baidu", shareId: "123456789", fileId: "42",
    playToken: JSON.stringify({ fsId: "42", surl: "abcXYZ", uk: "7", pwd: "wxyz" }) });
  const calls = [];
  const result = await resolveCatVodCloudPlayer({ id },
    { baiduCookie: "BDUSS=fixture-value-long; STOKEN=fixture-stoken; BDCLND=sekey%2Bvalue" },
    async (url) => {
      const text = String(url);
      calls.push(text);
      if (text.includes("share/verify")) return Response.json({ errno: 0 });
      if (text.includes("tplconfig")) {
        return Response.json({ errno: 0, data: { sign: "s", timestamp: 1, shareid: 9, uk: 8 } });
      }
      if (text.includes("sharedownload")) return Response.json({ errno: 118 });
      if (text.includes("gettemplatevariable")) {
        return Response.json({ result: { bdstoken: "fixture-bdstoken" } });
      }
      if (text.includes("share/transfer")) {
        assert.match(text, /shareid=9&from=8&sekey=sekey%2Bvalue/);
        return Response.json({ errno: 0, extra: { list: [{ to_fs_id: 99 }] } });
      }
      if (text.includes("d.pcs.baidu.com")) {
        return new Response("x", { status: 206,
          headers: { "content-type": "video/mp4" } });
      }
      if (text.includes("filemetas")) {
        return Response.json({ errno: 0, list: [{ dlink: "https://d.pcs.baidu.com/file/y" }] });
      }
      assert.fail(`unexpected ${text}`);
    });
  assert.equal(result.url, "https://d.pcs.baidu.com/file/y");
  assert.ok(calls.some(call => call.includes("share/transfer")));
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
      message: /分享签名未取到）（tplconfig HTTP 200，errno -9，凭据长\d+\/键1/ });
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
      // First (PC) form carries the unwrapped cookie; auth retries strip
      // the possibly-stale __puus.
      assert.ok([
        "__pus=fixture-cookie-value; __puus=fixture-puus-value",
        "__pus=fixture-cookie-value"
      ].includes(options.headers.cookie));
      return new Response(null, { status: 401 });
    }), { code: "CLOUD_AUTH_REQUIRED",
      message: /share\/sharepage\/detail HTTP 401，已试drive-pc·全量 HTTP 401\/drive-pc·去__puus HTTP 401\/drive·全量 HTTP 401，凭据长\d+\/键2 __pus长\d+ __puus长\d+/ });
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
      if (text.includes("d.pcs.baidu.com")) {
        return new Response("x", { status: 206,
          headers: { "content-type": "video/mp4" } });
      }
      downloads += 1;
      assert.match(String(options.body), /fresh-sekey/);
      if (downloads === 1) return Response.json({ errno: 112 });
      return Response.json({ list: [{ dlink: "https://d.pcs.baidu.com/file/y" }] });
    });
  assert.equal(result.url, "https://d.pcs.baidu.com/file/y");
  assert.match(result.header["User-Agent"], /^netdisk;/);
  assert.equal(calls.filter(c => c.includes("/share/verify")).length, 1);
  assert.equal(calls.filter(c => c.includes("tplconfig")).length, 2);
  assert.equal(downloads, 2);
});

test("Quark stale __puus recovers via stripped-cookie retry and drops it", async () => {
  const credentials = { quarkCookie: "__pus=fixture-cookie-value; __puus=stale-puus" };
  const sortCookies = [];
  const result = await resolveCatVodCloudPlayer({ id: encode(descriptor()) },
    credentials, async (url, options) => {
      const text = String(url);
      assert.match(options.headers["user-agent"], /quark-cloud-drive\/2\.5\.20/);
      // Spider shape (QuarkApi.getHeaders): drive-pc host,
      // pr/fr only, referer with trailing slash, content-type
      // on every call incl. GET, no Accept header.
      assert.equal(new URL(text).hostname, "drive-pc.quark.cn");
      assert.doesNotMatch(text, /uc_param_str=/);
      assert.equal(options.headers.referer, "https://pan.quark.cn/");
      assert.equal(options.headers["content-type"], "application/json");
      assert.equal(options.headers.accept, undefined);
      if (text.includes("/share/sharepage/detail")) {
        return Response.json({ data: { list: [{ fid: "fixture-file",
          share_fid_token: "fixture-fresh-token", file_name: "movie.mp4",
          size: 10 * 1024 * 1024 }] } });
      }
      if (text.includes("/file/sort")) {
        sortCookies.push(options.headers.cookie);
        if (options.headers.cookie.includes("__puus=stale-puus")) {
          return Response.json({ code: 31004 }, { status: 401 });
        }
        return Response.json({ data: { list: [] } });
      }
      if (new URL(text).pathname.endsWith("/file")) {
        return Response.json({ data: { fid: "fixture-dir" } });
      }
      if (text.includes("/share/sharepage/save")) {
        return Response.json({ data: { task_id: "fixture-task" } });
      }
      if (text.includes("/task")) {
        return Response.json({ data: { save_as: { save_as_top_fids: ["saved-file"] } } });
      }
      if (text.includes("/file/download")) {
        return Response.json({ data: [{ fid: "saved-file",
          download_url: "https://dl.quark.cn/movie.mp4" }] });
      }
      throw new Error(`unexpected ${text}`);
    });
  assert.equal(result.url, "https://dl.quark.cn/movie.mp4");
  assert.ok(sortCookies.some(cookie => !cookie.includes("__puus")));
  assert.equal(credentials.quarkCookie, "__pus=fixture-cookie-value");
});

test("Quark all forms 31004 recovers via config refresh without __puus", async () => {
  // Stored __puus is the pre-rotation original (expired ~3h);
  // server re-issues only on a __puus-less GET config
  // (AList #9596), never on file/sort itself.
  const credentials = {
    quarkCookie: "_UP_X=1; __pus=fixture-cookie-value; __puus=stale-puus"
  };
  const configCookies = [];
  const result = await resolveCatVodCloudPlayer({ id: encode(descriptor()) },
    credentials, async (url, options) => {
      const text = String(url);
      if (text.includes("/share/sharepage/detail")) {
        return Response.json({ data: { list: [{ fid: "fixture-file",
          share_fid_token: "fixture-file-token", file_name: "movie.mp4",
          size: 10 * 1024 * 1024 }] } });
      }
      if (text.includes("/config")) {
        configCookies.push(options.headers.cookie);
        assert.doesNotMatch(options.headers.cookie, /__puus=/);
        return new Response(JSON.stringify({ code: 0, data: {} }), {
          headers: { "content-type": "application/json",
            "set-cookie": "__puus=fresh-puus-value; Path=/; HttpOnly" }
        });
      }
      if (text.includes("/file/sort")) {
        if (!options.headers.cookie.includes("__puus=fresh-puus-value")) {
          return Response.json({ code: 31004 }, { status: 401 });
        }
        return Response.json({ data: { list: [] } });
      }
      if (new URL(text).pathname.endsWith("/file")) {
        return Response.json({ data: { fid: "fixture-dir" } });
      }
      if (text.includes("/share/sharepage/save")) {
        return Response.json({ data: { task_id: "fixture-task" } });
      }
      if (text.includes("/task")) {
        return Response.json({ data: { save_as: { save_as_top_fids: ["saved-file"] } } });
      }
      if (text.includes("/file/download")) {
        return Response.json({ data: [{ fid: "saved-file",
          download_url: "https://dl.quark.cn/movie.mp4" }] });
      }
      throw new Error(`unexpected ${text}`);
    });
  assert.equal(result.url, "https://dl.quark.cn/movie.mp4");
  assert.equal(configCookies.length, 1);
  assert.match(credentials.quarkCookie, /__puus=fresh-puus-value/);
  assert.ok(credentials.__cloudPanSteps
    .some(step => step.includes("config刷新") && step.includes("重发__puus长")));
});

test("Quark full web cookie goes verbatim first, minimal pair is next rung", async () => {
  // 2026-12-26: extracted credential carried 14 web keys and
  // file/sort rejected every form on the drive host while the
  // spider (drive-pc, cookie verbatim) plays. Spider shape
  // leads: full cookie as stored; minimal pair only after an
  // auth rejection.
  const full = "_UP_FIXTURE_=1; ctoken=fixture-ctoken; "
    + "__pus=fixture-cookie-value; __kp=fixture-kp; "
    + "__uid=fixture-uid; __puus=fixture-puus-value";
  const sortCookies = [];
  const result = await resolveCatVodCloudPlayer({ id: encode(descriptor()) },
    { quarkCookie: full }, async (url, options) => {
      const text = String(url);
      if (text.includes("/share/sharepage/detail")) {
        return Response.json({ data: { list: [{ fid: "fixture-file",
          share_fid_token: "fixture-file-token", file_name: "movie.mp4",
          size: 10 * 1024 * 1024 }] } });
      }
      if (text.includes("/file/sort")) {
        sortCookies.push(options.headers.cookie);
        if (options.headers.cookie.includes("_UP_")) {
          return Response.json({ code: 31004 }, { status: 401 });
        }
        return Response.json({ data: { list: [] } });
      }
      if (new URL(text).pathname.endsWith("/file")) {
        return Response.json({ data: { fid: "fixture-dir" } });
      }
      if (text.includes("/share/sharepage/save")) {
        return Response.json({ data: { task_id: "fixture-task" } });
      }
      if (text.includes("/task")) {
        return Response.json({ data: { save_as: { save_as_top_fids: ["saved-file"] } } });
      }
      if (text.includes("/file/download")) {
        return Response.json({ data: [{ fid: "saved-file",
          download_url: "https://dl.quark.cn/movie.mp4" }] });
      }
      throw new Error(`unexpected ${text}`);
    });
  assert.equal(result.url, "https://dl.quark.cn/movie.mp4");
  assert.ok(sortCookies.length > 1);
  assert.equal(sortCookies[0], full);
  assert.equal(sortCookies[1],
    "__pus=fixture-cookie-value; __puus=fixture-puus-value");
});

test("Baidu tplconfig errno 2 retries without BDUSS session, not auth failure", async () => {
  const id = encode({ providerId: "baidu", shareId: "123456789", fileId: "42",
    playToken: JSON.stringify({ fsId: "42", surl: "abcXYZ", uk: "7", pwd: "wxyz" }) });
  const tplCookies = [];
  const result = await resolveCatVodCloudPlayer({ id },
    { baiduCookie: "BDUSS=fixture-value-long; BDCLND=fresh-sekey" },
    async (url, options) => {
      const text = String(url);
      if (text.includes("/share/verify")) return Response.json({ errno: 0 });
      if (text.includes("tplconfig")) {
        tplCookies.push(options.headers.cookie);
        if (options.headers.cookie.includes("BDUSS")) {
          return Response.json({ errno: 2, data: {} });
        }
        return Response.json({ data: { sign: "s", timestamp: 1, shareid: 9, uk: 8 } });
      }
      return Response.json({ list: [{ dlink: "https://d.pcs.baidu.com/file/z" }] });
    });
  assert.equal(result.url, "https://d.pcs.baidu.com/file/z");
  assert.equal(tplCookies.length, 2);
  assert.equal(tplCookies[1], "BDCLND=fresh-sekey");
});

test("Baidu tplconfig errno 2 on every shape is playback failure, not login expiry", async () => {
  const id = encode({ providerId: "baidu", shareId: "123456789", fileId: "42",
    playToken: JSON.stringify({ fsId: "42", surl: "abcXYZ", uk: "7", pwd: "" }) });
  await assert.rejects(resolveCatVodCloudPlayer({ id },
    { baiduCookie: "BDUSS=fixture-value-long; BDCLND=sekey" },
    async () => Response.json({ errno: 2, data: {} })),
    { code: "CLOUD_PLAYBACK_FAILED",
      message: /tplconfig HTTP 200，errno 2，verify|已试surl HTTP 200 errno 2\/去BDUSS HTTP 200 errno 2\/shareid\+uk HTTP 200 errno 2\/surl异形 HTTP 200 errno 2/ });
});

test("Quark duplicated web-cookie key sets stay verbatim, minimal pair takes first set", async () => {
  // Web cookie shape: two __kp/__kps/__ktd/__puus groups.
  // Longest/last-wins dedupe spliced pairs across groups;
  // verbatim full first, minimal pair from the first group.
  const full = "__kp=kp-one; __kps=kps-one; __ktd=ktd-one; "
    + "__pus=pus-first-value; __puus=puus-first-value; "
    + "__kp=kp-two-longer; __kps=kps-two; __ktd=ktd-two; "
    + "__puus=puus-second-value-longer; ctoken=fixture-ctoken";
  const sortCookies = [];
  const result = await resolveCatVodCloudPlayer({ id: encode(descriptor()) },
    { quarkCookie: full }, async (url, options) => {
      const text = String(url);
      if (text.includes("/share/sharepage/detail")) {
        return Response.json({ data: { list: [{ fid: "fixture-file",
          share_fid_token: "fixture-file-token", file_name: "movie.mp4",
          size: 10 * 1024 * 1024 }] } });
      }
      if (text.includes("/file/sort")) {
        sortCookies.push(options.headers.cookie);
        if (options.headers.cookie.includes("ctoken")) {
          return Response.json({ code: 31004 }, { status: 401 });
        }
        return Response.json({ data: { list: [] } });
      }
      if (new URL(text).pathname.endsWith("/file")) {
        return Response.json({ data: { fid: "fixture-dir" } });
      }
      if (text.includes("/share/sharepage/save")) {
        return Response.json({ data: { task_id: "fixture-task" } });
      }
      if (text.includes("/task")) {
        return Response.json({ data: { save_as: { save_as_top_fids: ["saved-file"] } } });
      }
      if (text.includes("/file/download")) {
        return Response.json({ data: [{ fid: "saved-file",
          download_url: "https://dl.quark.cn/movie.mp4" }] });
      }
      throw new Error(`unexpected ${text}`);
    });
  assert.equal(result.url, "https://dl.quark.cn/movie.mp4");
  assert.equal(sortCookies[0], full);
  assert.equal(sortCookies[1],
    "__pus=pus-first-value; __puus=puus-first-value");
});

test("Quark auth rejection retries same form with Set-Cookie fresh __puus, then drive host", async () => {
  const attempts = [];
  const result = await resolveCatVodCloudPlayer({ id: encode(descriptor()) },
    { quarkCookie: "__pus=fixture-cookie-value; __puus=stale-puus" },
    async (url, options) => {
      const text = String(url);
      const host = new URL(text).hostname;
      if (text.includes("/share/sharepage/detail")) {
        return Response.json({ data: { list: [{ fid: "fixture-file",
          share_fid_token: "fixture-file-token", file_name: "movie.mp4",
          size: 10 * 1024 * 1024 }] } });
      }
      if (text.includes("/file/sort")) {
        attempts.push(`${host} ${options.headers.cookie}`);
        if (host === "drive-pc.quark.cn"
            && options.headers.cookie.includes("__puus=stale-puus")) {
          return new Response(JSON.stringify({ code: 31004 }), {
            status: 401,
            headers: { "content-type": "application/json",
              "set-cookie": "__puus=fresh-puus-value; Path=/; HttpOnly" } });
        }
        if (host === "drive-pc.quark.cn") {
          return Response.json({ code: 31004 }, { status: 401 });
        }
        return Response.json({ data: { list: [] } });
      }
      if (new URL(text).pathname.endsWith("/file")) {
        return Response.json({ data: { fid: "fixture-dir" } });
      }
      if (text.includes("/share/sharepage/save")) {
        return Response.json({ data: { task_id: "fixture-task" } });
      }
      if (text.includes("/task")) {
        return Response.json({ data: { save_as: { save_as_top_fids: ["saved-file"] } } });
      }
      if (text.includes("/file/download")) {
        return Response.json({ data: [{ fid: "saved-file",
          download_url: "https://dl.quark.cn/movie.mp4" }] });
      }
      throw new Error(`unexpected ${text}`);
    });
  assert.equal(result.url, "https://dl.quark.cn/movie.mp4");
  // Fresh __puus retried immediately on drive-pc before the
  // stripped/drive rungs; drive host eventually succeeds.
  assert.match(attempts[1], /drive-pc\.quark\.cn .*__puus=fresh-puus-value/);
  assert.ok(attempts.some(attempt => attempt.startsWith("drive.quark.cn ")));
});
