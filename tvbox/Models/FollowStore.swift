import Foundation
import SwiftUI

/// TMDB 单集排期（对齐 Android WatchCalendar.schedule）。
struct FollowScheduleEpisode: Codable, Hashable {
    var date: String
    var season: Int
    var episode: Int
}

/// 某一天的播出聚合：from...to 集，through 为累计集数。
struct FollowCalendarDay: Hashable {
    var date: String
    var season: Int
    var from: Int
    var to: Int
    var through: Int
}

/// 追剧条目：以「接口 + 站源 key + 影片标识」为唯一键，
/// 与收藏/历史的业务键口径一致（接口隔离）。
struct FollowItem: Codable, Identifiable, Hashable {
    /// 所属接口隔离标识；旧存档无此字段，迁移时归当前接口。
    var configId: String? = nil
    /// 影片标识（站源内唯一）。
    var vodId: String
    /// 站源 key。
    var sourceKey: String
    /// 片名。
    var name: String
    /// 海报地址。
    var pic: String
    /// 最新集备注（最近一次检查确认的 vod_remarks，如「更新至第20集」）。
    var latestNote: String
    /// 上次查看/确认时的备注；与 latestNote 不同即视为有更新。
    var lastCheckedNote: String
    /// 加入追剧时间。
    var addedAt: Date
    /// 最近一次更新检查时间，未检查过为 nil。
    var lastCheckedAt: Date?
    // 追剧日历增项（旧存档无此字段，全部可选解码）。
    var year: String?
    var tmdbId: Int?
    var schedule: [FollowScheduleEpisode]?
    var watchedSeason: Int?
    var watchedEpisode: Int?
    var syncedAt: Date?

    var id: String {
        "\(configId ?? "")|\(sourceKey.utf8.count):\(sourceKey)\(vodId)"
    }

    /// 检查到的最新备注与上次确认备注不一致时标记有更新。
    var hasUpdate: Bool {
        !latestNote.isEmpty && latestNote != lastCheckedNote
    }

    /// 按日期+季聚合排期（Android CalendarSchedule.days 同口径）。
    var calendarDays: [FollowCalendarDay] {
        let parsed = (schedule ?? []).filter { $0.date.count >= 10 && $0.episode > 0 }
        var through = 0
        return Dictionary(grouping: parsed, by: { "\($0.date)|\($0.season)" })
            .values
            .sorted { ($0.first?.date ?? "", $0.first?.season ?? 0) < ($1.first?.date ?? "", $1.first?.season ?? 0) }
            .map { group in
                through += group.count
                let numbers = group.map(\.episode)
                return FollowCalendarDay(date: group.first?.date ?? "", season: group.first?.season ?? 0,
                                         from: numbers.min() ?? 0, to: numbers.max() ?? 0, through: through)
            }
    }

    var totalEpisodes: Int { max(schedule?.count ?? 0, calendarDays.last?.through ?? 0) }

    func isWatched(_ day: FollowCalendarDay) -> Bool {
        let season = watchedSeason ?? 0
        let episode = watchedEpisode ?? 0
        guard season > 0, episode > 0 else { return false }
        if season != day.season { return season > day.season }
        return episode >= day.to
    }

    /// 已看到指针换算进度（Android CalendarSchedule.percent 同口径）。
    var watchedProgress: Double {
        let total = totalEpisodes
        guard total > 0 else { return 0 }
        let season = watchedSeason ?? 0
        let episode = watchedEpisode ?? 0
        var done = 0
        for day in calendarDays {
            let size = max(day.to - day.from + 1, 1)
            if day.season < season { done += size }
            else if day.season == season {
                done += min(max(episode - day.from + 1, 0), size)
            }
        }
        return min(max(Double(done) / Double(total), 0), 1)
    }

    /// 详情页入参。
    var video: Movie.Video {
        Movie.Video(id: vodId, name: name, pic: pic, note: latestNote, sourceKey: sourceKey)
    }
}

/// 追剧存储：UserDefaults JSON 持久化，增删查与更新备注维护。
/// 与 Android 追剧日历的区别：iOS 版不依赖 TMDB 排期，只跟踪站源备注变化。
@MainActor
final class FollowStore: ObservableObject {
    static let shared = FollowStore()

    @Published private(set) var items: [FollowItem] = []
    /// 自动同步收藏到追剧日历（Android 管理追剧开关，默认关）。
    @Published var autoSyncFavorites: Bool {
        didSet { defaults.set(autoSyncFavorites, forKey: Self.autoSyncKey) }
    }

