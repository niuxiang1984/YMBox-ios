import Foundation

/// 电影/视频数据模型 - 对应 Android 版 Movie.java
struct Movie: Codable {
    /// 列表数据主体。
    var videoList: [Video] = []
    /// 总页数。
    var pagecount: Int = 0
    /// 当前页码。
    var page: Int = 0
    /// 总条数。
    var total: Int = 0
    /// 每页条数。
    var limit: Int = 0
    
    /// 单个视频条目
    struct Video: Codable, Identifiable, Hashable {
        /// 视频唯一 ID（接口可能返回 Int 或 String，见自定义解码）。
        var id: String
        /// 片名。
        var name: String = ""
        /// 英文名/别名（vod_en）：TMDB 匹配第二候选名
        /// （对齐 Android video.en 作 altName），缺失为空。
        var en: String = ""
        /// 海报地址。
        var pic: String = ""
        /// 备注（如“更新至第20集”）。
        var note: String = ""
        /// 年份。
        var year: String = ""
        /// 地区。
        var area: String = ""
        /// 类型/分类名。
        var type: String = ""
        /// 导演。
        var director: String = ""
        /// 演员。
        var actor: String = ""
        /// 简介。
        var des: String = ""
        /// 来源站点 key，用于跨源隔离收藏与历史。
        var sourceKey: String = ""
        /// 分类 ID。
        var tid: String = ""
        /// 最后更新时间。
        var last: String = ""
        /// 播放来源信息（部分接口会复用该字段）。
        var dt: String = ""
        /// vod_tag 原值。盘搜等搜索聚合站回 "folder"
        /// 表示目录项：点击应以 type_id 走 category
        /// 下一层，detail 只回无集占位（2026-12-24
        /// 本地包实证 group-category）。
        var tag: String = ""

        /// 目录项下一层 category 的 tid：优先 type_id，
        /// 部分接口（9280 盘搜/全盘）只把分组 JSON 放
        /// vod_id、不填 type_id，旧版 isFolder 要求 tid
        /// 非空被挡，仍直达 detail 回无集占位
        /// （2026-12-24 真机 aa95115 仍不显示）。
        var folderTid: String { tid.isEmpty ? id : tid }

        var isFolder: Bool {
            let normalized = tag.trimmingCharacters(
                in: .whitespacesAndNewlines).lowercased()
            if normalized == "folder" { return !folderTid.isEmpty }
            // 无 vod_tag 兜底：vod_id/type_id 是分组 JSON
            // （mode 含 group-category）且类型名为目录。
            let payload = folderTid
            return payload.contains("group-category")
                || (type.contains("目录") && payload.hasPrefix("{"))
        }
        
        init(id: String = UUID().uuidString, name: String = "", pic: String = "",
             note: String = "", sourceKey: String = "") {
            self.id = id
            self.name = name
            self.pic = pic
            self.note = note
            self.sourceKey = sourceKey
        }
        
        enum CodingKeys: String, CodingKey {
            case id = "vod_id"
            case name = "vod_name"
            case en = "vod_en"
            case pic = "vod_pic"
            case note = "vod_remarks"
            case year = "vod_year"
            case area = "vod_area"
            case type = "type_name"
            case director = "vod_director"
            case actor = "vod_actor"
            case des = "vod_content"
            case tid = "type_id"
            case last = "vod_time"
            case dt = "vod_play_from"
            case tag = "vod_tag"
            case sourceKey
        }
        
        /// 自定义解码以兼容多源字段类型差异（如 `vod_id` / `type_id` 可能是 Int 或 String）。
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            // vod_id 全形态：盘搜/TG搜等搜索聚合站的
            // vod_id 常是编码了分享链接/提取码的对象或
            // 数组（JS 蜘蛛直接回对象，其它壳 JSON 化后
            // 原样喂 detail）。旧版只认 String/Int，其余
            // 落随机 UUID，搜索能显示、点进 detail 拿
            // UUID 去解必然回空（无内容）。对象/数组
            // JSON 化保真传递，detail 侧蜘蛛自行解析。
            if let intId = try? container.decode(Int.self, forKey: .id) {
                self.id = String(intId)
            } else if let stringId = try? container.decode(String.self, forKey: .id),
                      !stringId.isEmpty {
                self.id = stringId
            } else {
                self.id = (try? container.decode(AnyCodableValue.self, forKey: .id))?
                    .stringValue ?? UUID().uuidString
            }
            self.name = (try? container.decode(String.self, forKey: .name)) ?? ""
            self.en = (try? container.decode(String.self, forKey: .en)) ?? ""
            self.pic = (try? container.decode(String.self, forKey: .pic)) ?? ""
            self.note = (try? container.decode(String.self, forKey: .note)) ?? ""
            self.year = (try? container.decode(String.self, forKey: .year))
                ?? (try? container.decode(Int.self, forKey: .year)).map(String.init) ?? ""
            self.area = (try? container.decode(String.self, forKey: .area)) ?? ""
            self.type = (try? container.decode(String.self, forKey: .type)).flatMap(Self.nonblankType)
                ?? Self.decodeFallbackType(from: decoder)
                ?? ""
            self.director = (try? container.decode(String.self, forKey: .director)) ?? ""
            self.actor = (try? container.decode(String.self, forKey: .actor)) ?? ""
            self.des = (try? container.decode(String.self, forKey: .des)) ?? ""
            self.tid = {
                if let intTid = try? container.decode(Int.self, forKey: .tid) {
                    return String(intTid)
                }
                return (try? container.decode(String.self, forKey: .tid)) ?? ""
            }()
            self.last = (try? container.decode(String.self, forKey: .last)) ?? ""
            self.dt = (try? container.decode(String.self, forKey: .dt)) ?? ""
            self.tag = (try? container.decode(String.self, forKey: .tag)) ?? ""
            self.sourceKey = (try? container.decode(String.self, forKey: .sourceKey)) ?? ""
        }

        /// 部分源用 `vod_class`（如「动作,喜剧」）承载类型，而不填 `type_name`。
        /// 单独用兜底 key 解码，避免污染 CodingKeys 影响合成的 encode。
        private enum FallbackKeys: String, CodingKey {
            case vodClass = "vod_class"
            case vodTag = "vod_tag"
        }

        private static func decodeFallbackType(from decoder: Decoder) -> String? {
            guard let fallback = try? decoder.container(keyedBy: FallbackKeys.self) else { return nil }
            if let value = (try? fallback.decode(String.self, forKey: .vodClass)).flatMap(nonblankType) {
                return value
            }
            return (try? fallback.decode(String.self, forKey: .vodTag)).flatMap(nonblankType)
        }

        private static func nonblankType(_ value: String) -> String? {
            value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : value
        }
    }
}
