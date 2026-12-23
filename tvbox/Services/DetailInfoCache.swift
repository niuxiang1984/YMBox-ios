import Foundation
import CryptoKit

/// 详情缓存：退出再进秒开（内存 + 磁盘），后台刷新换新。
/// 旧版每次进详情都重新请求源站，网盘/CatVod 源慢时整页
/// 转圈；缓存命中先上屏，后台拉到新详情再无感替换
/// （播放中不换，防剧集列表变动串集）。
/// key 含配置地址+源 key+影片 id，换仓/换源不串。
enum DetailInfoCache {
    private struct Entry: Codable {
        var info: VodInfo
        var savedAt: Date
    }

    private static let lock = NSLock()
    private static var memory: [String: Entry] = [:]
    private static var memoryOrder: [String] = []
    private static let memoryLimit = 60
    /// 磁盘缓存最长保留 7 天（过期当无缓存走正常加载；
    /// 7 天内命中先上屏、后台刷新，剧集更新不丢）。
    private static let diskTTL: TimeInterval = 7 * 24 * 3600
    private static let diskLimit = 200

    static func key(configURL: String, sourceKey: String,
                    videoID: String) -> String {
        // v2：旧缓存存的是过滤后线路（只剩直连线），
        // 不失效则详情先上屏仍无线、后台刷新才补。
        let raw = "v2|" + configURL + "|" + sourceKey + "|" + videoID
        let digest = SHA256.hash(data: Data(raw.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func cached(key: String) -> VodInfo? {
        lock.lock()
        if let entry = memory[key] {
            lock.unlock()
            return entry.info
        }
        lock.unlock()
        guard let data = try? Data(contentsOf: fileURL(key: key)),
              let entry = try? JSONDecoder().decode(Entry.self, from: data),
              Date().timeIntervalSince(entry.savedAt) < diskTTL,
              !entry.info.playFlags.isEmpty
        else { return nil }
        storeMemory(key: key, entry: entry)
        return entry.info
    }

    static func store(key: String, info: VodInfo) {
        guard !info.playFlags.isEmpty,
              info.playUrlMap.values.contains(where: { !$0.isEmpty })
        else { return }
        let entry = Entry(info: info, savedAt: Date())
        storeMemory(key: key, entry: entry)
        Task.detached(priority: .utility) {
            let dir = directory
            try? FileManager.default.createDirectory(
                at: dir, withIntermediateDirectories: true)
            if let data = try? JSONEncoder().encode(entry) {
                try? data.write(to: fileURL(key: key), options: .atomic)
            }
            pruneDisk()
        }
    }

    private static func storeMemory(key: String, entry: Entry) {
        lock.lock()
        defer { lock.unlock() }
        if memory[key] == nil { memoryOrder.append(key) }
        memory[key] = entry
        while memoryOrder.count > memoryLimit {
            memory.removeValue(forKey: memoryOrder.removeFirst())
        }
    }

    private static var directory: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory,
                                              in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return caches.appendingPathComponent("DetailInfoCache",
                                             isDirectory: true)
    }

    private static func fileURL(key: String) -> URL {
        directory.appendingPathComponent(key + ".json")
    }

    private static func pruneDisk() {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey])
        else { return }
        let dated = items.map { url in
            (url, (try? url.resourceValues(
                forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? .distantPast)
        }.sorted { $0.1 < $1.1 }
        let excess = dated.count - diskLimit
        guard excess > 0 else { return }
        for (url, _) in dated.prefix(excess) {
            try? fm.removeItem(at: url)
        }
    }
}
