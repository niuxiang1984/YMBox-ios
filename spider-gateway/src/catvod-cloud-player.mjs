import { playQuarkSourceEpisode } from "./cloud-pan.mjs";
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
  return {
    shareId: String(episode.shareId || token.shareId || token.surl || ""),
    fsId: String(token.fsId || token.fs_id || episode.fileId || ""),
    uk: String(token.uk || ""),
    pwd: String(token.pwd || "")
  };
}

async function playBaiduEpisode(file, credentials, fetchValue) {
  if (!credentials.baiduCookie) {
    throw new GatewayError("CLOUD_AUTH_REQUIRED",
      "请先在配置页或设置→网盘设置保存百度网盘 Cookie", 401);
  }
  const headers = { cookie: credentials.baiduCookie, referer: "https://pan.baidu.com/",
                    "user-agent": BAIDU_UA, accept: "application/json, text/plain, */*" };
  const surl = file.shareId.replace(/^1/, "");
  const tpl = await fetchValue(
    `https://pan.baidu.com/share/tplconfig?surl=${encodeURIComponent(surl)}&fields=sign,timestamp,shareid,uk`,
    { headers, signal: AbortSignal.timeout(15_000) });
  const tplBody = await tpl.json().catch(() => null);
  const data = tplBody?.data || {};
  const sign = data.sign, timestamp = data.timestamp;
  const shareid = data.shareid || file.shareId;
  const uk = data.uk || file.uk;
  if (!sign || !timestamp || !file.fsId) {
    throw new GatewayError("CLOUD_PLAYBACK_FAILED",
      "百度播放地址解析失败（分享签名未取到），请重新打开资源详情", 502);
  }
  const body = new URLSearchParams({
    encrypt: "0", product: "share", uk: String(uk),
    primaryid: String(shareid), fid_list: `[${file.fsId}]`,
    ...(file.pwd ? { extra: JSON.stringify({ sekey: file.pwd }) } : {})
  });
  const response = await fetchValue(
    `https://pan.baidu.com/api/sharedownload?sign=${encodeURIComponent(sign)}&timestamp=${encodeURIComponent(timestamp)}`,
    { method: "POST", headers: { ...headers,
        "content-type": "application/x-www-form-urlencoded" },
      body, signal: AbortSignal.timeout(15_000) });
  const result = await response.json().catch(() => null);
  const link = result?.list?.[0]?.dlink;
  if (!link) {
    const auth = result?.errno === -6 || result?.errno === 2;
    throw new GatewayError(auth ? "CLOUD_AUTH_REQUIRED" : "CLOUD_PLAYBACK_FAILED",
      auth ? "百度登录已失效，请更新百度网盘 Cookie"
           : "百度播放地址解析失败，请重新打开资源详情或稍后重试",
      auth ? 401 : 502);
  }
  return { parse: 0, jx: 0, url: link,
           header: { "User-Agent": BAIDU_UA, Referer: "https://pan.baidu.com/",
                     Cookie: credentials.baiduCookie } };
}

export async function resolveCatVodCloudPlayer(argumentsValue, credentials, fetchValue) {
  const baidu = parseCatVodBaiduEpisode(argumentsValue.id);
  if (baidu) return playBaiduEpisode(baidu, credentials, fetchValue);
  const episode = parseCatVodQuarkEpisode(argumentsValue.id);
  if (!episode) return null;
  if (!credentials.quarkCookie) {
    throw new GatewayError("CLOUD_AUTH_REQUIRED", "请先在配置页或设置→网盘设置保存夸克 Cookie", 401);
  }
  // Prefer the source's requested mode. Original-file size restrictions may
  // use a transcode with a UI notice. Credentials stay in the trusted parent.
  try {
    return await playQuarkSourceEpisode(episode.file, credentials, fetchValue, episode.mode === "original");
  } catch (error) {
    const authentication = error?.code === "CLOUD_AUTH_REQUIRED";
    throw new GatewayError(authentication ? "CLOUD_AUTH_REQUIRED" : "CLOUD_PLAYBACK_FAILED",
      authentication ? "夸克登录已失效，请在 TVBox 网盘设置中更新 Cookie"
        : "夸克播放地址解析失败，请重新打开资源详情或稍后重试", authentication ? 401 : 502);
  }
}
