import CryptoKit
import Foundation

/// 本地导入 CatVod .js / .zip 本地包的持久标识与文件保管。
///
/// 旧版把带容器 UUID 的绝对 `file://…/LocalBundles/聚合音乐.js`
/// 存进订阅列表/当前接口，Bundle ID 变更或重装换容器后路径
/// 立刻失效，真机报「本地接口文件不存在」（2026-12-17）。
/// 现在只存相对标识 `local-bundle://<文件名>?sha256=<摘要>`，
/// 加载时按当前容器拼路径；命名文件被删/被覆盖时用
/// `LocalBundles/.sha256/<摘要>.<扩展名>` 持久副本恢复。
/// .zip 猫源本地包（2026-12-18 照 Arcane 路子）同法保管原包，
/// 加载时由网关解压到 `LocalBundles/.packages/<摘要>/`，
/// 入口为引擎目录里的 index.js（须含 index.config.js）。
enum LocalBundleStore {
    static let scheme = "local-bundle"

    struct Reference: Equatable {
        let fileName: String
        let sha256: String?

        var isZipPackage: Bool {
            fileName.lowercased().hasSuffix(".zip")
        }

        var fileExtension: String {
            isZipPackage ? "zip" : "js"
        }
    }

    /// zip 本地包上限，对 Arcane 口径（网关解压侧同限额）。
    static let maxZipBytes: Int64 = 128 * 1024 * 1024

    /// 与网关 configRoot 同根：Application Support/TVBox/
    /// MobileSpiderConfig/LocalBundles，凭据 runtime 的兄弟目录。
    static var directory: URL {
        let support = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first ?? FileManager.default.temporaryDirectory
        return support.appendingPathComponent(
            "TVBox/MobileSpiderConfig/LocalBundles", isDirectory: true)
    }

    private static func shaDirectory(in directory: URL) -> URL {
        directory.appendingPathComponent(".sha256", isDirectory: true)
    }

    // MARK: - 标识解析（纯字符串，无 IO）

