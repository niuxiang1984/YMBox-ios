import { randomUUID } from "node:crypto";
import { mkdir, readFile, rename, rm, stat, writeFile } from "node:fs/promises";
import path from "node:path";
import { inflateRawSync } from "node:zlib";
import { GatewayError } from "./errors.mjs";

// 本地 zip 猫源包导入（照 Arcane 路子，用户 2026-12-18 拍板）：
// zip 原包由 Swift 侧保管在 LocalBundles（相对标识 + SHA 副本），
// 网关加载时解压到 .packages/<zip 摘要>/ 独立目录，入口为引擎
// 目录里的 index.js，__dirname 即包目录，require 相对文件照常。
// 解压走暂存目录 + 原子换入，失败不弄坏已装的包；同摘要已解压
// 且清单齐全直接复用。iOS 无系统 unzip，解压器自研（Node zlib
// inflateRaw），限额与防护对 Arcane 口径：zip ≤128MB、单条目
// ≤64MB、总量 ≤256MB，只支持 store/deflate，拒绝加密/符号链接/
// 分卷，防路径穿越，逐文件 CRC32 校验。
export const ZIP_LIMITS = {
  maxZipBytes: 128 * 1024 * 1024,
  maxEntryBytes: 64 * 1024 * 1024,
  maxTotalBytes: 256 * 1024 * 1024,
  maxEntries: 10_000
};

const MANIFEST_NAME = ".ymbox-package.json";

function zipError(message) {
  return new GatewayError("LOCAL_ZIP_INVALID", message, 400);
}

const CRC_TABLE = (() => {
  const table = new Uint32Array(256);
  for (let n = 0; n < 256; n += 1) {
    let c = n;
    for (let k = 0; k < 8; k += 1) {
      c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1;
    }
    table[n] = c >>> 0;
  }
  return table;
})();

export function crc32(buffer) {
  let crc = 0xffffffff;
  for (let i = 0; i < buffer.length; i += 1) {
    crc = CRC_TABLE[(crc ^ buffer[i]) & 0xff] ^ (crc >>> 8);
  }
  return (crc ^ 0xffffffff) >>> 0;
}

// 条目名校验：拒绝绝对路径、反斜杠、.. 分量、冒号、NUL、
// 空名与重复条目（路径穿越防护，对 Arcane 口径）。
function validateEntryName(name, seen) {
  if (!name || name.includes("\0") || name.includes("\\")
      || name.includes(":") || name.startsWith("/")) {
    throw zipError(`ZIP 条目路径不安全：${name || "(空)"}`);
  }
  const parts = name.split("/");
  if (parts.some((part) => part === "..")) {
    throw zipError(`ZIP 条目路径不安全：${name}`);
  }
  if (seen.has(name)) {
    throw zipError(`ZIP 内有重复条目：${name}`);
  }
  seen.add(name);
}

// ZIP64 extra 字段（0x0001）：中央目录里 0xffffffff 的
// 大小/偏移按 未压缩大小、压缩大小、本地头偏移 顺序补读。
function zip64Values(extra, needed) {
  let offset = 0;
  while (offset + 4 <= extra.length) {
    const id = extra.readUInt16LE(offset);
    const size = extra.readUInt16LE(offset + 2);
    const body = extra.subarray(offset + 4, offset + 4 + size);
    if (id === 0x0001) {
      const values = [];
      for (let i = 0; i < needed; i += 1) {
        if (body.length < (i + 1) * 8) {
          throw zipError("ZIP64 扩展字段损坏");
        }
        const value = body.readBigUInt64LE(i * 8);
        if (value > BigInt(Number.MAX_SAFE_INTEGER)) {
          throw zipError("ZIP 条目过大");
        }
        values.push(Number(value));
      }
      return values;
    }
    offset += 4 + size;
  }
  return [];
}

