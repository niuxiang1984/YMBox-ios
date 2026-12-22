import Foundation
import SwiftData

/// SwiftData 持久化模型 - 对应 Android 版 Room 数据库

/// 收藏/历史的业务唯一键（接口 + source + vodId）。
/// 接口隔离（用户 2026-12-22 拍板每个接口单独）：configId
/// 为规范化接口地址哈希，换接口历史/收藏互不可见、进度不串。
private func makeVodBusinessKey(
    configId: String, vodId: String, sourceKey: String
) -> String {
    let normalizedVodId = vodId.trimmingCharacters(in: .whitespacesAndNewlines)
    let normalizedSourceKey = sourceKey.trimmingCharacters(in: .whitespacesAndNewlines)
    return "\(configId)::\(normalizedSourceKey)::\(normalizedVodId)"
}

/// 单部剧的续播状态
struct VodPlaybackState: Codable {
    /// 当前播放线路标识。
    var flag: String
    /// 剧集索引。
    var episodeIndex: Int
    /// 播放进度（秒）。
    var progressSeconds: Double
    /// 剧集总时长（秒），播放器回报后写入；旧记录无此字段，详情页
    /// 「继续播放」填充百分比取不到时只变文案不填充。
    var durationSeconds: Double? = nil
    /// 解析集号（S01E01→1）：列表顺序可乱序（28,29,30,1,2…），
    /// 首页继续观看显示集号用它，不用 episodeIndex 序号；
    /// 旧记录无此字段，显示时从 playNote 集名再解析。
    var episodeNumber: Int? = nil
    /// 解析季号（S01E01→1），继续观看剧照对齐用。
    var seasonNumber: Int? = nil
    /// 资源集名原文，集号解析的兜底来源。
    var episodeName: String? = nil
}

/// 视频收藏
@Model
final class VodCollect {
    /// 业务唯一键（configId + sourceKey + vodId）。
    var bizKey: String = ""
    /// 所属接口隔离标识；旧全局记录为空，迁移时归当前接口。
    var configId: String = ""
    /// 视频 ID（与 sourceKey 组成唯一语义键）。
    var vodId: String = ""
    /// 片名。
    var vodName: String = ""
    /// 海报地址。
    var vodPic: String = ""
    /// 来源站点 key。
    var sourceKey: String = ""
    /// 最近更新时间（收藏创建/刷新时间）。
    var updateTime: Date = Date()
    
    init(vodId: String, vodName: String, vodPic: String, sourceKey: String,
         configId: String = "") {
        self.configId = configId
        self.bizKey = makeVodBusinessKey(
            configId: configId, vodId: vodId, sourceKey: sourceKey)
        self.vodId = vodId
        self.vodName = vodName
        self.vodPic = vodPic
        self.sourceKey = sourceKey
        self.updateTime = Date()
    }
}

/// 播放历史记录
@Model
final class VodRecord {
    /// 业务唯一键（configId + sourceKey + vodId）。
    var bizKey: String = ""
    /// 所属接口隔离标识；旧全局记录为空，迁移时归当前接口。
    var configId: String = ""
    /// 视频 ID。
    var vodId: String = ""
    /// 片名。
    var vodName: String = ""
    /// 海报地址。
    var vodPic: String = ""
    /// 来源站点 key。
    var sourceKey: String = ""
    /// 播放标记，如“第5集 03:45”。
    var playNote: String = ""
    /// 续播状态 JSON（`VodPlaybackState` 编码结果）。
    var dataJson: String = ""
    /// 最近播放时间。
    var updateTime: Date = Date()
    
    init(vodId: String, vodName: String, vodPic: String, sourceKey: String,
         playNote: String = "", configId: String = "") {
        self.configId = configId
        self.bizKey = makeVodBusinessKey(
            configId: configId, vodId: vodId, sourceKey: sourceKey)
        self.vodId = vodId
        self.vodName = vodName
        self.vodPic = vodPic
        self.sourceKey = sourceKey
        self.playNote = playNote
        self.updateTime = Date()
    }
}

/// 通用缓存
@Model
final class CacheItem {
    /// 唯一缓存键。
    @Attribute(.unique) var key: String = ""
    /// 缓存值（字符串形式）。
    var value: String = ""
    /// 更新时间。
    var updateTime: Date = Date()
    
    init(key: String, value: String) {
        self.key = key
        self.value = value
        self.updateTime = Date()
    }
}

