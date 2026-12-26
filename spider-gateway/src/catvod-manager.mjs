import { createHash, randomUUID } from "node:crypto";
import { spawn } from "node:child_process";
import { copyFile, mkdir, mkdtemp, readdir, readFile, rename, rm, stat, writeFile } from "node:fs/promises";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { attachBoundedLineReader } from "./bounded-lines.mjs";
import { GatewayError } from "./errors.mjs";
import { CatVodResponseCache, responseCacheKey } from "./catvod-response-cache.mjs";
import { recordStage } from "./startup-stage.mjs";

const runnerPath = fileURLToPath(new URL("./catvod-runner.mjs", import.meta.url));

// The persistent runtime dir is keyed by bundle digest, so an interface
// update (new JS bundle) starts the engine in a fresh directory and the
// /website config center (netdisk logins in db.json) looks wiped even
// though the old digest dir still holds it. Before spawning, migrate the
// newest valid db.json from sibling digest dirs / the rolling backup
// into the current dir when it has none, and keep a rolling backup of
// the current db so a later digest change or truncation can recover.
//
// 接口隔离认领（2026-12-22 修复批）：runtime/<digest>/<configId>/db.json
// 是隔离仓；无 configId 子目录的旧 db.json（任意 digest 目录、滚动
// 备份根）与旧版封存的 db.json.legacy-claimed 是「无主旧池」。
// 旧版三处缺陷：只扫当前 digest 的无子目录 db（接口 JS 更新换
// digest 即搁浅）、首个建会话接口无条件认领+封存（路过/加载失败
// 接口认领错仓且封存后无人再扫）、合并抛错时只复制最高分候选却
// 封存全部（缺键实际丢失）。现口径：
// - 旧池全扫（含跨 digest 与 .legacy-claimed 恢复），深合并缺项到
//   当前仓，幂等：当前非空值永远优先，重复跑无新增。
// - 合并读取与封存分离：未确认接口（committed 门未过）只合并
//   读取不封存，旧池原样保留给真正归属接口；确认后才封存。
//   确认信号两条：请求带 committedConfigId 且与 configId 相等
//   （此前已成功加载过的接口），或本会话 catalog 成功后由
//   sealLegacyEngineConfig 补封存。封存改名带归属后缀
//   .legacy-claimed-<configId>，终局不再被任何接口扫描——与旧版
//   无后缀封存区分，旧封存才进恢复扫描，防恢复扫描串号到第三
//   个接口。残余风险：归属接口回来前，别的已确认接口先建会话
//   仍会认领封存（无主数据无法判归属），但未确认/路过接口不再
//   能拿走，且封存可审计（后缀即认领者）。
// - 封存逐文件核验：该文件全部键已在目标仓（合并成功或本就
//   含）才封存；合并/写入失败的文件不封存，下次会话重试。
// - 合并无新增也照常封存（旧池键已全在目标仓，留着会被之后
//   接口认领串号）；未确认时无新增同样不封存。
const CONFIG_BACKUP_DIR = ".config-backup";
const CONFIG_DB_MAX_BYTES = 64 * 1024 * 1024;

function isPlainObject(value) {
  return Boolean(value) && typeof value === "object" && !Array.isArray(value);
}

function countKeys(value) {
  if (!isPlainObject(value)) return 0;
  let total = 0;
  for (const entry of Object.values(value)) {
    total += 1 + (isPlainObject(entry) ? countKeys(entry) : 0);
  }
  return total;
}

// bundle 自有状态文件（2026-12-23 cookie 真身批）：配置中心
// 真身未必是 db.json——实测 cwd 根 wexfnwconfig.json 键121
// （{config:{sites:{list:[...]}}, _meta, pan:{<provider>:
// {config:"<JSON 字符串>"}}}，凭据藏在 pan.*.config 里）、
// .guazi-auth 键11、别仓 default.db.json 键11。旧口径只认
// db.json 形态：深扫列得出、detachedKind 全判 null、救援
// 候选0、Swift 扫描同样读不到，诊断凭据全无而配置中心能
// 播。现口径：状态文件（*config.json/*.db.json/*-auth）
// 纳入盘点/救援/扫描，但只抽凭据键合并进目标 db.json，
// 绝不整文件合并（sites 清单/pan 结构进 db.json 会污染）、
// 绝不改名封存真身（bundle 可能仍经绕过路径读写 cwd 根
// 真身，封存即配置中心变空壳）。隔离靠认领标记文件
// <真身>.ym-claimed-<configId>（只存凭据键名+值哈希+
// 源 mtime，不存值）：确认后写入，别接口见标记判 cross
// 不自动继承；同接口凭标记哈希做更新/删除同步，配置
// 中心改 cookie 能传播、删 cookie 不复活，目标仓独立
// 写入的值（哈希不符）永不被真身覆盖。
const CREDENTIAL_ALIASES = {
  quarkCookie: ["quarkcookie", "quark"],
  baiduCookie: ["baiducookie", "baidu"],
  ucCookie: ["uccookie", "uc"],
  pan115Cookie: ["pan115cookie", "115cookie", "pan115", "115"],
  tianyiCookie: ["tianyicookie", "189cookie", "tianyi", "189"],
  xunleiToken: ["xunleitoken", "thundertoken", "xunleicookie",
    "xunlei", "thunder"],
  aliToken: ["alitoken", "alirefreshtoken", "aliyuntoken",
    "alipantoken", "ali", "aliyun", "alipan"],
  pan123Cookie: ["pan123cookie", "123cookie", "pan123", "123"]
};
const NORMALIZED_CREDENTIAL_ALIASES = new Map();
for (const [canonical, aliases] of Object.entries(CREDENTIAL_ALIASES)) {
  for (const alias of aliases) {
    NORMALIZED_CREDENTIAL_ALIASES.set(alias, canonical);
  }
}

function normalizedCredentialKey(key) {
  return String(key).toLowerCase().replace(/[^a-z0-9]/g, "");
}

function isPlausibleCredentialValue(value, canonical) {
  if (!value || value.length > 32 * 1024) return false;
  const lower = value.toLowerCase();
  if (["your_cookie", "请填写", "请输入", "占位", "placeholder",
    "xxxxxx", "cookie_here", "填入", "示例"]
    .some(marker => lower.includes(marker))) return false;
  if (value.includes("=")) return true;
  return (canonical === "aliToken" || canonical === "xunleiToken")
    && value.length >= 16 && !value.includes(" ");
}

// 凭据值形态：字符串 / {cookie|token|value|refreshToken} /
// pan.<provider>.config 的 JSON 字符串（内含 cookie/token
// 字段或本身就是 cookie 串）/ [{name,value}] / cookie
// 键值集合。迅雷 pan.thunder.config 是设备 JSON（无
// cookie/token 字段）必须判无，不能把整串 JSON 当 token。
function credentialStringFrom(raw, canonical, depth = 0,
    fromConfigString = false) {
  if (depth > 4) return null;
  if (typeof raw === "string") {
    const text = raw.trim();
    if (!text) return null;
    if (text.startsWith("{") && text.length <= 64 * 1024) {
      try {
        return credentialStringFrom(JSON.parse(text), canonical,
          depth + 1, true);
      } catch { /* 不是 JSON 字符串，按 cookie 串判 */ }
    }
    return isPlausibleCredentialValue(text, canonical) ? text : null;
  }
  if (Array.isArray(raw)) {
    const pairs = raw.flatMap(item => {
      if (!isPlainObject(item)) return [];
      const name = item.name, value = item.value;
      return typeof name === "string" && typeof value === "string"
        && name && value ? [`${name}=${value}`] : [];
    });
    const joined = pairs.join("; ");
    return joined && isPlausibleCredentialValue(joined, canonical)
      ? joined : null;
  }
  if (!isPlainObject(raw)) return null;
  for (const key of ["cookie", "cookies", "token", "value", "refreshToken",
    "refresh_token", "authToken", "accessToken"]) {
    const value = credentialStringFrom(raw[key], canonical, depth + 1);
    if (value) return value;
  }
  // pan.<provider> 形态：{config: "<JSON 字符串|cookie 串>"}。
  if (typeof raw.config === "string") {
    const value = credentialStringFrom(raw.config, canonical,
      depth + 1);
    if (value) return value;
  }
  const cookieLike = Object.values(raw)
    .filter(value => typeof value === "string")
    .map(value => value.trim())
    .filter(value => value.includes("=") && value.includes(";")
      && isPlausibleCredentialValue(value, canonical));
  if (cookieLike.length) {
    return cookieLike.sort((a, b) => b.length - a.length)[0];
  }
  // cookie 键值集合只认 Cookie 类且非 config JSON 解析
  // 结果：pan.thunder.config 的设备 JSON（deviceId/
  // deviceSign/peerId）拼出来不是 token，绝不能采信。
  const entries = Object.entries(raw);
  if (!fromConfigString && canonical.endsWith("Cookie")
      && entries.length && entries.length <= 24
      && entries.every(([k, v]) => typeof v === "string" && v
        && /^[A-Za-z0-9_.-]+$/.test(k))) {
    const joined = entries.map(([k, v]) => `${k}=${v}`).sort()
      .join("; ");
    if (isPlausibleCredentialValue(joined, canonical)) return joined;
  }
  return null;
}

// 只抽凭据键（canonical 名 -> 值），其余结构一概不带。
// 同键多候选取最长（完整 cookie 胜过短残值）。
function extractCredentialSubset(parsed) {
  const subset = {};
  const walk = (node, depth) => {
    if (depth > 8 || node === null || typeof node !== "object") return;
    if (Array.isArray(node)) {
      for (const item of node) walk(item, depth + 1);
      return;
    }
    for (const [key, raw] of Object.entries(node)) {
      const canonical = NORMALIZED_CREDENTIAL_ALIASES
        .get(normalizedCredentialKey(key));
      if (canonical) {
        const value = credentialStringFrom(raw, canonical);
        // Essential-key-bearing value beats a longer blob: the
        // 9297-char quark shape (no literal __pus) must not
        // outrank a shorter real cookie by length alone.
        const essential = /__pus|__puus|BDUSS|COOKIE_LOGIN_USER/.test(value || "");
        const existingEssential = /__pus|__puus|BDUSS|COOKIE_LOGIN_USER/
          .test(subset[canonical] || "");
        if (value && (!subset[canonical]
            || (essential && !existingEssential)
            || (essential === existingEssential
              && value.length > subset[canonical].length))) {
          subset[canonical] = value;
        }
      }
      if (raw && typeof raw === "object") walk(raw, depth + 1);
      else if (typeof raw === "string" && raw.trim().startsWith("{")
          && raw.length <= 64 * 1024) {
        try { walk(JSON.parse(raw), depth + 1); } catch { /* 非 JSON */ }
      }
    }
  };
  walk(parsed, 0);
  return subset;
}

// 网盘推送直读当前接口仓（用户 2026-12-26 方向）：推送凭据
// 直接读 runtime/<digest>/<configId>/db.json 里的原始
// quarkCookie（及各盘对应键）原样使用，绕过认领副本、Swift
// 扫描评分与多层归一——那些层按长度/键数选候选、去重拼接，
// 送出的形态与蜘蛛读到的不一致（file/sort 401/31004）。
// 只做蜘蛛同款最小提取：按 canonical 键名（及别名）找值，
// 字符串原样；{cookie|token|value} 取字段；pan.<provider>.
// config 的 JSON 字符串取其 cookie/token 字段；[{name,value}]
// 拼回。候选选择按深度+键名精确度，不按长度（最长胜出正是
// 选错份的来源）。找不到/读不了返回 null，调用方回退主机
// 主机凭据，不拖垮推送。
function rawCredentialString(raw, depth = 0) {
  if (depth > 3) return null;
  if (typeof raw === "string") {
    const text = raw.trim();
    return text && text.length <= 32 * 1024 ? text : null;
  }
  if (Array.isArray(raw)) {
    const pairs = raw.flatMap(item => {
      if (!isPlainObject(item)) return [];
      const { name, value } = item;
      return typeof name === "string" && typeof value === "string"
        && name && value ? [`${name}=${value}`] : [];
    });
    return pairs.length ? pairs.join("; ") : null;
  }
  if (!isPlainObject(raw)) return null;
  for (const key of ["cookie", "token", "value", "refreshToken"]) {
    const value = rawCredentialString(raw[key], depth + 1);
    if (value) return value;
  }
  if (typeof raw.config === "string") {
    const text = raw.config.trim();
    if (text.startsWith("{")) {
      try {
        return rawCredentialString(JSON.parse(text), depth + 1);
      } catch { /* 非 JSON，按 cookie 串判 */ }
    }
    if (text.includes("=")) return text;
  }
  return null;
}

