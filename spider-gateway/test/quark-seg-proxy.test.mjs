import assert from "node:assert/strict";
import test from "node:test";
import {
  fetchQuarkSegment,
  forwardedSegHeaders,
  isQuarkSegURL
} from "../src/quark-seg-proxy.mjs";

test("quark seg whitelist only https quark segment shapes", () => {
  assert.equal(isQuarkSegURL(
    "https://v.example.quark.cn/qv/abc/seg1.ts?sign=1"), true);
  assert.equal(isQuarkSegURL(
    "https://video-h.quark.cn/qv/abc/media.m3u8?sign=1"), false);
  assert.equal(isQuarkSegURL(
    "http://v.example.quark.cn/qv/abc/seg1.ts"), false);
  assert.equal(isQuarkSegURL(
    "https://cdn.example.com/seg1.ts"), false);
  assert.equal(isQuarkSegURL(
    "https://quark.cn.evil.com/seg1.ts"), false);
  assert.equal(isQuarkSegURL("not a url"), false);
});

test("forwarded headers keep original trio only", () => {
  assert.deepEqual(forwardedSegHeaders({
    Cookie: "a=1",
    Referer: "https://pan.quark.cn/",
    "User-Agent": "Mozilla/5.0",
    Authorization: "Bearer secret",
    "X-Custom": "drop",
    Cookie2: "drop"
  }), {
    cookie: "a=1",
    referer: "https://pan.quark.cn/",
    "user-agent": "Mozilla/5.0"
  });
  assert.deepEqual(forwardedSegHeaders({
    Cookie: "a=1\r\nInjected: 1"
  }), {});
});

test("fetchQuarkSegment single pull returns upstream status and body", async () => {
  let calls = 0;
  const result = await fetchQuarkSegment({
    url: "https://v.example.quark.cn/qv/abc/seg1.ts?sign=1",
    headers: { Cookie: "a=1" }
  }, async (url, init) => {
    calls += 1;
    assert.equal(init.headers.cookie, "a=1");
    return new Response(Buffer.from([0x47, 0x40]), {
      status: 200,
      headers: { "content-type": "video/mp2t" }
    });
  });
  assert.equal(calls, 1);
  assert.equal(result.status, 200);
  assert.equal(result.body.length, 2);
});

test("fetchQuarkSegment rejects non-whitelist without fetching", async () => {
  await assert.rejects(
    fetchQuarkSegment(
      { url: "https://example.com/seg.ts", headers: {} },
      async () => { throw new Error("must not fetch"); }
    ),
    (error) => error?.code === "QUARK_SEG_FORBIDDEN"
  );
});
