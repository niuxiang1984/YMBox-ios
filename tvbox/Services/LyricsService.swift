import CryptoKit
import Foundation

// MARK: - 音频模式歌词（移植 YMBox 安卓 player/lyrics 七源套件）
//
// 七源：网易云 / QQ音乐 / 酷狗 / 酷我 / 咪咕 / LRCLIB / AMLL TTML。
// 接口口径以安卓源码为准（搜索参数、响应字段、歌词获取方式）。
// 逐字格式未移植：网易 yrc、QQ qrc、酷狗 krc、酷我 lrcx、咪咕 mrc
// 均走各源的行级 LRC 通道（网易 lrc / QQ 旧版接口 / 酷狗 fmt=lrc /
// 酷我 openapi lrclist / 咪咕 lrcUrl），TTML 取行级时间；不假装逐字。

struct LyricLineItem: Identifiable, Equatable, Codable, Sendable {
    var time: Double
    var text: String
    var id: String { "\(time)-\(text)" }
}

struct LyricCandidate: Identifiable, Equatable, Sendable {
    let id = UUID()
    var source: String
    var trackName: String
    var artistName: String
    var score: Int
    var lines: [LyricLineItem]
}

enum LyricsService {
    /// 歌词记忆：手动选择与高分自动匹配同片同集下次直接用
    /// （持久化歌词行），不再七源重搜（用户 2026-12-17：
    /// 已匹配好播放一会又重新匹配还卡一下——自动匹配此前
    /// 不落盘、也不进内存缓存，音频页一重建或片名/集名
    /// 口径一变就全量重搜）。
    private static let choiceKey = "audio_lyric_choice_v1"

    private struct StoredChoice: Codable {
        var source: String
        var trackName: String
        var artistName: String
        var lines: [LyricLineItem]
        /// 落盘时间（旧存档无此字段，淘汰时最先走）。
        var savedAt: Date? = nil
    }

    /// 缓存键：片名/集名归一化（剥画质标签、标点空格，
    /// 同画面适配口径），详情迟到/缓存刷新换名口径不
    /// 触发重匹配。
    static func cacheKey(title: String, episode: String) -> String {
        "\(TmdbService.normalize(title))|\(TmdbService.normalize(episode))"
    }

    /// 旧存档键（原始片名|集名）的归一化形态，迁移命中用。
    private static func normalizedLegacyKey(_ key: String) -> String {
        guard let split = key.lastIndex(of: "|") else {
            return TmdbService.normalize(key)
        }
        return cacheKey(title: String(key[..<split]),
                        episode: String(key[key.index(after: split)...]))
    }

    // 记忆表整表只解码一次并内存持有（同 TMDB 落盘缓存
    // 口径）：旧版每次查/写都整表重复解码，条目多了在
    // 主线程就是一卡。读写都在 autoMatchLock 内。
    private nonisolated(unsafe) static var storedChoicesCache: [String: StoredChoice]?

    private static func storedChoices() -> [String: StoredChoice] {
        autoMatchLock.lock()
        defer { autoMatchLock.unlock() }
        if let storedChoicesCache { return storedChoicesCache }
        let dict: [String: StoredChoice]
        if let data = UserDefaults.standard.data(forKey: choiceKey),
           let decoded = try? JSONDecoder().decode(
            [String: StoredChoice].self, from: data) {
            dict = decoded
        } else {
            dict = [:]
        }
        storedChoicesCache = dict
        return dict
    }

    static func rememberedChoice(title: String, episode: String) -> LyricCandidate? {
        let dict = storedChoices()
        let key = cacheKey(title: title, episode: episode)
        let stored = dict[key]
            ?? dict.first { normalizedLegacyKey($0.key) == key }?.value
        guard let stored, !stored.lines.isEmpty else { return nil }
        return LyricCandidate(source: stored.source, trackName: stored.trackName,
                              artistName: stored.artistName, score: Int.max,
                              lines: stored.lines)
    }

    /// 落盘串行队列：整表编码不压主线程（匹配命中那一下
    /// 不卡），会话缓存同步先行、重建立即命中。
    private static let persistQueue = DispatchQueue(
        label: "lyrics.remember.persist")

