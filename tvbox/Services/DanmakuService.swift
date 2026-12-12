import Foundation

/// 一条弹幕（B 站 XML / dandanplay JSON 统一形态）。
struct DanmakuItem: Identifiable, Equatable {
    let id: Int
    /// 出现时间（秒）。
    let time: Double
    /// 1 滚动 / 4 底部 / 5 顶部（其余按滚动）。
    let mode: Int
    /// 颜色 RGB（0xRRGGBB），nil 为白色。
    let colorRGB: Int?
    let text: String
}

/// 在线弹幕搜索候选（对齐 Android DanmuSearchResult）。
struct DanmuSearchResult: Identifiable, Equatable {
    let name: String
    let url: String
    let isBuiltIn: Bool
    var id: String { url }
    var displayName: String { name.isEmpty ? url : name }
}

/// 弹幕加载状态（播放器空态文案据此如实显示）。
enum DanmakuLoadStatus: Equatable {
    case idle
    case loading
    case loaded(Int)
    case empty
    case failed

    /// 播放器状态文案（idle 不显示）。
    var text: String? {
        switch self {
        case .idle: return nil
        case .loading: return "弹幕加载中…"
        case .loaded(let count): return "弹幕已加载 \(count) 条"
        case .empty: return "暂无弹幕"
        case .failed: return "弹幕加载失败"
        }
    }
}

/// 弹幕服务：对齐 Android DanmakuApi 口径。
/// API 地址优先级：设置里手填 > 配置顶层 `danmaku` 字段 > 内置默认。
/// 地址形态：含 {name}/{episode} 占位或以 /danmaku 结尾走远程搜索
/// （返回弹幕文件 URL 再拉内容）；其余按 dandanplay 风格
/// /api/v2/search/episodes → /api/v2/comment/{id} 匹配集数拉弹幕。
@MainActor
final class DanmakuLoader: ObservableObject {
    @Published private(set) var items: [DanmakuItem] = []
    @Published private(set) var status: DanmakuLoadStatus = .idle

    private var task: Task<Void, Never>?
    private var loadedKey = ""
    /// 在线搜索手动选中的弹幕只作用当前集：同 key 的自动加载
    /// 不覆盖，切集（key 变）后恢复自动匹配（对齐 Android）。
    private var manualOverride = false

    /// 内置默认 API（与 Android BUILTIN_API 同址）。
    static let builtinAPI = "https://logvardanmu.konfan.cn/87654321"

