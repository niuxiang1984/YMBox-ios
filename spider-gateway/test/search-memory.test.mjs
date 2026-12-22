import assert from "node:assert/strict";
import test from "node:test";
import { searchInvokeCapForHeap, SEARCH_INVOKE_BASE_CAP } from "../src/catvod-manager.mjs";
import { truncateSearchResult, SEARCH_RESULT_LIMIT } from "../src/catvod-runner.mjs";
import { CatVodResponseCache } from "../src/catvod-response-cache.mjs";

const MB = 1048576;

test("search concurrency shrinks only under heap pressure", () => {
  // 基线 8 路（与 Swift Spider 车道对齐，用户拍板）；
  // 堆看护三档：>280MB 降 4、>350MB 降 2、>500MB 降 1，
  // 中间档防首波 8 路全放行顶爆（2026-12-20 前科）。
  assert.equal(SEARCH_INVOKE_BASE_CAP, 8);
  assert.equal(searchInvokeCapForHeap(200 * MB, 8), 8);
  assert.equal(searchInvokeCapForHeap(280 * MB, 8), 8);
  assert.equal(searchInvokeCapForHeap(281 * MB, 8), 4);
  assert.equal(searchInvokeCapForHeap(350 * MB, 8), 4);
  assert.equal(searchInvokeCapForHeap(351 * MB, 8), 2);
  assert.equal(searchInvokeCapForHeap(500 * MB, 8), 2);
  assert.equal(searchInvokeCapForHeap(501 * MB, 8), 1);
  assert.equal(searchInvokeCapForHeap(900 * MB, 8), 1);
  // 基线低于档位时不放大（min 语义）。
  assert.equal(searchInvokeCapForHeap(300 * MB, 3), 3);
});

test("search result lists are capped in every known shape", () => {
  const items = Array.from({ length: SEARCH_RESULT_LIMIT + 50 },
    (_, i) => ({ vod_id: String(i) }));
  for (const shape of [
    { list: [...items] },
    { vod_list: [...items] },
    { results: [...items] },
    { data: [...items] },
    { data: { list: [...items] } },
    { data: { vod_list: [...items] } }
  ]) {
    const out = truncateSearchResult(shape);
    const list = out.list || out.vod_list || out.results
      || (Array.isArray(out.data) ? out.data : out.data.list || out.data.vod_list);
    assert.equal(list.length, SEARCH_RESULT_LIMIT);
    assert.equal(list[0].vod_id, "0");
  }
  assert.equal(truncateSearchResult(null), null);
  assert.deepEqual(truncateSearchResult({ list: [{ vod_id: "1" }] }),
    { list: [{ vod_id: "1" }] });
});

test("search responses bypass the response cache clone", async () => {
  const cache = new CatVodResponseCache();
  let calls = 0;
  const operation = async () => { calls += 1; return { list: [{ vod_id: "x" }] }; };
  await cache.load("k", "search", operation);
  await cache.load("k", "search", operation);
  assert.equal(calls, 2);
  assert.equal(cache.entries.size, 0);
});