function parseCentralDirectory(buffer) {
  // EOCD 在文件尾，注释最长 64KB，倒着找签名。
  const minLength = 22;
  if (buffer.length < minLength) {
    throw zipError("文件不是有效的 ZIP 压缩包，请重新选择");
  }
  const searchStart = Math.max(0, buffer.length - minLength - 0xffff);
  let eocd = -1;
  for (let i = buffer.length - minLength; i >= searchStart; i -= 1) {
    if (buffer.readUInt32LE(i) === 0x06054b50
        && i + minLength + buffer.readUInt16LE(i + 20) === buffer.length) {
      eocd = i;
      break;
    }
  }
  if (eocd < 0) {
    throw zipError("文件不是有效的 ZIP 压缩包，请重新选择");
  }
  const disk = buffer.readUInt16LE(eocd + 4);
  const directoryDisk = buffer.readUInt16LE(eocd + 6);
  const entryCount = buffer.readUInt16LE(eocd + 10);
  const directorySize = buffer.readUInt32LE(eocd + 12);
  const directoryOffset = buffer.readUInt32LE(eocd + 16);
  if (disk !== 0 || directoryDisk !== 0) {
    throw zipError("不支持分卷 ZIP，请重新选择");
  }
  if (entryCount === 0xffff || directorySize === 0xffffffff
      || directoryOffset === 0xffffffff) {
    throw zipError("不支持 ZIP64 目录的压缩包，请重新选择");
  }
  if (entryCount > ZIP_LIMITS.maxEntries) {
    throw zipError("ZIP 内文件太多");
  }
  if (directoryOffset + directorySize > eocd) {
    throw zipError("ZIP 目录损坏");
  }

  const entries = [];
  const seen = new Set();
  let totalBytes = 0;
  let offset = directoryOffset;
  for (let index = 0; index < entryCount; index += 1) {
    if (offset + 46 > buffer.length
        || buffer.readUInt32LE(offset) !== 0x02014b50) {
      throw zipError("ZIP 目录损坏");
    }
    const flags = buffer.readUInt16LE(offset + 8);
    const method = buffer.readUInt16LE(offset + 10);
    const crc = buffer.readUInt32LE(offset + 16);
    let compressedSize = buffer.readUInt32LE(offset + 20);
    let uncompressedSize = buffer.readUInt32LE(offset + 24);
    const nameLength = buffer.readUInt16LE(offset + 28);
    const extraLength = buffer.readUInt16LE(offset + 30);
    const commentLength = buffer.readUInt16LE(offset + 32);
    let localHeaderOffset = buffer.readUInt32LE(offset + 42);
    const externalAttributes = buffer.readUInt32LE(offset + 38);
    const nameStart = offset + 46;
    const extraStart = nameStart + nameLength;
    const next = extraStart + extraLength + commentLength;
    if (next > buffer.length) throw zipError("ZIP 目录损坏");
    let name;
    try {
      name = new TextDecoder("utf-8", { fatal: true })
        .decode(buffer.subarray(nameStart, extraStart));
    } catch {
      throw zipError("ZIP 条目名不是 UTF-8 编码，无法导入");
    }
    const zip64Needed = (uncompressedSize === 0xffffffff ? 1 : 0)
      + (compressedSize === 0xffffffff ? 1 : 0)
      + (localHeaderOffset === 0xffffffff ? 1 : 0);
    if (zip64Needed > 0) {
      const values = zip64Values(
        buffer.subarray(extraStart, extraStart + extraLength),
        zip64Needed);
      let cursor = 0;
      if (uncompressedSize === 0xffffffff) {
        uncompressedSize = values[cursor]; cursor += 1;
      }
      if (compressedSize === 0xffffffff) {
        compressedSize = values[cursor]; cursor += 1;
      }
      if (localHeaderOffset === 0xffffffff) {
        localHeaderOffset = values[cursor];
      }
    }
    offset = next;

    // macOS 打包的元数据条目跳过，不算包内容。
    if (name.startsWith("__MACOSX/")
        || name === ".DS_Store" || name.endsWith("/.DS_Store")) {
      continue;
    }
    validateEntryName(name, seen);
    if (flags & 0x0001) {
      throw zipError("ZIP 已加密，无法导入");
    }
    if (method !== 0 && method !== 8) {
      throw zipError(`ZIP 压缩方式不支持（${method}），无法导入`);
    }
    // Unix 文件类型在外部属性高 16 位；符号链接拒绝，
    // 防止解压后 require 跳出包目录。
    const unixMode = externalAttributes >>> 16;
    if ((unixMode & 0o170000) === 0o120000) {
      throw zipError(`ZIP 内含符号链接，无法导入：${name}`);
    }
    const isDirectory = name.endsWith("/");
    if (!isDirectory) {
      if (uncompressedSize > ZIP_LIMITS.maxEntryBytes) {
        throw zipError(`ZIP 内单个文件过大：${name}`);
      }
      totalBytes += uncompressedSize;
      if (totalBytes > ZIP_LIMITS.maxTotalBytes) {
        throw zipError("ZIP 解压后总大小超限");
      }
    }
    entries.push({
      name, method, crc, compressedSize, uncompressedSize,
      localHeaderOffset, isDirectory
    });
  }
  return entries;
}

function extractEntry(buffer, entry) {
  const offset = entry.localHeaderOffset;
  if (offset + 30 > buffer.length
      || buffer.readUInt32LE(offset) !== 0x04034b50) {
    throw zipError(`ZIP 条目损坏：${entry.name}`);
  }
  const nameLength = buffer.readUInt16LE(offset + 26);
  const extraLength = buffer.readUInt16LE(offset + 28);
  const dataStart = offset + 30 + nameLength + extraLength;
  const dataEnd = dataStart + entry.compressedSize;
  if (dataEnd > buffer.length) {
    throw zipError(`ZIP 条目损坏：${entry.name}`);
  }
  const compressed = buffer.subarray(dataStart, dataEnd);
  let data;
  if (entry.method === 0) {
    data = Buffer.from(compressed);
  } else {
    try {
      data = inflateRawSync(compressed, {
        maxOutputLength: entry.uncompressedSize
      });
    } catch {
      throw zipError(`ZIP 条目解压失败：${entry.name}`);
    }
  }
  if (data.length !== entry.uncompressedSize
      || crc32(data) !== entry.crc) {
    throw zipError(`ZIP 条目校验失败：${entry.name}`);
  }
  return data;
}

