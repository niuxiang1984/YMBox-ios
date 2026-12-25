import { credentialDiagnostic, normalizeCloudCookie, playQuarkSourceEpisode } from "./cloud-pan.mjs";
import { GatewayError } from "./errors.mjs";

function invalidEpisode() {
  throw new GatewayError("INVALID_CLOUD_EPISODE", "夸克剧集信息无效，请重新打开资源详情", 400);
}

function field(value, maximum) {
  if (typeof value !== "string" || !value.trim() || value.length > maximum || /[\x00-\x1f\x7f]/.test(value)) {
    invalidEpisode();
  }
  return value;
}

function decodeCatVodEpisode(id) {
  if (typeof id !== "string" || id.length > 4096 || !/^[A-Za-z0-9+/_-]+={0,2}(?![\s\S])/.test(id)) return null;
  let episode;
  try { episode = JSON.parse(Buffer.from(id, "base64").toString("utf8")); } catch { return null; }
  return episode && typeof episode === "object" && !Array.isArray(episode) ? episode : null;
}

// Provider check only (no field validation): server.mjs uses it to
// decide whether a failed cat-source parse may fall back to the
// gateway resolver. The cat source always parses first, as-is.
export function isCatVodCloudEpisode(id) {
  const episode = decodeCatVodEpisode(id);
  return episode?.providerId === "quark" || episode?.providerId === "baidu";
}

// Decode the modern CatVod cloud contract without executing provider code.
// Account credentials never become part of this public episode descriptor.
export function parseCatVodQuarkEpisode(id) {
  const episode = decodeCatVodEpisode(id);
  if (episode?.providerId !== "quark") return null;
  let token;
  try { token = JSON.parse(episode.playToken); } catch { invalidEpisode(); }
  if (!token || typeof token !== "object" || Array.isArray(token)) invalidEpisode();
  const file = {
    provider: "quark",
    shareId: field(token.shareId, 256),
    stoken: field(token.stoken, 8192),
    fileId: field(token.fid, 256),
    fileToken: field(token.shareFidToken, 8192),
    fileName: field(token.fileName, 1024)
  };
  if (episode.shareId !== file.shareId || episode.fileId !== file.fileId) invalidEpisode();
  const mode = episode.mode || "original";
  if (!["original", "speed"].includes(mode)) invalidEpisode();
  return { file, mode };
}

const BAIDU_UA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36";

function parseCatVodBaiduEpisode(id) {
  const episode = decodeCatVodEpisode(id);
  if (episode?.providerId !== "baidu") return null;
  let token;
  try { token = JSON.parse(episode.playToken); } catch { invalidEpisode(); }
  if (!token || typeof token !== "object" || Array.isArray(token)) invalidEpisode();
  // tplconfig 要短链 surl（/s/1xxxx 去掉首位 1），不是数字
  // shareid；旧实现优先 episode.shareId，shareId 为数字 id
  // 时 surl 必错、签名必空。优先 token 里的 surl/分享链接。
  const shareURL = String(token.shareUrl || token.shareURL || token.url || "");
  const surlFromURL = shareURL.match(/\/s\/1?([A-Za-z0-9_-]+)/)?.[1] || "";
  const surl = String(token.surl || token.shorturl || surlFromURL
    || episode.surl || "").replace(/^1(?=[A-Za-z])/, "");
  return {
    surl,
    shareId: String(token.shareid || token.shareId || episode.shareId || ""),
    fsId: String(token.fsId || token.fs_id || episode.fileId || ""),
    uk: String(token.uk || episode.uk || ""),
    pwd: String(token.pwd || token.password || episode.pwd || "")
  };
}

function baiduCookieHeader(raw) {
  const cookie = String(raw || "").trim();
  // 用户只贴了 BDUSS 值（无键名）时补键名，否则百度当未登录。
  return cookie && !cookie.includes("=") ? `BDUSS=${cookie}` : cookie;
}

function mergeSetCookie(cookie, response) {
  const setCookie = typeof response.headers.getSetCookie === "function"
    ? response.headers.getSetCookie().join("; ")
    : response.headers.get("set-cookie") || "";
  let merged = cookie;
  for (const pair of setCookie.matchAll(/(?:^|[,;]\s*)([A-Za-z0-9_]+)=([^;,]*)/g)) {
    const [, name, value] = pair;
    if (["expires", "path", "domain", "max-age"].includes(name.toLowerCase())) continue;
    const pattern = new RegExp(`(^|;\\s*)${name}=[^;]*`);
    merged = pattern.test(merged)
      ? merged.replace(pattern, `$1${name}=${value}`)
      : `${merged}; ${name}=${value}`;
  }
  return merged;
}