export async function readRawWarehouseCredentials(
  runtimeRoot, digest, configId, options = {}) {
  if (!runtimeRoot
      || !/^[a-f0-9]{8,128}$/.test(digest || "")
      || !/^[a-f0-9]{8,64}$/.test(configId || "")) return null;
  const warehouseDir = path.join(runtimeRoot, digest, configId);
  const file = path.join(warehouseDir, "db.json");
  let parsed;
  try {
    const info = await stat(file);
    if (!info.isFile() || info.size > CONFIG_DB_MAX_BYTES) return null;
    parsed = JSON.parse(await readFile(file, "utf8"));
  } catch { return null; }
  // 轮换仓未必写在 db.json：蜘蛛 localDb 可能落同仓其它
  // 状态文件（*config.json/*.db.json/*-auth），也可能经
  // scopedFS 残余绕过落 cwd 根真身 wexfnwconfig.json
  // （2026-12-26 诊断：仓内 db.json 只有 5 凭据键、无
  // 轮换键，cwd 真身 128 键——扩扫同仓仍无 +轮换仓）。
  // cwd 状态文件只进轮换查找池，命中仍须 md5 精确键+
  // __pus 同源双门，别账号/别接口轮换值不串用；凭据
  // 本体仍只认仓内 db.json 原始键。
  const rotationDocs = [{ name: "db.json", origin: "仓", doc: parsed }];
  const inventoryParts = [];
  const fileTypeNote = (name) => {
    const lower = name.toLowerCase();
    if (lower === "db.json") return "db.json";
    if (lower.endsWith(".db.json")) return "*.db.json";
    if (lower.includes("config") && lower.endsWith(".json")) return "*config.json";
    if (isAuthStateName(lower)) return "*-auth";
    const dot = lower.lastIndexOf(".");
    return dot > 0 ? `*${lower.slice(dot)}` : "无后缀";
  };
  const keyShapeNote = (doc) => {
    let keys = 0, md5Keys = 0, rotationKeys = 0, nested = 0;
    const walkKeys = (node, depth) => {
      if (depth > 6 || node === null || typeof node !== "object") return;
      if (Array.isArray(node)) {
        for (const item of node) walkKeys(item, depth + 1);
        return;
      }
      for (const [key, raw] of Object.entries(node)) {
        keys += 1;
        if (/^[a-f0-9]{32}$/.test(key)) md5Keys += 1;
        if (/^\/?(quark|uc)\/[a-f0-9]{32}$/.test(key)) rotationKeys += 1;
        if (raw && typeof raw === "object") {
          nested += 1;
          walkKeys(raw, depth + 1);
        } else if (typeof raw === "string"
            && raw.trim().startsWith("{") && raw.length <= 256 * 1024) {
          try { walkKeys(JSON.parse(raw), depth + 1); } catch { /* 非JSON */ }
        }
      }
    };
    walkKeys(doc, 0);
    return `键${keys}/md5键${md5Keys}/轮换键${rotationKeys}/嵌套${nested}`;
  };
  inventoryParts.push(`仓db.json:${keyShapeNote(parsed)}`);
  const scanStateDir = async (dir, origin) => {
    let names = [];
    try { names = await readdir(dir); } catch { return; }
    for (const name of names.sort()) {
      if (origin === "仓" && name === "db.json") continue;
      if (name !== "db.json" && !isStateFileName(name)) continue;
      // cwd 只认已知真身名，防扫到无关 config 噪声/误读。
      if (origin === "cwd"
          && !["db.json", "wexfnwconfig.json", "default.db.json",
               ".guazi-auth.json"].includes(name.toLowerCase())
          && !isAuthStateName(name.toLowerCase())) continue;
      try {
        const sibling = path.join(dir, name);
        const info = await stat(sibling);
        if (!info.isFile() || info.size > CONFIG_DB_MAX_BYTES) {
          inventoryParts.push(`${origin}${fileTypeNote(name)}:超限/非文件`);
          continue;
        }
        const doc = JSON.parse(await readFile(sibling, "utf8"));
        if (doc && typeof doc === "object") {
          rotationDocs.push({ name, origin, doc });
          inventoryParts.push(
            `${origin}${fileTypeNote(name)}:${keyShapeNote(doc)}`);
        } else {
          inventoryParts.push(`${origin}${fileTypeNote(name)}:非对象`);
        }
      } catch {
        inventoryParts.push(`${origin}${fileTypeNote(name)}:解析失败`);
      }
    }
  };
  await scanStateDir(warehouseDir, "仓");
  const cwdRoot = options.cwdRoot; // 仅调用方显式传（真机入口），桌面/测试不扫 cwd
  if (cwdRoot && path.resolve(cwdRoot) !== path.resolve(warehouseDir)) {
    await scanStateDir(cwdRoot, "cwd");
  }
  // 盘点只报结构（文件类型/键数/md5键/轮换键/嵌套），
  // 不报文件名全称与任何值；限长防诊断 1000 字截断。
  const inventory = [...new Set(inventoryParts)].join(",").slice(0, 260);
  if (!parsed || typeof parsed !== "object") return null;
  const best = new Map();
  const walk = (node, depth) => {
    if (depth > 6 || node === null || typeof node !== "object") return;
    if (Array.isArray(node)) {
      for (const item of node) walk(item, depth + 1);
      return;
    }
    for (const [key, raw] of Object.entries(node)) {
      const canonical = NORMALIZED_CREDENTIAL_ALIASES
        .get(normalizedCredentialKey(key));
      if (canonical) {
        const value = rawCredentialString(raw);
        if (value && isPlausibleCredentialValue(value, canonical)) {
          // Exact canonical key beats alias; shallower beats
          // deeper; first wins ties. Never longest-wins.
          const rank = (key === canonical ? 0 : 1) * 100 + depth;
          const existing = best.get(canonical);
          if (!existing || rank < existing.rank) {
            best.set(canonical, { value, rank, key });
          }
        }
      }
      if (raw && typeof raw === "object") walk(raw, depth + 1);
    }
  };
  walk(parsed, 0);
  if (best.size === 0) return null;
  // 蜘蛛轮换仓（2026-12-26 推送 401/31004 根因层）：夸克/UC
  // 蜘蛛 init 时以 ckey=md5(配置 cookie) 查 localDb 轮换仓
  // {"/quark/<ckey>": "<轮换后 cookie>"}（Java QuarkApi
  // local "quark"/"cookie" {ckey: cookie} 同形），命中就用
  // 轮换值、每次响应 Set-Cookie __puus 拼接后回写轮换仓；
  // 配置里的原始 cookie 永不更新。__puus 约 3 小时过期且
  // 服务端仅在请求不带 __puus 时重发（AList #9596），所以
  // 原始仓 __puus 早已失效而蜘蛛靠轮换仓一直能播——直读
  // 只取原始键必然 31004。只认 md5(原始值) 精确命中的
  // 轮换键（隔离：别账号/别接口的轮换值不串用）。
  const rotatedFor = (canonical, baseValue) => {
    const provider = canonical === "quarkCookie" ? "quark"
      : canonical === "ucCookie" ? "uc" : null;
    if (!provider || !baseValue.includes("__pus=")) return null;
    // md5 基底变体：蜘蛛 init 拿到的配置 cookie 可能已经过
    // 其归一（分号空格拼接/去重）或只剩最小对，原始串
    // md5 对不上就查不到轮换仓。变体只扩查找键，命中仍
    // 要求 __pus 同源（consider 内校验），不串账号。
    const pairs = baseValue.split(";").map(part => part.trim())
      .filter(part => part.includes("="));
    const seen = new Set();
    const deduped = pairs.filter(part => {
      const name = part.split("=")[0].trim();
      if (seen.has(name)) return false;
      seen.add(name);
      return true;
    });
    const minimalPairs = pairs.filter(part =>
      /^__(pus|puus)=/.test(part));
    const minimal = minimalPairs.join("; ");
    // 蜘蛛 cfg.cookie 形态未知：原始/归一/去重/最小对
    // 及无空格、尾分号、最小对逆序、键排序变体全试
    // md5（只扩查找键，命中仍双门校验不串账号）。
    const baseVariants = [
      ["原始", baseValue], ["trim", baseValue.trim()],
      ["归一", pairs.join("; ")], ["归一无空格", pairs.join(";")],
      ["去重", deduped.join("; ")],
      ["去重无空格", deduped.join(";")],
      ["最小对", minimal],
      ["最小对无空格", minimalPairs.join(";")],
      ["最小对逆序", [...minimalPairs].reverse().join("; ")],
      ["尾分号", `${pairs.join("; ")};`],
      ["键排序", [...deduped].sort().join("; ")]
    ].filter(([, value]) => value);
    const ckeyVariants = new Map(baseVariants.map(([label, value]) =>
      [createHash("md5").update(value).digest("hex"), label]));
    let found = null;
    const consider = (key, value) => {
      if (found || typeof value !== "string") return;
      const text = value.trim();
      if (!text.includes("__pus=") || text === baseValue.trim()) return;
      const basePus = baseValue.match(/(?:^|;\s*)__pus=([^;]*)/)?.[1];
      const foundPus = text.match(/(?:^|;\s*)__pus=([^;]*)/)?.[1];
      if (!basePus || foundPus !== basePus) return;
      for (const [ckey, variant] of ckeyVariants) {
        if (key === ckey || key === `/${provider}/${ckey}`
            || key === `${provider}/${ckey}`) {
          found = { value: text, variant,
            keyForm: key === ckey ? "裸md5键" : "路径键" };
          return;
        }
      }
    };
    const walkRotated = (node, depth) => {
      if (found || depth > 6 || node === null
          || typeof node !== "object") return;
      if (Array.isArray(node)) {
        for (const item of node) walkRotated(item, depth + 1);
        return;
      }
      for (const [key, raw] of Object.entries(node)) {
        consider(key, raw);
        if (raw && typeof raw === "object") walkRotated(raw, depth + 1);
        else if (typeof raw === "string"
            && raw.trim().startsWith("{") && raw.length <= 64 * 1024) {
          try { walkRotated(JSON.parse(raw), depth + 1); }
          catch { /* 非 JSON 字符串 */ }
        }
      }
    };
    for (const entry of rotationDocs) {
      walkRotated(entry.doc, 0);
      if (found) {
        return { ...found, fileType: entry.origin
          + (entry.name === "db.json" ? "db.json"
            : entry.name.toLowerCase().includes("config")
              ? "*config.json" : "状态文件") };
      }
    }
    return null;
  };
  const values = {};
  const sources = {};
  const rotation = {};
  for (const [canonical, entry] of best) {
    const rotated = rotatedFor(canonical, entry.value);
    values[canonical] = rotated?.value || entry.value;
    sources[canonical] = rotated ? `${entry.key}+轮换仓` : entry.key;
    rotation[canonical] = rotated
      ? `命中${rotated.fileType}/${rotated.keyForm}/${rotated.variant}md5`
      : "未命中";
  }
  return { values, sources, rotation, inventory };
}

// 诊断判层只报键名：顶层键名（限量、限长、字符白名单）
// 与抽到的凭据 canonical 键名，绝不报值。
function topKeyNames(parsed) {
  return Object.keys(parsed).slice(0, 8).map(key =>
    /^[A-Za-z0-9_.\-\u4e00-\u9fff]{1,32}$/.test(key) ? key : "?");
}

function isAuthStateName(lower) {
  return /(^|[._-])auth($|[._-])/.test(lower)
    || lower.endsWith("-auth") || lower.endsWith(".auth")
    || lower.endsWith("_auth");
}

// bundle 自有状态文件名（db.json 之外）：*config.json /
// *.db.json / *-auth。内容门在救援层（只抽凭据键、无
// 凭据键不算候选），文件名本身不证明有凭据。
function isStateFileName(name) {
  const lower = name.toLowerCase();
  if (lower === "db.json") return false;
  return lower.endsWith(".db.json")
    || (lower.includes("config") && lower.endsWith(".json"))
    || isAuthStateName(lower);
}

function credentialValueHash(value) {
  return createHash("sha256").update(String(value)).digest("hex");
}

const STATE_CLAIM_MARKER = ".ym-claimed-";

async function readStateClaimMarkers(file) {
  const dir = path.dirname(file);
  const prefix = `${path.basename(file)}${STATE_CLAIM_MARKER}`;
  const markers = new Map();
  const entries = await readdir(dir).catch(() => []);
  for (const entry of entries) {
    if (!entry.startsWith(prefix)) continue;
    const owner = entry.slice(prefix.length);
    if (!/^[a-f0-9]{8,64}$/.test(owner)) continue;
    try {
      const marker = JSON.parse(
        await readFile(path.join(dir, entry), "utf8"));
      if (isPlainObject(marker)) markers.set(owner, marker);
    } catch { /* 标记损坏按无标记，合并仍 fill-missing */ }
  }
  return markers;
}

async function writeStateClaimMarker(file, configId, subset, mtimeMs) {
  const marker = { v: 1, sourceMtimeMs: mtimeMs || 0, keys: {} };
  for (const [key, value] of Object.entries(subset)) {
    marker.keys[key] = credentialValueHash(value);
  }
  const target = `${file}${STATE_CLAIM_MARKER}${configId}`;
  const tmp = `${target}.tmp-${process.pid}`;
  try {
    await writeFile(tmp, JSON.stringify(marker), { mode: 0o600 });
    await rename(tmp, target);
    return true;
  } catch {
    await rm(tmp, { force: true }).catch(() => {});
    return false;
  }
}

// 失败原因分级进面包屑：此前 >64MB/解析失败/空壳一律当不存在，
// 诊断「凭据=无」无从判层。只报原因与字节数，不报内容。
async function inspectConfigDB(file) {
  let info;
  try {
    info = await stat(file);
  } catch {
    return { file, ok: false, reason: "missing" };
  }
  if (!info.isFile()) return { file, ok: false, reason: "not-file" };
  if (info.size <= 2) {
    return { file, ok: false, reason: "empty", size: info.size };
  }
  if (info.size > CONFIG_DB_MAX_BYTES) {
    return { file, ok: false, reason: "too-large", size: info.size };
  }
  let parsed;
  try {
    parsed = JSON.parse(await readFile(file, "utf8"));
  } catch {
    return { file, ok: false, reason: "parse-failed", size: info.size };
  }
  if (!isPlainObject(parsed) || !Object.keys(parsed).length) {
    return { file, ok: false, reason: "no-keys", size: info.size };
  }
  // 内容分：凭据/WebDAV 都在 db.json 里，空壳 db
  // （新包崩溃会话刚建、只有默认键）分数低，不能
  // 覆盖好备份、也不能挡住迁移（用户 2026-12-16
  // 网盘 cookie+WebDAV 全没）。
  const credentialSubset = extractCredentialSubset(parsed);
  return { file, ok: true, size: info.size, mtimeMs: info.mtimeMs,
    score: JSON.stringify(parsed).length, keys: countKeys(parsed),
    topKeys: topKeyNames(parsed),
    credentialKeys: Object.keys(credentialSubset),
    credentialSubset, parsed };
}

async function validConfigDB(file) {
  const inspected = await inspectConfigDB(file);
  return inspected.ok ? inspected : null;
}

// 深合并缺项：当前非空值优先，缺/空从候选递归补。
function fillMissing(dst, src) {
  for (const [k, v] of Object.entries(src)) {
    const cur = dst[k];
    if (isPlainObject(v) && isPlainObject(cur)) {
      fillMissing(cur, v);
    } else if (cur === undefined || cur === null || cur === ""
               || (Array.isArray(cur) && !cur.length)) {
      dst[k] = v;
    }
  }
  return dst;
}

// 该旧池文件的键是否已全部落进目标（值非空处不要求相等，
// 当前值优先；只判缺键，避免封存后丢键）。
function isContainedIn(target, src) {
  for (const [k, v] of Object.entries(src)) {
    const cur = target[k];
    if (isPlainObject(v) && isPlainObject(cur)) {
      if (!isContainedIn(cur, v)) return false;
    } else if (cur === undefined || cur === null || cur === ""
               || (Array.isArray(cur) && !cur.length)) {
      // 源本身为空值时不算缺键。
      if (!(v === undefined || v === null || v === ""
            || (Array.isArray(v) && !v.length))) return false;
    }
  }
  return true;
}

// 无主旧池候选：所有 digest 目录的无子目录 db.json、其旧版
// 无后缀封存 db.json.legacy-claimed、滚动备份根同名两文件。
// 带归属后缀的封存（.legacy-claimed-<configId>）是终局，不扫。
async function legacyPoolFiles(runtimeRoot) {
  const files = [];
  const entries = await readdir(runtimeRoot, { withFileTypes: true })
    .catch(() => []);
  for (const entry of entries) {
    if (!entry.isDirectory()) continue;
    const dir = path.join(runtimeRoot, entry.name);
    files.push(path.join(dir, "db.json"));
    files.push(path.join(dir, "db.json.legacy-claimed"));
  }
  return [...new Set(files)];
}