// 引擎目录：同时含 index.js 与 index.config.js 的目录
// （可套一层或多层文件夹），取最浅的一个，对 Arcane 口径。
function findEnginePrefix(entries) {
  const files = new Set(
    entries.filter((entry) => !entry.isDirectory)
      .map((entry) => entry.name));
  let best = null;
  for (const name of files) {
    if (!name.endsWith("index.js")) continue;
    const prefix = name.slice(0, -"index.js".length);
    if (prefix && !prefix.endsWith("/")) continue;
    if (!files.has(`${prefix}index.config.js`)) continue;
    if (best === null
        || prefix.split("/").length < best.split("/").length) {
      best = prefix;
    }
  }
  if (best === null) {
    throw zipError(
      "ZIP 中必须包含一个带 index.js 与 index.config.js 的引擎目录");
  }
  return best;
}

async function packageReady(packageDir, digest) {
  try {
    const manifest = JSON.parse(
      await readFile(path.join(packageDir, MANIFEST_NAME), "utf8"));
    if (manifest?.digest !== digest || manifest?.entry !== "index.js") {
      return false;
    }
    await stat(path.join(packageDir, "index.js"));
    await stat(path.join(packageDir, "index.config.js"));
    return true;
  } catch {
    return false;
  }
}

const inflight = new Map();

/// 确保 zip 已解压到 LocalBundles/.packages/<digest>/，
/// 返回入口 index.js 路径。同摘要并发调用只解压一次。
export function ensureZipPackageExtracted({ zipPath, digest, localBundleDir }) {
  const key = `${localBundleDir}\0${digest}`;
  const current = inflight.get(key);
  if (current) return current;
  const operation = extractZipPackage({ zipPath, digest, localBundleDir })
    .finally(() => inflight.delete(key));
  inflight.set(key, operation);
  return operation;
}

async function extractZipPackage({ zipPath, digest, localBundleDir }) {
  const packagesDir = path.join(localBundleDir, ".packages");
  const packageDir = path.join(packagesDir, digest);
  const entryPath = path.join(packageDir, "index.js");
  if (await packageReady(packageDir, digest)) return entryPath;

  const info = await stat(zipPath);
  if (!info.isFile() || info.size === 0
      || info.size > ZIP_LIMITS.maxZipBytes) {
    throw zipError("ZIP 本地包为空或超过 128MB 上限");
  }
  const buffer = await readFile(zipPath);
  const magic = buffer.subarray(0, 4);
  const isZip = magic.equals(Buffer.from([0x50, 0x4b, 0x03, 0x04]))
    || magic.equals(Buffer.from([0x50, 0x4b, 0x05, 0x06]))
    || magic.equals(Buffer.from([0x50, 0x4b, 0x07, 0x08]));
  if (!isZip) {
    throw zipError("文件不是有效的 ZIP 压缩包，请重新选择");
  }
  const entries = parseCentralDirectory(buffer);
  const prefix = findEnginePrefix(entries);

  await mkdir(packagesDir, { recursive: true, mode: 0o700 });
  const staging = path.join(packagesDir, `.staging-${randomUUID()}`);
  try {
    await mkdir(staging, { recursive: true, mode: 0o700 });
    for (const entry of entries) {
      if (!entry.name.startsWith(prefix)) continue;
      const relative = entry.name.slice(prefix.length);
      if (!relative) continue;
      const destination = path.join(staging, relative);
      if (entry.isDirectory) {
        await mkdir(destination, { recursive: true, mode: 0o700 });
        continue;
      }
      await mkdir(path.dirname(destination),
        { recursive: true, mode: 0o700 });
      await writeFile(destination, extractEntry(buffer, entry),
        { mode: 0o600 });
    }
    // 缺 package.json 补 commonjs（对 Arcane）：引擎以 CJS
    // 求值、require 相对文件，目录类型要钉死。
    try {
      await stat(path.join(staging, "package.json"));
    } catch {
      await writeFile(path.join(staging, "package.json"),
        `${JSON.stringify({ type: "commonjs" })}\n`, { mode: 0o600 });
    }
    await writeFile(path.join(staging, MANIFEST_NAME),
      `${JSON.stringify({ digest, entry: "index.js" })}\n`,
      { mode: 0o600 });

    // 原子换入：旧目录（残缺/旧版）先挪走，换入失败回滚。
    let trash = null;
    try {
      await stat(packageDir);
      trash = path.join(packagesDir, `.trash-${randomUUID()}`);
      await rename(packageDir, trash);
    } catch { /* 首次解压无旧目录 */ }
    try {
      await rename(staging, packageDir);
    } catch (error) {
      if (trash) await rename(trash, packageDir).catch(() => {});
      throw error;
    }
    if (trash) await rm(trash, { recursive: true, force: true })
      .catch(() => {});
    return entryPath;
  } catch (error) {
    await rm(staging, { recursive: true, force: true }).catch(() => {});
    throw error;
  }
}