const BAIDU_COMMON_QUERY = "channel=chunlei&web=1&app_id=250528&clienttype=0";

// 探活诊断只留形态/状态/content-type/重定向 host 链/错误名，
// 不带路径与 query（dlink 带签名 token），可安全进 App 诊断导出。
function probeHost(url) {
  try { return new URL(url).hostname || "?"; } catch { return "?"; }
}

function probeError(error) {
  const name = String(error?.name || "fetch").replace(/[^\w.-]/g, "").slice(0, 40);
  const code = String(error?.cause?.code || "").replace(/[^\w.-]/g, "").slice(0, 40);
  return code ? `${name}/${code}` : name;
}

// d.pcs 直链对请求头形态挑剔且两种来源口径不同：sharedownload
// 的 dlink 认 pan.baidu.com UA，转存 filemetas 的 dlink 真机
// sourceRefused（pan UA+Referer+全量 Cookie）。猫源实现分歧在
// netdisk 客户端 UA / 只带 BDUSS / 不带 Cookie。各形态 Range
// 探针 1KB 并行竞速，首个 200/206 的头返回播放器并取消其余
// （旧版串行逐形态等，每形态最长 10s×多跳，全拒/首形态挂起
// 时起播被探活拖几十秒）；单形态总时限 4s、探活总上限 5s，
// 超时按全拒走本地代理，不无限等。全拒时退 netdisk+BDUSS
// （own-drive dlink 最常见口径）并置 localProxy，Swift 侧改
// 本地 HTTP 代理转发（AE 只连 127.0.0.1，绕开其对重定向丢头/
// Range/证书的拒绝）。重定向手动跟随并记链，否则 fetch 自动
// 跟随看不到中间跳、也分不清哪跳拒的。非百度资源不探活。
async function baiduDlinkProbe(link, cookie, fetchValue) {
  const bduss = cookie.match(/(?:^|;\s*)(BDUSS=[^;]+)/)?.[1].trim() || "";
  const candidates = [
    { label: "netdisk+BDUSS",
      header: { "User-Agent": "netdisk;13.0.0;PC;PC-Windows;10.0.19045;WindowsBaiduYunGuanJia",
                ...(bduss ? { Cookie: bduss } : {}) } },
    { label: "pan+全量Cookie",
      header: { "User-Agent": "pan.baidu.com",
                Referer: "https://pan.baidu.com/", Cookie: cookie } },
    { label: "netdisk+全量Cookie",
      header: { "User-Agent": "netdisk;13.0.0;PC;PC-Windows;10.0.19045;WindowsBaiduYunGuanJia",
                Cookie: cookie } },
    { label: "浏览器+全量Cookie",
      header: { "User-Agent": BAIDU_UA,
                Referer: "https://pan.baidu.com/", Cookie: cookie } },
    { label: "netdisk无Cookie",
      header: { "User-Agent": "netdisk;13.0.0;PC;PC-Windows;10.0.19045;WindowsBaiduYunGuanJia" } },
    // Transfer (filemetas) dlinks also answer the P2SP client UA,
    // and some PCS nodes reject a small Range probe outright while
    // serving a plain GET; cover both shapes before declaring 403.
    { label: "P2SP+BDUSS",
      header: { "User-Agent": "netdisk;P2SP;3.0.0.8;netdisk;11.12.3;ANG-AN00;android-android;10.0;JSbridge4.4.0;jointBridge;1.1.0;",
                ...(bduss ? { Cookie: bduss } : {}) } },
    { label: "netdisk+BDUSS无Range", noRange: true,
      header: { "User-Agent": "netdisk;13.0.0;PC;PC-Windows;10.0.19045;WindowsBaiduYunGuanJia",
                ...(bduss ? { Cookie: bduss } : {}) } }
  ];
  const seen = new Set();
  const unique = candidates.filter(candidate => {
    const key = JSON.stringify([candidate.header, candidate.noRange === true]);
    if (seen.has(key)) return false;
    seen.add(key);
    return true;
  });
  const startedAt = Date.now();
  const finish = (header, winner, notes) => ({
    header,
    localProxy: winner === null,
    // Every shape answered 403: the dlink itself refuses this
    // session (stale BDUSS/STOKEN for download), local proxying
    // the same headers cannot help — caller reports re-login.
    rejected403: winner === null && notes.length > 0
      && notes.every(note => note.includes("403@")),
    diagnostic: `百度直链探活 胜出=${winner ?? "无（全拒，走本地代理）"}`
      + ` 探活耗时${Date.now() - startedAt}ms（并行${unique.length}形态）`
      + (notes.length ? `｜${notes.join("；")}` : "")
  });
  // 单形态探活：重定向手动跟随记链，AbortController 同时管
  // 单形态 4s 时限与胜出后取消落败形态（fetch 忽略 signal
  // 的测试替身也不阻塞返回，竞速只等首个胜出/全部落定/总上限）。
  async function probeCandidate(candidate, controller) {
    const chain = [];
    const timer = setTimeout(() => controller.abort(), 4_000);
    try {
      let target = link;
      let probe = null;
      for (let hop = 0; hop <= 5; hop += 1) {
        probe = await fetchValue(target, {
          headers: candidate.noRange
            ? { ...candidate.header }
            : { ...candidate.header, Range: "bytes=0-1023" },
          redirect: "manual",
          signal: controller.signal });
        chain.push(`${probe.status}@${probeHost(target)}`);
        const location = probe.headers.get("location");
        await probe.body?.cancel().catch(() => {});
        if (![301, 302, 303, 307, 308].includes(probe.status)
            || !location) break;
        if (hop === 5) {
          return { candidate, accepted: false,
            note: `${candidate.label} 重定向超5跳 ${chain.join("→")}` };
        }
        target = new URL(location, target).href;
      }
      const type = (probe.headers.get("content-type") || "")
        .split(";")[0].trim().slice(0, 40) || "无type";
      const accepted = [200, 206].includes(probe.status)
        && !/json|html/i.test(type);
      return { candidate, accepted,
        note: `${candidate.label} ${chain.join("→")} ${type}`
          + `${accepted ? " 胜出" : ""}` };
    } catch (error) {
      return { candidate, accepted: false,
        note: `${candidate.label} ${chain.length ? `${chain.join("→")} ` : ""}`
          + `错误 ${probeError(error)}` };
    } finally {
      clearTimeout(timer);
    }
  }
  const controllers = unique.map(() => new AbortController());
  const notes = [];
  return await new Promise(resolve => {
    let settled = 0;
    let done = false;
    const complete = (header, winner) => {
      if (done) return;
      done = true;
      clearTimeout(deadline);
      for (const controller of controllers) controller.abort();
      resolve(finish(header, winner, notes));
    };
    // 总上限：fetch 不响应 abort 时也不拖过 5s，按全拒走
    // 本地代理（已落定形态的诊断照常带出）。
    const deadline = setTimeout(() => {
      notes.push("探活总上限5s未决，按全拒走本地代理");
      complete(candidates[0].header, null);
    }, 5_000);
    unique.forEach((candidate, index) => {
      probeCandidate(candidate, controllers[index]).then(result => {
        if (done) return;
        notes.push(result.note);
        settled += 1;
        if (result.accepted) {
          complete(result.candidate.header, result.candidate.label);
        } else if (settled >= unique.length) {
          complete(candidates[0].header, null);
        }
      });
    });
    if (unique.length === 0) complete(candidates[0].header, null);
  });
}

