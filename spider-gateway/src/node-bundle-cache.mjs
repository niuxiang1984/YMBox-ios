import { createHash, randomUUID } from "node:crypto";
import dns from "node:dns/promises";
import { createReadStream } from "node:fs";
import { copyFile, mkdir, open, rename, stat, unlink, writeFile } from "node:fs/promises";
import path from "node:path";
import { GatewayError } from "./errors.mjs";
import { isPrivateAddress } from "./jar-reference.mjs";
import { readBoundedBuffer } from "./bounded-response.mjs";
import { ensureZipPackageExtracted, ZIP_LIMITS } from "./local-zip-package.mjs";

const MAX_REDIRECTS = 4;

async function fileDigests(filePath) {
  const sha256 = createHash("sha256");
  const md5 = createHash("md5");
  for await (const chunk of createReadStream(filePath)) {
    sha256.update(chunk);
    md5.update(chunk);
  }
  return { sha256: sha256.digest("hex"), md5: md5.digest("hex") };
}

function parseBundleURL(value, allowCredentials = false) {
  let url;
  try {
    url = new URL(value);
  } catch {
    throw new GatewayError("INVALID_BUNDLE_URL", "CatVod bundle must be an HTTP or HTTPS URL", 400);
  }
  url.hash = "";
  if (!["http:", "https:"].includes(url.protocol)) {
    throw new GatewayError("INVALID_BUNDLE_URL", "CatVod bundle must be an HTTP or HTTPS URL", 400);
  }
  let authorization = "";
  if (url.username || url.password) {
    if (!allowCredentials) {
      throw new GatewayError("INVALID_BUNDLE_URL", "CatVod redirect credentials are not allowed", 400);
    }
    let username;
    let password;
    try {
      username = decodeURIComponent(url.username);
      password = decodeURIComponent(url.password);
    } catch {
      throw new GatewayError("INVALID_BUNDLE_URL", "CatVod Basic Auth credentials are invalid", 400);
    }
    authorization = `Basic ${Buffer.from(`${username}:${password}`).toString("base64")}`;
    url.username = "";
    url.password = "";
  }
  return { url, authorization };
}

function assertAllowedProtocol(url, allowHTTP) {
  if (url.protocol !== "https:" && !allowHTTP) {
    throw new GatewayError("INVALID_BUNDLE_URL", "Allowlisted CatVod bundles must use HTTPS", 400);
  }
}

function assertAllowedURL(url, allowedURLs, allowHTTP) {
  assertAllowedProtocol(url, allowHTTP);
  if (!allowedURLs.includes(url.toString())) {
    throw new GatewayError("BUNDLE_URL_NOT_ALLOWED", "CatVod bundle URL is not in the allowlist", 403);
  }
}

async function validateBundleDestination(url, allowPrivateNetwork) {
  if (allowPrivateNetwork) return;
  let addresses;
  try {
    addresses = await dns.lookup(url.hostname, { all: true, verbatim: true });
  } catch {
    throw new GatewayError("BUNDLE_DNS_FAILED", "Unable to resolve the CatVod bundle host", 400);
  }
  if (addresses.length === 0 || addresses.some(({ address }) => isPrivateAddress(address))) {
    throw new GatewayError("BUNDLE_PRIVATE_ADDRESS", "CatVod bundle downloads from private networks are blocked", 403);
  }
}

// 本地导入相对标识 local-bundle://<文件名>?sha256=<摘要>：
// 订阅只存标识，加载时按当前容器 LocalBundles 拼路径；
// 命名文件缺失/被覆盖时用 .sha256/<摘要>.<扩展名> 持久副本
// 恢复（2026-12-17，旧绝对路径带容器 UUID 换容器即失效）。
// 文件名可为 .js 单文件脚本或 .zip 猫源本地包（2026-12-18
// 照 Arcane 路子）：zip 原包同法保管，加载时解压到
// .packages/<摘要>/，入口 index.js，见 local-zip-package.mjs。
function parseLocalBundleReference(value) {
  if (!value.toLowerCase().startsWith("local-bundle://")) return null;
  const rest = value.slice("local-bundle://".length);
  const [encodedName, query = ""] = rest.split("?", 2);
  let fileName;
  try {
    fileName = decodeURIComponent(encodedName);
  } catch {
    return null;
  }
  const lowered = fileName.toLowerCase();
  if (!fileName || fileName.startsWith(".") || fileName.includes("/")
      || !(lowered.endsWith(".js") || lowered.endsWith(".zip"))
      || fileName.length <= 4) {
    return null;
  }
  const sha = new URLSearchParams(query).get("sha256")?.toLowerCase();
  return {
    fileName,
    sha256: sha && /^[0-9a-f]{64}$/.test(sha) ? sha : null
  };
}