    static func resolvedAPIURL() -> String {
        let custom = (UserDefaults.standard.string(forKey: HawkConfig.DANMAKU_API) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !custom.isEmpty { return custom }
        let config = ApiConfig.shared.danmakuApi
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !config.isEmpty { return config }
        return builtinAPI
    }

    /// 按片名/集名加载；同 key 重复调用不重拉，切集自动重拉。
    func load(title: String, episode: String, enabled: Bool) {
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard enabled, !name.isEmpty else {
            task?.cancel()
            items = []
            status = .idle
            loadedKey = ""
            manualOverride = false
            return
        }
        let api = Self.resolvedAPIURL()
        let key = "\(api)|\(name)|\(episode)"
        guard key != loadedKey else { return }
        loadedKey = key
        manualOverride = false
        task?.cancel()
        items = []
        status = .loading
        task = Task { [weak self] in
            let result = await DanmakuService.fetch(api: api, name: name, episode: episode)
            guard !Task.isCancelled, let self, self.loadedKey == key else { return }
            switch result {
            case .success(let loaded):
                self.items = loaded
                self.status = loaded.isEmpty ? .empty : .loaded(loaded.count)
            case .failure:
                self.items = []
                self.status = .failed
            }
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
    }

    /// 在线搜索选中候选后替换当前集弹幕（状态条数同步）。
    func applyManual(_ loaded: [DanmakuItem]) {
        task?.cancel()
        manualOverride = true
        items = loaded.sorted { $0.time < $1.time }
        status = loaded.isEmpty ? .empty : .loaded(loaded.count)
    }

    var isManualOverride: Bool { manualOverride }
}

enum DanmakuService {
    enum FetchError: Error { case badResponse }

    static func fetch(api: String, name: String, episode: String) async -> Result<[DanmakuItem], Error> {
        do {
            let items: [DanmakuItem]
            if api.contains("{name}") || api.contains("{episode}") || isSearchAPI(api) {
                items = try await fetchRemote(api: api, name: name, episode: episode)
            } else {
                items = try await fetchBuiltinStyle(api: api, name: name, episode: episode)
            }
            return .success(items.sorted { $0.time < $1.time })
        } catch is CancellationError {
            return .failure(CancellationError())
        } catch {
            return .failure(error)
        }
    }

    // MARK: 在线弹幕搜索（对齐 Android searchList/loadSearchResult）

    struct SearchFailure: Error {
        let message: String
    }

    /// 搜索候选列表：内置/dandanplay 形态走 search/episodes
    /// （只带片名，候选为各集 comment 地址）；远程形态请求同一
    /// 搜索接口后按 data/list/results/url 解析候选。
    static func searchList(name: String, episode: String) async throws -> [DanmuSearchResult] {
        let api = await MainActor.run { DanmakuLoader.resolvedAPIURL() }
        guard !api.isEmpty else {
            throw SearchFailure(message: "弹幕搜索接口为空")
        }
        do {
            if api.contains("{name}") || api.contains("{episode}") || isSearchAPI(api) {
                let body: String
                if api.contains("{name}") || api.contains("{episode}") {
                    let filled = api
                        .replacingOccurrences(of: "{name}", with: encode(name))
                        .replacingOccurrences(of: "{episode}", with: encode(episode))
                    body = try await requestText(urlString: filled)
                } else {
                    guard let url = URL(string: api) else { throw FetchError.badResponse }
                    var request = URLRequest(url: url, timeoutInterval: 20)
                    request.httpMethod = "POST"
                    request.setValue("application/x-www-form-urlencoded",
                                     forHTTPHeaderField: "Content-Type")
                    request.httpBody = "name=\(encode(name))&episode=\(encode(episode))"
                        .data(using: .utf8)
                    body = try await requestText(request: request)
                }
                return parseSearchList(body)
            }
            var base = api.trimmingCharacters(in: .whitespacesAndNewlines)
            while base.hasSuffix("/") { base.removeLast() }
            if base.hasSuffix("/87654321") { base = String(base.dropLast("/87654321".count)) }
            let body = try await requestText(
                urlString: "\(base)/api/v2/search/episodes?anime=\(encode(name))")
            return parseBuiltinSearchList(body, base: base)
        } catch let failure as SearchFailure {
            throw failure
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw SearchFailure(message: "弹幕搜索失败")
        }
    }

    /// 加载候选弹幕内容（内置 comment JSON / 远程 XML·JSON 统一解析）。
    static func loadSearchResult(_ result: DanmuSearchResult) async throws -> [DanmakuItem] {
        guard !result.url.isEmpty else {
            throw SearchFailure(message: "弹幕地址为空")
        }
        do {
            let body = try await requestText(urlString: result.url)
            var items = parse(body)
            if items.isEmpty, let fileURL = extractURL(from: body) {
                items = parse(try await requestText(urlString: fileURL))
            }
            guard !items.isEmpty else {
                throw SearchFailure(message: "未获取到弹幕内容")
            }
            return items.sorted { $0.time < $1.time }
        } catch let failure as SearchFailure {
            throw failure
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw SearchFailure(message: "弹幕搜索失败")
        }
    }

    private static func parseSearchList(_ body: String) -> [DanmuSearchResult] {
        let text = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) else { return [] }
        var results: [DanmuSearchResult] = []
        func append(_ rows: [[String: Any]]) {
            for row in rows {
                guard let url = stringValue(row, ["url"])?.trimmingCharacters(in: .whitespaces),
                      !url.isEmpty else { continue }
                let name = stringValue(row, ["name", "title", "episode", "vod_name"]) ?? ""
                results.append(DanmuSearchResult(name: name, url: url, isBuiltIn: false))
            }
        }
        if let rows = json as? [[String: Any]] {
            append(rows)
        } else if let dict = json as? [String: Any] {
            for key in ["data", "list", "results"] {
                if let rows = dict[key] as? [[String: Any]] {
                    append(rows)
                    return results
                }
            }
            if let url = stringValue(dict, ["url"])?.trimmingCharacters(in: .whitespaces),
               !url.isEmpty {
                results.append(DanmuSearchResult(
                    name: stringValue(dict, ["name", "title"]) ?? "",
                    url: url, isBuiltIn: false))
            }
        }
        return results
    }

    private static func parseBuiltinSearchList(_ body: String, base: String) -> [DanmuSearchResult] {
        guard let data = body.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [] }
        var results: [DanmuSearchResult] = []
        func appendEpisodes(_ dict: [String: Any], animeName: String) {
            for episode in (dict["episodes"] as? [[String: Any]]) ?? [] {
                guard let id = stringValue(episode, ["episodeId", "id"]), !id.isEmpty
                else { continue }
                let episodeName = stringValue(episode, ["episodeTitle", "title", "name"]) ?? ""
                var name = animeName.isEmpty ? episodeName : "\(animeName) \(episodeName)"
                if name.trimmingCharacters(in: .whitespaces).isEmpty { name = id }
                results.append(DanmuSearchResult(
                    name: name,
                    url: "\(base)/api/v2/comment/\(id)?format=json",
                    isBuiltIn: true))
            }
        }
        func appendAnime(_ dict: [String: Any]) {
            let animeName = stringValue(dict, ["animeTitle", "title", "name"]) ?? ""
            appendEpisodes(dict, animeName: animeName)
            if let bangumi = dict["bangumi"] as? [String: Any] {
                appendEpisodes(bangumi, animeName: animeName)
            }
        }
        appendEpisodes(json, animeName: "")
        if let bangumi = json["bangumi"] as? [String: Any] {
            appendEpisodes(bangumi,
                           animeName: stringValue(bangumi, ["animeTitle", "title", "name"]) ?? "")
        }
        for key in ["animes", "anime", "data"] {
            for anime in (json[key] as? [[String: Any]]) ?? [] {
                appendAnime(anime)
            }
        }
        return results
    }