// 全仓盘点（2026-12-23）：诊断凭据全无、候选0、旧池0，但
// 配置中心一直有 cookie——数据在，只是扫错地方。此前扫描
// 盲区：.config-backup/<configId> 备份分仓（只写不读）、
// 带归属后缀封存 db.json.legacy-claimed-<configId>（终局
// 不扫）、别的接口仓（隔离不扫）。三处都不可见，诊断无从
// 判层。盘点只读遍历 runtime 全仓分类计数，只报文件数与
// 键数，绝不报值；备份分仓与本仓封存是同接口数据，纳入
// 认领候选（见 migrateEngineConfig）；别仓只盘点不合并，
// 跨仓一次性迁移开关 allowCrossWarehouseRescue 默认关，
// 用户确认后才执行（且仍须 committed 门确认，只复制
// 缺项、不封存不删除源仓）。
const CONFIG_FILE_PATTERN =
  /^db\.json(?:\.legacy-claimed(?:-([a-f0-9]{8,64}))?)?$/;
const INVENTORY_MAX_FILES = 64;
const INVENTORY_MAX_BYTES = 128 * 1024 * 1024;

// 三根深扫（2026-12-23 cookie 脱钩批）：12-16 同 isolate
// 删 worker 后 cwd 变 Caches/TVBox/MobileSpider，bundle
// 硬编码 ./db.json 绕过 scopedFS 落 cwd 根，配置中心一直
// 读写那份能播；runtime 树盘点/认领却只看
// MobileSpiderConfig/runtime，诊断全仓全 0。旧 Swift 扫描
// 三根（MobileSpiderConfig、Caches/TVBox/MobileSpider、
// Caches/TVBox/SpiderGateway/runtime）整棵能读到，现把
// 网关盘点与救援候选同样放宽到三根任意深度：只报相对
// 层级与键数不报值，visited/matched/深度三重 cap 防爆
// （bundles/jars/LocalBundles 都在树内）。根路径按生产
// 形状推导（runtimeRoot=<MobileSpiderConfig>/runtime、
// cwd=<MobileSpider>）；形状不符（桌面/测试临时目录）
// 不自动扫，避免误扫宿主目录，测试经 scope.legacyRoots
// 显式注入。cwd 根排第一：脱钩落点最可能在那，防配置
// 根大树先耗完 visited cap。
const DEEP_MAX_VISITED_PER_ROOT = 4000;
const DEEP_MAX_STRONG = 64;
const DEEP_MAX_WEAK = 16;
const DEEP_MAX_DEPTH = 8;
const DEEP_LIST_MAX = 20;
// 救援候选不进包体目录：bundles/jars/LocalBundles 里的
// db.json 是包内文件/模板，不是配置中心落点，合并+封存
// 会污染凭据且改坏包体。盘点仍列出，只是不救援。
const DEEP_CANDIDATE_SKIP_SEGMENTS = new Set(
  ["bundles", "jars", "LocalBundles"]);

function legacyScanRoots(runtimeRoot, scope = {}) {
  if (Array.isArray(scope.legacyRoots)) {
    return scope.legacyRoots.filter(root => root?.dir)
      .map(root => ({ label: root.label || path.basename(root.dir),
        dir: root.dir }));
  }
  const roots = [];
  const cwd = scope.cwdRoot || process.cwd();
  if (path.basename(cwd) === "MobileSpider") {
    roots.push({ label: "cwd根", dir: cwd });
    roots.push({ label: "SpiderGateway根",
      dir: path.join(path.dirname(cwd), "SpiderGateway", "runtime") });
  }
  const configRoot = path.dirname(runtimeRoot);
  if (path.basename(configRoot) === "MobileSpiderConfig") {
    roots.push({ label: "配置根", dir: configRoot });
  }
  return roots;
}

function isUnderDir(file, dir) {
  const rel = path.relative(dir, file);
  return rel === "" || (!rel.startsWith("..") && !path.isAbsolute(rel));
}

// 强匹配（db/config 落点形态）优先占 cap，弱匹配（其它
// .json）限量，避免包体 json 淹没真正的 db.json。
function deepMatchTier(name) {
  const lower = name.toLowerCase();
  // 状态文件同强匹配：default.db.json 此前只算 weak .json、
  // .guazi-auth 无 .json 后缀根本不入列，真身在盘点里
  // 要么弱要么 invisible。认领标记文件不入列。
  if (lower.includes(STATE_CLAIM_MARKER)) return null;
  if (lower.startsWith("db.json") || lower.endsWith(".db")
      || lower.endsWith(".db.json") || isAuthStateName(lower)
      || (lower.includes("config") && lower.endsWith(".json"))) {
    return "strong";
  }
  return lower.endsWith(".json") ? "weak" : null;
}

// 相对层级展示：长 hex 段（digest/configId）截 8 位，
// 封存后缀同理，只报层级不报完整标识与值。
function shortRel(rel) {
  return rel.split("/").map(segment =>
    /^[a-f0-9]{16,64}$/.test(segment) ? segment.slice(0, 8)
      : segment.replace(/legacy-claimed-([a-f0-9]{8})[a-f0-9]*/,
        "legacy-claimed-$1")).join("/");
}

async function deepScanRoots(roots) {
  const strong = [];
  const weak = [];
  let visited = 0;
  let truncated = 0;
  for (const root of roots) {
    let rootVisited = 0;
    // BFS：浅层落点（cwd 根 db.json）先于深层包体文件命中。
    const queue = [{ dir: root.dir, rel: "", depth: 0 }];
    while (queue.length) {
      const { dir, rel, depth } = queue.shift();
      const entries = await readdir(dir, { withFileTypes: true })
        .catch(() => []);
      for (const entry of entries) {
        if (rootVisited >= DEEP_MAX_VISITED_PER_ROOT) {
          truncated += 1;
          continue;
        }
        rootVisited += 1;
        visited += 1;
        const entryRel = rel ? `${rel}/${entry.name}` : entry.name;
        const file = path.join(dir, entry.name);
        if (entry.isDirectory()) {
          if (depth < DEEP_MAX_DEPTH) {
            queue.push({ dir: file, rel: entryRel, depth: depth + 1 });
          } else {
            truncated += 1;
          }
          continue;
        }
        // 符号链接 isFile/isDirectory 皆 false，天然跳过防环。
        if (!entry.isFile()) continue;
        const tier = deepMatchTier(entry.name);
        if (!tier) continue;
        const item = { file, rootLabel: root.label, rel: entryRel,
          depth: depth + 1, name: entry.name, tier };
        if (tier === "strong") {
          if (strong.length < DEEP_MAX_STRONG) strong.push(item);
          else truncated += 1;
        } else if (weak.length < DEEP_MAX_WEAK) {
          weak.push(item);
        } else {
          truncated += 1;
        }
      }
    }
  }
  return { matched: [...strong, ...weak], visited, truncated };
}

// 脱钩落点分类：runtime 树外的 db.json 形态文件。
// unowned=无归属段（cwd 根/配置根/旧网关根的无主落点，
// 与旧池同口径认领+封存）；same=路径含当前 configId 或
// 本仓封存（同接口救援副本，不封存）；cross=别仓段/别仓
// 封存（隔离，只盘点，跨仓开关开且确认才复制）。
// 64 位 hex 段是 digest 不是 configId，不算归属。
function detachedKind(item, runtimeRoot, configId) {
  if (isUnderDir(item.file, runtimeRoot)) return null;
  const sealed = /^(?:db\.json|[\w.-]+\.db\.json)\.legacy-claimed(?:-([a-f0-9]{8,64}))?$/
    .exec(item.name);
  if (item.name !== "db.json" && !sealed
      && !isStateFileName(item.name)) return null;
  const segments = item.rel.split("/").slice(0, -1);
  if (segments.some(segment =>
      DEEP_CANDIDATE_SKIP_SEGMENTS.has(segment))) return null;
  if (item.depth > 4) return null;
  if (sealed?.[1]) return sealed[1] === configId ? "same" : "cross";
  if (configId && segments.includes(configId)) return "same";
  if (segments.some(segment => /^[a-f0-9]{8,63}$/.test(segment))) {
    return "cross";
  }
  return "unowned";
}

function classifyConfigFile(name, ownerId, configId, inBackup) {
  const match = CONFIG_FILE_PATTERN.exec(name)
    || /^[\w.-]+\.db\.json(?:\.legacy-claimed(?:-([a-f0-9]{8,64}))?)?$/
      .exec(name);
  if (!match) {
    // 接口仓/备份分仓内的状态文件（wexfnwconfig.json /
    // .guazi-auth 已被 scopedFS 重定向进仓）同桶盘点；
    // 无归属段的状态文件不进 runtime 桶（深扫判脱钩）。
    if (isStateFileName(name) && (ownerId || inBackup)) {
      if (inBackup) {
        if (!ownerId) return "backupRoot";
        return ownerId === configId ? "backupCurrent" : "backupOther";
      }
      return ownerId === configId ? "current" : "otherInterface";
    }
    return name.startsWith("db.json.") ? "otherFiles" : null;
  }
  const sealedOwner = match[1] || "";
  if (sealedOwner) {
    return sealedOwner === configId ? "sealedCurrent" : "sealedOther";
  }
  if (inBackup) {
    if (!ownerId) return "backupRoot";
    return ownerId === configId ? "backupCurrent" : "backupOther";
  }
  if (!ownerId) return "legacyPool";
  return ownerId === configId ? "current" : "otherInterface";
}

// 遍历 runtime 两层：<digest>/[<configId>/]db* 与
// .config-backup/[<configId>/]db*。返回 [{file, bucket}]，
// 不读内容；内容键数由 inventoryEngineConfig 统计。
async function walkConfigFiles(runtimeRoot, configId) {
  const found = [];
  const entries = await readdir(runtimeRoot, { withFileTypes: true })
    .catch(() => []);
  const scanDir = async (dir, ownerId, inBackup) => {
    const names = await readdir(dir, { withFileTypes: true })
      .catch(() => []);
    for (const name of names) {
      if (!name.isFile()) continue;
      const bucket = classifyConfigFile(
        name.name, ownerId, configId, inBackup);
      if (bucket) found.push({ file: path.join(dir, name.name), bucket });
    }
  };
  for (const entry of entries) {
    if (!entry.isDirectory()) continue;
    const dir = path.join(runtimeRoot, entry.name);
    const inBackup = entry.name === CONFIG_BACKUP_DIR;
    await scanDir(dir, "", inBackup);
    const subEntries = await readdir(dir, { withFileTypes: true })
      .catch(() => []);
    for (const sub of subEntries) {
      if (!sub.isDirectory()) continue;
      // 接口子目录名是 hex configId；其余子目录不是仓，不扫。
      if (!/^[a-f0-9]{8,64}$/.test(sub.name)) continue;
      await scanDir(path.join(dir, sub.name), sub.name, inBackup);
    }
  }
  return found;
}

const INVENTORY_LABELS = [
  ["current", "本仓"], ["backupCurrent", "备份分仓"],
  ["sealedCurrent", "封存本仓"], ["legacyPool", "旧池"],
  ["backupRoot", "备份根"], ["otherInterface", "别仓"],
  ["backupOther", "别仓备份"], ["sealedOther", "封存别仓"],
  ["otherFiles", "其他db文件"]
];

// 只读盘点：每桶文件数/键数（拒收文件键数记 0 并计拒收），
// 外加三根深扫相对层级清单。返回值不含任何凭据值；
// summary 可直接进诊断面包屑。runtime 树无 db 而三根有
// 脱钩候选时标 detachedSuspect，诊断报疑落点脱钩+层级，
// 不再只报全 0 吓人（数据在配置中心、只是落点脱钩）。
export async function inventoryEngineConfig(runtimeRoot, scope = {}) {
  const configId = /^[a-f0-9]{8,64}$/.test(scope.configId || "")
    ? scope.configId : "";
  const files = await walkConfigFiles(runtimeRoot, configId);
  const buckets = {};
  for (const [bucket] of INVENTORY_LABELS) {
    buckets[bucket] = { files: 0, keys: 0, rejected: 0 };
  }
  let inspectedBytes = 0;
  let truncated = 0;
  const inspectedByFile = new Map();
  for (const [index, entry] of files.entries()) {
    const stat = buckets[entry.bucket];
    stat.files += 1;
    if (entry.bucket === "otherFiles") continue;
    if (index >= INVENTORY_MAX_FILES
        || inspectedBytes > INVENTORY_MAX_BYTES) {
      truncated += 1;
      continue;
    }
    const inspected = await inspectConfigDB(entry.file);
    inspectedByFile.set(entry.file, inspected);
    inspectedBytes += inspected.size || 0;
    if (inspected.ok) stat.keys += inspected.keys;
    else if (inspected.reason !== "missing") stat.rejected += 1;
  }
  const roots = legacyScanRoots(runtimeRoot, scope);
  const deepScan = roots.length
    ? await deepScanRoots(roots)
    : { matched: [], visited: 0, truncated: 0 };
  const deep = [];
  for (const item of deepScan.matched) {
    let inspected = inspectedByFile.get(item.file);
    if (!inspected) {
      // 弱匹配 json 只在小文件时数键，防包体大 json 拖慢盘点。
      const info = await stat(item.file).catch(() => null);
      if (!info || inspectedBytes > INVENTORY_MAX_BYTES
          || (item.tier === "weak" && info.size > 2 * 1024 * 1024)) {
        inspected = { ok: false, reason: "skipped", size: info?.size || 0 };
      } else {
        inspected = await inspectConfigDB(item.file);
        inspectedBytes += inspected.size || 0;
      }
    }
    // runtime 树内文件 kind 为 null（不重复救援），但判层
    // 要报仓属：default.db.json 在别仓段是 cross 隔离、
    // 不是没扫到。scope 只展示，救援口径仍走桶分类。
    const segments = item.rel.split("/").slice(0, -1);
    const scope = !isUnderDir(item.file, runtimeRoot) ? ""
      : configId && segments.includes(configId) ? "same"
      : segments.some(segment => /^[a-f0-9]{8,63}$/.test(segment))
        ? "cross" : "unowned";
    deep.push({ ...item, keys: inspected.ok ? inspected.keys : 0,
      size: inspected.size || 0,
      rejected: inspected.ok ? "" : inspected.reason,
      topKeys: inspected.ok ? inspected.topKeys : [],
      credentialKeys: inspected.ok ? inspected.credentialKeys : [],
      scope,
      kind: detachedKind(item, runtimeRoot, configId) });
  }
  const detached = deep.filter(item => item.kind && item.keys > 0);
  const runtimeDBFiles = files
    .filter(entry => entry.bucket !== "otherFiles").length;
  const detachedSuspect = runtimeDBFiles === 0 && detached.length > 0;
  const deepList = [...deep].sort((a, b) =>
    (b.name === "db.json") - (a.name === "db.json")
    || a.depth - b.depth || b.keys - a.keys);
  const deepSummary = deepList.slice(0, DEEP_LIST_MAX)
    .map(item => `${item.rootLabel}/${shortRel(item.rel)}:键${item.keys}`
      + (item.rejected && item.rejected !== "skipped"
        ? `/拒收${item.rejected}` : "")
      + (item.kind ? `/${item.kind}`
        : item.scope ? `/${item.scope}` : "")
      // 判层键名分类（只报键名不报值）：真身形态
      // （顶键 config/_meta/pan）与抽到的凭据键一目了然，
      // 下次候选0 能直接判是文件名/隔离/内容哪一层。
      + (item.topKeys?.length
        ? `/顶键[${item.topKeys.join(",")}]` : "")
      + (item.credentialKeys?.length
        ? `/凭据键[${item.credentialKeys.join(",")}]` : ""))
    .join(" ")
    + (deepList.length > DEEP_LIST_MAX
      ? ` +${deepList.length - DEEP_LIST_MAX}` : "");
  const summary = INVENTORY_LABELS
    .map(([bucket, label]) => {
      const stat = buckets[bucket];
      return `${label}${stat.files}文件/键${stat.keys}`
        + (stat.rejected ? `/拒收${stat.rejected}` : "");
    }).join(" ")
    + (truncated ? ` 截断${truncated}` : "")
    + (roots.length
      ? ` 三根深扫[${deepSummary || "无"}]`
        + (deepScan.truncated ? ` 深扫截断${deepScan.truncated}` : "")
      : "")
    + (detachedSuspect
      ? ` 疑落点脱钩[${detached.map(item =>
          `${item.rootLabel}/${shortRel(item.rel)}:键${item.keys}`)
          .join(" ")}]`
      : "");
  return { configId: configId.slice(0, 8), buckets,
    totalFiles: files.length, truncated, summary,
    deep, detached, detachedSuspect,
    deepVisited: deepScan.visited, deepTruncated: deepScan.truncated };
}