async function copyOver(source, destination) {
  await mkdir(path.dirname(destination), { recursive: true, mode: 0o700 });
  const temporary = path.join(
    path.dirname(destination), `.tmp-${randomUUID()}.tmp`);
  try {
    await copyFile(source, temporary);
    await rename(temporary, destination);
  } catch (error) {
    await unlink(temporary).catch(() => {});
    throw error;
  }
}

export class NodeBundleCache {
  constructor(options) {
    this.cacheDir = options.nodeBundleCacheDir;
    this.setAllowedURLs(options.nodeBundleAllowedURLs);
    this.allowHTTP = options.nodeBundleAllowHTTP === true;
    this.allowChecksumRedirects = options.nodeBundleAllowChecksumRedirects === true;
    this.allowPrivateNetwork = options.nodeBundleAllowPrivateNetwork === true;
    this.fetchValue = options.fetchValue || fetch;
    this.maxBytes = options.nodeBundleMaxBytes;
    this.timeoutMs = options.nodeBundleDownloadTimeoutMs;
    this.inflight = new Map();
    this.completed = new Map();
    // iOS runtimeDir=configRoot/runtime，兄弟目录即
    // LocalBundles；显式配置优先（macOS 持久目录不同根）。
    this.localBundleDir = options.localBundleDir
      || (options.nodeBundleRuntimeDir
        ? path.join(path.dirname(options.nodeBundleRuntimeDir), "LocalBundles")
        : null);
    this.artifactCacheTTLms = options.artifactCacheTTLms || 30_000;
    this.artifactCacheEntries = options.artifactCacheEntries || 32;
    // 同目录 index.config.js 拉取失败的负缓存，避免无 config
    // 的接口每次 resolve 都多打一枪 404。
    this.configNegativeUntil = new Map();
  }

  // Runtime allowlist updates (iOS interface switch) must go
  // through the same normalization as construction: assertAllowedURL
  // compares against URL.toString() form, so raw Swift strings with
  // percent-encoding/default-port/case differences never matched
  // and the switched-to interface failed as not-allowed.
  setAllowedURLs(values) {
    this.allowedURLs = (values || [])
      .filter((value) => typeof value === "string"
        && !value.trim().startsWith("file://")
        && !value.trim().toLowerCase().startsWith("local-bundle://"))
      .flatMap((value) => {
        try {
          return [parseBundleURL(value, true).url.toString()];
        } catch {
          return [];
        }
      });
  }