    static func remember(_ candidate: LyricCandidate, title: String, episode: String) {
        storeAutoMatch(candidate, title: title, episode: episode)
        persistQueue.async {
            var dict = storedChoices()
            let key = cacheKey(title: title, episode: episode)
            // 同歌旧口径键清掉，只留归一化键。
            dict = dict.filter { normalizedLegacyKey($0.key) != key }
            dict[key] = StoredChoice(
                source: candidate.source, trackName: candidate.trackName,
                artistName: candidate.artistName, lines: candidate.lines,
                savedAt: Date())
            if dict.count > 300 {
                let sorted = dict.sorted {
                    ($0.value.savedAt ?? .distantPast)
                        < ($1.value.savedAt ?? .distantPast)
                }
                for stale in sorted.prefix(dict.count - 300) {
                    dict[stale.key] = nil
                }
            }
            if let data = try? JSONEncoder().encode(dict) {
                UserDefaults.standard.set(data, forKey: choiceKey)
            }
            autoMatchLock.lock()
            storedChoicesCache = dict
            autoMatchLock.unlock()
        }
    }

    /// 等待落盘队列清空（测试用；生产路径不调用）。
    static func flushRememberWrites() {
        persistQueue.sync {}
    }

    // MARK: 自动匹配会话缓存
    //
    // 音频页重建（重解析/换线重建播放器子树、进出音频模式、
    // 切歌再切回）时直接命中，不再七源重搜与播放抢带宽。
    // 命中结果整个会话有效；未找到只记 10 分钟，防网络
    // 抽风一次就整会话无歌词（手动搜索不受影响）。

    private struct AutoMatchEntry {
        var candidate: LyricCandidate?
        var at: Date
    }

    private static let autoMatchLock = NSLock()
    // 全部读写都在 autoMatchLock 内，故 nonisolated(unsafe)。
    private nonisolated(unsafe) static var autoMatchCache: [String: AutoMatchEntry] = [:]

    enum AutoMatchLookup {
        case miss
        /// 命中：candidate 为 nil 表示此前搜过且未找到。
        case hit(LyricCandidate?)
    }

    static func cachedAutoMatch(title: String, episode: String) -> AutoMatchLookup {
        let key = cacheKey(title: title, episode: episode)
        autoMatchLock.lock()
        defer { autoMatchLock.unlock() }
        guard let entry = autoMatchCache[key] else { return .miss }
        if entry.candidate == nil,
           Date().timeIntervalSince(entry.at) > 600 {
            autoMatchCache[key] = nil
            return .miss
        }
        return .hit(entry.candidate)
    }

    static func storeAutoMatch(_ candidate: LyricCandidate?,
                               title: String, episode: String) {
        let key = cacheKey(title: title, episode: episode)
        autoMatchLock.lock()
        defer { autoMatchLock.unlock() }
        autoMatchCache[key] = AutoMatchEntry(candidate: candidate, at: Date())
        if autoMatchCache.count > 200 {
            let sorted = autoMatchCache.sorted { $0.value.at < $1.value.at }
            for stale in sorted.prefix(autoMatchCache.count - 200) {
                autoMatchCache[stale.key] = nil
            }
        }
    }

    static func clearAutoMatchCache() {
        autoMatchLock.lock()
        defer { autoMatchLock.unlock() }
        autoMatchCache = [:]
        storedChoicesCache = nil
    }

    /// 搜索关键词：集名像歌名时优先集名，否则片名；「第X集」类
    /// 通用集名不作关键词（搜不到歌），只用片名。
    static func keywords(title: String, episode: String) -> [String] {
        var result: [String] = []
        let ep = episode.trimmingCharacters(in: .whitespacesAndNewlines)
        let ti = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !ep.isEmpty, !isGenericEpisodeName(ep) { result.append(ep) }
        if !ti.isEmpty, !result.contains(ti) { result.append(ti) }
        if result.count == 2 {
            result.append("\(ti) \(ep)")
        }
        return result
    }

    static func isGenericEpisodeName(_ name: String) -> Bool {
        let pattern = #"^(第\s*[0-9一二三四五六七八九十百]+\s*[集话期回]|EP?\s*\d+|更新至.*|全\d+集.*)$"#
        return name.range(of: pattern, options: .regularExpression) != nil
    }