    // MARK: 远程搜索形态

    private static func isSearchAPI(_ api: String) -> Bool {
        var url = api.trimmingCharacters(in: .whitespacesAndNewlines)
        while url.hasSuffix("/") { url.removeLast() }
        return url.hasSuffix("/danmaku")
    }

    private static func fetchRemote(api: String, name: String, episode: String) async throws -> [DanmakuItem] {
        let body: String
        if api.contains("{name}") || api.contains("{episode}") {
            let filled = api
                .replacingOccurrences(of: "{name}", with: encode(name))
                .replacingOccurrences(of: "{episode}", with: encode(episode))
            body = try await requestText(urlString: filled)
        } else {
            // 无占位的 /danmaku 搜索接口：POST 表单 name/episode（Android 口径）。
            guard let url = URL(string: api) else { throw FetchError.badResponse }
            var request = URLRequest(url: url, timeoutInterval: 20)
            request.httpMethod = "POST"
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            request.httpBody = "name=\(encode(name))&episode=\(encode(episode))".data(using: .utf8)
            body = try await requestText(request: request)
        }
        // 响应本身可能就是弹幕内容，也可能只是弹幕文件 URL。
        let direct = parse(body)
        if !direct.isEmpty { return direct }
        guard let fileURL = extractURL(from: body) else { return [] }
        let content = try await requestText(urlString: fileURL)
        return parse(content)
    }