function claimBreadcrumb(message) {
  recordStage(`凭据认领 ${message}`);
  console.error(`CatVod config claim: ${message}`);
}

// 逐文件封存：目标已含该文件全部键才改名带归属后缀；
// 未含（合并失败/写入失败）保留原文件下次重试。
async function sealLegacyFiles(files, targetParsed, configId) {
  let sealed = 0;
  const unsealed = [];
  for (const candidate of files) {
    if (!isContainedIn(targetParsed, candidate.parsed)) {
      unsealed.push(path.basename(path.dirname(candidate.file)));
      continue;
    }
    try {
      await rename(candidate.file,
        `${candidate.file}.legacy-claimed-${configId}`);
      sealed += 1;
    } catch {
      unsealed.push(path.basename(path.dirname(candidate.file)));
    }
  }
  return { sealed, unsealed };
}


// 状态文件候选：只抽凭据键；无凭据键且无本仓认领标记
// 不算候选（盘点顶键已判层）。已被别接口认领标记的真身
// 判 cross 隔离，跨仓开关开且确认才复制子集、不改标记。
async function stateCandidateFrom(inspected, options) {
  const { kind, label, configId, crossWarehouse } = options;
  const markers = await readStateClaimMarkers(inspected.file);
  const ownMarker = markers.get(configId) || null;
  const claimedOther = [...markers.keys()]
    .some(owner => owner !== configId);
  if (claimedOther && !ownMarker && !crossWarehouse) {
    return { rejected: `${label}:claimed-other` };
  }
  const subset = inspected.credentialSubset || {};
  if (!Object.keys(subset).length && !ownMarker) return null;
  return { file: inspected.file, subset,
    mtimeMs: inspected.mtimeMs, size: inspected.size,
    kind, label, ownMarker, claimedOther };
}

// 状态子集应用：无标记只填缺项（当前仓优先）；有本仓
// 标记时真身对标记键权威——配置中心改值传播、删值同步
// 删除（仅当目标值哈希仍等于上次合并值），目标仓独立
// 写入的值哈希不符、永不覆盖/删除。
function applyStateSubset(merged, candidate) {
  const changed = [];
  const markerKeys = isPlainObject(candidate.ownMarker?.keys)
    ? candidate.ownMarker.keys : null;
  if (markerKeys) {
    for (const [key, hash] of Object.entries(markerKeys)) {
      if (!(key in candidate.subset) && merged[key] !== undefined
          && credentialValueHash(merged[key]) === hash) {
        delete merged[key];
        changed.push(key);
      }
    }
  }
  for (const [key, value] of Object.entries(candidate.subset)) {
    const currentValue = merged[key];
    const fillable = currentValue === undefined
      || currentValue === null || currentValue === "";
    const ownMerged = markerKeys
      && credentialValueHash(currentValue ?? "") === markerKeys[key];
    if ((fillable || ownMerged) && currentValue !== value) {
      merged[key] = value;
      changed.push(key);
    }
  }
  return changed;
}

export async function migrateEngineConfig(runtimeRoot, runtimeDir, scope = {}) {
  const configId = /^[a-f0-9]{8,64}$/.test(scope.configId || "")
    ? scope.configId : "";
  // committed 门：此前已成功加载（Swift 持久化 committed 与
  // 当前 configId 相等）才许封存；未确认只合并读取。
  const claimConfirmed = Boolean(configId) && scope.claimConfirmed === true;
  // 跨仓一次性迁移开关：默认关。用户确认后才由 Swift 侧
  // 打开（UserDefaults ym_cross_warehouse_rescue），且仍须
  // committed 门确认；只复制缺项，源仓不封存不删除。
  const crossWarehouseEnabled =
    scope.allowCrossWarehouseRescue === true;
  const crossWarehouse = crossWarehouseEnabled && claimConfirmed;
  // 全仓盘点（只读、只报键数）：候选0 时也能判层——数据
  // 在备份分仓/本仓封存/别仓哪一桶。合并前盘点，报的是
  // 救援前状态。
  const inventory = configId
    ? await inventoryEngineConfig(runtimeRoot,
        { configId, legacyRoots: scope.legacyRoots,
          cwdRoot: scope.cwdRoot })
    : null;
  if (inventory) {
    claimBreadcrumb(`目标仓${configId.slice(0, 8)} 全仓盘点 `
      + inventory.summary
      + ` 跨仓开关${crossWarehouseEnabled ? 1 : 0}`
      + (crossWarehouseEnabled && !claimConfirmed
        ? "(未确认不执行)" : ""));
  }
  const target = path.join(runtimeDir, "db.json");
  const backupDir = configId
    ? path.join(runtimeRoot, CONFIG_BACKUP_DIR, configId)
    : path.join(runtimeRoot, CONFIG_BACKUP_DIR);
  const current = await validConfigDB(target);
  const candidates = [];
  const stateCandidates = [];
  const legacyCandidates = [];
  const rejected = [];
  const entries = await readdir(runtimeRoot, { withFileTypes: true }).catch(() => []);
  for (const entry of entries) {
    if (!entry.isDirectory() || entry.name === CONFIG_BACKUP_DIR) continue;
    const dir = path.join(runtimeRoot, entry.name);
    if (configId) {
      // 接口隔离：只认同接口子目录（接口更新换 digest 时
      // 同 configId 的旧 db 可迁），别的接口 db 绝不合并。
      const scoped = path.join(dir, configId, "db.json");
      if (scoped === target) continue;
      const candidate = await validConfigDB(scoped);
      if (candidate) candidates.push(candidate);
    } else {
      if (dir === runtimeDir) continue;
      const candidate = await validConfigDB(path.join(dir, "db.json"));
      if (candidate) candidates.push(candidate);
    }
  }
  if (configId) {
    // 无主旧池全扫：跨 digest 无子目录 db + 旧版封存恢复。
    for (const file of await legacyPoolFiles(runtimeRoot)) {
      if (file === target) continue;
      const inspected = await inspectConfigDB(file);
      if (inspected.ok) {
        candidates.push(inspected);
        legacyCandidates.push(inspected);
      } else if (inspected.reason !== "missing") {
        rejected.push(`${path.basename(path.dirname(file))}:`
          + `${path.basename(file)}=${inspected.reason}`
          + (inspected.size ? `(${inspected.size}B)` : ""));
      }
    }
  }
  let crossCandidates = 0;
  if (configId) {
    // 同接口救援候选：备份分仓（此前只写不读，目标仓丢
    // 数据时备份永远回不来）与本仓封存（封存时键已全在
    // 目标仓，目标仓后来丢失/变空壳时它是同接口副本）。
    // 两者都不进 legacyCandidates：不封存、不改名，源
    // 文件原样保留。别仓仅在跨仓开关开且已确认时加入。
    const walked = await walkConfigFiles(runtimeRoot, configId);
    for (const entry of walked) {
      const stateFile = isStateFileName(path.basename(entry.file));
      const sameInterface = entry.bucket === "backupCurrent"
        || entry.bucket === "sealedCurrent"
        // 本仓状态文件（scopedFS 重定向进仓的
        // wexfnwconfig.json/.guazi-auth、换 digest 前同
        // configId 仓的 default.db.json）：只抽凭据键。
        || (stateFile && entry.bucket === "current");
      const cross = crossWarehouse
        && (entry.bucket === "otherInterface"
          || entry.bucket === "backupOther"
          || entry.bucket === "sealedOther");
      if (!sameInterface && !cross) continue;
      if (entry.file === target) continue;
      const inspected = await inspectConfigDB(entry.file);
      if (inspected.ok && stateFile) {
        const label = `${entry.bucket}/`
          + `${path.basename(path.dirname(entry.file)).slice(0, 8)}/`
          + path.basename(entry.file);
        const candidate = await stateCandidateFrom(inspected, {
          kind: cross ? "cross" : "same", label, configId,
          crossWarehouse });
        if (candidate?.rejected) {
          rejected.push(candidate.rejected);
          continue;
        }
        if (!candidate) continue;
        // 备份/封存/旧 digest 状态副本受 mtime 守卫防删除
        // 复活；本仓活真身与已有本仓标记的走标记同步。
        const liveInTarget = path.dirname(entry.file) === runtimeDir;
        if (!cross && current && !liveInTarget && !candidate.ownMarker
            && inspected.mtimeMs < current.mtimeMs) {
          rejected.push(`${label}:older-than-target`);
          continue;
        }
        if (!stateCandidates.some(c => c.file === entry.file)) {
          stateCandidates.push(candidate);
          if (cross) crossCandidates += 1;
        }
        continue;
      }
      if (inspected.ok) {
        // 防删除复活：备份/封存是旧副本，用户在配置中心
        // 删掉 cookie 后引擎落盘使目标仓比副本新，此时
        // 回填等于撤销删除。仅目标仓缺失/无效，或副本
        // 不旧于目标仓（目标被回滚/截断）时才救援。跨仓
        // 是用户确认的一次性动作，不受此守卫。
        if (sameInterface && current
            && inspected.mtimeMs < current.mtimeMs) {
          rejected.push(`${entry.bucket}:older-than-target`);
          continue;
        }
        candidates.push(inspected);
        if (cross) crossCandidates += 1;
      } else if (inspected.reason !== "missing") {
        rejected.push(`${entry.bucket}:`
          + `${path.basename(entry.file)}=${inspected.reason}`
          + (inspected.size ? `(${inspected.size}B)` : ""));
      }
    }
  }
  // 脱钩落点救援（cwd 根 db.json 等已定位落点）：三根深扫
  // 里 runtime 树外的 db.json 形态文件。unowned 与旧池同
  // 口径——深合并缺项（当前仓非空优先，fillMissing）后
  // 确认即封存带归属后缀防复活/串号，未确认只合并读取；
  // 不加 mtime 守卫：目标仓常是新会话空壳、比脱钩真 db
  // 新，守卫会把主救援挡死，防复活靠封存。same 是同
  // 接口副本，受 mtime 守卫防删除复活、不封存。cross
  // 隔离口径不变：跨仓开关默认关，开且确认才复制缺项、
  // 源文件不封存不删除。
  let detachedCandidates = 0;
  const detachedLabels = new Map();
  if (configId && inventory?.deep?.length) {
    const seen = new Set(candidates.map(candidate => candidate.file));
    for (const item of inventory.deep) {
      if (!item.kind || item.file === target || seen.has(item.file)) {
        continue;
      }
      const cross = item.kind === "cross";
      if (cross && !crossWarehouse) continue;
      const inspected = await inspectConfigDB(item.file);
      const label = `${item.rootLabel}/${shortRel(item.rel)}`;
      if (!inspected.ok) {
        if (inspected.reason !== "missing") {
          rejected.push(`脱钩${label}=${inspected.reason}`
            + (inspected.size ? `(${inspected.size}B)` : ""));
        }
        continue;
      }
      if (isStateFileName(item.name)) {
        // 真身文件：只抽凭据键、不整合并、不改名封存，
        // 隔离/防复活靠认领标记（见 stateCandidateFrom）。
        const candidate = await stateCandidateFrom(inspected, {
          kind: item.kind, label, configId, crossWarehouse });
        if (candidate?.rejected) {
          rejected.push(`脱钩${candidate.rejected}`);
          continue;
        }
        if (!candidate) {
          rejected.push(`脱钩${label}:no-credential-keys`
            + `/顶键[${inspected.topKeys.join(",")}]`);
          continue;
        }
        if (item.kind === "same" && current && !candidate.ownMarker
            && inspected.mtimeMs < current.mtimeMs) {
          rejected.push(`脱钩${label}:older-than-target`);
          continue;
        }
        seen.add(item.file);
        if (!stateCandidates.some(c => c.file === item.file)) {
          stateCandidates.push(candidate);
        }
        detachedLabels.set(item.file, label);
        detachedCandidates += 1;
        if (cross) crossCandidates += 1;
        continue;
      }
      if (item.kind === "same" && current
          && inspected.mtimeMs < current.mtimeMs) {
        rejected.push(`脱钩${label}:older-than-target`);
        continue;
      }
      seen.add(item.file);
      candidates.push(inspected);
      detachedLabels.set(item.file, label);
      detachedCandidates += 1;
      if (item.kind === "unowned") legacyCandidates.push(inspected);
      if (cross) crossCandidates += 1;
    }
  }
  // 候选按内容分优先、时间次之：空壳新 db 不能赢
  // 过有凭据的旧 db。
  candidates.sort((a, b) => b.score - a.score || b.mtimeMs - a.mtimeMs);
  const source = candidates[0] || stateCandidates[0];
  const backupCurrent = async (fromFile) => {
    await mkdir(backupDir, { recursive: true, mode: 0o700 }).catch(() => {});
    await copyFile(fromFile, path.join(backupDir, "db.json")).catch(() => {});
  };
  if (!source) {
    // 无候选但当前 db 有效：滚动备份当前 db（按接口分仓）。
    if (current) await backupCurrent(target);
    if (configId) {
      // runtime 无候选但三根有脱钩落点（拒收/别仓未开开关
      // 等）：报疑落点脱钩+层级判层，不只报候选0吓人。
      const detachedNote = inventory?.detached?.length
        ? ` 疑落点脱钩[${inventory.detached.map(item =>
            `${item.rootLabel}/${shortRel(item.rel)}:键${item.keys}`
            + `/${item.kind}`
            + (item.topKeys?.length
              ? `/顶键[${item.topKeys.join(",")}]` : "")
            + (item.credentialKeys?.length
              ? `/凭据键[${item.credentialKeys.join(",")}]` : ""))
            .join(" ")}]未合并`
        : "";
      claimBreadcrumb(`目标仓${configId.slice(0, 8)} 候选0 `
        + `当前键${current?.keys ?? 0} 确认${claimConfirmed ? 1 : 0}`
        + detachedNote
        + (rejected.length ? ` 拒收[${rejected.join(",")}]` : ""));
    }
    return { migrated: false, backedUp: Boolean(current),
      candidates: 0, stateCandidates: 0, legacyCandidates: 0,
      sealed: 0,
      detachedCandidates, claimConfirmed, rejected, inventory,
      crossWarehouse: { enabled: crossWarehouseEnabled,
        executed: crossWarehouse, candidates: 0 } };
  }
  // 无条件深合并所有候选：当前 db 可能比候选大
  // （默认键+历史）但缺凭据键，分数门槛挡住
  // 迁移、配置还是没回来（用户 2026-12-16）。
  const merged = current ? structuredClone(current.parsed) : {};
  const beforeKeys = countKeys(merged);
  const before = JSON.stringify(merged);
  for (const candidate of candidates) fillMissing(merged, candidate.parsed);
  // 状态真身子集最后应用（旧到新，新真身胜）：只动凭据
  // 键，sites/pan 结构不进 db.json。
  const stateChangedKeys = [];
  for (const candidate of [...stateCandidates]
      .sort((a, b) => a.mtimeMs - b.mtimeMs)) {
    stateChangedKeys.push(...applyStateSubset(merged, candidate));
  }
  const added = JSON.stringify(merged) !== before;
  let wrote = false;
  let failure = "";
  if (added) {
    const tmp = `${target}.migrate-${process.pid}`;
    try {
      await mkdir(runtimeDir, { recursive: true, mode: 0o700 });
      await writeFile(tmp, JSON.stringify(merged));
      await rename(tmp, target);
      wrote = true;
    } catch (error) {
      failure = error?.code || error?.message || "write-failed";
      await rm(tmp, { force: true }).catch(() => {});
      // 写失败绝不封存、绝不拿单候选覆盖当前仓（旧版
      // catch 只复制最高分候选却封存全部，缺键丢失）。
      claimBreadcrumb(`目标仓${configId.slice(0, 8)} 合并写失败`
        + `(${failure}) 候选${candidates.length} 旧池${legacyCandidates.length}`
        + ` 未封存下次重试`);
      return { migrated: false, backedUp: false, failure,
        candidates: candidates.length,
        stateCandidates: stateCandidates.length,
        legacyCandidates: legacyCandidates.length, sealed: 0,
        detachedCandidates, claimConfirmed, rejected, inventory,
        crossWarehouse: { enabled: crossWarehouseEnabled,
          executed: crossWarehouse, candidates: crossCandidates } };
    }
    await backupCurrent(target);
  } else if (current) {
    await backupCurrent(target);
  }
  // 封存：确认接口才封；无新增也封（键已全在目标仓，
  // 留着会被之后接口认领串号）。逐文件核验含键才封。
  let sealed = 0;
  let unsealed = [];
  if (claimConfirmed && legacyCandidates.length) {
    ({ sealed, unsealed } = await sealLegacyFiles(
      legacyCandidates, merged, configId));
  }
  // 状态真身认领标记：确认后写（合并写失败已提前返回、
  // 不写标记下次重试）；cross 复制与已被别仓认领的不写。
  // 真身文件本身不改名不删除，bundle 照常读写。
  let stateClaimed = 0;
  if (claimConfirmed) {
    for (const candidate of stateCandidates) {
      if (candidate.kind === "cross" || candidate.claimedOther) {
        continue;
      }
      if (await writeStateClaimMarker(candidate.file, configId,
          candidate.subset, candidate.mtimeMs)) {
        stateClaimed += 1;
      }
    }
  }
  if (configId) {
    const from = [...candidates.map(c =>
      `${detachedLabels.get(c.file)
        || `${path.basename(path.dirname(c.file))}/${path.basename(c.file)}`}`
      + `:键${c.keys}`),
      ...stateCandidates.map(c =>
        `${c.label}:凭据键[${Object.keys(c.subset).join(",")}]`)]
      .join(",");
    claimBreadcrumb(`目标仓${configId.slice(0, 8)} 来源[${from}] `
      + `键${beforeKeys}->${countKeys(merged)} 新增${added ? 1 : 0} `
      + `确认${claimConfirmed ? 1 : 0} 封存${sealed}/${legacyCandidates.length}`
      + (detachedCandidates ? ` 脱钩救援${detachedCandidates}` : "")
      + (stateCandidates.length
        ? ` 状态真身${stateCandidates.length}认领标记${stateClaimed}` : "")
      + (crossCandidates ? ` 跨仓候选${crossCandidates}` : "")
      + (unsealed.length ? ` 未封[${unsealed.join(",")}]` : "")
      + (rejected.length ? ` 拒收[${rejected.join(",")}]` : ""));
  }
  return { migrated: wrote, from: source.file, size: source.size,
    candidates: candidates.length,
    stateCandidates: stateCandidates.length, stateClaimed,
    stateChangedKeys: [...new Set(stateChangedKeys)],
    legacyCandidates: legacyCandidates.length, sealed, unsealed,
    detachedCandidates, claimConfirmed, rejected, inventory,
    crossWarehouse: { enabled: crossWarehouseEnabled,
      executed: crossWarehouse, candidates: crossCandidates },
    keysBefore: beforeKeys, keysAfter: countKeys(merged) };
}