    /// 七源并行搜索，先到先显：每源完成即回调当前候选（按分降序），
    /// 全部完成回调 complete=true。回调返回 true 表示已采用
    /// 高分结果，立即取消其余在途源——旧版采用后仍等七源
    /// 全部跑完（每源两轮关键词搜索+两份歌词拉取），与播放/
    /// 预缓存抢带宽与 CPU，播一会卡一下即此。取消时静默结束。
    static func search(title: String, episode: String, duration: Double,
                       onUpdate: @escaping @MainActor ([LyricCandidate], Bool) -> Bool) async {
        let keywords = keywords(title: title, episode: episode)
        guard !keywords.isEmpty else {
            _ = await onUpdate([], true)
            return
        }
        let wantedTitle = keywords[0]
        let wantedArtist = keywords.count > 1 ? title : ""
        var collected: [LyricCandidate] = []
        var stoppedEarly = false
        await withTaskGroup(of: [LyricCandidate].self) { group in
            let sources: [@Sendable () async -> [LyricCandidate]] = [
                { await netease(keywords: keywords, wanted: wantedTitle, artist: wantedArtist, duration: duration) },
                { await qqMusic(keywords: keywords, wanted: wantedTitle, artist: wantedArtist, duration: duration) },
                { await kugou(keywords: keywords, wanted: wantedTitle, artist: wantedArtist, duration: duration) },
                { await kuwo(keywords: keywords, wanted: wantedTitle, artist: wantedArtist, duration: duration) },
                { await migu(keywords: keywords, wanted: wantedTitle, artist: wantedArtist, duration: duration) },
                { await lrcLib(keywords: keywords, wanted: wantedTitle, artist: wantedArtist, duration: duration) },
                { await ttml(keywords: keywords, wanted: wantedTitle, artist: wantedArtist, duration: duration) }
            ]
            for source in sources {
                group.addTask { await source() }
            }
            for await batch in group {
                if Task.isCancelled { return }
                if stoppedEarly { continue }
                collected.append(contentsOf: batch)
                let sorted = collected.sorted { $0.score > $1.score }
                if await onUpdate(sorted, false) {
                    stoppedEarly = true
                    group.cancelAll()
                }
            }
        }
        if !Task.isCancelled, !stoppedEarly {
            _ = await onUpdate(collected.sorted { $0.score > $1.score }, true)
        }
    }

    // MARK: 打分（对齐安卓 LyricsMatcher 口径的简化版）

    static func normalize(_ text: String) -> String {
        text.lowercased()
            .folding(options: [.widthInsensitive], locale: Locale(identifier: "zh_CN"))
            .filter { $0.isLetter || $0.isNumber }
    }

    static func score(wanted: String, artist: String, duration: Double,
                      trackName: String, artistName: String, trackDuration: Double) -> Int {
        let a = normalize(wanted)
        let b = normalize(trackName)
        var value = 0
        if !a.isEmpty, a == b {
            value += 100
        } else if !a.isEmpty, !b.isEmpty, a.contains(b) || b.contains(a) {
            value += 70
        } else if !a.isEmpty, !b.isEmpty {
            // 字符集重叠率兜底，避免完全无关的结果混进来。
            let setA = Set(a), setB = Set(b)
            let overlap = Double(setA.intersection(setB).count) / Double(max(setA.count, 1))
            value += Int(overlap * 40)
        }
        let wantedArtist = normalize(artist)
        let actualArtist = normalize(artistName)
        if !wantedArtist.isEmpty, !actualArtist.isEmpty,
           wantedArtist.contains(actualArtist) || actualArtist.contains(wantedArtist) {
            value += 30
        }
        if duration > 0, trackDuration > 0 {
            let diff = abs(duration - trackDuration)
            if diff <= 2 { value += 20 }
            else if diff <= 5 { value += 10 }
            else if diff > 20 { value -= 20 }
        }
        return value
    }

    // MARK: HTTP / JSON 工具

    private static let userAgent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15"

