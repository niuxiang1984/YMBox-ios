import Foundation

/// 视频详情模型 - 对应 Android 版 VodInfo.java
struct VodInfo: Codable, Identifiable {
    /// 视频唯一 ID。
    var id: String
    /// 标题。
    var name: String = ""
    /// 英文名/别名（vod_en）：TMDB 匹配第二候选名。
    var en: String = ""
    /// 海报地址。
    var pic: String = ""
    /// 备注（更新状态等）。
    var note: String = ""
    /// 年份。
    var year: String = ""
    /// 地区。
    var area: String = ""
    /// 类型名。
    var typeName: String = ""
    /// 导演。
    var director: String = ""
    /// 演员。
    var actor: String = ""
    /// 简介。
    var des: String = ""
    /// 来源站点 key。
    var sourceKey: String = ""
    
    /// 播放来源（线路）列表
    var playFlags: [String] = []
    /// key: flag名称, value: 剧集列表
    var playUrlMap: [String: [Episode]] = [:]
    
    /// 当前选中线路。
    var playFlag: String = ""
    /// 当前播放剧集索引。
    var playIndex: Int = 0
    
    /// 单集信息
    struct Episode: Codable, Identifiable, Hashable {
        var id: String { name }
        /// 集标题。
        let name: String
        /// 集播放地址。
        let url: String
        
        init(name: String, url: String) {
            self.name = name
            self.url = url
        }
    }
    