    private static let storageKey = "ym_follow_items_v1"
    private static let autoSyncKey = "ym_follow_auto_sync_favorites"
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.autoSyncFavorites = defaults.bool(forKey: Self.autoSyncKey)
        load()
    }

    // MARK: - 接口隔离

    /// 当前接口的追剧条目（换接口互不可见，切回恢复）。
    var currentItems: [FollowItem] {
        let configId = ApiConfig.shared.currentConfigId
        return items.filter { ($0.configId ?? "") == configId }
    }

    /// 旧全局追剧（无 configId）归当前接口一次性认领；
    /// 当前接口为空时跳过，等接口加载后再调。
    func migrateLegacyToCurrentConfig() {
        let configId = ApiConfig.shared.currentConfigId
        guard !configId.isEmpty,
              configId == ApiConfig.shared.committedConfigId,
              items.contains(where: { ($0.configId ?? "").isEmpty })
        else { return }
        var seen: Set<String> = []
        var migrated: [FollowItem] = []
        for var item in items {
            if (item.configId ?? "").isEmpty { item.configId = configId }
            if seen.insert(item.id).inserted { migrated.append(item) }
        }
        items = migrated
        save()
    }

    // MARK: - 查询

    func isFollowing(vodId: String, sourceKey: String) -> Bool {
        migrateLegacyToCurrentConfig()
        let configId = ApiConfig.shared.currentConfigId
        return items.contains {
            ($0.configId ?? "") == configId
                && $0.vodId == vodId && $0.sourceKey == sourceKey
        }
    }

    func isFollowing(_ video: Movie.Video) -> Bool {
        isFollowing(vodId: video.id, sourceKey: video.sourceKey)
    }

    // MARK: - 增删

    /// 加入追剧；已存在时只刷新片名/海报，不重置备注基线与加入时间。
    func add(vodId: String, sourceKey: String, name: String, pic: String, note: String = "", year: String = "") {
        migrateLegacyToCurrentConfig()
        let configId = ApiConfig.shared.currentConfigId
        if let index = items.firstIndex(where: {
            ($0.configId ?? "") == configId
                && $0.vodId == vodId && $0.sourceKey == sourceKey
        }) {
            items[index].name = name
            if !pic.isEmpty { items[index].pic = pic }
            if !year.isEmpty { items[index].year = year }
        } else {
            items.insert(
                FollowItem(configId: configId, vodId: vodId, sourceKey: sourceKey, name: name, pic: pic,
                           latestNote: note, lastCheckedNote: note, addedAt: Date(), lastCheckedAt: nil,
                           year: year.isEmpty ? nil : year),
                at: 0
            )
        }
        save()
    }

    func add(_ video: Movie.Video) {
        add(vodId: video.id, sourceKey: video.sourceKey, name: video.name, pic: video.pic,
            note: video.note, year: video.year)
    }

    /// 已看到指针（0/0 清除观看记录，Android setWatched 同口径）。
    func setWatched(id: String, season: Int, episode: Int) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].watchedSeason = max(season, 0)
        items[index].watchedEpisode = season <= 0 ? 0 : max(episode, 0)
        save()
    }

    /// 写入 TMDB 排期同步结果；空排期保留旧排期，只更新同步时间。
    func applySchedule(id: String, tmdbId: Int, schedule: [FollowScheduleEpisode]) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        if tmdbId > 0 { items[index].tmdbId = tmdbId }
        if !schedule.isEmpty { items[index].schedule = schedule }
        items[index].syncedAt = Date()
        save()
    }

    func remove(id: String) {
        items.removeAll { $0.id == id }
        save()
    }

    func remove(vodId: String, sourceKey: String) {
        migrateLegacyToCurrentConfig()
        let configId = ApiConfig.shared.currentConfigId
        items.removeAll {
            ($0.configId ?? "") == configId
                && $0.vodId == vodId && $0.sourceKey == sourceKey
        }
        save()
    }

    /// 标记已看：把确认基线推进到最新备注，清除「有更新」。
    func markSeen(id: String) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].lastCheckedNote = items[index].latestNote
        save()
    }

    // MARK: - 更新检查结果

    /// 写入一次检查结果：更新最新备注（变化即产生「有更新」），失败由调用方静默跳过。
    func applyCheck(id: String, newNote: String, newPic: String = "") {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        let trimmed = newNote.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            items[index].latestNote = trimmed
        }
        if !newPic.isEmpty {
            items[index].pic = newPic
        }
        items[index].lastCheckedAt = Date()
        save()
    }

    // MARK: - 持久化

    private func load() {
        guard let data = defaults.data(forKey: Self.storageKey) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        items = (try? decoder.decode([FollowItem].self, from: data)) ?? []
    }

    private func save() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(items) {
            defaults.set(data, forKey: Self.storageKey)
        }
    }
}