// catalog 成功 = 接口加载成功确认：补封存此前只合并读取的
// 旧池。引擎已在跑、db 可能已进内存，此处只做含键核验后
// 改名封存，不再改写目标 db（防与引擎落盘竞态）；目标缺键
// 的文件不封存，留待下次会话合并重试。
export async function sealLegacyEngineConfig(runtimeRoot, runtimeDir, scope = {}) {
  const configId = /^[a-f0-9]{8,64}$/.test(scope.configId || "")
    ? scope.configId : "";
  if (!configId) return { sealed: 0, unsealed: [] };
  const target = path.join(runtimeDir, "db.json");
  const current = await validConfigDB(target);
  if (!current) {
    claimBreadcrumb(`目标仓${configId.slice(0, 8)} 目录成功后封存`
      + `跳过:目标仓无有效db`);
    return { sealed: 0, unsealed: [], skipped: "no-target-db" };
  }
  const legacyCandidates = [];
  for (const file of await legacyPoolFiles(runtimeRoot)) {
    if (file === target) continue;
    const candidate = await validConfigDB(file);
    if (candidate) legacyCandidates.push(candidate);
  }
  // 脱钩落点（cwd 根 db.json 等）未确认时只合并读取，
  // catalog 成功确认后同样补封存防复活/串号；含键核验
  // 不过（目标缺键）不封，留待下次会话合并。same/cross
  // 不封：同接口副本与别仓源文件原样保留。
  const roots = legacyScanRoots(runtimeRoot, scope);
  const stateCandidates = [];
  if (roots.length) {
    const seen = new Set(legacyCandidates.map(c => c.file));
    const { matched } = await deepScanRoots(roots);
    for (const item of matched) {
      if (item.file === target || seen.has(item.file)) continue;
      if (detachedKind(item, runtimeRoot, configId) !== "unowned") {
        continue;
      }
      const candidate = await validConfigDB(item.file);
      if (!candidate) continue;
      if (isStateFileName(item.name)) {
        // 状态真身不改名封存：子集已在目标仓才补认领
        // 标记防串号，缺键留待下次会话合并。
        const state = await stateCandidateFrom(candidate, {
          kind: "unowned", label: item.name, configId,
          crossWarehouse: false });
        if (state && !state.rejected
            && Object.keys(state.subset).every(key =>
              current.parsed[key] !== undefined
              && current.parsed[key] !== "")) {
          stateCandidates.push(state);
        }
        continue;
      }
      legacyCandidates.push(candidate);
    }
  }
  let stateClaimed = 0;
  for (const candidate of stateCandidates) {
    if (await writeStateClaimMarker(candidate.file, configId,
        candidate.subset, candidate.mtimeMs)) {
      stateClaimed += 1;
    }
  }
  if (!legacyCandidates.length && !stateClaimed) {
    return { sealed: 0, unsealed: [], stateClaimed };
  }
  const { sealed, unsealed } = await sealLegacyFiles(
    legacyCandidates, current.parsed, configId);
  claimBreadcrumb(`目标仓${configId.slice(0, 8)} 目录成功后封存`
    + `${sealed}/${legacyCandidates.length}`
    + (stateClaimed ? ` 状态真身认领标记${stateClaimed}` : "")
    + (unsealed.length ? ` 未封[${unsealed.join(",")}]` : ""));
  return { sealed, unsealed, stateClaimed };
}

export function safeProxyEnvironment(environment = process.env) {
  const result = {};
  for (const name of ["HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY"]) {
    const value = environment[name];
    if (!value) continue;
    try {
      const url = new URL(value);
      if (!["http:", "https:", "socks:", "socks5:"].includes(url.protocol) || url.username || url.password) continue;
      result[name] = url.toString();
    } catch {
      // Ignore malformed or credential-bearing proxy settings.
    }
  }
  return result;
}

// Official CatPawOpen-style hosting: no --permission model. Heap
// capped at 1024MB instead of MiraPlay's unlimited 163840: with an
// effectively infinite limit V8 GC turns lazy, same-isolate bundle
// residue balloons, and the process dies by SIGABRT/jetsam instead
// of collecting (device SIGABRT x2, 2026-12-17). 1024MB is 2x the
// largest bundle need seen (smdl 512MB) and forces timely GC.
export function catVodNodeArguments() {
  return ["--max-old-space-size=1024", "--expose-gc"];
}

// 搜索并发随堆压力收缩：config 喂全后聚合站真发上游并在
// 内部扇出（玩偶一站搜 11 个二级站），8 路叠加 + 旧接口
// 同 isolate 残留可把 1024MB 堆顶到 V8 abort（2026-12-20
// luyett 35 站搜索 SIGABRT，崩在任一单站回包面包屑之前）。
// 堆健康时不降速，只在逼近上限时逐档收窄到串行。
export function searchInvokeCapForHeap(heapUsedBytes, baseCap) {
  const heapMB = heapUsedBytes / 1048576;
  if (heapMB > 500) return 1;
  if (heapMB > 350) return Math.min(baseCap, 2);
  // 中间档：8 路基线下堆一过 280MB 先收窄到 4 路，
  // 不等冲到 350MB 才急刹——2026-12-20 顶爆正是首波
  // 8 路全放行后扇出叠加残留。放行时查堆，堆已高
  // 的首波只放 4 路，其余排队等堆回落再补。
  if (heapMB > 280) return Math.min(baseCap, 4);
  return baseCap;
}

// 基线取 8 路（用户 2026-12-22 拍板）：真机视频实证
// UZN 约 6 站/秒、约 12 秒基本搜完，反推有效并发
// 8–10 路；我们 3 路整轮 45 秒+，6 路估算仍约 23 秒。
// 8 路风险有前科：config 成对拉取后聚合站真扇出
// （玩偶一站 11 二级），2026-12-20 luyett 首波 8 路
// 全放行后在任一单站回包前顶爆同 isolate 堆
// SIGABRT。对策是堆看护加中间档（searchInvokeCapForHeap：
// >280MB 降 4 路、>350MB 降 2 路、>500MB 降 1 路），
// 放行时查堆，堆已高时首波只放 4 路。97 站 8 路约
// 13 波（3 路约 33 波）；与 Swift Spider 车道同为 8 路
// 对齐，Swift 放行的站进网关即执行、不在网关排队吃
// Swift 单站 40 秒预算（排队超时与执行超时本就分开计：
// 队列 timer 见 #acquireInvoke，执行 timer 在放行后
// session.request 才起算）。降档期新站才会在网关排队。
// 详情/播放车道不变，maxConcurrentInvokes 10 路给
// 它们留 2 路（#searchInvokeCap 取 min(8, 10-2)=8）。
export const SEARCH_INVOKE_BASE_CAP = 8;

export function isCatVodSessionIdle(session, now, idleMs) {
  return session.closed || (session.pending.size === 0 && now - session.lastUsedAt >= idleMs);
}