    /// 从 Movie.Video 和详情数据构建
    static func from(video: Movie.Video, playFrom: String, playUrl: String) -> VodInfo {
        var info = VodInfo(id: video.id)
        info.name = video.name
        info.en = video.en
        info.pic = video.pic
        info.note = video.note
        info.year = video.year
        info.area = video.area
        info.typeName = video.type
        info.director = video.director
        info.actor = video.actor
        info.des = video.des.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        info.sourceKey = video.sourceKey
        
        // 解析播放列表：
        // playFrom 格式: "线路1$$$线路2$$$线路3"
        // playUrl  格式: "第1集$url1#第2集$url2$$$第1集$url3#第2集$url4"
        // 不过滤空段再 zip：空 flag 段过滤会让后续
        // 线路与 urls 错位串线。逐段对齐。
        let flags = playFrom.components(separatedBy: "$$$")
        let urls = playUrl.components(separatedBy: "$$$")
        var parsedRoutes: [(flag: String, episodes: [Episode], directScore: Int)] = []
        // 搜索聚合站 detail 形态不齐：vod_play_from
        // 为空只回 vod_play_url、或 flag 段为空而 url
        // 段有集。旧版空 flag 整段跳过，playFlags 空
        // 详情显示无内容。url 段有集就合成线路名保留，
        // 不因 flag 缺失丢整条资源。
        for i in urls.indices {
            let rawFlag = i < flags.count ? flags[i] : ""
            let trimmedFlag = rawFlag.trimmingCharacters(
                in: .whitespacesAndNewlines)
            let flag = trimmedFlag.isEmpty
                ? (urls.count > 1 ? "线路\(i + 1)" : "播放")
                : trimmedFlag
            do {
                let episodes = urls[i].components(separatedBy: "#")
                    .enumerated().compactMap { index, item -> Episode? in
                    let trimmed = item.trimmingCharacters(
                        in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { return nil }
                    guard let separator = trimmed.firstIndex(of: "$") else {
                        // 无 $ 分隔的裸地址段（聚合站直接
                        // 回分享链接）：URL 形态才收，集名
                        // 合成；纯文本段不是地址丢弃。
                        guard trimmed.contains("://") else { return nil }
                        return Episode(name: "第\(index + 1)集", url: trimmed)
                    }
                    let name = String(trimmed[..<separator]).trimmingCharacters(in: .whitespacesAndNewlines)
                    let url = String(trimmed[trimmed.index(after: separator)...])
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !url.isEmpty else { return nil }
                    return Episode(
                        name: name.isEmpty ? "第\(index + 1)集" : name,
                        url: url)
                }
                parsedRoutes.append((
                    flag: flag,
                    episodes: episodes,
                    directScore: directPlaybackScore(flag: flag, episodes: episodes)
                ))
            }
        }

        // 多线路完整保留（2026-12-23 真机：咕噜秒播
        // 云初令 ReelFlow 显示咕噜4K/旋风VIP/蚂蚁资源/
        // 爱奇艺等多线，我们只剩直连线）：旧版只要有
        // 直连线就隐藏其余线，详情/选集 chips 无线可切，
        // 失败自动换线也用不到被藏的线。现全部保留
        // 原序显示可切换；默认选中仍优先直连分最高线
        // （share 页线不作默认），自动换线环绕试全线。
        // 同名 flag 无法在 map/chips 区分，保留集数
        // 多的一份防覆盖丢集。
        var seenFlags: Set<String> = []
        for route in parsedRoutes where !route.episodes.isEmpty {
            if seenFlags.contains(route.flag) {
                if route.episodes.count
                    > (info.playUrlMap[route.flag]?.count ?? 0) {
                    info.playUrlMap[route.flag] = route.episodes
                }
                continue
            }
            seenFlags.insert(route.flag)
            info.playFlags.append(route.flag)
            info.playUrlMap[route.flag] = route.episodes
        }
        let bestDirect = parsedRoutes
            .filter { $0.directScore > 0 && !$0.episodes.isEmpty }
            .max { $0.directScore < $1.directScore }
        info.playFlag = bestDirect?.flag
            ?? info.playFlags.first ?? ""

        return info
    }

    /// vod_play_from/vod_play_url 全形态提取：字符串
    /// 原样，数组按 $$$ 拼段（部分聚合蜘蛛回数组），
    /// 数字转字符串，其余空。旧版只认 String，数组
    /// 形态整表丢弃、详情无内容。
    static func playField(_ value: Any?) -> String {
        switch value {
        case let text as String:
            return text
        case let array as [Any]:
            return array.map { playField($0) }
                .filter { !$0.isEmpty }
                .joined(separator: "$$$")
        case let number as NSNumber:
            return number.stringValue
        default:
            return ""
        }
    }

    /// detail 字典里按候选键取 play 字段（聚合站
    /// 偶用 vod_play_urls/play_url 等变体键）。
    static func playField(in dict: [String: Any], keys: [String]) -> String {
        for key in keys {
            let value = playField(dict[key])
            if !value.isEmpty { return value }
        }
        return ""
    }

    private static func directPlaybackScore(flag: String, episodes: [Episode]) -> Int {
        let normalizedFlag = flag.lowercased()
        var score = 0
        if normalizedFlag.contains("m3u8") { score += 100 }
        if normalizedFlag.contains("mp4") { score += 90 }
        if normalizedFlag.contains("直连") || normalizedFlag.contains("direct") { score += 80 }

        let directExtensions = ["m3u8", "mp4", "m4v", "mov", "mkv", "flv", "mpd"]
        for episode in episodes.prefix(5) {
            guard let components = URLComponents(string: episode.url),
                  let scheme = components.scheme?.lowercased(),
                  scheme == "http" || scheme == "https" else { continue }
            let pathExtension = (components.path as NSString).pathExtension.lowercased()
            if directExtensions.contains(pathExtension) { score += 20 }
        }
        return score
    }
    
    /// 自动换线试线顺序：当前线之后环绕到线首，
    /// 已试线跳过。默认线常为直连线（不在首位），
    /// 只试其后会漏掉前面的多条线路。
    static func autoSwitchOrder(
        flags: [String], current: String, tried: Set<String>
    ) -> [String] {
        guard let position = flags.firstIndex(of: current) else {
            return flags.filter { !tried.contains($0) }
        }
        let rotated = Array(flags[(position + 1)...])
            + Array(flags[...position])
        return rotated.filter {
            $0 != current && !tried.contains($0)
        }
    }

    /// 当前线路下的剧集。
    var currentEpisodes: [Episode] {
        playUrlMap[playFlag] ?? []
    }
    
    /// 当前线路 + 当前索引对应的剧集对象。
    var currentEpisode: Episode? {
        let eps = currentEpisodes
        guard playIndex >= 0, playIndex < eps.count else { return nil }
        return eps[playIndex]
    }
}
