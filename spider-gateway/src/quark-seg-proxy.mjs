import { GatewayError } from "./errors.mjs";

// 夸克极速分片蜘蛛代理拉取实验（2026-12-25）：
// 宿主 URLSession 原头单拉分片恒 HTTP400，cookie
// 形态正常（长415 键 __pus/__uid/__puus），停清晰度
// 二拉未治；UZN/ReelFlow 同 AE 能播。单变量只换
// 拉取执行者：分片改由 gateway 的 Node fetch 拉取
// （蜘蛛回环同进程栈），playlist/AE 参数/预载形态
// 不变。不是通用代理：只放行 https *.quark.cn
// 分片形态，头只透传 cookie/referer/user-agent 原样。
const MAX_SEG_BYTES = 64 * 1024 * 1024;
const FORWARDED_HEADERS = new Set(["cookie", "referer", "user-agent"]);

export function isQuarkSegURL(value) {
  let url;
  try {
    url = new URL(String(value || ""));
  } catch {
    return false;
  }
  if (url.protocol !== "https:") return false;
  const host = url.hostname.toLowerCase();
  if (host !== "quark.cn" && !host.endsWith(".quark.cn")) return false;
  // 分片形态：非 playlist 清单（playlist 仍宿主拉，
  // 单变量只换分片执行者）。
  const path = url.pathname.toLowerCase();
  if (path.endsWith(".m3u8") || path.endsWith(".m3u")) return false;
  return true;
}

export function forwardedSegHeaders(headers) {
  const out = {};
  if (!headers || typeof headers !== "object") return out;
  for (const [name, value] of Object.entries(headers)) {
    const lower = name.toLowerCase();
    if (!FORWARDED_HEADERS.has(lower)) continue;
    const text = String(value || "");
    if (!text || /[\r\n]/.test(text)) continue;
    out[lower] = text;
  }
  return out;
}

export async function fetchQuarkSegment(body, fetchValue = fetch) {
  const url = String(body?.url || "");
  if (!isQuarkSegURL(url)) {
    throw new GatewayError(
      "QUARK_SEG_FORBIDDEN",
      "只放行夸克极速分片地址",
      403
    );
  }
  const response = await fetchValue(url, {
    method: "GET",
    headers: forwardedSegHeaders(body?.headers),
    redirect: "follow",
    signal: AbortSignal.timeout(30_000)
  });
  const buffer = Buffer.from(await response.arrayBuffer());
  if (buffer.length > MAX_SEG_BYTES) {
    throw new GatewayError(
      "QUARK_SEG_TOO_LARGE",
      "分片响应过大",
      502
    );
  }
  return {
    status: response.status,
    contentType: response.headers.get("content-type")
      || "application/octet-stream",
    body: buffer
  };
}