class CatVodSession {
  constructor(processValue, options) {
    this.process = processValue;
    this.options = options;
    this.pending = new Map();
    this.lastUsedAt = Date.now();
    this.closed = false;
    this.degraded = false;
    this.consecutiveTimeouts = 0;
    this.degradedReason = "";
    this.listenStatus = null;
    // Resolves when the worker/process has really exited. Switching
    // interfaces must wait on this, not a fixed delay: terminating a
    // 9-10MB bundle worker can outlast any guessed sleep, and the
    // overlap of old+new workers is the memory peak that gets the
    // app killed on device (切 douer/smdl 崩，2026-12-16).
    this.exited = new Promise(resolve => { this.resolveExited = resolve; });
    this.lines = attachBoundedLineReader(processValue.stdio[3], {
      maximumBytes: options.maxLineBytes,
      onLine: (line) => this.#receive(line),
      onOverflow: () => {
        this.#fail(new GatewayError("CATVOD_RESPONSE_TOO_LARGE", "CatVod response is too large", 502));
        this.close();
      },
      onError: (error) => {
        this.#fail(new GatewayError("CATVOD_EXITED", "CatVod control channel failed", 502, { cause: error }));
        this.close();
      }
    });
    processValue.once("error", (error) => {
      this.closed = true;
      // Do NOT resolveExited here: a worker 'error' (uncaught
      // exception in the bundle) does not mean the thread stopped.
      // Treating it as exited let a switch spawn the new 9-10MB
      // bundle worker while the old isolate was still resident —
      // the double-worker memory peak that jetsams the app
      // (切 JS 接口闪退无崩溃信号，2026-12-16). Only exit/close
      // proves the worker is gone; close() still terminate()s it
      // because closeRequested is tracked separately from closed.
      this.#fail(new GatewayError("CATVOD_START_FAILED", "Unable to start CatVod", 503, { cause: error }));
    });
    processValue.once("close", () => {
      this.closed = true;
      this.resolveExited();
    });
    processValue.once("exit", () => {
      this.closed = true;
      this.resolveExited();
      const tail = typeof processValue.stderrTail === "function"
        ? processValue.stderrTail() : "";
      this.#fail(new GatewayError("CATVOD_EXITED",
        tail ? `CatVod exited unexpectedly: ${tail.slice(0, 300)}`
          : "CatVod exited unexpectedly", 502));
    });
  }

  request(payload, options = {}) {
    if (this.closed) return Promise.reject(new GatewayError("CATVOD_EXITED", "CatVod is unavailable", 502));
    this.lastUsedAt = Date.now();
    const id = randomUUID();
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        this.lastUsedAt = Date.now();
        this.pending.delete(id);
        reject(new GatewayError("CATVOD_TIMEOUT", "CatVod execution timed out", 504));
        // Catalog timeouts never kill the session: /config can hang
        // on dead post-background sockets inside the bundle while
        // invokes still work, and closing here forced a full bundle
        // re-evaluation whose catalog timed out again — the repeat
        // interface-load error after backgrounding (2026-12-18).
        if (payload.type === "catalog") return;
        this.consecutiveTimeouts += 1;
        // One slow provider must not kill the shared session and fail
        // every other in-flight search/detail (93-site search died at
        // ~40/93 this way). Only restart when this was the sole pending
        // request (worker truly hung) or timeouts keep repeating.
        if (this.pending.size === 0 || this.consecutiveTimeouts >= 3) this.close();
      }, options.timeoutMs ?? this.options.timeoutMs);
      this.pending.set(id, { resolve, reject, timer });
      this.process.stdin.write(`${JSON.stringify({ id, ...payload })}\n`, (error) => {
        if (!error) return;
        clearTimeout(timer);
        this.pending.delete(id);
        reject(new GatewayError("CATVOD_WRITE_FAILED", "Unable to communicate with CatVod", 502, { cause: error }));
      });
    });
  }

  #receive(line) {
    let message;
    try { message = JSON.parse(line); } catch {
      this.#fail(new GatewayError("INVALID_CATVOD_RESPONSE", "CatVod returned invalid JSON", 502));
      return this.close();
    }
    const pending = this.pending.get(message.id);
    if (!pending) return;
    this.consecutiveTimeouts = 0;
    this.lastUsedAt = Date.now();
    clearTimeout(pending.timer);
    this.pending.delete(message.id);
    if (message.ok === true) pending.resolve(message.result ?? null);
    else pending.reject(new GatewayError(message.code || "CATVOD_ERROR", message.message || "CatVod execution failed", 502));
  }

  #fail(error) {
    for (const pending of this.pending.values()) {
      clearTimeout(pending.timer);
      pending.reject(error);
    }
    this.pending.clear();
  }

  async lifecycle(type) {
    const result = await this.request({ type });
    if (result?.listen) this.listenStatus = result.listen;
    return this.listenStatus;
  }

  close() {
    if (this.closeRequested) return this.exited;
    this.closeRequested = true;
    this.closed = true;
    // Let the manager register this session as closing so EVERY
    // later creation path (switch, restart, degraded retry,
    // ensureListen, reset recovery) waits for the real exit
    // before spawning another worker, not just #create.
    try { this.onClose?.(this); } catch {}
    this.#fail(new GatewayError("CATVOD_STOPPED", "CatVod stopped", 502));
    this.lines.close();
    const child = this.process;
    try { child.stdin.end(); } catch {}
    // Mobile kill() is worker.terminate() and returns a promise;
    // swallow its rejection so it cannot surface as an unhandled
    // rejection in the gateway process.
    const kill = (signal) => {
      try { Promise.resolve(child.kill(signal)).catch(() => {}); } catch {}
    };
    kill("SIGTERM");
    const forceKill = setTimeout(() => {
      if (child.exitCode == null && child.signalCode == null) kill("SIGKILL");
    }, 1_000);
    forceKill.unref();
    return this.exited;
  }
}

// Same-isolate session: bundle runs in the gateway process (Arcane-style
// model). No worker spawn/terminate, so switching has no overlap peak;
// close() force-closes the bundle's tracked resources and races its
// stop() at 1s inside the engine.
class InProcessCatVodSession {
  constructor(engine, options) {
    this.engine = engine;
    this.options = options;
    this.pending = new Map();
    this.lastUsedAt = Date.now();
    this.closed = false;
    this.degraded = false;
    this.consecutiveTimeouts = 0;
    this.degradedReason = "";
    this.listenStatus = engine.listenStatus || null;
    this.exited = new Promise(resolve => { this.resolveExited = resolve; });
  }

  async request(payload, options = {}) {
    if (this.closed) {
      throw new GatewayError("CATVOD_EXITED", "CatVod is unavailable", 502);
    }
    if (options.signal?.aborted) {
      throw new GatewayError("CLIENT_ABORTED", "Client disconnected", 499);
    }
    this.lastUsedAt = Date.now();
    const id = randomUUID();
    // True cancellation: timeout / client abort aborts the
    // per-invoke resource context in the runner (its sockets,
    // requests and timers are force-closed), instead of merely
    // abandoning the promise while hung spider work keeps
    // occupying the isolate and upstream (搜索 1/93 假死).
    const controller = new AbortController();
    const onExternalAbort = () => controller.abort();
    options.signal?.addEventListener("abort", onExternalAbort,
      { once: true });
    let rejectPending;
    this.pending.set(id, {
      reject: error => { controller.abort(); rejectPending?.(error); }
    });
    let timer;
    try {
      const result = await Promise.race([
        this.engine.handle(payload, { signal: controller.signal }),
        new Promise((_, reject) => { rejectPending = reject; }),
        new Promise((_, reject) => {
          const onAbort = () => reject(new GatewayError(
            "CLIENT_ABORTED", "Client disconnected", 499));
          if (options.signal) {
            options.signal.addEventListener("abort", onAbort,
              { once: true });
          }
          timer = setTimeout(() => {
            controller.abort();
            reject(new GatewayError("CATVOD_TIMEOUT",
              "CatVod execution timed out", 504));
            if (payload.type === "catalog") return;
            this.consecutiveTimeouts += 1;
            // Invoke resources are truly cancelled above, so a
            // sole hung search no longer forces a session close;
            // only repeated timeouts (engine itself wedged) do.
            if (this.consecutiveTimeouts >= 3) void this.close();
          }, options.timeoutMs ?? this.options.timeoutMs);
          timer.unref?.();
        })
      ]);
      this.consecutiveTimeouts = 0;
      this.lastUsedAt = Date.now();
      if (result?.listen) this.listenStatus = result.listen;
      return result;
    } finally {
      clearTimeout(timer);
      options.signal?.removeEventListener("abort", onExternalAbort);
      this.pending.delete(id);
    }
  }

  async lifecycle(type) {
    const method = {
      suspendListen: "suspendListen",
      resumeListen: "resumeListen",
      repairListen: "repairListen"
    }[type];
    this.listenStatus = await this.engine[method]();
    return this.listenStatus;
  }

  close() {
    if (this.closeRequested) return this.exited;
    this.closeRequested = true;
    this.closed = true;
    try { this.onClose?.(this); } catch {}
    // Reject in-flight requests immediately: switching interfaces
    // must free the manager's invoke slots now, not when each old
    // search hits its 40s timeout and the new interface's invokes
    // queue behind dead work (切换后新接口全失效/慢，2026-12-19).
    for (const pending of this.pending.values()) {
      pending.reject(new GatewayError("CATVOD_STOPPED",
        "CatVod stopped", 502));
    }
    this.pending.clear();
    // Engine stop force-closes tracked sockets/timers, races bundle
    // stop() at 1s and clears require cache. Never rejects.
    Promise.resolve()
      .then(() => this.engine.stop())
      .catch(() => {})
      .finally(() => this.resolveExited());
    return this.exited;
  }
}

export class CatVodManager {
  constructor(options) {
    this.runtimeRoot = options.nodeBundleRuntimeDir;
    this.timeoutMs = options.workerTimeoutMs;
    // Catalog gets its own longer budget: cold bundle /config may
    // await remote site lists and netdisk checks, and after
    // backgrounding its sockets are dead until they time out
    // inside the bundle. The generic 20s invoke budget made
    // interface load fail repeatedly after background switches
    // (2026-12-18); invokes keep the tight budget.
    this.catalogTimeoutMs = options.catVodCatalogTimeoutMs
      ?? Math.max(45_000, this.timeoutMs);
    this.lifecycleTail = Promise.resolve();
    this.idleMs = options.catVodIdleMs;
    this.maxSessions = options.catVodMaxSessions;
    this.maxLineBytes = options.workerMaxLineBytes;
    this.sessions = new Map();
    this.creating = new Map();
    this.startingSessions = new Set();
    // Interface creations are serialized across digests and each new
    // creation supersedes the previous one, so a switch during a
    // slow/hung start aborts that start instead of running two
    // bundle workers at once.
    this.creationTail = Promise.resolve();
    this.creationGeneration = 0;
    // Sessions whose worker is terminating but has not exited yet.
    // A 512MB-heap bundle worker can take seconds to tear down;
    // spawning the next interface before this set drains is the
    // overlap peak behind switch crashes. Every spawn gates on it.
    this.closingSessions = new Set();
    // All spawn attempts (including ensureListen/degraded paths
    // that bypass #session) serialize through this tail.
    this.attemptTail = Promise.resolve();
    // activeDigest: bundle whose session is resident.
    // catalogDigest: bundle the user last explicitly selected via
    // catalog/ensureListen/restart. They differ after switching to
    // an online JSON interface: JSON configs never call catalog,
    // their sites invoke with the config's spider jar, so invoke
    // must be allowed to switch the resident session (invoke-led
    // switch). The old guard rejected every such invoke as stale,
    // so after adding a CatVod interface (luyett) every other
    // online JSON interface failed wholesale (2026-12-19). Stale
    // invokes for the catalog interface after an invoke-led switch
    // away still fail fast; stale JSON invokes are suppressed on
    // the Swift side by current-config source membership.
    this.activeDigest = null;
    this.catalogDigest = null;
    // Builtin cloudpan/kk sites invoke with their own bundle jar
    // inside another interface; switching to it and back is legit,
    // not a stale catalog invoke.
    this.builtinDigest = null;
    // Digest of an in-flight catalog/ensureListen/restart: invoke-led
    // switches for other digests must not fight it.
    this.explicitInFlightDigest = null;
    this.activeInvokeDigests = new Map();
    this.closed = false;
    // Background light-suspend: bundle listeners are down but
    // sessions/module state stay resident (Arcane-style). Demand
    // (catalog/invoke/ensureListen) resumes the same objects.
    this.suspended = false;
    this.responseCaches = new WeakMap();
    this.responseCacheOptions = options.responseCacheOptions;
    this.createProcess = options.createProcess;
    this.createEngine = options.createEngine;
    // Single resident worker serves every site: cap in-flight invokes
    // so a 93-site search cannot flood it (memory/event-loop overload),
    // and let detail/player jump queued searches.
    // 总 invoke 上限 10 路：搜索基线 8 路（与 Swift Spider
    // 车道对齐，见 SEARCH_INVOKE_BASE_CAP），其余给详情/
    // 播放留位并靠 priority 插队。队列上限与排队超时不变兜底。
    this.maxConcurrentInvokes = options.catVodMaxConcurrentInvokes ?? 10;
    this.memoryUsage = options.memoryUsage || (() => process.memoryUsage());
    this.lastMemoryStageAt = 0;
    this.activeInvokes = 0;
    this.activeSearchInvokes = 0;
    this.invokeSeq = 0;
    this.invokeWaiters = [];
    this.persistentRuntime = options.catVodPersistentRuntime === true;
    // idleMs <= 0: resident session (engine /website config center must
    // stay reachable at 127.0.0.1:9988 while the app is foreground).
    this.sweeper = this.idleMs > 0
      ? setInterval(() => this.sweep(), Math.min(this.idleMs, 5_000))
      : null;
    this.sweeper?.unref();
  }