/// 缓存管理器
actor CacheStore {
    static let shared = CacheStore()
    
    private init() {}

    /// 当前接口隔离标识（写入/查询/裁剪/清空统一口径）。
    @MainActor
    private var currentConfigId: String {
        ApiConfig.shared.currentConfigId
    }

    /// 旧全局记录（configId 为空）归当前接口：历史+收藏
    /// 一次性认领，认领后换接口互不可见。同键冲突保留
    /// 最新一条，其余删除。当前接口为空时不认领（等接口
    /// 加载后再调），避免把旧记录认领到空接口。
    @MainActor
    func migrateLegacyToCurrentConfig(context: ModelContext) {
        let configId = currentConfigId
        guard !configId.isEmpty,
              configId == ApiConfig.shared.committedConfigId
        else { return }
        do {
            var changed = false
            let records = try context.fetch(FetchDescriptor<VodRecord>(
                predicate: #Predicate { $0.configId == "" }))
            var seenRecords: Set<String> = []
            for record in records.sorted(by: { $0.updateTime > $1.updateTime }) {
                let key = makeVodBusinessKey(
                    configId: configId, vodId: record.vodId,
                    sourceKey: record.sourceKey)
                if seenRecords.contains(key) {
                    context.delete(record)
                } else {
                    seenRecords.insert(key)
                    record.configId = configId
                    record.bizKey = key
                }
                changed = true
            }
            let collects = try context.fetch(FetchDescriptor<VodCollect>(
                predicate: #Predicate { $0.configId == "" }))
            var seenCollects: Set<String> = []
            for collect in collects.sorted(by: { $0.updateTime > $1.updateTime }) {
                let key = makeVodBusinessKey(
                    configId: configId, vodId: collect.vodId,
                    sourceKey: collect.sourceKey)
                if seenCollects.contains(key) {
                    context.delete(collect)
                } else {
                    seenCollects.insert(key)
                    collect.configId = configId
                    collect.bizKey = key
                }
                changed = true
            }
            if changed { try context.save() }
        } catch {
            print("旧历史/收藏接口迁移失败: \(error)")
        }
    }

    @MainActor
    func addCollect(_ video: Movie.Video, context: ModelContext) {
        let vodId = video.id
        let sourceKey = video.sourceKey
        let configId = currentConfigId
        let bizKey = makeVodBusinessKey(
            configId: configId, vodId: vodId, sourceKey: sourceKey)

        do {
            let matched = try fetchCollects(vodId: vodId, sourceKey: sourceKey, context: context)
            if let first = matched.first {
                first.configId = configId
                first.bizKey = bizKey
                first.vodName = video.name
                first.vodPic = video.pic
                first.updateTime = Date()
                for duplicate in matched.dropFirst() {
                    context.delete(duplicate)
                }
            } else {
                let collect = VodCollect(
                    vodId: vodId,
                    vodName: video.name,
                    vodPic: video.pic,
                    sourceKey: sourceKey,
                    configId: configId
                )
                context.insert(collect)
            }
            try context.save()
        } catch {
            print("写入收藏失败: \(error)")
        }
    }
    
    @MainActor
    func removeCollect(vodId: String, sourceKey: String, context: ModelContext) {
        do {
            let items = try fetchCollects(vodId: vodId, sourceKey: sourceKey, context: context)
            guard !items.isEmpty else { return }
            for item in items {
                context.delete(item)
            }
            try context.save()
        } catch {
            print("删除收藏失败: \(error)")
        }
    }
    
    @MainActor
    func isCollected(vodId: String, sourceKey: String, context: ModelContext) -> Bool {
        let configId = currentConfigId
        let bizKey = makeVodBusinessKey(
            configId: configId, vodId: vodId, sourceKey: sourceKey)
        let predicate = #Predicate<VodCollect> { item in
            item.bizKey == bizKey
                || (item.configId == "" && item.vodId == vodId
                    && item.sourceKey == sourceKey)
        }
        let descriptor = FetchDescriptor<VodCollect>(predicate: predicate)
        
        do {
            let count = try context.fetchCount(descriptor)
            return count > 0
        } catch {
            print("查询收藏状态失败: \(error)")
            return false
        }
    }
    
    @MainActor
    func addRecord(
        _ video: Movie.Video,
        playNote: String,
        playbackState: VodPlaybackState? = nil,
        context: ModelContext
    ) {
        let vodId = video.id
        let sourceKey = video.sourceKey
        let encodedState = Self.encodePlaybackState(playbackState)
        let configId = currentConfigId
        let bizKey = makeVodBusinessKey(
            configId: configId, vodId: vodId, sourceKey: sourceKey)
        
        do {
            let matched = try fetchRecords(vodId: vodId, sourceKey: sourceKey, context: context)
            
            // 更新或插入
            if let record = matched.first {
                record.configId = configId
                record.bizKey = bizKey
                record.playNote = playNote
                if let encodedState {
                    record.dataJson = encodedState
                }
                record.updateTime = Date()
                for duplicate in matched.dropFirst() {
                    context.delete(duplicate)
                }
            } else {
                let record = VodRecord(
                    vodId: vodId,
                    vodName: video.name,
                    vodPic: video.pic,
                    sourceKey: sourceKey,
                    playNote: playNote,
                    configId: configId
                )
                if let encodedState {
                    record.dataJson = encodedState
                }
                context.insert(record)
            }
            
            try context.save()
            // 历史记录上限（设置页主页，默认 30）：写入后按最近播放裁剪。
            trimHistory(limit: AppSettings.historyLimit, context: context)
        } catch {
            print("写入播放记录失败: \(error)")
        }
    }

    /// 按最近播放时间裁剪当前接口历史到上限（每接口独立
    /// 池，设置页改上限时也调用，立即生效）。
    @MainActor
    func trimHistory(limit: Int, context: ModelContext) {
        guard limit > 0 else { return }
        let configId = currentConfigId
        do {
            let descriptor = FetchDescriptor<VodRecord>(
                predicate: #Predicate { $0.configId == configId },
                sortBy: [SortDescriptor(\.updateTime, order: .reverse)]
            )
            let records = try context.fetch(descriptor)
            guard records.count > limit else { return }
            for record in records.dropFirst(limit) {
                context.delete(record)
            }
            try context.save()
        } catch {
            print("裁剪播放记录失败: \(error)")
        }
    }
    
    /// 读取续播状态（若无记录或 JSON 无法解码则返回 `nil`）。
    @MainActor
    func getPlaybackState(vodId: String, sourceKey: String, context: ModelContext) -> VodPlaybackState? {
        do {
            guard let record = try fetchRecords(vodId: vodId, sourceKey: sourceKey, context: context).first else {
                return nil
            }
            return Self.decodePlaybackState(record.dataJson)
        } catch {
            print("读取续播状态失败: \(error)")
            return nil
        }
    }
    
    @MainActor
    func clearHistory(context: ModelContext) {
        let configId = currentConfigId
        do {
            try context.delete(
                model: VodRecord.self,
                where: #Predicate { $0.configId == configId })
            try context.save()
        } catch {
            print("清空历史记录失败: \(error)")
        }
    }
    
    @MainActor
    private func fetchRecords(vodId: String, sourceKey: String, context: ModelContext) throws -> [VodRecord] {
        let configId = currentConfigId
        let bizKey = makeVodBusinessKey(
            configId: configId, vodId: vodId, sourceKey: sourceKey)
        let predicate = #Predicate<VodRecord> { item in
            item.bizKey == bizKey
                || (item.configId == "" && item.vodId == vodId
                    && item.sourceKey == sourceKey)
        }
        let descriptor = FetchDescriptor<VodRecord>(predicate: predicate)
        let records = try context.fetch(descriptor)

        // 旧全局记录命中即认领到当前接口（迁移兜底，
        // 与 migrateLegacyToCurrentConfig 同口径）。
        var needsSave = false
        for record in records where record.configId.isEmpty {
            record.configId = configId
            record.bizKey = bizKey
            needsSave = true
        }
        if needsSave {
            try context.save()
        }
        
        return records.sorted(by: { $0.updateTime > $1.updateTime })
    }
    
    @MainActor
    private func fetchCollects(vodId: String, sourceKey: String, context: ModelContext) throws -> [VodCollect] {
        let configId = currentConfigId
        let bizKey = makeVodBusinessKey(
            configId: configId, vodId: vodId, sourceKey: sourceKey)
        let predicate = #Predicate<VodCollect> { item in
            item.bizKey == bizKey
                || (item.configId == "" && item.vodId == vodId
                    && item.sourceKey == sourceKey)
        }
        let descriptor = FetchDescriptor<VodCollect>(predicate: predicate)
        let collects = try context.fetch(descriptor)

        // 旧全局收藏命中即认领到当前接口（迁移兜底）。
        var needsSave = false
        for collect in collects where collect.configId.isEmpty {
            collect.configId = configId
            collect.bizKey = bizKey
            needsSave = true
        }
        if needsSave {
            try context.save()
        }
        
        return collects.sorted(by: { $0.updateTime > $1.updateTime })
    }
    
    private nonisolated static func encodePlaybackState(_ state: VodPlaybackState?) -> String? {
        guard let state else { return nil }
        guard let data = try? JSONEncoder().encode(state) else { return nil }
        return String(data: data, encoding: .utf8)
    }
    
    /// 从 JSON 字符串反序列化续播状态。
    private nonisolated static func decodePlaybackState(_ json: String) -> VodPlaybackState? {
        guard let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(VodPlaybackState.self, from: data)
    }
}