    private static func extractURL(from body: String) -> String? {
        let text = body.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("http") { return text }
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) else { return nil }
        if let dict = json as? [String: Any],
           let url = (dict["url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !url.isEmpty {
            return url
        }
        if let array = json as? [[String: Any]] {
            for item in array {
                if let url = (item["url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !url.isEmpty {
                    return url
                }
            }
        }
        return nil
    }

    // MARK: dandanplay 风格（内置/配置同形态）

    private static func fetchBuiltinStyle(api: String, name: String, episode: String) async throws -> [DanmakuItem] {
        var base = api.trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasSuffix("/") { base.removeLast() }
        if base.hasSuffix("/87654321") { base = String(base.dropLast("/87654321".count)) }

        let number = extractNumber(episode)
        // 先带集数搜，匹配不到再不带集数搜，最后走 anime→bangumi。
        var queries: [String] = []
        if number > 0 {
            queries.append("\(base)/api/v2/search/episodes?anime=\(encode(name))&episode=\(number)")
        }
        queries.append("\(base)/api/v2/search/episodes?anime=\(encode(name))")
        for query in queries {
            if let body = try? await requestText(urlString: query),
               let match = matchEpisode(inSearchBody: body, episode: episode),
               let items = try? await loadComment(base: base, episodeID: match),
               !items.isEmpty {
                return items
            }
            try Task.checkCancellation()
        }
        // anime 搜索兜底。
        let animeBody = try await requestText(
            urlString: "\(base)/api/v2/search/anime?keyword=\(encode(name))")
        guard let animeID = firstAnimeID(in: animeBody) else { return [] }
        let bangumiBody = try await requestText(urlString: "\(base)/api/v2/bangumi/\(animeID)")
        guard let match = matchEpisode(inSearchBody: bangumiBody, episode: episode) else { return [] }
        return try await loadComment(base: base, episodeID: match)
    }

    private static func loadComment(base: String, episodeID: String) async throws -> [DanmakuItem] {
        let body = try await requestText(
            urlString: "\(base)/api/v2/comment/\(episodeID)?format=json")
        return parse(body)
    }

    /// 在 search/episodes 或 bangumi 响应里匹配目标集，返回 episodeId。
    private static func matchEpisode(inSearchBody body: String, episode: String) -> String? {
        guard let data = body.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        var episodeLists: [(episodes: [[String: Any]], isMovie: Bool)] = []
        func collect(_ dict: [String: Any]) {
            if let episodes = dict["episodes"] as? [[String: Any]], !episodes.isEmpty {
                let type = (dict["type"] as? String) ?? (dict["typeDescription"] as? String) ?? ""
                episodeLists.append((episodes, type == "电影"))
            }
        }
        collect(json)
        if let bangumi = json["bangumi"] as? [String: Any] { collect(bangumi) }
        for key in ["animes", "anime", "data"] {
            for anime in (json[key] as? [[String: Any]]) ?? [] {
                collect(anime)
                if let bangumi = anime["bangumi"] as? [String: Any] { collect(bangumi) }
            }
        }
        let target = extractNumber(episode)
        var firstID: String?
        var firstMovieID: String?
        for list in episodeLists {
            for item in list.episodes {
                guard let id = stringValue(item, ["episodeId", "id"]), !id.isEmpty else { continue }
                if firstID == nil { firstID = id }
                if list.isMovie, firstMovieID == nil { firstMovieID = id }
                let title = stringValue(item, ["episodeTitle", "title", "name"]) ?? ""
                let numberText = stringValue(item, ["episodeNumber", "number", "sort"]) ?? ""
                let number = Int(Double(numberText) ?? -1)
                if !episode.isEmpty, title.contains(episode) { return id }
                if target > 0, number == target { return id }
                if target > 0, extractNumber(title) == target { return id }
            }
        }
        if episode.isEmpty { return firstID }
        // 电影无集数概念：取首个电影集兜底（Android 同口径）。
        return firstMovieID
    }

    private static func firstAnimeID(in body: String) -> String? {
        guard let data = body.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        for key in ["animes", "anime", "data"] {
            if let first = (json[key] as? [[String: Any]])?.first,
               let id = stringValue(first, ["animeId", "id"]), !id.isEmpty {
                return id
            }
        }
        return nil
    }

    // MARK: 解析

    /// 解析弹幕内容：B 站 XML（<d p="time,mode,size,color,...">）或
    /// JSON（comments/data 数组，p/m 字段）。
    static func parse(_ body: String) -> [DanmakuItem] {
        let text = body.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("{") || text.hasPrefix("[") {
            return parseJSON(text)
        }
        return parseXML(text)
    }

    private static func parseJSON(_ text: String) -> [DanmakuItem] {
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) else { return [] }
        var rows: [[String: Any]] = []
        if let dict = json as? [String: Any] {
            rows = (dict["comments"] as? [[String: Any]])
                ?? (dict["data"] as? [[String: Any]]) ?? []
        } else if let array = json as? [[String: Any]] {
            rows = array
        }
        var items: [DanmakuItem] = []
        for row in rows {
            let content = stringValue(row, ["m", "text", "content"]) ?? ""
            guard !content.isEmpty else { continue }
            if let param = stringValue(row, ["p"]), !param.isEmpty {
                if let item = item(id: items.count, param: param, text: content) {
                    items.append(item)
                }
            } else if let time = doubleValue(row, ["time", "t"]) {
                items.append(DanmakuItem(
                    id: items.count, time: time,
                    mode: Int(doubleValue(row, ["mode", "type"]) ?? 1),
                    colorRGB: colorValue(row["color"]),
                    text: content))
            }
        }
        return items
    }