// sharedownload 118/113/加密 list 兜底：转存到自己网盘根目录
// （ondup=newcopy 不覆盖已有），再 filemetas 取 dlink。转存件
// 不立即删除（删了直链 404），与参考实现同口径。
async function baiduTransferFallback({ file, shareid, uk, cookie, headers, fetchValue }) {
  const steps = [];
  const tokenResponse = await fetchValue(
    "https://pan.baidu.com/api/gettemplatevariable?fields="
      + encodeURIComponent('["bdstoken","token","uk","isdocuser","servertime"]')
      + `&${BAIDU_COMMON_QUERY}`,
    { headers: headers(), signal: AbortSignal.timeout(15_000) });
  const tokenBody = await tokenResponse.json().catch(() => null);
  const bdstoken = tokenBody?.result?.bdstoken || "";
  steps.push(`bdstoken HTTP ${tokenResponse.status}${bdstoken ? "有" : "无"}`);
  const rawSekey = cookie.match(/(?:^|;\s*)BDCLND=([^;]+)/)?.[1] || "";
  let sekey = rawSekey;
  try { sekey = decodeURIComponent(rawSekey); } catch { /* Keep raw. */ }
  const transferURL = "https://pan.baidu.com/share/transfer"
    + `?shareid=${encodeURIComponent(shareid)}&from=${encodeURIComponent(uk)}`
    + (sekey ? `&sekey=${encodeURIComponent(sekey)}` : "")
    + `&ondup=newcopy&async=1&${BAIDU_COMMON_QUERY}`
    + (bdstoken ? `&bdstoken=${encodeURIComponent(bdstoken)}` : "");
  const transfer = await fetchValue(transferURL, {
    method: "POST",
    headers: { ...headers(),
      "content-type": "application/x-www-form-urlencoded" },
    body: new URLSearchParams({
      fsidlist: `[${file.fsId}]`, path: "/" }),
    signal: AbortSignal.timeout(15_000) });
  const transferBody = await transfer.json().catch(() => null);
  steps.push(`transfer HTTP ${transfer.status}`
    + `${transferBody?.errno !== undefined ? ` errno ${transferBody.errno}` : ""}`);
  const toFsId = transferBody?.extra?.list?.[0]?.to_fs_id
    || transferBody?.extra?.list?.[0]?.to_fsids?.[0]
    || transferBody?.info?.[0]?.to_fs_id || "";
  const toPath = transferBody?.extra?.list?.[0]?.to
    || transferBody?.extra?.list?.[0]?.to_path || "";
  if (!toFsId && !toPath) {
    return { error: steps.join("，") };
  }
  const metaURLs = [];
  if (toFsId) {
    metaURLs.push("https://pan.baidu.com/rest/2.0/xpan/multimedia"
      + `?method=filemetas&fsids=${encodeURIComponent(`[${toFsId}]`)}&dlink=1`);
  }
  if (toPath) {
    metaURLs.push("https://pan.baidu.com/api/filemetas"
      + `?target=${encodeURIComponent(JSON.stringify([toPath]))}&dlink=1&text=1&${BAIDU_COMMON_QUERY}`);
  }
  for (const metaURL of metaURLs) {
    const meta = await fetchValue(metaURL, {
      headers: headers(), signal: AbortSignal.timeout(15_000) });
    const metaBody = await meta.json().catch(() => null);
    steps.push(`filemetas HTTP ${meta.status}`
      + `${metaBody?.errno !== undefined ? ` errno ${metaBody.errno}` : ""}`);
    const link = metaBody?.list?.[0]?.dlink || metaBody?.info?.[0]?.dlink;
    if (link) {
      const probe = await baiduDlinkProbe(link, cookie, fetchValue);
      if (probe.rejected403) {
        return { error: `转存直链全形态403（${probe.diagnostic}），`
          + "百度登录态对下载已失效，请在配置中心重新登录百度网盘",
          authRequired: true };
      }
      return { parse: 0, jx: 0, url: link, header: probe.header,
               diagnostic: `转存直链 ${probe.diagnostic}`,
               localProxy: probe.localProxy };
    }
  }
  return { error: steps.join("，") };
}

