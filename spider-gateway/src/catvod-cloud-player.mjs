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

const BAIDU_UA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 Chrome/124 Safari/537.36";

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

async function playBaiduEpisode(file, credentials, fetchValue) {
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
  const diag = () => [verifyNote, credentialDiagnostic(cookie)]
    .filter(Boolean).join("，");
  // errno 112 = sign/timestamp expired between tplconfig and
  // sharedownload; refetch the signature once instead of failing.
  for (let attempt = 0; attempt < 2; attempt += 1) {
    let tplBody = null, tplStatus = 0;
    try {
      const tpl = await fetchValue(
        `https://pan.baidu.com/share/tplconfig?surl=${encodeURIComponent(surl)}`
        + `&fields=sign,timestamp,shareid,uk&${BAIDU_COMMON_QUERY}`,
        { headers: headers(), signal: AbortSignal.timeout(15_000) });
      tplStatus = tpl.status;
      cookie = mergeSetCookie(cookie, tpl);
      tplBody = await tpl.json().catch(() => null);
    } catch (error) {
      throw new GatewayError("CLOUD_PLAYBACK_FAILED",
        `百度播放地址解析失败（tplconfig 网络错误：${error?.name || "fetch"}，${diag()}），请稍后重试`, 502);
    }
    const data = tplBody?.data || tplBody || {};
    const sign = data.sign, timestamp = data.timestamp;
    const shareid = data.shareid || data.share_id || file.shareId;
    const uk = data.uk || file.uk;
    if (!sign || !timestamp) {
      const errno = tplBody?.errno;
      const auth = errno === -6 || errno === 2 || tplStatus === 401;
      throw new GatewayError(auth ? "CLOUD_AUTH_REQUIRED" : "CLOUD_PLAYBACK_FAILED",
        `${auth ? "百度登录已失效，请更新百度网盘 Cookie" : "百度播放地址解析失败（分享签名未取到）"}`
          + `（tplconfig HTTP ${tplStatus}`
          + `${errno !== undefined ? `，errno ${errno}` : ""}，${diag()}`
          + `${file.surl ? "" : "，剧集无短链仅有 shareId"}）`,
        auth ? 401 : 502);
    }
    const rawSekey = cookie.match(/(?:^|;\s*)BDCLND=([^;]+)/)?.[1] || "";
    let sekey = rawSekey;
    try { sekey = decodeURIComponent(rawSekey); } catch { /* Keep raw. */ }
    const body = new URLSearchParams({
      encrypt: "0", product: "share", uk: String(uk),
      primaryid: String(shareid), fid_list: `[${file.fsId}]`,
      ...(sekey ? { extra: JSON.stringify({ sekey }) }
        : file.pwd ? { extra: JSON.stringify({ sekey: file.pwd }) } : {})
    });
    let response, result;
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
      return { parse: 0, jx: 0, url: link,
               header: { "User-Agent": "pan.baidu.com",
                         Referer: "https://pan.baidu.com/",
                         Cookie: cookie } };
    }
    const errno = result?.errno;
    if (errno === 112 && attempt === 0) continue;
    const auth = errno === -6 || errno === 2;
    throw new GatewayError(auth ? "CLOUD_AUTH_REQUIRED" : "CLOUD_PLAYBACK_FAILED",
      `${auth ? "百度登录已失效，请更新百度网盘 Cookie" : "百度播放地址解析失败"}`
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
    return await playQuarkSourceEpisode(episode.file, credentials, fetchValue, episode.mode === "original");
  } catch (error) {
    const authentication = error?.code === "CLOUD_AUTH_REQUIRED";
    const rawDetail = String(error?.message || "").slice(0, 160);
    // 只透传步骤/HTTP/code 类诊断，防上游 message 夹带地址/凭据。
    const detail = /HTTP \d+|code \d+|网络错误|没有找到|播放缓存|原画地址无效|目录过多|超时|无法保存|没有返回可播放地址|缓存内容|暂时繁忙|限制该文件/
      .test(rawDetail) && !/https?:|cookie|token/i.test(rawDetail)
      ? rawDetail : "未知步骤失败";
    const diag = `${detail.replace(/^夸克登录已失效（(.*)）$/, "$1")}`
      + `，${credentialDiagnostic(credentials.quarkCookie)}`;
    throw new GatewayError(authentication ? "CLOUD_AUTH_REQUIRED" : "CLOUD_PLAYBACK_FAILED",
      authentication
        ? `夸克登录已失效，请在 TVBox 网盘设置中更新 Cookie（${diag}）`
        : `夸克播放地址解析失败（${diag}），请重新打开资源详情或稍后重试`,
      authentication ? 401 : 502);
  }
}
