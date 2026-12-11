import Foundation
import SwiftUI

/// 追剧条目：以「站源 key + 影片标识」为唯一键，与收藏/历史的业务键口径一致。
struct FollowItem: Codable, Identifiable, Hashable {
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

    var id: String { "\(sourceKey.utf8.count):\(sourceKey)\(vodId)" }

    /// 检查到的最新备注与上次确认备注不一致时标记有更新。
    var hasUpdate: Bool {
        !latestNote.isEmpty && latestNote != lastCheckedNote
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

    private static let storageKey = "ym_follow_items_v1"
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        load()
    }

    // MARK: - 查询

    func isFollowing(vodId: String, sourceKey: String) -> Bool {
        items.contains { $0.vodId == vodId && $0.sourceKey == sourceKey }
    }

    func isFollowing(_ video: Movie.Video) -> Bool {
        isFollowing(vodId: video.id, sourceKey: video.sourceKey)
    }

    // MARK: - 增删

    /// 加入追剧；已存在时只刷新片名/海报，不重置备注基线与加入时间。
    func add(vodId: String, sourceKey: String, name: String, pic: String, note: String = "") {
        if let index = items.firstIndex(where: { $0.vodId == vodId && $0.sourceKey == sourceKey }) {
            items[index].name = name
            if !pic.isEmpty { items[index].pic = pic }
        } else {
            items.insert(
                FollowItem(vodId: vodId, sourceKey: sourceKey, name: name, pic: pic,
                           latestNote: note, lastCheckedNote: note, addedAt: Date(), lastCheckedAt: nil),
                at: 0
            )
        }
        save()
    }

    func add(_ video: Movie.Video) {
        add(vodId: video.id, sourceKey: video.sourceKey, name: video.name, pic: video.pic, note: video.note)
    }

    func remove(id: String) {
        items.removeAll { $0.id == id }
        save()
    }

    func remove(vodId: String, sourceKey: String) {
        items.removeAll { $0.vodId == vodId && $0.sourceKey == sourceKey }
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