    /// 认相对标识与旧绝对路径（…/LocalBundles/<名>.js|.zip）。
    /// LocalBundles 之外的 file:// 不是本地导入，不接管。
    static func parse(_ value: String) -> Reference? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix("\(scheme)://") {
            let rest = String(trimmed.dropFirst(scheme.count + 3))
            let parts = rest.split(separator: "?", maxSplits: 1)
            guard let encodedName = parts.first,
                  let fileName = String(encodedName).removingPercentEncoding,
                  isValidFileName(fileName) else { return nil }
            var sha: String?
            if parts.count > 1 {
                for item in parts[1].split(separator: "&") {
                    let pair = item.split(separator: "=", maxSplits: 1)
                    if pair.count == 2, pair[0] == "sha256" {
                        sha = validSHA256(String(pair[1]))
                    }
                }
            }
            return Reference(fileName: fileName, sha256: sha)
        }
        guard let url = URL(string: trimmed),
              url.scheme?.lowercased() == "file" else { return nil }
        let components = url.pathComponents
        guard components.count >= 2,
              components[components.count - 2] == "LocalBundles",
              isValidFileName(url.lastPathComponent) else { return nil }
        return Reference(fileName: url.lastPathComponent, sha256: nil)
    }

    static func isLocalReference(_ value: String) -> Bool {
        parse(value) != nil
    }

    static func identifier(fileName: String, sha256: String?) -> String {
        let allowed = CharacterSet.urlPathAllowed
            .subtracting(CharacterSet(charactersIn: "/?#"))
        let encoded = fileName.addingPercentEncoding(
            withAllowedCharacters: allowed) ?? fileName
        guard let sha256, validSHA256(sha256) != nil else {
            return "\(scheme)://\(encoded)"
        }
        return "\(scheme)://\(encoded)?sha256=\(sha256.lowercased())"
    }

    /// 订阅身份只看文件名：旧绝对路径、无摘要标识、带摘要
    /// 标识互相匹配，切换/去重不因摘要有无而分裂成两条。
    static func identity(for value: String) -> String? {
        guard let reference = parse(value) else { return nil }
        return identifier(fileName: reference.fileName, sha256: nil)
    }

    private static func isValidFileName(_ fileName: String) -> Bool {
        let lowered = fileName.lowercased()
        return !fileName.isEmpty
            && !fileName.hasPrefix(".")
            && !fileName.contains("/")
            && (lowered.hasSuffix(".js") || lowered.hasSuffix(".zip"))
            && fileName.count > 4
    }

    private static func validSHA256(_ value: String) -> String? {
        let lowered = value.lowercased()
        guard lowered.count == 64,
              lowered.allSatisfy({ $0.isHexDigit }) else { return nil }
        return lowered
    }

    // MARK: - 迁移与加载前准备

    /// 旧记录迁移：绝对路径/无摘要标识 → 带摘要相对标识。
    /// 当前容器里命名文件还在就现算摘要并补 SHA 副本；
    /// 命名文件没了但标识带摘要且副本在，先恢复命名文件。
    /// 非本地引用原样返回（仅 trim）。
    static func migratedReference(
        _ value: String, directory: URL = directory
    ) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let reference = parse(trimmed) else { return trimmed }
        let prepared = prepare(reference, directory: directory)
        return identifier(
            fileName: reference.fileName,
            sha256: reference.sha256 ?? prepared?.sha256)
    }

    /// 加载前把相对标识落到当前容器：命名文件缺失/被覆盖
    /// 时从 SHA 副本恢复，命名文件在则补齐 SHA 副本。
    /// 返回可读文件与其实测摘要；文件真不存在返回 nil，
    /// 由网关报「本地接口文件不存在，请重新导入」。
    @discardableResult
    static func prepareForLoading(
        _ value: String, directory: URL = directory
    ) -> (fileURL: URL, sha256: String)? {
        guard let reference = parse(value) else { return nil }
        return prepare(reference, directory: directory)
    }

    private static func prepare(
        _ reference: Reference, directory: URL
    ) -> (fileURL: URL, sha256: String)? {
        let fileManager = FileManager.default
        let named = directory.appendingPathComponent(reference.fileName)
        let shaCopy = reference.sha256.map {
            shaDirectory(in: directory)
                .appendingPathComponent(
                    "\($0).\(reference.fileExtension)")
        }
        if fileManager.fileExists(atPath: named.path),
           let actual = try? sha256(of: named) {
            if let expected = reference.sha256, actual != expected,
               let shaCopy,
               (try? sha256(of: shaCopy)) == expected {
                // 命名文件被同名新包覆盖/损坏，保存的版本以
                // SHA 副本为准，恢复后加载。
                if (try? replaceItem(at: named, withCopyOf: shaCopy)) != nil {
                    return (named, expected)
                }
                return (shaCopy, expected)
            }
            seedSHACopy(of: named, sha256: actual, directory: directory)
            return (named, actual)
        }
        if let expected = reference.sha256, let shaCopy,
           (try? sha256(of: shaCopy)) == expected {
            try? fileManager.createDirectory(
                at: directory, withIntermediateDirectories: true)
            if (try? replaceItem(at: named, withCopyOf: shaCopy)) != nil {
                return (named, expected)
            }
            return (shaCopy, expected)
        }
        return nil
    }

    // MARK: - 导入

    /// 拷贝用户选的 .js / .zip 进 LocalBundles 并留 SHA 副本，
    /// 返回相对标识（调用方只存标识，不存绝对路径）。
    /// zip 先验扩展名、PK 魔数与 128MB 上限（对 Arcane），
    /// 解压与引擎目录校验在网关加载时做，失败报具体原因。
    static func importFile(
        at picked: URL, directory: URL = directory
    ) throws -> String {
        let fileManager = FileManager.default
        try fileManager.createDirectory(
            at: directory, withIntermediateDirectories: true)
        var fileName = picked.lastPathComponent
        let lowered = fileName.lowercased()
        if lowered.hasSuffix(".zip") {
            try validateZipPackage(at: picked)
        } else if !lowered.hasSuffix(".js") {
            fileName += ".js"
        }
        guard isValidFileName(fileName) else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        let destination = directory.appendingPathComponent(fileName)
        try replaceItem(at: destination, withCopyOf: picked)
        let digest = try sha256(of: destination)
        seedSHACopy(of: destination, sha256: digest, directory: directory)
        return identifier(fileName: fileName, sha256: digest)
    }

    private static func validateZipPackage(at picked: URL) throws {
        let attributes = try? FileManager.default
            .attributesOfItem(atPath: picked.path)
        let size = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
        guard size > 0, size <= maxZipBytes else {
            throw importError("ZIP 本地包为空或超过 128MB 上限")
        }
        let handle = try FileHandle(forReadingFrom: picked)
        defer { try? handle.close() }
        let magic = try handle.read(upToCount: 4) ?? Data()
        let validMagics: [[UInt8]] = [
            [0x50, 0x4B, 0x03, 0x04],
            [0x50, 0x4B, 0x05, 0x06],
            [0x50, 0x4B, 0x07, 0x08]
        ]
        guard validMagics.contains(Array(magic)) else {
            throw importError("文件不是有效的 ZIP 压缩包，请重新选择")
        }
    }

    private static func importError(_ message: String) -> NSError {
        NSError(
            domain: "LocalBundleStore", code: 1,
            userInfo: [NSLocalizedDescriptionKey: message])
    }

    // MARK: - 文件工具

    /// 摘要内存缓存：prepare 在每次站点调用前跑，文件
    /// 大小+修改时间没变就不重算哈希（搜索几十站同包）。
    private static let digestCacheLock = NSLock()
    private nonisolated(unsafe) static var digestCache:
        [String: (size: Int64, modified: Date, digest: String)] = [:]

    static func sha256(of fileURL: URL) throws -> String {
        let attributes = try? FileManager.default
            .attributesOfItem(atPath: fileURL.path)
        let size = (attributes?[.size] as? NSNumber)?.int64Value
        let modified = attributes?[.modificationDate] as? Date
        if let size, let modified {
            digestCacheLock.lock()
            let cached = digestCache[fileURL.path]
            digestCacheLock.unlock()
            if let cached, cached.size == size,
               cached.modified == modified {
                return cached.digest
            }
        }
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20),
              !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        let digest = hasher.finalize()
            .map { String(format: "%02x", $0) }.joined()
        if let size, let modified {
            digestCacheLock.lock()
            digestCache[fileURL.path] = (size, modified, digest)
            digestCacheLock.unlock()
        }
        return digest
    }

    /// SHA 副本缺失才补；已有副本按摘要命名即内容寻址，
    /// 不复核（恢复时 prepare 会实测摘要再用）。
    private static func seedSHACopy(
        of fileURL: URL, sha256 digest: String, directory: URL
    ) {
        let ext = fileURL.pathExtension.lowercased()
        let destination = shaDirectory(in: directory)
            .appendingPathComponent(
                "\(digest).\(ext.isEmpty ? "js" : ext)")
        guard !FileManager.default.fileExists(atPath: destination.path)
        else { return }
        try? FileManager.default.createDirectory(
            at: shaDirectory(in: directory),
            withIntermediateDirectories: true)
        try? replaceItem(at: destination, withCopyOf: fileURL)
    }

    /// 先拷临时文件再换入，中途失败不丢原文件、不留半截副本。
    private static func replaceItem(
        at destination: URL, withCopyOf source: URL
    ) throws {
        let fileManager = FileManager.default
        try fileManager.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        let temporary = destination.deletingLastPathComponent()
            .appendingPathComponent(
                ".tmp-\(UUID().uuidString).tmp")
        do {
            try fileManager.copyItem(at: source, to: temporary)
            if fileManager.fileExists(atPath: destination.path) {
                _ = try fileManager.replaceItemAt(
                    destination, withItemAt: temporary)
            } else {
                try fileManager.moveItem(at: temporary, to: destination)
            }
        } catch {
            try? fileManager.removeItem(at: temporary)
            throw error
        }
    }
}