export async function playBaiduEpisode(file, credentials, fetchValue) {
  if (!credentials.baiduCookie) {
    throw new GatewayError("CLOUD_AUTH_REQUIRED",
      "请先在配置页或设置→网盘设置保存百度网盘 Cookie", 401);
  }
  if (!file.fsId) {
    throw new GatewayError("CLOUD_PLAYBACK_FAILED",
      "百度播放地址解析失败（剧集缺少文件 id），请重新打开资源详情", 502);
  }
  if (!file.surl && !file.shareId) {
    throw new GatewayError("CLOUD_PLAYBACK_FAILED",
      "百度播放地址解析失败（剧集缺少分享短链），请重新打开资源详情", 502);
  }
  let cookie = baiduCookieHeader(normalizeCloudCookie(credentials.baiduCookie));
  if (!/(?:^|;\s*)BDUSS=[^;\s]{8,}/.test(cookie)) {
    throw new GatewayError("CLOUD_AUTH_REQUIRED",
      `百度 Cookie 不完整（缺 BDUSS 或过短，长 ${cookie.length}，键 ${cookie.split(";").map(part => part.split("=")[0].trim()).filter(Boolean).join(",") || "无"}），请重新保存完整 Cookie`, 401);
  }
  const referer = file.surl
    ? `https://pan.baidu.com/s/1${file.surl}` : "https://pan.baidu.com/";
  const headers = () => ({ cookie, referer,
    "user-agent": BAIDU_UA, accept: "application/json, text/plain, */*" });

  let verifyNote = "";
  // BDCLND/sekey is per-share: a scanned browser cookie carries the
  // BDCLND of whatever share was visited last, so its mere presence
  // must not skip verify for this share (stale sekey → sharedownload
  // rejection). Always verify when an extraction code is known.
  if (file.pwd && file.surl) {
    try {
      const verify = await fetchValue(
        `https://pan.baidu.com/share/verify?surl=${encodeURIComponent(file.surl)}`
        + `&t=${Date.now()}&${BAIDU_COMMON_QUERY}`,
        { method: "POST",
          headers: { ...headers(),
            "content-type": "application/x-www-form-urlencoded" },
          body: new URLSearchParams({ pwd: file.pwd, vcode: "", vcode_str: "" }),
          signal: AbortSignal.timeout(15_000) });
      cookie = mergeSetCookie(cookie, verify);
      const verifyBody = await verify.clone().json().catch(() => null);
      verifyNote = `verify HTTP ${verify.status}`
        + `${verifyBody?.errno !== undefined ? ` errno ${verifyBody.errno}` : ""}`;
      await verify.body?.cancel().catch(() => {});
    } catch (error) {
      verifyNote = `verify 网络错误 ${error?.name || "fetch"}`;
    }
  }

  const surl = file.surl || file.shareId.replace(/^1(?=[A-Za-z])/, "");
  const diag = () => [verifyNote, credentialDiagnostic(cookie),
    /(?:^|;\s*)STOKEN=/.test(cookie) ? "STOKEN有" : "STOKEN缺（网页登录态不完整）"]
    .filter(Boolean).join("，");
  // errno 2 is a parameter/share error (bad surl form, or the logged-in
  // session confusing tplconfig), not login expiry — that is errno -6.
  // Device evidence: verify errno 0 (share + code valid) yet tplconfig
  // errno 2 with a complete BDUSS/BDCLND cookie. Reference parsers fetch
  // the sign with the BDUSS session stripped (BDCLND only), and some
  // shares only answer the shareid+uk form or the 1-prefixed surl, so
  // try those shapes before failing.
  const tplVariants = () => {
    const bdclnd = cookie.match(/(?:^|;\s*)(BDCLND=[^;]+)/)?.[1].trim() || "";
    const fields = "fields=sign,timestamp,shareid,uk";
    const variants = [
      { label: "surl", cookie,
        url: `https://pan.baidu.com/share/tplconfig?surl=${encodeURIComponent(surl)}&${fields}&${BAIDU_COMMON_QUERY}` },
      { label: "去BDUSS", cookie: bdclnd,
        url: `https://pan.baidu.com/share/tplconfig?surl=${encodeURIComponent(surl)}&${fields}&${BAIDU_COMMON_QUERY}` }
    ];
    if (file.shareId && file.uk) {
      variants.push({ label: "shareid+uk", cookie: bdclnd,
        url: `https://pan.baidu.com/share/tplconfig?shareid=${encodeURIComponent(file.shareId)}`
          + `&uk=${encodeURIComponent(file.uk)}&${fields}&${BAIDU_COMMON_QUERY}` });
    }
    const toggled = surl.startsWith("1") ? surl.slice(1) : `1${surl}`;
    variants.push({ label: "surl异形", cookie,
      url: `https://pan.baidu.com/share/tplconfig?surl=${encodeURIComponent(toggled)}&${fields}&${BAIDU_COMMON_QUERY}` });
    const seen = new Set();
    return variants.filter(variant => {
      const key = `${variant.url}\0${variant.cookie}`;
      if (seen.has(key)) return false;
      seen.add(key);
      return true;
    });
  };
  // errno 112 = sign/timestamp expired between tplconfig and
  // sharedownload; refetch the signature once instead of failing.
  for (let attempt = 0; attempt < 2; attempt += 1) {
    let tplBody = null, tplStatus = 0, data = {}, tried = [];
    for (const variant of tplVariants()) {
      try {
        const tpl = await fetchValue(variant.url, {
          headers: { ...headers(), cookie: variant.cookie },
          signal: AbortSignal.timeout(15_000) });
        tplStatus = tpl.status;
        cookie = mergeSetCookie(cookie, tpl);
        tplBody = await tpl.json().catch(() => null);
      } catch (error) {
        throw new GatewayError("CLOUD_PLAYBACK_FAILED",
          `百度播放地址解析失败（tplconfig 网络错误：${error?.name || "fetch"}，${diag()}），请稍后重试`, 502);
      }
      data = tplBody?.data || tplBody || {};
      if (data.sign && data.timestamp) break;
      tried.push(`${variant.label} HTTP ${tplStatus}`
        + `${tplBody?.errno !== undefined ? ` errno ${tplBody.errno}` : ""}`);
      // errno -6 is a genuine login rejection; other shapes share the
      // same session and will not help.
      if (tplBody?.errno === -6) break;
    }
    const sign = data.sign, timestamp = data.timestamp;
    const shareid = data.shareid || data.share_id || file.shareId;
    const uk = data.uk || file.uk;
    if (!sign || !timestamp) {
      const errno = tplBody?.errno;
      const auth = errno === -6 || tplStatus === 401;
      throw new GatewayError(auth ? "CLOUD_AUTH_REQUIRED" : "CLOUD_PLAYBACK_FAILED",
        `${auth ? "百度请求被拒（分享签名未取到）" : "百度播放地址解析失败（分享签名未取到）"}`
          + `（tplconfig HTTP ${tplStatus}`
          + `${errno !== undefined ? `，errno ${errno}` : ""}，${diag()}`
          + `${tried.length > 1 ? `，已试${tried.join("/")}` : ""}`
          + `${file.surl ? "" : "，剧集无短链仅有 shareId"}）`,
        auth ? 401 : 502);
    }
    const rawSekey = cookie.match(/(?:^|;\s*)BDCLND=([^;]+)/)?.[1] || "";
    let decodedSekey = rawSekey;
    try { decodedSekey = decodeURIComponent(rawSekey); } catch { /* Keep raw. */ }
    // Parsers disagree on sekey form (BDCLND raw vs URL-decoded); try
    // the decoded form first, then the raw cookie value.
    const sekeyForms = [...new Set([decodedSekey, rawSekey].filter(Boolean))];
    if (sekeyForms.length === 0 && file.pwd) sekeyForms.push(file.pwd);
    let response, result, errno;
    for (let sekeyIndex = 0; sekeyIndex < Math.max(sekeyForms.length, 1); sekeyIndex += 1) {
      const sekey = sekeyForms[sekeyIndex];
      const body = new URLSearchParams({
        encrypt: "0", product: "share", uk: String(uk),
        primaryid: String(shareid), fid_list: `[${file.fsId}]`,
        ...(sekey ? { extra: JSON.stringify({ sekey }) } : {})
      });
      try {
        response = await fetchValue(
          `https://pan.baidu.com/api/sharedownload?sign=${encodeURIComponent(sign)}`
          + `&timestamp=${encodeURIComponent(timestamp)}&${BAIDU_COMMON_QUERY}`,
          { method: "POST", headers: { ...headers(),
              "content-type": "application/x-www-form-urlencoded" },
            body, signal: AbortSignal.timeout(15_000) });
        result = await response.json().catch(() => null);
      } catch (error) {
        throw new GatewayError("CLOUD_PLAYBACK_FAILED",
          `百度播放地址解析失败（sharedownload 网络错误：${error?.name || "fetch"}，${diag()}），请稍后重试`, 502);
      }
      const link = result?.list?.[0]?.dlink;
      if (link) {
        // Baidu dlinks reject browser UAs (403); spider convention is
        // the pan.baidu.com client UA for playback.
        const probe = await baiduDlinkProbe(link, cookie, fetchValue);
        if (probe.rejected403) {
          throw new GatewayError("CLOUD_AUTH_REQUIRED",
            `百度直链全形态403（${probe.diagnostic}，${diag()}），`
              + "百度登录态对下载已失效，请在配置中心重新登录百度网盘", 401);
        }
        return { parse: 0, jx: 0, url: link, header: probe.header,
                 diagnostic: `分享直链 ${probe.diagnostic}`,
                 localProxy: probe.localProxy };
      }
      errno = result?.errno;
      // New share page: sharedownload may return errno 118/113
      // (no download permission on the share route) or errno 0
      // with an encrypted string list only the client can decode.
      // Both need the transfer-to-own-drive fallback below, not
      // another sekey form.
      if (typeof result?.list === "string" && result.list) {
        errno = 118;
        break;
      }
      if ([112, -6, 118, 113].includes(errno)) break;
    }
    if ([118, 113].includes(errno)) {
      const transferred = await baiduTransferFallback({
        file, shareid, uk, cookie, headers, fetchValue, diag
      }).catch(error => ({ error: error?.message || "转存兜底失败" }));
      if (transferred?.url) return transferred;
      throw new GatewayError(
        transferred?.authRequired ? "CLOUD_AUTH_REQUIRED" : "CLOUD_PLAYBACK_FAILED",
        `百度播放地址解析失败（sharedownload errno ${errno}，转存兜底：`
          + `${transferred?.error || "未取到直链"}，${diag()}）`,
        transferred?.authRequired ? 401 : 502);
    }
    if (errno === 112 && attempt === 0) continue;
    const auth = errno === -6;
    throw new GatewayError(auth ? "CLOUD_AUTH_REQUIRED" : "CLOUD_PLAYBACK_FAILED",
      `${auth ? "百度请求被拒" : "百度播放地址解析失败"}`
        + `（tplconfig HTTP ${tplStatus}，sharedownload HTTP ${response.status}`
        + `${errno !== undefined ? `，errno ${errno}` : ""}，${diag()}）`,
      auth ? 401 : 502);
  }
  throw new GatewayError("CLOUD_PLAYBACK_FAILED",
    `百度播放地址解析失败（签名重试后仍失败，${diag()}）`, 502);
}