    private static func get(_ urlString: String, referer: String? = nil,
                            headers: [String: String] = [:]) async -> Data? {
        guard let url = URL(string: urlString) else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 12)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        if let referer {
            request.setValue(referer, forHTTPHeaderField: "Referer")
        }
        for (field, value) in headers {
            request.setValue(value, forHTTPHeaderField: field)
        }
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? false
        else { return nil }
        return data
    }

    private static func getJSON(_ urlString: String, referer: String? = nil,
                                headers: [String: String] = [:]) async -> [String: Any]? {
        guard let data = await get(urlString, referer: referer, headers: headers)
        else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func getText(_ urlString: String, referer: String? = nil) async -> String? {
        guard let data = await get(urlString, referer: referer) else { return nil }
        // 部分源（咪咕等）歌词为 GB18030 编码，UTF-8 失败时兜底。
        return String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .init(rawValue:
                CFStringConvertEncodingToNSStringEncoding(0x0632)))
    }

    private static func queryURL(_ base: String, _ items: [(String, String)]) -> String {
        var components = URLComponents(string: base)
        components?.queryItems = items.map { URLQueryItem(name: $0.0, value: $0.1) }
        return components?.url?.absoluteString ?? base
    }

    private static func string(_ dict: [String: Any], _ keys: String...) -> String {
        for key in keys {
            if let value = dict[key] as? String, !value.isEmpty { return value }
            if let value = dict[key] as? NSNumber { return value.stringValue }
        }
        return ""
    }

    private static func artists(_ value: Any?) -> String {
        guard let array = value as? [[String: Any]] else { return "" }
        return array.compactMap { item -> String? in
            let name = string(item, "name", "singerName")
            return name.isEmpty ? nil : name
        }.joined(separator: " / ")
    }

    // MARK: LRC / TTML 解析

    static func parseLRC(_ text: String) -> [LyricLineItem] {
        var offset = 0.0
        var lines: [LyricLineItem] = []
        let tagPattern = #"\[(\d+):(\d+(?:[.:]\d+)?)\]"#
        guard let regex = try? NSRegularExpression(pattern: tagPattern) else { return [] }
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[offset:") {
                let value = line.dropFirst(8).prefix { $0 != "]" }
                offset = (Double(value) ?? 0) / 1000
                continue
            }
            let nsLine = line as NSString
            let matches = regex.matches(in: line, range: NSRange(location: 0, length: nsLine.length))
            guard !matches.isEmpty else { continue }
            let content = regex.stringByReplacingMatches(
                in: line, range: NSRange(location: 0, length: nsLine.length), withTemplate: "")
                .trimmingCharacters(in: .whitespaces)
            guard !content.isEmpty else { continue }
            for match in matches {
                let minutes = Double(nsLine.substring(with: match.range(at: 1))) ?? 0
                let seconds = Double(nsLine.substring(with: match.range(at: 2))
                    .replacingOccurrences(of: ":", with: ".")) ?? 0
                lines.append(LyricLineItem(time: max(minutes * 60 + seconds + offset, 0),
                                           text: content))
            }
        }
        return lines.sorted { $0.time < $1.time }
    }

    static func parseTTML(_ text: String) -> [LyricLineItem] {
        guard let regex = try? NSRegularExpression(
            pattern: #"<p[^>]*\bbegin="([^"]+)"[^>]*>(.*?)</p>"#,
            options: [.dotMatchesLineSeparators]) else { return [] }
        let nsText = text as NSString
        var lines: [LyricLineItem] = []
        for match in regex.matches(in: text, range: NSRange(location: 0, length: nsText.length)) {
            let begin = nsText.substring(with: match.range(at: 1))
            var content = nsText.substring(with: match.range(at: 2))
            content = content.replacingOccurrences(
                of: #"<[^>]+>"#, with: "", options: .regularExpression)
            content = decodeEntities(content).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !content.isEmpty, let time = parseTTMLTime(begin) else { continue }
            lines.append(LyricLineItem(time: time, text: content))
        }
        return lines.sorted { $0.time < $1.time }
    }

    private static func parseTTMLTime(_ value: String) -> Double? {
        let parts = value.split(separator: ":").map(String.init)
        if parts.count == 3 {
            return (Double(parts[0]) ?? 0) * 3600 + (Double(parts[1]) ?? 0) * 60
                + (Double(parts[2]) ?? 0)
        }
        if parts.count == 2 {
            return (Double(parts[0]) ?? 0) * 60 + (Double(parts[1]) ?? 0)
        }
        return Double(value.replacingOccurrences(of: "s", with: ""))
    }

    static func decodeEntities(_ text: String) -> String {
        var result = text
        let map = ["&amp;": "&", "&lt;": "<", "&gt;": ">", "&quot;": "\"",
                   "&#39;": "'", "&apos;": "'", "&nbsp;": " "]
        for (entity, value) in map {
            result = result.replacingOccurrences(of: entity, with: value)
        }
        return result
    }

    // MARK: 网易云

    private static func netease(keywords: [String], wanted: String, artist: String,
                                duration: Double) async -> [LyricCandidate] {
        var entries: [(id: Int64, name: String, artist: String, duration: Double)] = []
        var seen = Set<Int64>()
        for keyword in keywords.prefix(2) {
            let url = queryURL("https://music.163.com/api/cloudsearch/pc", [
                ("s", keyword), ("type", "1"), ("limit", "8"),
                ("offset", "0"), ("total", "true")
            ])
            guard let object = await getJSON(url, referer: "https://music.163.com/"),
                  let result = object["result"] as? [String: Any],
                  let songs = result["songs"] as? [[String: Any]] else { continue }
            for item in songs {
                let id = (item["id"] as? NSNumber)?.int64Value ?? 0
                let name = string(item, "name")
                guard id > 0, !name.isEmpty, seen.insert(id).inserted else { continue }
                let trackArtist = artists(item["ar"] ?? item["artists"])
                let dt = (item["dt"] as? NSNumber)?.doubleValue
                    ?? (item["duration"] as? NSNumber)?.doubleValue ?? 0
                entries.append((id, name, trackArtist, dt > 1000 ? dt / 1000 : dt))
            }
        }
        return await candidates(source: "网易云", entries: entries, wanted: wanted,
                                artist: artist, duration: duration) { entry in
            let url = queryURL("https://music.163.com/api/song/lyric", [
                ("id", String(entry.id)), ("lv", "1"), ("kv", "1"), ("tv", "-1")
            ])
            guard let object = await getJSON(url, referer: "https://music.163.com/"),
                  let lrc = object["lrc"] as? [String: Any],
                  let lyric = lrc["lyric"] as? String else { return [] }
            return parseLRC(lyric)
        }
    }

    // MARK: QQ音乐（旧版搜索 + 旧版歌词接口，行级 LRC）

    private static func qqMusic(keywords: [String], wanted: String, artist: String,
                                duration: Double) async -> [LyricCandidate] {
        var entries: [(mid: String, name: String, artist: String, duration: Double)] = []
        var seen = Set<String>()
        for keyword in keywords.prefix(2) {
            let url = queryURL("https://c.y.qq.com/soso/fcgi-bin/client_search_cp", [
                ("format", "json"), ("inCharset", "utf8"), ("outCharset", "utf-8"),
                ("notice", "0"), ("platform", "yqq"), ("needNewCode", "0"),
                ("w", keyword), ("p", "1"), ("n", "8"), ("cr", "1")
            ])
            guard let object = await getJSON(url, referer: "https://y.qq.com/"),
                  let data = object["data"] as? [String: Any],
                  let song = data["song"] as? [String: Any],
                  let list = song["list"] as? [[String: Any]] else { continue }
            for item in list {
                let mid = string(item, "songmid", "mid")
                let name = string(item, "songname", "name", "title")
                guard !mid.isEmpty, !name.isEmpty, seen.insert(mid).inserted else { continue }
                entries.append((mid, name, artists(item["singer"]),
                                (item["interval"] as? NSNumber)?.doubleValue ?? 0))
            }
        }
        return await candidates(source: "QQ音乐", entries: entries, wanted: wanted,
                                artist: artist, duration: duration) { entry in
            let url = queryURL("https://c.y.qq.com/lyric/fcgi-bin/fcg_query_lyric_new.fcg", [
                ("format", "json"), ("inCharset", "utf8"), ("outCharset", "utf-8"),
                ("notice", "0"), ("platform", "yqq"), ("needNewCode", "0"),
                ("nobase64", "1"), ("songmid", entry.mid), ("songtype", "0"),
                ("loginUin", "0"), ("hostUin", "0"), ("g_tk", "5381")
            ])
            guard let object = await getJSON(url, referer: "https://y.qq.com/portal/player.html"),
                  let lyric = object["lyric"] as? String else { return [] }
            return parseLRC(decodeEntities(lyric))
        }
    }

    // MARK: 酷狗（搜索→歌词候选→fmt=lrc 下载，base64）

    private static func kugou(keywords: [String], wanted: String, artist: String,
                              duration: Double) async -> [LyricCandidate] {
        var entries: [(hash: String, name: String, artist: String, duration: Double)] = []
        var seen = Set<String>()
        for keyword in keywords.prefix(2) {
            let url = queryURL("http://mobilecdn.kugou.com/api/v3/search/song", [
                ("format", "json"), ("keyword", keyword), ("page", "1"),
                ("pagesize", "8"), ("api_ver", "1"), ("area_code", "1"),
                ("correct", "1"), ("plat", "2"), ("tag", "1"), ("sver", "5"),
                ("showtype", "10"), ("version", "8990")
            ])
            guard let object = await getJSON(url, referer: "https://www.kugou.com/"),
                  let data = object["data"] as? [String: Any],
                  let info = data["info"] as? [[String: Any]] else { continue }
            for item in info {
                let hash = string(item, "hash")
                let name = string(item, "songname_original", "songname")
                guard !hash.isEmpty, !name.isEmpty, seen.insert(hash).inserted else { continue }
                entries.append((hash, name, string(item, "singername"),
                                (item["duration"] as? NSNumber)?.doubleValue ?? 0))
            }
        }
        return await candidates(source: "酷狗", entries: entries, wanted: wanted,
                                artist: artist, duration: duration) { entry in
            let searchURL = queryURL("http://lyrics.kugou.com/search", [
                ("ver", "1"), ("man", "yes"), ("client", "pc"),
                ("keyword", entry.artist.isEmpty ? entry.name : "\(entry.artist) - \(entry.name)"),
                ("duration", String(Int(entry.duration * 1000))), ("hash", entry.hash)
            ])
            guard let object = await getJSON(searchURL),
                  let list = object["candidates"] as? [[String: Any]],
                  let first = list.first else { return [] }
            let id = string(first, "download_id", "id")
            let accessKey = string(first, "accesskey")
            guard !id.isEmpty, !accessKey.isEmpty else { return [] }
            let downloadURL = queryURL("http://lyrics.kugou.com/download", [
                ("ver", "1"), ("client", "pc"), ("id", id),
                ("accesskey", accessKey), ("fmt", "lrc"), ("charset", "utf8")
            ])
            guard let download = await getJSON(downloadURL),
                  let content = download["content"] as? String,
                  let data = Data(base64Encoded: content),
                  let text = String(data: data, encoding: .utf8) else { return [] }
            return parseLRC(text.replacingOccurrences(of: "\u{FEFF}", with: ""))
        }
    }

    // MARK: 酷我（搜索→openapi lrclist）

    private static func kuwo(keywords: [String], wanted: String, artist: String,
                             duration: Double) async -> [LyricCandidate] {
        var entries: [(id: String, name: String, artist: String, duration: Double)] = []
        var seen = Set<String>()
        for keyword in keywords.prefix(2) {
            let url = queryURL("https://search.kuwo.cn/r.s", [
                ("all", keyword), ("ft", "music"), ("newsearch", "1"),
                ("itemset", "web_2013"), ("client", "kt"), ("pn", "0"),
                ("rn", "8"), ("rformat", "json"), ("encoding", "utf8")
            ])
            guard let object = await getJSON(url, referer: "https://www.kuwo.cn/"),
                  let list = object["abslist"] as? [[String: Any]] else { continue }
            for item in list {
                var id = string(item, "DC_TARGETID", "MUSICRID", "MP3RID")
                if let index = id.lastIndex(of: "_") {
                    id = String(id[id.index(after: index)...])
                }
                let name = string(item, "SONGNAME", "NAME")
                guard !id.isEmpty, !name.isEmpty, seen.insert(id).inserted else { continue }
                entries.append((id, name, string(item, "ARTIST", "AARTIST"),
                                Double(string(item, "DURATION")) ?? 0))
            }
        }
        return await candidates(source: "酷我", entries: entries, wanted: wanted,
                                artist: artist, duration: duration) { entry in
            let url = queryURL("https://www.kuwo.cn/openapi/v1/www/lyric/getlyric", [
                ("musicId", entry.id), ("httpsStatus", "1"),
                ("reqId", UUID().uuidString)
            ])
            guard let object = await getJSON(url, referer: "https://www.kuwo.cn/"),
                  let data = object["data"] as? [String: Any],
                  let list = data["lrclist"] as? [[String: Any]] else { return [] }
            return list.compactMap { item -> LyricLineItem? in
                let text = string(item, "lineLyric")
                guard !text.isEmpty,
                      let time = Double(string(item, "time")) else { return nil }
                return LyricLineItem(time: time, text: text)
            }.sorted { $0.time < $1.time }
        }
    }

    // MARK: 咪咕（搜索→lrcUrl 行级 LRC；mrc 逐字未移植）

    private static func migu(keywords: [String], wanted: String, artist: String,
                             duration: Double) async -> [LyricCandidate] {
        struct Entry {
            var id: String
            var copyrightId: String
            var name: String
            var artist: String
            var duration: Double
            var lrcUrl: String
        }
        var entries: [Entry] = []
        var seen = Set<String>()
        for keyword in keywords.prefix(2) {
            let url = queryURL("https://jadeite.migu.cn/music_search/v3/search/searchAll", [
                ("isCorrect", "0"), ("isCopyright", "1"),
                ("searchSwitch", #"{"song":1,"album":0,"singer":0,"tagSong":1,"mvSong":0,"bestShow":1,"songlist":0,"lyricSong":0}"#),
                ("pageSize", "8"), ("text", keyword), ("pageNo", "1"),
                ("sort", "0"), ("sid", "USS")
            ])
            // 咪咕搜索需签名头（照安卓 MiguClient：md5(关键词+盐+
            // deviceId+时间戳)），无签名返回空。
            let deviceId = ObfuscatedString.decode([5, 11, 13, 125, 15, 120, 123, 11, 112, 7, 7, 2, 1, 0, 119, 119, 20, 29, 25, 106, 109, 28, 18, 31, 18, 96, 101, 31, 23, 101, 16, 19], key: 0x3C)
            let timestamp = String(Int64(Date().timeIntervalSince1970 * 1000))
            let signSource = keyword
                + ObfuscatedString.decode([71, 19, 23, 17, 66, 70, 22, 66, 74, 65, 24, 31, 27, 69, 70, 31, 82, 84, 82, 90, 1, 86, 6, 81, 81, 9, 10, 88, 85, 15, 88, 93], key: 0x71)
                + ObfuscatedString.decode([93, 92, 71, 87, 80, 19, 70, 18, 26, 28, 26, 23, 31, 17, 26, 74, 5, 81, 85, 84, 7, 5, 2, 11, 89, 13, 8, 12, 11, 15, 88, 2, 60, 102, 96, 99, 53, 49], key: 0x24)
                + deviceId + timestamp
            let sign = Insecure.MD5.hash(data: Data(signSource.utf8))
                .map { String(format: "%02x", $0) }.joined()
            guard let object = await getJSON(
                    url, referer: "https://app.c.nf.migu.cn/",
                    headers: [
                        "User-Agent": "Mozilla/5.0 (Linux; U; Android 11.0.0; zh-cn; MI 11 Build/OPR1.170623.032) AppleWebKit/534.30 (KHTML, like Gecko) Version/4.0 Mobile Safari/534.30",
                        "uiVersion": "A_music_3.6.1",
                        "deviceId": deviceId,
                        "timestamp": timestamp,
                        "sign": sign,
                        "channel": "0146921",
                    ]),
                  string(object, "code") == "000000",
                  let data = object["songResultData"] as? [String: Any],
                  let list = data["resultList"] as? [Any] else { continue }
            func collect(_ value: Any) {
                if let array = value as? [Any] {
                    array.forEach(collect)
                    return
                }
                guard let item = value as? [String: Any] else { return }
                let id = string(item, "songId")
                let name = string(item, "name", "songName")
                guard !id.isEmpty, !name.isEmpty, seen.insert(id).inserted else { return }
                let rawDuration = item["duration"]
                let durationValue = (rawDuration as? NSNumber)?.doubleValue
                    ?? Double(string(item, "duration")) ?? 0
                entries.append(Entry(
                    id: id, copyrightId: string(item, "copyrightId"), name: name,
                    artist: artists(item["singerList"]),
                    duration: durationValue > 1000 ? durationValue / 1000 : durationValue,
                    lrcUrl: string(item, "lrcUrl", "lyricUrl")))
            }
            list.forEach(collect)
        }
        return await candidates(source: "咪咕", entries: entries, wanted: wanted,
                                artist: artist, duration: duration,
                                name: { $0.name }, artistName: { $0.artist },
                                trackDuration: { $0.duration }) { entry in
            var lrcUrl = entry.lrcUrl
            if lrcUrl.isEmpty, !entry.copyrightId.isEmpty {
                let url = queryURL(
                    "https://app.c.nf.migu.cn/MIGUM3.0/v1.0/content/resourceinfo.do",
                    [("copyrightId", entry.copyrightId), ("resourceType", "2")])
                if let object = await getJSON(url, referer: "https://app.c.nf.migu.cn/"),
                   let resource = object["resource"] as? [[String: Any]],
                   let first = resource.first {
                    lrcUrl = string(first, "lrcUrl", "lyricUrl")
                }
            }
            guard !lrcUrl.isEmpty,
                  let text = await getText(lrcUrl, referer: "https://app.c.nf.migu.cn/")
            else { return [] }
            return parseLRC(text)
        }
    }

    // MARK: LRCLIB

    private static func lrcLib(keywords: [String], wanted: String, artist: String,
                               duration: Double) async -> [LyricCandidate] {
        var entries: [(name: String, artist: String, duration: Double, synced: String)] = []
        var seen = Set<String>()
        for keyword in keywords.prefix(2) {
            let url = queryURL("https://lrclib.net/api/search", [("q", keyword)])
            guard let data = await get(url),
                  let list = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]]
            else { continue }
            for item in list {
                let name = string(item, "trackName")
                let synced = string(item, "syncedLyrics")
                let key = "\(name)|\(string(item, "artistName"))"
                guard !name.isEmpty, !synced.isEmpty, seen.insert(key).inserted else { continue }
                entries.append((name, string(item, "artistName"),
                                (item["duration"] as? NSNumber)?.doubleValue ?? 0, synced))
            }
        }
        return await candidates(source: "LRCLIB", entries: entries, wanted: wanted,
                                artist: artist, duration: duration) { entry in
            parseLRC(entry.synced)
        }
    }

    // MARK: AMLL TTML（网易搜索取 id→TTML 镜像，行级时间）

    private static func ttml(keywords: [String], wanted: String, artist: String,
                             duration: Double) async -> [LyricCandidate] {
        var entries: [(id: Int64, name: String, artist: String, duration: Double)] = []
        var seen = Set<Int64>()
        for keyword in keywords.prefix(1) {
            let url = queryURL("https://music.163.com/api/search/get/web", [
                ("s", keyword), ("type", "1"), ("limit", "8"), ("offset", "0")
            ])
            guard let object = await getJSON(url, referer: "https://music.163.com/"),
                  let result = object["result"] as? [String: Any],
                  let songs = result["songs"] as? [[String: Any]] else { continue }
            for item in songs {
                let id = (item["id"] as? NSNumber)?.int64Value ?? 0
                let name = string(item, "name")
                guard id > 0, !name.isEmpty, seen.insert(id).inserted else { continue }
                let dt = (item["duration"] as? NSNumber)?.doubleValue ?? 0
                entries.append((id, name, artists(item["artists"]),
                                dt > 1000 ? dt / 1000 : dt))
            }
        }
        let mirrors = [
            "https://amlldb.bikonoo.com/ncm-lyrics/%lld.ttml",
            "https://amll-ttml-db.stevexmh.net/ncm/%lld",
            "https://amll.mirror.dimeta.top/api/db/ncm-lyrics/%lld.ttml",
            "https://cdn.jsdmirror.cn/gh/Steve-xmh/amll-ttml-db@main/ncm-lyrics/%lld.ttml"
        ]
        return await candidates(source: "AMLL TTML", entries: entries, wanted: wanted,
                                artist: artist, duration: duration) { entry in
            for mirror in mirrors {
                let url = String(format: mirror, entry.id)
                if let text = await getText(url), text.contains("<tt") {
                    let lines = parseTTML(text)
                    if !lines.isEmpty { return lines }
                }
            }
            return []
        }
    }

    // MARK: 候选组装（打分排序，取前两名拉歌词）

    private static func candidates<Entry>(
        source: String, entries: [Entry], wanted: String, artist: String,
        duration: Double,
        name: (Entry) -> String = { entry in
            // 元组条目走 Mirror 取 name 字段，结构体条目传显式闭包。
            Mirror(reflecting: entry).children.first { $0.label == "name" }?.value as? String ?? ""
        },
        artistName: (Entry) -> String = { entry in
            Mirror(reflecting: entry).children.first { $0.label == "artist" }?.value as? String ?? ""
        },
        trackDuration: (Entry) -> Double = { entry in
            Mirror(reflecting: entry).children.first { $0.label == "duration" }?.value as? Double ?? 0
        },
        fetch: @escaping (Entry) async -> [LyricLineItem]
    ) async -> [LyricCandidate] {
        let scored = entries.map { entry in
            (entry: entry, score: score(wanted: wanted, artist: artist, duration: duration,
                                        trackName: name(entry), artistName: artistName(entry),
                                        trackDuration: trackDuration(entry)))
        }.sorted { $0.score > $1.score }
        var result: [LyricCandidate] = []
        for item in scored.prefix(2) where item.score >= 40 {
            let lines = await fetch(item.entry)
            guard !lines.isEmpty else { continue }
            result.append(LyricCandidate(
                source: source, trackName: name(item.entry),
                artistName: artistName(item.entry), score: item.score, lines: lines))
        }
        return result
    }
}