    private static func parseXML(_ text: String) -> [DanmakuItem] {
        guard let regex = try? NSRegularExpression(
            pattern: #"<d\s+p="([^"]*)"[^>]*>(.*?)</d>"#,
            options: [.dotMatchesLineSeparators]) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        var items: [DanmakuItem] = []
        for match in regex.matches(in: text, range: range) {
            guard let paramRange = Range(match.range(at: 1), in: text),
                  let textRange = Range(match.range(at: 2), in: text) else { continue }
            let content = unescapeXML(String(text[textRange]))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !content.isEmpty,
                  let item = item(id: items.count,
                                  param: String(text[paramRange]), text: content)
            else { continue }
            items.append(item)
        }
        return items
    }

    /// p 参数：time,mode,size,color,...（个别源 size/color 互换，做容错）。
    private static func item(id: Int, param: String, text: String) -> DanmakuItem? {
        let parts = param.split(separator: ",", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count >= 2, let time = Double(parts[0]), time.isFinite, time >= 0
        else { return nil }
        let mode = Int(parts[1]) ?? 1
        var color: Int?
        if parts.count >= 4 {
            color = parseColor(parts[3]) ?? parseColor(parts[2])
        }
        return DanmakuItem(id: id, time: time, mode: mode, colorRGB: color, text: text)
    }

    private static func parseColor(_ value: String) -> Int? {
        let text = value.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("#") {
            return Int(text.dropFirst(), radix: 16)
        }
        if text.lowercased().hasPrefix("0x") {
            return Int(text.dropFirst(2), radix: 16)
        }
        guard let number = Int(text), number >= 0, number <= 0xFFFFFF else { return nil }
        // 字号档（18/25/36 等小整数）不是颜色，避免误判。
        if number < 0x010000, [12, 18, 20, 25, 30, 36, 45, 64].contains(number) { return nil }
        return number
    }

    private static func colorValue(_ raw: Any?) -> Int? {
        if let number = raw as? NSNumber { return parseColor(number.stringValue) }
        if let text = raw as? String { return parseColor(text) }
        return nil
    }

    private static func unescapeXML(_ text: String) -> String {
        text.replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&amp;", with: "&")
    }

    // MARK: 工具

    private static func requestText(urlString: String) async throws -> String {
        guard let url = URL(string: urlString) else { throw FetchError.badResponse }
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        return try await requestText(request: request)
    }

    private static func requestText(request: URLRequest) async throws -> String {
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw FetchError.badResponse
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw FetchError.badResponse
        }
        return text
    }

    private static func encode(_ text: String) -> String {
        text.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? text
    }

    private static func extractNumber(_ text: String) -> Int {
        let digits = text.filter(\.isNumber)
        return Int(digits) ?? -1
    }

    private static func stringValue(_ dict: [String: Any], _ keys: [String]) -> String? {
        for key in keys {
            if let value = dict[key] as? String, !value.isEmpty { return value }
            if let value = dict[key] as? NSNumber { return value.stringValue }
        }
        return nil
    }

    private static func doubleValue(_ dict: [String: Any], _ keys: [String]) -> Double? {
        for key in keys {
            if let value = dict[key] as? NSNumber { return value.doubleValue }
            if let value = dict[key] as? String, let number = Double(value) { return number }
        }
        return nil
    }
}
