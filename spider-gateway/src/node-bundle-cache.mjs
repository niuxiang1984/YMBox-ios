import { createHash, randomUUID } from "node:crypto";
import dns from "node:dns/promises";
import { createReadStream } from "node:fs";
import { mkdir, open, rename, stat, unlink } from "node:fs/promises";
import path from "node:path";
import { GatewayError } from "./errors.mjs";
import { isPrivateAddress } from "./jar-reference.mjs";
import { readBoundedBuffer } from "./bounded-response.mjs";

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

export class NodeBundleCache {
  constructor(options) {
    this.cacheDir = options.nodeBundleCacheDir;
    this.allowedURLs = options.nodeBundleAllowedURLs
      .filter((value) => !value.trim().startsWith("file://"))
      .map((value) => parseBundleURL(value, true).url.toString());
    this.allowHTTP = options.nodeBundleAllowHTTP === true;
    this.allowChecksumRedirects = options.nodeBundleAllowChecksumRedirects === true;
    this.allowPrivateNetwork = options.nodeBundleAllowPrivateNetwork === true;
    this.fetchValue = options.fetchValue || fetch;
    this.maxBytes = options.nodeBundleMaxBytes;
    this.timeoutMs = options.nodeBundleDownloadTimeoutMs;
    this.inflight = new Map();
    this.completed = new Map();
    this.artifactCacheTTLms = options.artifactCacheTTLms || 30_000;
    this.artifactCacheEntries = options.artifactCacheEntries || 32;
  }

  async resolve(reference) {
    // 本地猫源包（用户 2026-12-15，参考 ReelFlow）：
    // file:// 路径直接读，摘要照算，会话按 digest 隔离。
    const trimmed = reference.trim();
    if (trimmed.startsWith("file://")) {
      const filePath = decodeURIComponent(
        new URL(trimmed).pathname);
      if (!filePath.endsWith(".js")) {
        throw new GatewayError("INVALID_BUNDLE_URL",
          "Local CatVod bundle must end with .js", 400);
      }
      let info;
      try {
        info = await stat(filePath);
      } catch (error) {
        // Saved local-bundle path whose file is gone (container
        // changed with Bundle ID, file deleted): raw ENOENT stat
        // told the user nothing (2026-12-17). Name the remedy.
        if (error.code === "ENOENT") {
          throw new GatewayError("LOCAL_BUNDLE_MISSING",
            "本地接口文件不存在，请重新导入该 .js 文件", 400);
        }
        throw error;
      }
      if (!info.isFile() || info.size === 0
          || info.size > this.maxBytes) {
        throw new GatewayError("INVALID_BUNDLE_URL",
          "Local CatVod bundle is empty or too large", 400);
      }
      const digests = await fileDigests(filePath);
      return {
        path: filePath, digest: digests.sha256,
        sourceURL: trimmed
      };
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