  #trackSession(session) {
    session.onClose = (closing) => {
      this.closingSessions.add(closing);
      closing.exited.then(() => this.closingSessions.delete(closing));
    };
    return session;
  }

  #setActiveDigest(digest, { explicit = false } = {}) {
    if (explicit) this.catalogDigest = digest;
    if (this.activeDigest === digest) return;
    this.activeDigest = digest;
    // Queued invokes for the previous interface are stale by
    // construction; reject them now instead of letting them occupy
    // slots ahead of the new interface's invokes.
    const waiters = this.invokeWaiters;
    this.invokeWaiters = [];
    for (const waiter of waiters) {
      if (waiter.digest === digest) {
        this.invokeWaiters.push(waiter);
      } else {
        waiter.reject(new GatewayError("CATVOD_STOPPED",
          "CatVod stopped", 502));
      }
    }
  }

  // Gate every worker spawn on all terminating workers having
  // really exited. If one refuses to die, fail the switch with a
  // retryable error instead of overlapping two 512MB-heap workers
  // and letting jetsam kill the whole app (no crash signal).
  async #awaitWorkersGone() {
    const closing = [...this.closingSessions];
    if (!closing.length) return;
    let timer;
    const timedOut = await Promise.race([
      Promise.all(closing.map(session => session.exited)).then(() => false),
      new Promise(resolve => { timer = setTimeout(() => resolve(true), 10_000); })
    ]);
    clearTimeout(timer);
    if (timedOut) {
      console.error("CatVod old worker did not exit within 10s; refusing to overlap workers");
      throw new GatewayError("CATVOD_STOPPED",
        "CatVod stopped: previous interface still shutting down, retry", 502);
    }
    // Brief settle so the old isolate's pages return to the
    // allocator before the new bundle evaluation peak.
    await new Promise(resolve => setTimeout(resolve, 250));
  }

  async #explicit(artifact, operation) {
    this.explicitInFlightDigest = artifact.digest;
    try {
      return await operation();
    } finally {
      if (this.explicitInFlightDigest === artifact.digest) {
        this.explicitInFlightDigest = null;
      }
    }
  }

  async catalog(artifact) {
    return this.#explicit(artifact, () => this.#catalogInner(artifact));
  }

  async #catalogInner(artifact) {
    recordStage("目录取会话");
    if (this.suspended) await this.resume();
    this.#setActiveDigest(artifact.digest, { explicit: true });
    try {
      const session = await this.#session(artifact);
      const result = await session.request({ type: "catalog" },
        { timeoutMs: this.catalogTimeoutMs });
      if (result?.listen) session.listenStatus = result.listen;
      await this.#sealLegacyAfterCatalog(artifact);
      return result;
    } catch (error) {
      // Connect errors to the bundle's own 9988 listener are
      // the same post-background dead-socket family as a
      // catalog timeout: generic-HTTP bundles answer /config
      // via a real fetch to 127.0.0.1:9988, and a suspended/
      // half-rebuilt listener surfaces as connect ETIMEDOUT
      // instead of CATVOD_TIMEOUT, so interface load failed
      // outright with no retry (2026-12-19 diagnostic).
      const connectDead = /connect (ETIMEDOUT|ECONNREFUSED) 127\.0\.0\.1:9988|aborted due to timeout/
        .test(String(error?.message || error || ""));
      if (error?.code !== "CATVOD_TIMEOUT" && !connectDead) {
        throw error;
      }
      // One automatic retry on the preserved warm session: the
      // first /config usually spent its budget waiting out dead
      // post-background sockets; by the retry the bundle has
      // finished initializing and answers from its own cache.
      // The retry inject queues behind the still-running first
      // one on the catalog queue, so it cannot stampede /config.
      console.error("CatVod catalog timed out, retrying once on warm session");
      if (connectDead) {
        // Listener itself is dead: repair it on the same
        // session objects before re-injecting /config.
        try { await this.repair(); } catch {}
      }
      const session = await this.#session(artifact);
      const result = await session.request({ type: "catalog" },
        { timeoutMs: this.catalogTimeoutMs });
      if (result?.listen) session.listenStatus = result.listen;
      await this.#sealLegacyAfterCatalog(artifact);
      return result;
    }
  }

  // Config-center entry point: make sure the engine /website listener
  // is really bound, recovering a degraded (listener-disabled) session
  // by restarting it with listening enabled. A failed recovery falls
  // back to a degraded session again so catalog/site calls stay alive,
  // and the concrete error is returned for display.
  async ensureListen(artifact) {
    return this.#explicit(artifact, () => this.#ensureListenInner(artifact));
  }

  async #ensureListenInner(artifact) {
    if (this.suspended) await this.resume();
    this.#setActiveDigest(artifact.digest, { explicit: true });
    let session = await this.#session(artifact);
    if (!session.degraded) {
      const result = await session.request({ type: "listenStatus", ensure: true });
      session.listenStatus = result?.listen || session.listenStatus;
      return { ...(session.listenStatus || { listening: false, error: "unknown" }),
        degraded: false };
    }
    const reason = session.degradedReason;
    // Await the real exit: this path used to spawn the recovery
    // worker immediately, overlapping the terminating one.
    await session.close();
    this.sessions.delete(artifact.digest);
    try {
      session = await this.#createAttempt(artifact, {
        persistent: this.persistentRuntime, disableListen: false
      });
      this.sessions.set(artifact.digest, session);
      return { ...(session.listenStatus || { listening: false, error: "unknown" }),
        degraded: false, recoveredFrom: reason };
    } catch (error) {
      console.error("CatVod listen recovery failed, restoring degraded session:",
        error?.message || error);
      session = await this.#createAttempt(artifact, {
        persistent: false, disableListen: true, ephemeralRoot: true
      });
      session.degraded = true;
      session.degradedReason = error?.message || String(error);
      this.sessions.set(artifact.digest, session);
      return { listening: false, host: "", port: 9988,
        error: session.degradedReason, degraded: true };
    }
  }

  status() {
    return {
      sessions: this.sessions.size,
      activeInvokes: this.activeInvokes,
      queuedInvokes: this.invokeWaiters.length,
      activeSearchInvokes: this.activeSearchInvokes,
      searchInvokeCap: this.#searchInvokeCap(),
      // Starting sessions count too: lifecycle suspend waits on
      // pending==0, and a cold catalog creation not yet in the
      // sessions map used to look idle, so background suspend
      // tore down its listener mid-start.
      pending: [...new Set([...this.sessions.values(),
        ...this.startingSessions])]
        .reduce((sum, s) => sum + s.pending.size, 0),
      suspended: this.suspended,
      memory: process.memoryUsage()
    };
  }

  async restart(artifact) {
    return this.#explicit(artifact, () => this.#restartInner(artifact));
  }

  async #restartInner(artifact) {
    this.#setActiveDigest(artifact.digest, { explicit: true });
    // Flush queued invokes: they belong to the dead/stale session
    // generation (often already abandoned by the client) and would
    // otherwise occupy the fresh worker ahead of new detail/search.
    const waiters = this.invokeWaiters;
    this.invokeWaiters = [];
    for (const waiter of waiters) waiter.reject(
      new GatewayError("CATVOD_STOPPED", "CatVod stopped", 502));
    const existing = this.sessions.get(artifact.digest);
    // Deleting before awaiting used to hide this session from
    // #create's closing wait, so restart overlapped workers.
    if (existing) { this.sessions.delete(artifact.digest); await existing.close(); }
    const session = await this.#session(artifact);
    return { restarted: true, degraded: session.degraded === true };
  }

  // Priority tiers: player/detail > home/category > search.
  // Search is capped at max-2 active so detail/player always
  // have reserved lanes even mid 93-site search; queued
  // searches are slimmed (evicted) before a live detail/player
  // is ever rejected for a full queue.
  #invokePriority(action) {
    if (action === "player" || action === "detail") return 3;
    if (action === "search") return 0;
    return 1;
  }

  #searchInvokeCap() {
    const baseCap = Math.min(SEARCH_INVOKE_BASE_CAP, Math.max(1, this.maxConcurrentInvokes - 2));
    let heapUsed = 0;
    try { heapUsed = this.memoryUsage().heapUsed || 0; } catch {}
    return searchInvokeCapForHeap(heapUsed, baseCap);
  }

  #canRunInvoke(action) {
    if (this.activeInvokes >= this.maxConcurrentInvokes) return false;
    if (action === "search"
        && this.activeSearchInvokes >= this.#searchInvokeCap()) {
      this.#noteMemoryPressure();
      return false;
    }
    return true;
  }

  // 限流定性进诊断阶段日志（10 秒节流）：下次搜索崩/慢时
  // 能区分堆压力限流与上游慢。堆 >500MB 顺手 gc 一次。
  #noteMemoryPressure() {
    const now = Date.now();
    if (now - this.lastMemoryStageAt < 10_000) return;
    let heapMB = 0;
    try { heapMB = Math.round((this.memoryUsage().heapUsed || 0) / 1048576); } catch {}
    if (heapMB <= 280) return;
    this.lastMemoryStageAt = now;
    recordStage(`搜索内存限流 heap${heapMB}MB 活跃搜索${this.activeSearchInvokes} 上限${this.#searchInvokeCap()}`);
    if (heapMB > 500) { try { globalThis.gc?.(); } catch {} }
  }

  #grantInvoke(action) {
    this.activeInvokes += 1;
    if (action === "search") {
      if (this.activeSearchInvokes === 0) {
        // 首波放行前清旧接口残留，堆高先 gc 再扇出。
        let heapMB = 0;
        try { heapMB = (this.memoryUsage().heapUsed || 0) / 1048576; } catch {}
        if (heapMB > 300) { try { globalThis.gc?.(); } catch {} }
        recordStage(`搜索开始 heap${Math.round(heapMB)}MB 上限${this.#searchInvokeCap()}`);
        this.#startSearchHeapWatchdog();
      }
      this.activeSearchInvokes += 1;
    }
  }

  // 搜索期堆看护：2 秒采样落阶段日志（同步落盘，崩后
  // 可读峰值定性），>500MB 主动 gc。搜索结束自停。
  #startSearchHeapWatchdog() {
    if (this.searchHeapTimer) return;
    this.searchHeapTimer = setInterval(() => {
      if (this.activeSearchInvokes === 0) {
        clearInterval(this.searchHeapTimer);
        this.searchHeapTimer = null;
        return;
      }
      let heapMB = 0;
      try { heapMB = Math.round((this.memoryUsage().heapUsed || 0) / 1048576); } catch {}
      recordStage(`搜索堆 heap${heapMB}MB 活跃搜索${this.activeSearchInvokes}`);
      if (heapMB > 500) { try { globalThis.gc?.(); } catch {} }
    }, 2000);
    this.searchHeapTimer.unref?.();
  }

  #pumpInvokeWaiters() {
    this.invokeWaiters.sort((a, b) =>
      b.priority - a.priority || a.seq - b.seq);
    for (let i = 0; i < this.invokeWaiters.length;) {
      const waiter = this.invokeWaiters[i];
      if (waiter.signal?.aborted) {
        this.invokeWaiters.splice(i, 1);
        waiter.reject(new GatewayError(
          "CLIENT_ABORTED", "Client disconnected", 499));
        continue;
      }
      if (!this.#canRunInvoke(waiter.action)) { i += 1; continue; }
      this.invokeWaiters.splice(i, 1);
      this.#grantInvoke(waiter.action);
      waiter.settle();
    }
  }

  async #acquireInvoke(action, signal, digest) {
    if (signal?.aborted) {
      throw new GatewayError("CLIENT_ABORTED", "Client disconnected", 499);
    }
    if (this.#canRunInvoke(action)
        && !this.invokeWaiters.some(w => w.priority
          > this.#invokePriority(action))) {
      this.#grantInvoke(action);
      return;
    }
    if (this.invokeWaiters.length >= 32) {
      // Queue slimming: evict oldest queued searches to make
      // room for detail/player; search itself fails fast.
      if (action === "search") {
        throw new GatewayError("CATVOD_BUSY", "CatVod queue is full", 503);
      }
      const searches = this.invokeWaiters
        .filter(w => w.action === "search")
        .sort((a, b) => a.seq - b.seq);
      for (const stale of searches.slice(0, 8)) {
        stale.reject(new GatewayError(
          "CATVOD_BUSY", "CatVod queue slimmed for detail/player", 503));
      }
      if (this.invokeWaiters.length >= 32) {
        throw new GatewayError("CATVOD_BUSY", "CatVod queue is full", 503);
      }
    }
    await new Promise((resolve, reject) => {
      const waiter = { action, priority: this.#invokePriority(action),
        seq: this.invokeSeq++, digest, signal,
        resolve, reject, timer: null, onAbort: null };
      const remove = () => {
        const index = this.invokeWaiters.indexOf(waiter);
        if (index >= 0) this.invokeWaiters.splice(index, 1);
        clearTimeout(waiter.timer);
        if (waiter.onAbort) signal?.removeEventListener("abort", waiter.onAbort);
      };
      waiter.settle = () => { remove(); resolve(); };
      waiter.reject = (error) => { remove(); reject(error); };
      waiter.timer = setTimeout(() => waiter.reject(
        new GatewayError("CATVOD_QUEUE_TIMEOUT", "CatVod queue wait timed out", 504)
      ), action === "search" ? Math.max(this.timeoutMs, 40_000) : this.timeoutMs);
      waiter.timer.unref?.();
      if (signal) {
        waiter.onAbort = () => waiter.reject(
          new GatewayError("CLIENT_ABORTED", "Client disconnected", 499));
        signal.addEventListener("abort", waiter.onAbort, { once: true });
      }
      this.invokeWaiters.push(waiter);
      this.#pumpInvokeWaiters();
    });
  }

  #releaseInvoke(action) {
    this.activeInvokes = Math.max(0, this.activeInvokes - 1);
    if (action === "search") {
      this.activeSearchInvokes = Math.max(0, this.activeSearchInvokes - 1);
    }
    this.#pumpInvokeWaiters();
  }

  async invoke(artifact, site, action, argumentsValue, options = {}) {
    if (this.suspended) await this.resume();
    if (site.key === "builtin_cloudpan" || site.key === "builtin_kkpans") {
      this.builtinDigest = artifact.digest;
    }
    if (this.maxSessions <= 1 && this.catalogDigest
        && artifact.digest === this.catalogDigest
        && this.activeDigest && this.activeDigest !== this.catalogDigest
        && this.activeDigest !== this.builtinDigest) {
      // Stale invoke from the catalog interface after the user
      // switched away to a JSON interface (invoke-led switch).
      // Recreating its session would close the new interface's
      // session and ping-pong bundle evaluations. Switching back
      // from the builtin cloudpan bundle is legit same-interface
      // traffic; stale sources are suppressed Swift-side.
      throw new GatewayError("CATVOD_STOPPED", "CatVod stopped", 502);
    }
    await this.#acquireInvoke(action, options.signal, artifact.digest);
    this.activeInvokeDigests.set(artifact.digest,
      (this.activeInvokeDigests.get(artifact.digest) || 0) + 1);
    try {
      return await this.#invokeInner(artifact, site, action, argumentsValue, options.signal);
    } finally {
      const remaining = (this.activeInvokeDigests.get(artifact.digest) || 1) - 1;
      if (remaining > 0) this.activeInvokeDigests.set(artifact.digest, remaining);
      else this.activeInvokeDigests.delete(artifact.digest);
      this.#releaseInvoke(action);
    }
  }

  async #invokeInner(artifact, site, action, argumentsValue, signal) {
    // The parent resolves site.jar; it may contain private bundle credentials.
    // Remote code needs only the provider route and its initialization value.
    const runnerSite = { key: site.key, api: site.api, ext: site.ext || "" };
    // Invoke-led switch: online JSON interfaces never call catalog,
    // so a site invoke with a different spider jar IS the interface
    // switch. #session closes the previous resident session.
    if (this.maxSessions <= 1 && this.activeDigest
        && artifact.digest !== this.activeDigest) {
      if (this.explicitInFlightDigest
          && artifact.digest !== this.explicitInFlightDigest) {
        throw new GatewayError("CATVOD_STOPPED", "CatVod stopped", 502);
      }
      // Multi-jar configs (builtin cloudpan + interface spider)
      // invoke both jars concurrently; switching mid-flight would
      // close the session under the other jar's active invokes.
      // Drain other-digest invokes first (bounded: a hung old
      // invoke times out at 40s, then the switch proceeds and
      // close() rejects its pending request).
      const deadline = Date.now() + 50_000;
      while ([...this.activeInvokeDigests.keys()]
          .some(digest => digest !== artifact.digest)
          && Date.now() < deadline) {
        await new Promise(resolve => setTimeout(resolve, 50));
        if (this.explicitInFlightDigest
            && artifact.digest !== this.explicitInFlightDigest) {
          throw new GatewayError("CATVOD_STOPPED", "CatVod stopped", 502);
        }
        if (this.activeDigest === artifact.digest) break;
      }
    }
    this.#setActiveDigest(artifact.digest);
    const session = await this.#session(artifact);
    let cache = this.responseCaches.get(session);
    if (!cache) {
      cache = new CatVodResponseCache(this.responseCacheOptions);
      this.responseCaches.set(session, cache);
    }
    session.lastUsedAt = Date.now();
    return cache.load(responseCacheKey(runnerSite, action, argumentsValue), action, async () => {
      // 搜索执行预算下限 40 秒：通用 worker 超时 20 秒会先于 Swift
      // 单站预算掐断慢上游（TG搜/网盘聚合单请求常十几到几十秒）。
      const result = await session.request(
        { type: "invoke", site: runnerSite, action, arguments: argumentsValue },
        action === "search"
          ? { timeoutMs: Math.max(this.timeoutMs, 40_000), signal }
          : { signal });
      if (!result || typeof result !== "object" || Array.isArray(result)) {
        throw new GatewayError("INVALID_CATVOD_RESPONSE", "CatVod result must be a JSON object", 502);
      }
      return result;
    }, argumentsValue.verifyResource === true);
  }

  async #session(artifact) {
    if (this.closed) {
      throw new GatewayError("CATVOD_STOPPED", "CatVod manager is stopped", 503);
    }
    const existing = this.sessions.get(artifact.digest);
    if (existing && !existing.closed) {
      // 接口隔离：同 bundle 被两个接口引用时会话内存里的
      // db/cookie 属于旧接口，必须关掉按新接口 runtime
      // 重建，不能复用。configId 缺失（旧客户端）不触发。
      if (existing.configId === (artifact.configId || "")) {
        return existing;
      }
      this.sessions.delete(artifact.digest);
      await existing.close();
    }
    const creatingKey = `${artifact.digest}|${artifact.configId || ""}`;
    const inflight = this.creating.get(creatingKey);
    if (inflight) return inflight;
    const generation = ++this.creationGeneration;
    // Abort a still-starting previous interface right away so the
    // serialized chain below does not wait out its catalog timeout;
    // its generation is superseded, so it will not retry degraded
    // and resurrect the interface the user just switched away from.
    for (const session of this.startingSessions) session.close();
    const creation = this.creationTail
      .catch(() => {})
      .then(() => this.#create(artifact, generation))
      .finally(() => this.creating.delete(creatingKey));
    this.creationTail = creation.catch(() => {});
    this.creating.set(creatingKey, creation);
    return creation;
  }

  async #create(artifact, generation) {
    // 切换接口：先关全部旧 session（含还在启动、
    // 没进 sessions 表的）并等 worker 真退出再起
    // 新，防双 worker 内存峰值被杀（用户
    // 2026-12-16 切 douer/smdl 崩）。固定 sleep
    // 猜不准 terminate 时长，改等 exit 信号，
    // 3 秒兜底防个别 worker 退不干净卡死切换。
    for (const [key, session] of this.sessions) {
      if (key !== artifact.digest) {
        session.close();
        this.sessions.delete(key);
      }
    }
    for (const session of this.startingSessions) session.close();
    // The spawn gate in #createAttemptInner waits for every
    // closing worker's real exit. The old 3s race started the
    // new interface anyway on timeout — exactly the overlap
    // that still crashed switching on device.
    if (this.sessions.size >= this.maxSessions) this.#evictOldest();
    try {
      return await this.#createAttempt(artifact, {
        persistent: this.persistentRuntime, disableListen: false
      });
    } catch (error) {
      if (this.closed) throw error;
      if (error?.code === "CATVOD_TIMEOUT") {
        // Degraded retry re-evaluates the whole bundle and its
        // catalog times out again; the warm session is preserved
        // in the sessions map for catalog()'s retry instead.
        throw error;
      }
      if (generation !== undefined && generation !== this.creationGeneration) {
        // Superseded by a newer interface switch while starting:
        // do not retry degraded and bring the old interface back.
        throw new GatewayError("CATVOD_STOPPED", "CatVod stopped", 502);
      }
      // Never ship a dead catalog because of the config-center listener
      // or the persistent runtime directory: retry once with an
      // ephemeral runtime and no HTTP listener (injection only).
      console.error("CatVod session start failed, retrying degraded:",
        error?.message || error);
      const session = await this.#createAttempt(artifact, {
        persistent: false, disableListen: true, ephemeralRoot: true
      });
      session.degraded = true;
      session.degradedReason = error?.message || String(error);
      return session;
    }
  }

  // catalog 成功后补封存旧池（接口加载成功确认）。
  // 失败只留面包屑，绝不拖垮目录本身。
  async #sealLegacyAfterCatalog(artifact) {
    if (!this.persistentRuntime || !artifact.configId) return;
    const runtimeDir = path.join(
      this.runtimeRoot, artifact.digest, artifact.configId);
    await sealLegacyEngineConfig(this.runtimeRoot, runtimeDir,
      { configId: artifact.configId }).catch(error => {
      claimBreadcrumb(`目标仓${artifact.configId.slice(0, 8)} `
        + `目录后封存异常(${error?.code || error?.message || "unknown"})`);
    });
  }

  #createAttempt(artifact, options) {
    const attempt = this.attemptTail
      .catch(() => {})
      .then(() => this.#createAttemptInner(artifact, options));
    this.attemptTail = attempt.catch(() => {});
    return attempt;
  }

  async #createAttemptInner(artifact, { persistent, disableListen, ephemeralRoot = false }) {
    await this.#awaitWorkersGone();
    const runtimeRoot = ephemeralRoot
      ? path.join(path.dirname(artifact.path), "runtime")
      : this.runtimeRoot;
    await mkdir(runtimeRoot, { recursive: true, mode: 0o700 });
    // Provider databases are disposable session state by default. On
    // mobile the runtime dir is persistent per bundle: the engine's
    // /website config center stores netdisk credentials in its local
    // config file there, which must survive session restarts.
    // 接口隔离：持久 runtime 按接口分子目录，同 bundle
    // 两接口各一份 db.json，配置中心 cookie 不共享。
    const runtimeDir = persistent
      ? (artifact.configId
          ? path.join(runtimeRoot, artifact.digest, artifact.configId)
          : path.join(runtimeRoot, artifact.digest))
      : await mkdtemp(path.join(runtimeRoot, `${artifact.digest}-`));
    if (persistent) {
      await mkdir(runtimeDir, { recursive: true, mode: 0o700 });
      // Interface update = new digest = new dir: carry the netdisk
      // logins (db.json) over instead of starting with an empty
      // config center.
      await migrateEngineConfig(runtimeRoot, runtimeDir, {
        configId: artifact.configId || "",
        // committed 门：此前成功加载过的接口才封存旧池；
        // 未确认只合并读取，catalog 成功后补封存。
        claimConfirmed: Boolean(artifact.configId)
          && artifact.configId === artifact.committedConfigId,
        // 跨仓救援开关默认关，用户确认后 Swift 才传 true。
        allowCrossWarehouseRescue:
          artifact.allowCrossWarehouseRescue === true
      }).catch(error => {
        claimBreadcrumb(`目标仓${(artifact.configId || "").slice(0, 8)} `
          + `迁移异常(${error?.code || error?.message || "unknown"})未封存`);
      });
    }
    if (this.closed) {
      // Never delete a persistent runtime dir: it holds db.json.
      if (!persistent) await rm(runtimeDir, { recursive: true, force: true });
      throw new GatewayError("CATVOD_STOPPED", "CatVod manager is stopped", 503);
    }
    // Node 26 also gates network access. CatVod providers inherently need
    // outbound HTTP, while older supported Node releases do not expose this flag.
    if (this.createEngine) {
      recordStage("目录建引擎求值bundle");
      const engine = await this.createEngine({
        bundlePath: artifact.path, configPath: artifact.configPath,
        runtimeDir,
        maxLineBytes: this.maxLineBytes, disableListen });
      const session = this.#trackSession(new InProcessCatVodSession(engine,
        { timeoutMs: this.timeoutMs, maxLineBytes: this.maxLineBytes }));
      session.artifact = artifact;
      session.configId = artifact.configId || "";
      this.startingSessions.add(session);
      // Register before catalog: a catalog timeout must leave
      // the warm session resident for the retry, not destroy it.
      this.sessions.set(artifact.digest, session);
      try {
        const catalog = await session.request({ type: "catalog" },
          { timeoutMs: this.catalogTimeoutMs });
        if (catalog?.listen) session.listenStatus = catalog.listen;
        if (persistent) await this.#sealLegacyAfterCatalog(artifact);
        if (this.closed) {
          throw new GatewayError("CATVOD_STOPPED",
            "CatVod manager is stopped", 503);
        }
        return session;
      } catch (error) {
        if (error?.code === "CATVOD_TIMEOUT" && !this.closed) {
          if (disableListen) {
            session.degraded = true;
            session.degradedReason = error.message;
          }
          throw error;
        }
        if (this.sessions.get(artifact.digest) === session) {
          this.sessions.delete(artifact.digest);
        }
        await session.close();
        throw error;
      } finally {
        this.startingSessions.delete(session);
      }
    }
    const child = this.createProcess
      ? this.createProcess({ bundlePath: artifact.path,
          configPath: artifact.configPath, runtimeDir, runnerPath,
          maxLineBytes: this.maxLineBytes, disableListen })
      : spawn(process.execPath, [
      ...catVodNodeArguments(),
      runnerPath,
      artifact.path,
      ...(artifact.configPath ? [artifact.configPath] : [])
    ], {
      cwd: runtimeDir,
      stdio: ["pipe", "ignore", "ignore", "pipe"],
      // qist bundle uses NODE_ENV to enable Fastify's stdout logger. Keep it off
      // because stdout is reserved for the JSON-lines control protocol.
      env: {
        PATH: process.env.PATH || "",
        LANG: "C.UTF-8",
        NODE_ENV: "development",
        NODE_PATH: runtimeDir,
        ...(disableListen ? { CATVOD_DISABLE_LISTEN: "1" } : {}),
        ...safeProxyEnvironment()
      }
    });
    // Wait for the process and its streams to close before removing its
    // files. Persistent runtime dirs keep the engine config database.
    if (!persistent) {
      child.once("close", () => {
        void rm(runtimeDir, { recursive: true, force: true }).catch(() => {});
      });
    }
    const session = this.#trackSession(new CatVodSession(child,
      { timeoutMs: this.timeoutMs, maxLineBytes: this.maxLineBytes }));
    session.artifact = artifact;
    session.configId = artifact.configId || "";
    this.startingSessions.add(session);
    this.sessions.set(artifact.digest, session);
    try {
      const catalog = await session.request({ type: "catalog" },
        { timeoutMs: this.catalogTimeoutMs });
      if (catalog?.listen) session.listenStatus = catalog.listen;
      if (persistent) await this.#sealLegacyAfterCatalog(artifact);
      if (this.closed) {
        throw new GatewayError("CATVOD_STOPPED", "CatVod manager is stopped", 503);
      }
      return session;
    } catch (error) {
      if (error?.code === "CATVOD_TIMEOUT" && !this.closed) {
        if (disableListen) {
          session.degraded = true;
          session.degradedReason = error.message;
        }
        throw error;
      }
      if (this.sessions.get(artifact.digest) === session) {
        this.sessions.delete(artifact.digest);
      }
      session.close();
      throw error;
    } finally {
      this.startingSessions.delete(session);
    }
  }

  #evictOldest() {
    const oldest = [...this.sessions.entries()].sort((a, b) => a[1].lastUsedAt - b[1].lastUsedAt)[0];
    if (!oldest) return;
    oldest[1].close();
    this.sessions.delete(oldest[0]);
  }

  sweep(now = Date.now()) {
    for (const [key, session] of this.sessions) {
      if (isCatVodSessionIdle(session, now, this.idleMs)) {
        session.close();
        this.sessions.delete(key);
      }
    }
  }

  // Background light-suspend (Arcane-style): close only bundle
  // HTTP listeners; sessions, module objects and provider state
  // stay resident. Native only calls this when idle — no
  // keepalive task (preload/verification) and not playing — so
  // an in-flight proxy stream is never torn down here.
  #enqueueLifecycle(operation) {
    const run = this.lifecycleTail.catch(() => {}).then(operation);
    this.lifecycleTail = run.catch(() => {});
    return run;
  }

  async suspend() {
    if (this.closed) return;
    // Flag synchronously so a catalog arriving mid-suspend
    // queues its resume behind this suspend instead of racing
    // the listener close (repeated background switches).
    this.suspended = true;
    return this.#enqueueLifecycle(async () => {
      for (const session of this.sessions.values()) {
        if (session.closed) continue;
        try { await session.lifecycle("suspendListen"); } catch {}
      }
    });
  }

  // Foreground resume / listener repair (ReelFlow-style): rebuild
  // only the listening sockets on the same session/engine objects.
  // Bundle re-evaluation (session restart) is the fallback solely
  // when same-object resume cannot bind again.
  async resume() {
    return this.#enqueueLifecycle(() => this.#restore("resumeListen"));
  }
  async repair() {
    return this.#enqueueLifecycle(() => this.#restore("repairListen"));
  }

  async #restore(type) {
    this.suspended = false;
    for (const session of [...this.sessions.values()]) {
      if (session.closed) continue;
      let status = null;
      try { status = await session.lifecycle(type); } catch {}
      if (status?.listening || session.degraded || !session.artifact) {
        continue;
      }
      console.error("CatVod same-object listener restore failed, restarting session:",
        status?.error || "unknown");
      try { await this.restart(session.artifact); } catch {}
    }
  }

  // Full session reset for overnight-suspension recovery: the
  // worker/session sockets die with the suspended process while
  // the manager object survives; close() is terminal, reset()
  // drops every session/queue and lets the next invoke rebuild.
  reset() {
    const waiters = this.invokeWaiters;
    this.invokeWaiters = [];
    for (const waiter of waiters) waiter.reject(
      new GatewayError("CATVOD_STOPPED", "CatVod stopped", 502));
    for (const session of this.startingSessions) session.close();
    this.startingSessions.clear();
    for (const session of this.sessions.values()) session.close();
    this.sessions.clear();
    this.creating.clear();
    this.activeDigest = null;
    this.catalogDigest = null;
    this.builtinDigest = null;
    this.explicitInFlightDigest = null;
    this.activeInvokeDigests.clear();
    this.activeInvokes = 0;
    // 搜索计数同清：reset 时在途搜索的 finally 靠 max(0)
    // 兜底，不清则陈旧计数（8 路下至多 8）会假限流新搜索。
    this.activeSearchInvokes = 0;
    this.suspended = false;
    this.closed = false;
  }

  close() {
    if (this.closed) return;
    this.closed = true;
    if (this.sweeper) clearInterval(this.sweeper);
    for (const session of this.startingSessions) session.close();
    this.startingSessions.clear();
    for (const session of this.sessions.values()) session.close();
    this.sessions.clear();
  }
}