  async #localArtifact(filePath, sourceURL, maxBytes = this.maxBytes) {
    let info;
    try {
      info = await stat(filePath);
    } catch (error) {
      if (error.code === "ENOENT") return null;
      throw error;
    }
    if (!info.isFile() || info.size === 0 || info.size > maxBytes) {
      throw new GatewayError("INVALID_BUNDLE_URL",
        "Local CatVod bundle is empty or too large", 400);
    }
    const digests = await fileDigests(filePath);
    return { path: filePath, digest: digests.sha256, sourceURL };
  }

  async #seedSHACopy(artifact) {
    if (!this.localBundleDir) return;
    const extension = path.extname(artifact.path).toLowerCase() || ".js";
    const destination = path.join(
      this.localBundleDir, ".sha256", `${artifact.digest}${extension}`);
    if (path.resolve(destination) === path.resolve(artifact.path)) return;
    try {
      await stat(destination);
    } catch {
      await copyOver(artifact.path, destination).catch(() => {});
    }
  }

  async #resolveLocal(reference, sourceURL) {
    const stored = await this.#resolveLocalFile(reference, sourceURL);
    if (!reference.fileName.toLowerCase().endsWith(".zip")) {
      return stored;
    }
    // zip 本地包：原包摘要即包身份（runtime 目录按它隔离，
    // 凭据不串包），解压目录同摘要，入口 index.js。
    const entryPath = await ensureZipPackageExtracted({
      zipPath: stored.path,
      digest: stored.digest,
      localBundleDir: this.localBundleDir
    });
    return { path: entryPath, digest: stored.digest, sourceURL };
  }

  async #resolveLocalFile(reference, sourceURL) {
    const extension = path.extname(reference.fileName).toLowerCase();
    const maxBytes = extension === ".zip"
      ? ZIP_LIMITS.maxZipBytes : this.maxBytes;
    if (!this.localBundleDir) {
      throw new GatewayError("LOCAL_BUNDLE_MISSING",
        "本地接口文件不存在，请重新导入该文件", 400);
    }
    const namedPath = path.join(this.localBundleDir, reference.fileName);
    const shaPath = reference.sha256
      ? path.join(this.localBundleDir, ".sha256",
          `${reference.sha256}${extension}`)
      : null;
    const named = await this.#localArtifact(namedPath, sourceURL, maxBytes);
    if (named) {
      if (reference.sha256 && named.digest !== reference.sha256 && shaPath) {
        const saved = await this.#localArtifact(shaPath, sourceURL, maxBytes)
          .catch(() => null);
        if (saved && saved.digest === reference.sha256) {
          // 命名文件被同名新包覆盖/损坏，以保存版本为准恢复。
          try {
            await copyOver(shaPath, namedPath);
            return { ...saved, path: namedPath };
          } catch {
            return saved;
          }
        }
      }
      await this.#seedSHACopy(named);
      return named;
    }
    if (shaPath) {
      const saved = await this.#localArtifact(shaPath, sourceURL, maxBytes)
        .catch(() => null);
      if (saved && saved.digest === reference.sha256) {
        try {
          await copyOver(shaPath, namedPath);
          return { ...saved, path: namedPath };
        } catch {
          return saved;
        }
      }
    }
    throw new GatewayError("LOCAL_BUNDLE_MISSING",
      "本地接口文件不存在，请重新导入该文件", 400);
  }

  // bundle 同目录 index.config.js 是 start(config) 正式入参
  // （各站 urls/tgsou/pansou 参数）；缺了玩偶聚合等站
  // category/search 秒回空（2026-12-20 luyett）。远程成对
  // 拉取落盘缓存，本地认同目录文件；config 摘要并入
  // artifact digest，config 更新即换会话（db 由 manager
  // 跨 digest 迁移）。拉不到不阻塞接口，退回空段兼容。
  async #attachSiblingConfig(artifact, configPath) {
    if (!configPath || artifact.configPath) return artifact;
    try {
      const info = await stat(configPath);
      if (!info.isFile() || info.size === 0
          || info.size > 4 * 1024 * 1024) return artifact;
      const digests = await fileDigests(configPath);
      const digest = createHash("sha256")
        .update(artifact.digest).update("\0").update(digests.sha256)
        .digest("hex");
      return { ...artifact, configPath, digest };
    } catch {
      return artifact;
    }
  }

  async #attachLocalSiblingConfig(artifact) {
    if (!artifact.path.endsWith(".js")) return artifact;
    return this.#attachSiblingConfig(artifact,
      `${artifact.path.slice(0, -3)}.config.js`);
  }

  async #attachRemoteSiblingConfig(parsed, artifact, cacheKey) {
    let configURL;
    try {
      configURL = new URL(artifact.sourceURL);
    } catch {
      return artifact;
    }
    if (!configURL.pathname.endsWith(".js")
        || configURL.pathname.endsWith(".config.js")) return artifact;
    configURL.pathname = `${configURL.pathname.slice(0, -3)}.config.js`;
    configURL.search = "";
    const configPath = path.join(this.cacheDir, `${cacheKey}.config.js`);
    const info = await stat(configPath).catch(() => null);
    const fresh = info && Date.now() - info.mtimeMs < 6 * 60 * 60 * 1000;
    if (!fresh
        && (this.configNegativeUntil.get(cacheKey) || 0) <= Date.now()) {
      try {
        assertAllowedProtocol(configURL, this.allowHTTP);
        const text = await this.#fetchText(
          configURL, 2 * 1024 * 1024, parsed.authorization);
        if (!text.trim()) throw new Error("empty sibling config");
        // 同目录 index.config.js.md5 存在则校验（对齐 Arcane
        // 成对 MD5）；清单拉不到不阻塞，校验不一致丢弃新
        // config、保留旧落盘副本。
        const manifestURL = new URL(configURL);
        manifestURL.pathname = `${manifestURL.pathname}.md5`;
        const manifest = await this.#fetchText(
          manifestURL, 1024, parsed.authorization).catch(() => "");
        const expected = manifest.trim().match(/^[a-fA-F0-9]{32}$/)?.[0]
          .toLowerCase();
        if (expected
            && createHash("md5").update(text).digest("hex") !== expected) {
          throw new Error("sibling config checksum mismatch");
        }
        await mkdir(this.cacheDir, { recursive: true, mode: 0o700 });
        const temporary = path.join(
          this.cacheDir, `.${cacheKey}.config-${randomUUID()}.part`);
        await writeFile(temporary, text, { mode: 0o600 });
        await rename(temporary, configPath);
      } catch {
        this.configNegativeUntil.set(cacheKey, Date.now() + 10 * 60 * 1000);
      }
    }
    return this.#attachSiblingConfig(artifact, configPath);
  }

  async resolve(reference) {
    const trimmed = reference.trim();
    const local = parseLocalBundleReference(trimmed);
    if (local) {
      return this.#attachLocalSiblingConfig(
        await this.#resolveLocal(local, trimmed));
    }
    // 本地猫源包旧形态 file:// 绝对路径（用户 2026-12-15）：
    // 路径还在直接读；容器已换导致 ENOENT 时按文件名到
    // 当前容器 LocalBundles 找（旧 jar/旧记录未迁移兜底）。
    if (trimmed.startsWith("file://")) {
      const filePath = decodeURIComponent(
        new URL(trimmed).pathname);
      const loweredPath = filePath.toLowerCase();
      if (!loweredPath.endsWith(".js") && !loweredPath.endsWith(".zip")) {
        throw new GatewayError("INVALID_BUNDLE_URL",
          "Local CatVod bundle must end with .js or .zip", 400);
      }
      const artifact = await this.#localArtifact(filePath, trimmed,
        loweredPath.endsWith(".zip")
          ? ZIP_LIMITS.maxZipBytes : this.maxBytes);
      if (artifact) {
        await this.#seedSHACopy(artifact);
        if (loweredPath.endsWith(".zip") && this.localBundleDir) {
          const entryPath = await ensureZipPackageExtracted({
            zipPath: artifact.path,
            digest: artifact.digest,
            localBundleDir: this.localBundleDir
          });
          return this.#attachLocalSiblingConfig(
            { path: entryPath, digest: artifact.digest,
              sourceURL: trimmed });
        }
        return this.#attachLocalSiblingConfig(artifact);
      }
      const segments = filePath.split("/");
      if (segments[segments.length - 2] === "LocalBundles") {
        return this.#attachLocalSiblingConfig(await this.#resolveLocal(
          { fileName: segments[segments.length - 1], sha256: null },
          trimmed));
      }
      throw new GatewayError("LOCAL_BUNDLE_MISSING",
        "本地接口文件不存在，请重新导入该文件", 400);
    }
    const parsed = parseBundleURL(trimmed, true);
    assertAllowedURL(parsed.url, this.allowedURLs, this.allowHTTP);
    const key = createHash("sha256")
      .update(parsed.url.toString())
      .update("\0")
      .update(parsed.authorization)
      .digest("hex");
    const cached = this.completed.get(key);
    if (cached && cached.expiresAt > Date.now()) {
      this.completed.delete(key);
      this.completed.set(key, cached);
      return cached.artifact;
    }
    this.completed.delete(key);
    const current = this.inflight.get(key);
    if (current) return current;
    const operation = this.#resolve(parsed, key)
      .then((artifact) => this.#attachRemoteSiblingConfig(parsed, artifact, key))
      .then((artifact) => {
        this.#remember(key, artifact);
        return artifact;
      })
      .finally(() => this.inflight.delete(key));
    this.inflight.set(key, operation);
    return operation;
  }

  #remember(key, artifact) {
    this.completed.delete(key);
    this.completed.set(key, {
      artifact,
      expiresAt: Date.now() + this.artifactCacheTTLms
    });
    while (this.completed.size > this.artifactCacheEntries) {
      this.completed.delete(this.completed.keys().next().value);
    }
  }

  async #resolve(parsed, cacheKey) {
    const requestedURL = parsed.url;
    let bundleURL = requestedURL;
    let expectedMD5 = null;
    if (requestedURL.pathname.endsWith(".js.md5")) {
      bundleURL = new URL(requestedURL);
      bundleURL.pathname = bundleURL.pathname.slice(0, -4);
      assertAllowedURL(bundleURL, this.allowedURLs, this.allowHTTP);
      try {
        const manifest = await this.#fetchText(requestedURL, 1024, parsed.authorization);
        const match = manifest.trim().match(/^[a-fA-F0-9]{32}$/);
        if (!match) throw new GatewayError("INVALID_BUNDLE_MANIFEST", "CatVod MD5 manifest is invalid", 422);
        expectedMD5 = match[0].toLowerCase();
      } catch (error) {
        // 清单拉取失败（接口主机抖动/断网）时回退本地
        // 已缓存 bundle：旧版清单先行、失败整接口加载
        // 失败，明明本地有可用副本（2026-12-15 真机）。
        // 无缓存才抛原错误。
        const cached = await this.#cachedArtifact(cacheKey, bundleURL);
        if (cached) return cached;
        throw error;
      }
    }
    if (!bundleURL.pathname.endsWith(".js")) {
      throw new GatewayError("INVALID_BUNDLE_URL", "CatVod bundle URL must end with .js or .js.md5", 400);
    }

    await mkdir(this.cacheDir, { recursive: true, mode: 0o700 });
    const filePath = path.join(this.cacheDir, `${cacheKey}.js`);
    const cached = await this.#cachedArtifact(cacheKey, bundleURL, expectedMD5);
    if (cached) return cached;

    const temporaryPath = path.join(this.cacheDir, `.${cacheKey}.${randomUUID()}.part`);
    try {
      const result = await this.#download(
        bundleURL, temporaryPath, parsed.authorization,
        this.allowChecksumRedirects && expectedMD5 !== null
      );
      if (expectedMD5 && result.md5 !== expectedMD5) {
        throw new GatewayError("BUNDLE_CHECKSUM_MISMATCH", "CatVod bundle checksum does not match", 422);
      }
      await rename(temporaryPath, filePath);
      return { path: filePath, digest: result.sha256, sourceURL: bundleURL.toString() };
    } catch (error) {
      await unlink(temporaryPath).catch(() => {});
      // 新版下载失败但本地有旧副本：先用旧的，接口
      // 不至于整页打不开；下次加载再重试更新。
      const stale = await this.#cachedArtifact(cacheKey, bundleURL);
      if (stale) return stale;
      throw error;
    }
  }

  async #cachedArtifact(cacheKey, bundleURL, expectedMD5 = null) {
    const filePath = path.join(this.cacheDir, `${cacheKey}.js`);
    try {
      const info = await stat(filePath);
      if (!info.isFile() || info.size === 0 || info.size > this.maxBytes) {
        return null;
      }
      const digests = await fileDigests(filePath);
      if (expectedMD5 && digests.md5 !== expectedMD5) return null;
      return { path: filePath, digest: digests.sha256, sourceURL: bundleURL.toString() };
    } catch (error) {
      if (error.code === "ENOENT") return null;
      throw error;
    }
  }

  async #fetchText(url, maximumBytes, authorization) {
    const response = await this.#fetch(url, authorization);
    const buffer = await readBoundedBuffer(response, {
      maximumBytes,
      code: "BUNDLE_MANIFEST_TOO_LARGE",
      message: "CatVod manifest is too large"
    });
    return buffer.toString("utf8");
  }

  async #download(initialURL, destination, authorization, allowChecksumRedirects) {
    const response = await this.#fetch(initialURL, authorization, allowChecksumRedirects);
    const declared = Number.parseInt(response.headers.get("content-length") || "0", 10);
    if (declared > this.maxBytes) throw new GatewayError("BUNDLE_TOO_LARGE", "CatVod bundle exceeds the size limit", 413);
    const file = await open(destination, "wx", 0o600);
    const sha256 = createHash("sha256");
    const md5 = createHash("md5");
    let total = 0;
    try {
      for await (const chunk of response.body) {
        total += chunk.length;
        if (total > this.maxBytes) throw new GatewayError("BUNDLE_TOO_LARGE", "CatVod bundle exceeds the size limit", 413);
        sha256.update(chunk);
        md5.update(chunk);
        await file.write(chunk);
      }
    } finally {
      await file.close();
    }
    if (total === 0) throw new GatewayError("INVALID_BUNDLE", "CatVod bundle is empty", 422);
    return { sha256: sha256.digest("hex"), md5: md5.digest("hex") };
  }

  async #fetch(initialURL, authorization, allowChecksumRedirects = false) {
    let currentURL = initialURL;
    const credentialOrigin = initialURL.origin;
    for (let redirects = 0; redirects <= MAX_REDIRECTS; redirects += 1) {
      await validateBundleDestination(currentURL, this.allowPrivateNetwork);
      const requestAuthorization = currentURL.origin === credentialOrigin ? authorization : "";
      // 网络错误重试 3 次（0.8s/1.6s 退避）：接口主机
      // 抖动时单次 fetch failed 就整页打不开（真机
      // 2026-12-15 两次），清单/脚本都走这里。
      let response;
      for (let attempt = 0; ; attempt += 1) {
        try {
          response = await this.fetchValue(currentURL, {
            redirect: "manual",
            signal: AbortSignal.timeout(this.timeoutMs),
            headers: {
              "user-agent": "tvbox-spider-gateway/0.2",
              ...(requestAuthorization ? { authorization: requestAuthorization } : {})
            }
          });
          break;
        } catch (error) {
          if (attempt >= 2) {
            if (error.name === "TimeoutError") throw new GatewayError("BUNDLE_DOWNLOAD_TIMEOUT", "CatVod download timed out", 504);
            throw new GatewayError("BUNDLE_DOWNLOAD_FAILED", "Unable to download the CatVod bundle", 502, { cause: error });
          }
          await new Promise((resolve) =>
            setTimeout(resolve, 800 * (attempt + 1)));
        }
      }
      if ([301, 302, 303, 307, 308].includes(response.status)) {
        const location = response.headers.get("location");
        if (!location || redirects === MAX_REDIRECTS) throw new GatewayError("BUNDLE_REDIRECT_FAILED", "Invalid CatVod redirect", 502);
        await response.body?.cancel().catch(() => {});
        const redirected = parseBundleURL(new URL(location, currentURL).toString());
        if (allowChecksumRedirects && currentURL.protocol === "https:" && redirected.url.protocol === "http:") {
          throw new GatewayError("INVALID_BUNDLE_URL", "CatVod redirects must not downgrade HTTPS", 400);
        }
        if (allowChecksumRedirects && !this.allowedURLs.includes(redirected.url.toString())) {
          // The allowlisted manifest pins the complete downloaded bytes before
          // execution. Only its script may follow CDN redirects; manifests and
          // unchecked .js entries retain the exact URL allowlist.
          assertAllowedProtocol(redirected.url, this.allowHTTP);
        } else {
          assertAllowedURL(redirected.url, this.allowedURLs, this.allowHTTP);
        }
        currentURL = redirected.url;
        continue;
      }
      if (!response.ok || !response.body) {
        throw new GatewayError("BUNDLE_DOWNLOAD_FAILED", `CatVod server returned HTTP ${response.status}`, 502);
      }
      return response;
    }
    throw new GatewayError("BUNDLE_REDIRECT_FAILED", "Too many CatVod redirects", 502);
  }
}