export async function resolveCatVodCloudPlayer(argumentsValue, credentials, fetchValue) {
  const baidu = parseCatVodBaiduEpisode(argumentsValue.id);
  if (baidu) return playBaiduEpisode(baidu, credentials, fetchValue);
  const episode = parseCatVodQuarkEpisode(argumentsValue.id);
  if (!episode) return null;
  if (credentials.quarkCookie) {
    credentials.quarkCookie = normalizeCloudCookie(credentials.quarkCookie);
  }
  if (!credentials.quarkCookie) {
    throw new GatewayError("CLOUD_AUTH_REQUIRED", "请先在配置页或设置→网盘设置保存夸克 Cookie", 401);
  }
  if (!/(?:^|;\s*)__(?:pus|puus)=[^;\s]{8,}/.test(credentials.quarkCookie)) {
    const keys = credentials.quarkCookie.split(";")
      .map(part => part.split("=")[0].trim()).filter(Boolean).join(",");
    throw new GatewayError("CLOUD_AUTH_REQUIRED",
      `夸克 Cookie 不完整（缺 __pus/__puus 或过短，长 ${credentials.quarkCookie.length}，键 ${keys || "无"}），请重新保存完整 Cookie`, 401);
  }
  // Prefer the source's requested mode. Original-file size restrictions may
  // use a transcode with a UI notice. Credentials stay in the trusted parent.
  try {
    const result = await playQuarkSourceEpisode(episode.file, credentials, fetchValue, episode.mode === "original");
    if (credentials.__cloudPanSteps?.length) {
      result.diagnostic = `网盘推送步骤 ${credentials.__cloudPanSteps.join(" | ")}`;
    }
    return result;
  } catch (error) {
    const authentication = error?.code === "CLOUD_AUTH_REQUIRED";
    const rawDetail = String(error?.message || "").slice(0, 600);
    // 只透传步骤/HTTP/code 类诊断，防上游 message 夹带地址/凭据。
    const detail = /HTTP \d+|code \d+|网络错误|没有找到|播放缓存|原画地址无效|目录过多|超时|无法保存|没有返回可播放地址|缓存内容|暂时繁忙|限制该文件/
      .test(rawDetail) && !/https?:|cookie|token/i.test(rawDetail)
      ? rawDetail : "未知步骤失败";
    const steps = credentials.__cloudPanSteps?.length
      ? `，步骤 ${credentials.__cloudPanSteps.join(" | ")}` : "";
    const diag = `${detail.replace(/^夸克请求被拒（(.*)）$/, "$1")}`
      + `，${credentialDiagnostic(credentials.quarkCookie)}${steps}`;
    throw new GatewayError(authentication ? "CLOUD_AUTH_REQUIRED" : "CLOUD_PLAYBACK_FAILED",
      authentication
        ? `夸克请求被拒（${diag}）`
        : `夸克播放地址解析失败（${diag}），请重新打开资源详情或稍后重试`,
      authentication ? 401 : 502);
  }
}
