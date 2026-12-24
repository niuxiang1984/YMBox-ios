import Foundation

/// type=4 源的 extend 内容缓存：同一 URL 在 TTL 内只下载一次，
/// 避免每次 getList/search 都重新拉取。只缓存成功结果，失败回源。
actor ExtendContentCache {
    static let shared = ExtendContentCache()

    private struct Entry {
        let content: String
        let expiresAt: Date
    }

    private var entries: [String: Entry] = [:]
    private let ttl: TimeInterval = 600
    private let maximumEntries = 32

    func cachedContent(for url: String, now: Date = Date()) -> String? {
        guard let entry = entries[url], entry.expiresAt > now else { return nil }
        return entry.content
    }

    func store(_ content: String, for url: String, now: Date = Date()) {
        if entries.count >= maximumEntries, entries[url] == nil {
            if let oldest = entries.min(by: { $0.value.expiresAt < $1.value.expiresAt })?.key {
                entries.removeValue(forKey: oldest)
            }
        }
        entries[url] = Entry(content: content, expiresAt: now.addingTimeInterval(ttl))
    }
}

/// 视频源数据服务 - 对应 Android 版 SourceViewModel.java
/// 负责从各视频源获取分类、列表、详情和搜索数据
class SourceService {
    static let shared = SourceService()

    private let network: NetworkManager

    init(network: NetworkManager = .shared) {
        self.network = network
    }
    
    // MARK: - 获取分类列表
    
    /// 获取指定源的分类列表和首页推荐
    func getSort(
        sourceBean: SourceBean,
        maxRetries: Int = NetworkManager.defaultMaxRetries
    ) async throws -> (sorts: [MovieSort.SortData], homeVideos: [Movie.Video]) {
        if sourceBean.type == 3 {
            return try await SpiderGatewayService.shared.home(source: sourceBean)
        }
        let api = sourceBean.api
        guard !api.isEmpty else {
            throw SourceError.emptyApi
        }
        
        // 未识别的其他协议类型不进入 CMS 请求路径。
        guard sourceBean.isSupportedInSwift else {
            throw SourceError.unsupportedType(sourceBean.typeDescription)
        }
        
        // 确保 api 是有效的 HTTP URL
        guard sourceBean.isHttpApi else {
            throw SourceError.invalidApiUrl(api)
        }
        
        let resolvedExtend = sourceBean.type == 4 ? await resolveExtend(sourceBean.ext ?? "") : ""
        let jsonStr: String
        // ac=class 响应通常没有带海报的推荐列表；与分类请求并发预取列表接口，
        // 需要兜底时直接复用结果，减少一次串行等待。
        var speculativeListURL: String?
        var speculativeListTask: Task<[Movie.Video]?, Never>?
        defer { speculativeListTask?.cancel() }
        if sourceBean.type == 4 {
            // Type 4: 远程接口，需要 extend 和 filter 参数
            var queryItems: [URLQueryItem] = [
                URLQueryItem(name: "filter", value: "true")
            ]
            if !resolvedExtend.isEmpty {
                queryItems.append(URLQueryItem(name: "extend", value: resolvedExtend))
            }
            let url = try buildURL(base: api, queryItems: queryItems)
            // type=4 列表用 ac=detail 格式，与 getList 保持一致
            let ext = Data("{}".utf8).base64EncodedString()
            speculativeListURL = try buildURL(
                base: api,
                queryItems: [
                    URLQueryItem(name: "ac", value: "detail"),
                    URLQueryItem(name: "filter", value: "true"),
                    URLQueryItem(name: "pg", value: "1"),
                    URLQueryItem(name: "ext", value: ext),
                    URLQueryItem(name: "extend", value: resolvedExtend)
                ]
            )
            let listURL = speculativeListURL!
            speculativeListTask = Task { try? await self.loadVideoList(url: listURL, source: sourceBean, maxRetries: 0) }
            jsonStr = try await network.getString(from: url, maxRetries: maxRetries)
        } else if sourceBean.type == 0 {
            // XML 接口
            jsonStr = try await network.getString(from: api, maxRetries: maxRetries)
        } else {
            // JSON 接口 (type=1)
            let url = try buildURL(
                base: api,
                queryItems: [URLQueryItem(name: "ac", value: "class")]
            )
            // type=1 列表用 ac=videolist 格式
            let listURL = try buildURL(
                base: api,
                queryItems: [
                    URLQueryItem(name: "ac", value: "videolist"),
                    URLQueryItem(name: "pg", value: "1")
                ]
            )
            speculativeListURL = listURL
            speculativeListTask = Task { try? await self.loadVideoList(url: listURL, source: sourceBean, maxRetries: 0) }
            jsonStr = try await network.getString(from: url, maxRetries: maxRetries)
        }

        var (sorts, homeVideos) = try parseSort(jsonStr, sourceBean: sourceBean)

        // 当大多数推荐视频的 vod_pic 为空时（ac=class 接口常见情况），
        // 使用列表接口获取带完整海报的推荐视频
        let picMissingCount = homeVideos.filter { $0.pic.trimmingCharacters(in: .whitespaces).isEmpty }.count
        let needsFallback = homeVideos.isEmpty || picMissingCount > homeVideos.count / 2

        if needsFallback, let listURL = speculativeListURL {
            let speculative: [Movie.Video]?
            if let task = speculativeListTask {
                speculative = await withTaskCancellationHandler {
                    await task.value
                } onCancel: {
                    task.cancel()
                }
            } else { speculative = nil }
            try Task.checkCancellation()
            if let speculative, !speculative.isEmpty {
                homeVideos = speculative
            } else if let fallback = try? await loadVideoList(url: listURL, source: sourceBean, maxRetries: maxRetries), !fallback.isEmpty {
                homeVideos = fallback
            }
        }

        try Task.checkCancellation()
        return (sorts, homeVideos)
    }
    
    private func parseSort(_ jsonStr: String, sourceBean: SourceBean) throws -> (sorts: [MovieSort.SortData], homeVideos: [Movie.Video]) {
        guard let data = jsonStr.data(using: .utf8) else {
            throw SourceError.parseError("无法解析数据")
        }
        
        var sorts: [MovieSort.SortData] = []
        var homeVideos: [Movie.Video] = []
        
        if sourceBean.type == 0 {
            // XML 格式
            let response = try CMSXMLResponseParser.parse(data, sourceKey: sourceBean.key)
            return (response.sorts, response.homeVideos)
        } else {
            // JSON 格式 (type=1, type=4)
            if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                // 解析分类
                if let classList = json["class"] as? [[String: Any]] {
                    sorts = Self.categoriesWithFilters(
                        Self.leafCategories(from: classList),
                        object: json,
                        parentIDs: Self.parentIDs(from: classList)
                    )
                }
                
                // 解析首页推荐视频
                if let list = json["list"] as? [[String: Any]] {
                    for item in list {
                        let decoder = JSONDecoder()
                        if let itemData = try? JSONSerialization.data(withJSONObject: item),
                           var video = try? decoder.decode(Movie.Video.self, from: itemData) {
                            video.sourceKey = sourceBean.key
                            homeVideos.append(video)
                        }
                    }
                }
            }
        }
        
        return (sorts, homeVideos)
    }

    /// CMS 常同时返回父分类和子分类，但父 ID 往往不能直接查询影片。
    /// 保留叶子分类，以及没有任何子分类的独立根分类。
    static func leafCategories(from classList: [[String: Any]]) -> [MovieSort.SortData] {
        let categories = classList.compactMap { item -> (id: String, parentID: String, name: String)? in
            // type_id/type_name 是协议键；个别蜘蛛回 id/tid/name，
            // 只认协议键时分类整表被丢（tid 真实值排查）。
            let id = [item["type_id"], item["id"], item["tid"]]
                .map(flexibleString).first { !$0.isEmpty } ?? ""
            guard !id.isEmpty else { return nil }
            return (
                id: id,
                parentID: [item["type_pid"], item["pid"], item["parent_id"]]
                    .map(flexibleString).first { !$0.isEmpty } ?? "",
                name: [item["type_name"], item["name"]]
                    .map(flexibleString).first { !$0.isEmpty } ?? ""
            )
        }
        let parentIDs = Set(categories.compactMap { category in
            let parentID = category.parentID
            return parentID.isEmpty || parentID == "0" ? nil : parentID
        })
        return categories.compactMap { category in
            guard !parentIDs.contains(category.id) else { return nil }
            return MovieSort.SortData(id: category.id, name: category.name)
        }
    }

    private static func flexibleString(_ value: Any?) -> String {
        if let value = value as? String { return value }
        if let value = value as? NSNumber { return value.stringValue }
        return ""
    }

    /// 提取 type_id → type_pid 的映射，用于子分类沿父链继承筛选声明。
    static func parentIDs(from classList: [[String: Any]]) -> [String: String] {
        var parents: [String: String] = [:]
        for item in classList {
            let id = [item["type_id"], item["id"], item["tid"]]
                .map(flexibleString).first { !$0.isEmpty } ?? ""
            let pid = [item["type_pid"], item["pid"], item["parent_id"]]
                .map(flexibleString).first { !$0.isEmpty } ?? ""
            guard !id.isEmpty, !pid.isEmpty, pid != "0" else { continue }
            parents[id] = pid
        }
        return parents
    }

    /// TVBox 的筛选值可能是数字；保留接口参数，并去掉会造成重复控件的键和值。
    /// CMS 常把年份/地区筛选声明在父分类 ID 上，叶子分类需沿父链继承（最多 6 层，防环）。
    static func categoriesWithFilters(_ categories: [MovieSort.SortData], object: [String: Any], parentIDs: [String: String] = [:]) -> [MovieSort.SortData] {
        let filtersByID = object["filters"] as? [String: Any] ?? [:]
        return categories.map { category in
            var category = category
            category.filters = declaredFilters(for: category.id, filtersByID: filtersByID, parentIDs: parentIDs)
            return category
        }
    }

    private static func declaredFilters(for id: String, filtersByID: [String: Any], parentIDs: [String: String]) -> [MovieSort.SortFilter] {
        var keys = Set<String>()
        var filters: [MovieSort.SortFilter] = []
        var currentID = id
        var visited = Set<String>()
        while !currentID.isEmpty, visited.insert(currentID).inserted, visited.count <= 6 {
            let rawFilters = filtersByID[currentID] as? [[String: Any]] ?? []
            for raw in rawFilters {
                let key = flexibleString(raw["key"])
                guard !key.isEmpty, keys.insert(key).inserted else { continue }
                var values = Set<String>()
                let options = (raw["value"] as? [[String: Any]] ?? []).compactMap { option -> MovieSort.SortFilter.SortFilterValue? in
                    guard option["v"] != nil else { return nil }
                    let value = flexibleString(option["v"])
                    let name = flexibleString(option["n"])
                    guard !name.isEmpty, values.insert(value).inserted else { return nil }
                    return .init(n: name, v: value)
                }
                guard !options.isEmpty else { continue }
                filters.append(MovieSort.SortFilter(key: key, name: flexibleString(raw["name"]), values: options))
            }
            currentID = parentIDs[currentID] ?? ""
        }
        return filters
    }
    
    // MARK: - 获取分类视频列表
    
    /// 获取分类下的视频列表
    func getList(sourceBean: SourceBean, sortData: MovieSort.SortData, page: Int = 1, filters: [String: String]? = nil) async throws -> [Movie.Video] {
        if sourceBean.type == 3 {
            let videos = try await SpiderGatewayService.shared.category(
                source: sourceBean,
                tid: sortData.id,
                page: page,
                filters: filters
            )
            // 网盘聚合蜘蛛的筛选组常无「全部」项（如网盘类型
            // 首项即夸克），extend 缺键时蜘蛛不知道列哪种盘，
            // 直接回空；其它壳进分类默认选中每组首项。我们
            // 只在空结果时带声明默认值重试一次：{} 本就有效
            // 的蜘蛛不付额外请求，用户已选的键不覆盖。
            guard videos.isEmpty else { return videos }
            var defaults = filters ?? [:]
            var filled = false
            for filter in sortData.filters where defaults[filter.key] == nil {
                // 首项常是「全部」v=""，要跳过它取首个非空值，
                // 旧版只看首项、为空即整组放弃重试。
                if let first = filter.values.first(where: { !$0.v.isEmpty }) {
                    defaults[filter.key] = first.v
                    filled = true
                }
            }
            guard filled else {
                CrashLogStore.breadcrumb(
                    "分类空无筛选默认值 站\(sourceBean.name) 分类\(sortData.name) "
                    + "tid=\(sortData.id) 声明筛选\(sortData.filters.count)组")
                return videos
            }
            CrashLogStore.breadcrumb(
                "分类空带筛选默认值重试 站\(sourceBean.name) 分类\(sortData.name)")
            return try await SpiderGatewayService.shared.category(
                source: sourceBean,
                tid: sortData.id,
                page: page,
                filters: defaults
            )
        }
        let api = sourceBean.api
        guard !api.isEmpty else { throw SourceError.emptyApi }
        guard sourceBean.isSupportedInSwift else { throw SourceError.unsupportedType(sourceBean.typeDescription) }
        guard sourceBean.isHttpApi else { throw SourceError.invalidApiUrl(api) }
        
        let url: String
        if sourceBean.type == 0 {
            // XML 接口
            url = try buildURL(
                base: api,
                queryItems: [
                    URLQueryItem(name: "ac", value: "videolist"),
                    URLQueryItem(name: "t", value: sortData.id),
                    URLQueryItem(name: "pg", value: String(page))
                ]
            )
        } else if sourceBean.type == 4 {
            // Type 4: 远程接口
            var queryItems: [URLQueryItem] = [
                URLQueryItem(name: "ac", value: "detail"),
                URLQueryItem(name: "filter", value: "true"),
                URLQueryItem(name: "t", value: sortData.id),
                URLQueryItem(name: "pg", value: String(page))
            ]
            
            // 附加筛选参数（base64 编码）
            if let filters = filters, !filters.isEmpty {
                if let filterData = try? JSONSerialization.data(withJSONObject: filters),
                   let filterStr = String(data: filterData, encoding: .utf8) {
                    let ext = Data(filterStr.utf8).base64EncodedString()
                    queryItems.append(URLQueryItem(name: "ext", value: ext))
                }
            } else {
                let ext = Data("{}".utf8).base64EncodedString()
                queryItems.append(URLQueryItem(name: "ext", value: ext))
            }
            
            // 加载 extend
            if let ext = sourceBean.ext, !ext.isEmpty {
                let extend = await resolveExtend(ext)
                if !extend.isEmpty {
                    queryItems.append(URLQueryItem(name: "extend", value: extend))
                }
            }
            url = try buildURL(base: api, queryItems: queryItems)
        } else {
            // JSON 接口 (type=1)
            var queryItems: [URLQueryItem] = [
                URLQueryItem(name: "ac", value: "videolist"),
                URLQueryItem(name: "t", value: sortData.id),
                URLQueryItem(name: "pg", value: String(page))
            ]
            
            // 附加筛选参数
            if let filters = filters {
                for (key, value) in filters {
                    queryItems.append(URLQueryItem(name: key, value: value))
                }
            }
            url = try buildURL(base: api, queryItems: queryItems)
        }
        
        return try await loadVideoList(url: url, source: sourceBean)
    }
    
    /// Some JSON CMS servers implement ac=detail but reject ac=videolist.
    private func loadVideoList(url: String, source: SourceBean, maxRetries: Int = NetworkManager.defaultMaxRetries) async throws -> [Movie.Video] {
        var originalError: Error?
        do {
            let text = try await network.getString(from: url, maxRetries: maxRetries)
            let videos = try parseVideoList(text, sourceKey: source.key, type: source.type)
            if !videos.isEmpty || source.type != 1 { return videos }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            guard source.type == 1 else { throw error }
            originalError = error
        }
        try Task.checkCancellation()
        guard var components = URLComponents(string: url) else { throw SourceError.invalidApiUrl(url) }
        components.queryItems = (components.queryItems ?? []).map {
            $0.name == "ac" ? URLQueryItem(name: "ac", value: "detail") : $0
        }
        guard let alternate = components.url?.absoluteString else { throw SourceError.invalidApiUrl(url) }
        do {
            let text = try await network.getString(from: alternate, maxRetries: maxRetries)
            return try parseVideoList(text, sourceKey: source.key, type: source.type)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw originalError ?? error
        }
    }

    private func parseVideoList(_ jsonStr: String, sourceKey: String, type: Int) throws -> [Movie.Video] {
        guard let data = jsonStr.data(using: .utf8) else {
            throw SourceError.parseError("无法解析数据")
        }
        
        var videos: [Movie.Video] = []
        
        if type == 0 {
            videos = try CMSXMLResponseParser.parse(data, sourceKey: sourceKey).homeVideos
        } else {
            // JSON 格式 (type=1, type=4)
            if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let list = json["list"] as? [[String: Any]] {
                let decoder = JSONDecoder()
                for item in list {
                    if let itemData = try? JSONSerialization.data(withJSONObject: item),
                       var video = try? decoder.decode(Movie.Video.self, from: itemData) {
                        video.sourceKey = sourceKey
                        videos.append(video)
                    }
                }
            }
        }
        
        return videos
    }
    
    // MARK: - 获取详情
    
    /// 获取视频详情
    func getDetail(sourceBean: SourceBean, vodId: String, verifyResource: Bool = false) async throws -> VodInfo? {
        if sourceBean.type == 3 {
            return try await SpiderGatewayService.shared.detail(source: sourceBean, id: vodId, verifyResource: verifyResource)
        }
        let api = sourceBean.api
        guard !api.isEmpty else { throw SourceError.emptyApi }
        guard sourceBean.isSupportedInSwift else { throw SourceError.unsupportedType(sourceBean.typeDescription) }
        guard sourceBean.isHttpApi else { throw SourceError.invalidApiUrl(api) }
        
        let url: String
        if sourceBean.type == 0 {
            url = try buildURL(
                base: api,
                queryItems: [
                    URLQueryItem(name: "ac", value: "videolist"),
                    URLQueryItem(name: "ids", value: vodId)
                ]
            )
        } else if sourceBean.type == 4 {
            // Type 4: 远程接口
            var queryItems: [URLQueryItem] = [
                URLQueryItem(name: "ac", value: "detail"),
                URLQueryItem(name: "ids", value: vodId)
            ]
            
            // 加载 extend
            if let ext = sourceBean.ext, !ext.isEmpty {
                let extend = await resolveExtend(ext)
                if !extend.isEmpty {
                    queryItems.append(URLQueryItem(name: "extend", value: extend))
                }
            }
            url = try buildURL(base: api, queryItems: queryItems)
        } else {
            // JSON 接口 (type=1)
            url = try buildURL(
                base: api,
                queryItems: [
                    URLQueryItem(name: "ac", value: "detail"),
                    URLQueryItem(name: "ids", value: vodId)
                ]
            )
        }
        
        let jsonStr = try await network.getString(from: url)
        return try parseDetail(jsonStr, sourceKey: sourceBean.key, type: sourceBean.type)
    }
    
    private func parseDetail(_ jsonStr: String, sourceKey: String, type: Int) throws -> VodInfo? {
        if type == 0 {
            return try CMSXMLResponseParser.parse(Data(jsonStr.utf8), sourceKey: sourceKey).details.first
        }
        
        guard let data = jsonStr.data(using: .utf8) else {
            throw SourceError.parseError("无法解析数据")
        }
        
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let list = json["list"] as? [[String: Any]],
           let first = list.first {
            
            let decoder = JSONDecoder()
            if let itemData = try? JSONSerialization.data(withJSONObject: first),
               var video = try? decoder.decode(Movie.Video.self, from: itemData) {
                video.sourceKey = sourceKey
                
                let playFrom = VodInfo.playField(
                    in: first, keys: ["vod_play_from", "vod_play_froms", "play_from"])
                let playUrl = VodInfo.playField(
                    in: first, keys: ["vod_play_url", "vod_play_urls", "play_url"])
                
                return VodInfo.from(video: video, playFrom: playFrom, playUrl: playUrl)
            }
        }
        
        return nil
    }
    
    // MARK: - 搜索
    
    /// 在指定源中搜索
    func search(sourceBean: SourceBean, keyword: String) async throws -> [Movie.Video] {
        if sourceBean.type == 3 {
            do {
                return try await SpiderGatewayService.shared.search(source: sourceBean, keyword: keyword)
            } catch {
                // 瞬时失败（上游断连/网关队列满/5xx）单站重试一次：
                // 全站搜 8 站失败里多为 socket hang up/队列类，Arcane
                // 同站能出结果；404/403 等确定性失败不重试白占车道。
                // 仍在单站 40 秒预算竞速内，超时由外层裁决。
                let message = error.localizedDescription.lowercased()
                let transient = ["socket hang up", "econnreset", "econnrefused",
                                 "etimedout", "queue", "busy", "502", "503", "504",
                                 "network connection was lost", "timed out"]
                    .contains { message.contains($0) }
                guard transient, !Task.isCancelled else { throw error }
                try await Task.sleep(nanoseconds: 800_000_000)
                return try await SpiderGatewayService.shared.search(source: sourceBean, keyword: keyword)
            }
        }
        let api = sourceBean.api
        guard !api.isEmpty else { throw SourceError.emptyApi }
        guard sourceBean.isSupportedInSwift else { throw SourceError.unsupportedType(sourceBean.typeDescription) }
        guard sourceBean.isHttpApi else { throw SourceError.invalidApiUrl(api) }
        
        let url: String
        if sourceBean.type == 0 {
            url = try buildURL(
                base: api,
                queryItems: [URLQueryItem(name: "wd", value: keyword)]
            )
        } else if sourceBean.type == 4 {
            // Type 4: 远程接口。quick 同蜘蛛口径：完整搜索传 false，
            // 站点 quickSearch 标记不是搜索模式（见 SpiderGatewayService.search）。
            let quickValue = "false"
            var queryItems: [URLQueryItem] = [
                URLQueryItem(name: "wd", value: keyword),
                URLQueryItem(name: "ac", value: "detail"),
                URLQueryItem(name: "quick", value: quickValue)
            ]
            
            // 加载 extend
            if let ext = sourceBean.ext, !ext.isEmpty {
                let extend = await resolveExtend(ext)
                if !extend.isEmpty {
                    queryItems.append(URLQueryItem(name: "extend", value: extend))
                }
            }
            url = try buildURL(base: api, queryItems: queryItems)
        } else {
            // JSON 接口 (type=1)
            url = try buildURL(
                base: api,
                queryItems: [URLQueryItem(name: "wd", value: keyword)]
            )
        }
        
        // 搜索是交互操作：失败时由其他来源补充结果，不做指数退避重试。
        let jsonStr = try await network.getString(from: url, maxRetries: 0)
        let videos = try parseVideoList(jsonStr, sourceKey: sourceBean.key, type: sourceBean.type)
        // 单站异常返回上万条时先截断再做关键词归一化过滤，避免
        // 12 路并发各自对巨型列表 folding 把 CPU 占满、饿死主线程。
        return filterSearchResults(Array(videos.prefix(1000)), keyword: keyword)
    }
    
    /// 多源搜索结果汇总：结果之外保留首个错误与超时计数，
    /// 供搜索页空态区分无站源/超时/失败/真无结果，错误不再被吞。
    struct SearchOutcome {
        var videos: [Movie.Video] = []
        /// 实际参与搜索的站源数（0 = 无可用站源）。
        var searchedSourceCount = 0
        /// 已返回（成功/失败/超时都算）的站源数，供进度与停滞看门狗。
        var completedSourceCount = 0
        /// 结果触及单站/总量上限被截断，页面须如实提示而非假装全量。
        var truncated = false
        var firstError: String?
        var timedOutCount = 0
        var failedCount = 0
        /// 有结果的站数（诊断区分搜了多少站 vs 多少站真出结果）。
        var sourcesWithResults = 0
        /// 成功但回空的站名（全量单站结果数日志的聚合形态：
        /// 93 站逐条面包屑会冲掉 96 条环，空站名单分段记）。
        var emptySourceNames: [String] = []
    }

    /// 单站结果上限：网盘聚合一站可回上千条分享，全量上屏会让
    /// 列表 diff/图片任务随 partial 反复膨胀（真机搜索卡死）。
    /// 500 条已远超人工翻找范围，超出截断并在 outcome 标记。
    static let searchPerSourceResultLimit = 500
    /// 整轮结果上限：全站搜站数不限，总量必须封顶；触顶即停
    /// 剩余站源（网盘源调度靠前，不会被在线站先挤掉名额）。
    static let searchTotalResultLimit = 3000

    private enum SourceSearchResult {
        case success([Movie.Video], String)
        case failure(String)
        case timedOut
    }

    /// Spider（type=3）同时在途的搜索路数上限，与网关搜索
    /// 基线并发对齐（catvod-manager SEARCH_INVOKE_BASE_CAP
    /// 同为 8 路，用户 2026-12-22 拍板）：Swift 放行的站进
    /// 网关即执行，不在网关排队吃单站 40 秒预算（旧 Swift
    /// 10 路/网关 3 路时 7 站在网关排队、预算照走）。8 路
    /// 有顶爆前科（2026-12-20 luyett 首波 8 路全放行后
    /// 同 isolate 堆 SIGABRT），靠网关堆看护中间档兜底：
    /// >280MB 降 4 路、>350MB 降 2 路、>500MB 降 1 路，
    /// 放行时查堆、堆已高时首波只放 4 路。8 路对 97 站
    /// 约 13 波（3 路约 33 波），对齐 UZN 视频实证的约
    /// 6 站/秒吞吐量级。降档期新站才会在网关排队，排队/
    /// 执行超时在网关侧分开计。慢站仍只占自己一路，单站
    /// 超时+流式 partial 不变。看门狗波次由本值推导。
    static let searchMaxConcurrency = 8

    /// 首波优先站数：全站搜先把最可能快出结果的 6–8 站
    /// 排到队首开跑（UZN 两阶段优先站同理），其余站紧随
    /// 后台继续搜——只改出结果顺序，不改全站口径、不减
    /// 结果量。取 8：与 Spider 车道 8 路同宽（HTTP 车道并行），
    /// 首波站基本同批开跑，首屏不必等慢站。
    static let searchFirstWaveCount = 8

    /// 普通 HTTP 源（type 0/1/4，不走网关）单独车道上限：不与
    /// Spider 抢网关队列，CMS 配置全站搜不必被 4 路卡住；
    /// 8 路仍在 URLSession 常规并发量级内，不对单站形成压力
    /// （每站只发 1 个请求）。
    static let searchHTTPMaxConcurrency = 10

    /// 整轮搜索看门狗时限：按最坏情况（全是 Spider 源、每波都
    /// 吃满 40 秒单站超时）推导，站数越多时限越长，全站搜不会被
    /// 旧 60 秒固定看门狗腰斩；下限 60 秒、上限 600 秒——旧版
    /// 无上限缩放下 200 站要等约 21 分钟才触发，等于没有看门狗，
    /// 真机表现为搜索卡死只能杀 App。触顶取消保留已到结果可重试；
    /// 另有 ViewModel 的无进展停滞看门狗（75 秒）先行兜底真卡死。
    static func searchWatchdogNanoseconds(sourceCount: Int) -> UInt64 {
        let waves = max(1, (max(0, sourceCount) + searchMaxConcurrency - 1) / searchMaxConcurrency)
        return min(600_000_000_000,
                   max(60_000_000_000, UInt64(waves) * 40_000_000_000 + 15_000_000_000))
    }

    /// 多源并发搜索。`sources` 非 nil 时只搜指定站源（详情页换源勾选、
    /// 搜索设置选定站源）；nil 时搜全部可搜索站源。两条路径都不再
    /// 截断站数，只按优先顺序排调度次序（见 prioritizedSearchSources）。
    func searchAll(
        keyword: String,
        sources explicitSources: [SourceBean]? = nil,
        onPartialResults: @escaping @MainActor ([Movie.Video]) -> Void = { _ in },
        shouldStop: @escaping @MainActor ([Movie.Video]) -> Bool = { _ in false }
    ) async -> [Movie.Video] {
        await searchAllOutcome(
            keyword: keyword, sources: explicitSources,
            onPartialResults: onPartialResults, shouldStop: shouldStop
        ).videos
    }

    func searchAllOutcome(
        keyword: String,
        sources explicitSources: [SourceBean]? = nil,
        onPartialResults: @escaping @MainActor ([Movie.Video]) -> Void = { _ in },
        onProgress: @escaping @MainActor (_ completed: Int, _ total: Int) -> Void = { _, _ in },
        shouldStop: @escaping @MainActor ([Movie.Video]) -> Bool = { _ in false }
    ) async -> SearchOutcome {
        // 全站搜：候选为全部可搜索站源（或调用方勾选范围），
        // prioritizedSearchSources 只排调度次序+去重+剔除不可搜假站，
        // 不再截断到 12 个；勾选范围同样排序，避免配置顺序把
        // 网盘/分享目录排在前面堵满窗口。
        let candidateSources: [SourceBean]
        if let explicitSources {
            candidateSources = explicitSources
        } else {
            candidateSources = await ApiConfig.shared.getSearchableSources()
        }
        let homeSource = await ApiConfig.shared.homeSourceBean
        // 首波选站信号：播放成功历史 + 单站搜索历史耗时
        // （见 SourceVerificationStore.searchSignals）；不做
        // 站源检测。旧 verificationRanks 只标成功站 0、沉底
        // 阈值 ≥2 无站达标，排序实际空转，现由首波评分接管。
        let configURL = await ApiConfig.shared.configUrl
        let searchSignals = await MainActor.run {
            SourceVerificationStore.shared.searchSignals(
                configURL: configURL, sources: candidateSources)
        }
        let sources = Self.prioritizedSearchSources(
            candidateSources, homeSource: homeSource,
            searchSignals: searchSignals)

        var outcome = SearchOutcome(searchedSourceCount: sources.count)
        guard !sources.isEmpty, !Task.isCancelled else { return outcome }

        // 首波站与入选依据一并记：TG搜/播放成功站是否进
        // 首波、靠什么进，一眼可见（2026-12-19 诊断只有
        // 单站成功0条刷屏，无法定性谁先开跑）。
        CrashLogStore.breadcrumb(
            "搜索开始 站数\(sources.count) 首波"
                + Self.searchFirstWaveDescription(
                    Array(sources.prefix(Self.searchFirstWaveCount)),
                    homeKey: homeSource?.key, signals: searchSignals))

        var latencySamples: [(source: SourceBean, milliseconds: Double)] = []
        await withTaskGroup(
            of: (isSpider: Bool, source: SourceBean,
                 elapsedMs: Double, result: SourceSearchResult).self
        ) { group in
            // 双车道滑动窗口：Spider 8 路（与网关对齐）+ HTTP 10 路
            // （直连不经网关）。哪一路先空哪一路先补，排在前面的
            // Spider 慢站不会挡住后面的 HTTP 站，反之亦然；
            // 每站超时从进窗口开跑起算，排队不计入。
            // 不再分批屏障：旧版每批 24 站须整批跑完才进下一批，
            // 批内几个慢站（吃满超时）会把后面批次的快站（如 TG搜）
            // 挡几十秒才开跑，其他壳全并发时它们结果靠前。车道
            // 并发本身已限流，pending 全量排队、空位即补即可；
            // 引擎心跳/自愈由回前台与调用失败路径负责，不靠批间。
            var pending = sources
            var spiderInFlight = 0
            var httpInFlight = 0
            func fillLanes() {
                while spiderInFlight < Self.searchMaxConcurrency,
                      let index = pending.firstIndex(where: { $0.type == 3 }) {
                    let source = pending.remove(at: index)
                    spiderInFlight += 1
                    group.addTask { [self] in
                        let startedAt = Date()
                        let result = await self.searchWithTimeout(source: source, keyword: keyword)
                        return (isSpider: true, source: source,
                                elapsedMs: Date().timeIntervalSince(startedAt) * 1000,
                                result: result)
                    }
                }
                while httpInFlight < Self.searchHTTPMaxConcurrency,
                      let index = pending.firstIndex(where: { $0.type != 3 }) {
                    let source = pending.remove(at: index)
                    httpInFlight += 1
                    group.addTask { [self] in
                        let startedAt = Date()
                        let result = await self.searchWithTimeout(source: source, keyword: keyword)
                        return (isSpider: false, source: source,
                                elapsedMs: Date().timeIntervalSince(startedAt) * 1000,
                                result: result)
                    }
                }
            }
            // 跨站去重在此层完成：重复条目不再进 partial 拷贝与
            // 页面列表 diff（旧版靠页面每帧过滤去重，结果量大时
            // 主线程反复扫全表）。
            var seenResourceIDs = Set<String>()
            fillLanes()
            for await (isSpider, source, elapsedMs, result) in group {
                if isSpider { spiderInFlight -= 1 } else { httpInFlight -= 1 }
                outcome.completedSourceCount += 1
                await onProgress(outcome.completedSourceCount, sources.count)
                if Task.isCancelled {
                    group.cancelAll()
                    break
                }
                switch result {
                case .success(let videos, let sourceName):
                    // 成功耗时入历史（整轮结束批量落盘），供
                    // 下一轮首波选站；失败/超时不记，防毒化。
                    latencySamples.append((source: source, milliseconds: elapsedMs))
                    var appendedCount = 0
                    if videos.count > 2000 { outcome.truncated = true }
                    for video in videos.prefix(2000) {
                        if appendedCount >= Self.searchPerSourceResultLimit
                            || outcome.videos.count >= Self.searchTotalResultLimit {
                            outcome.truncated = true
                            break
                        }
                        guard seenResourceIDs.insert(video.resourceID).inserted else { continue }
                        outcome.videos.append(video)
                        appendedCount += 1
                    }
                    if appendedCount > 0 { outcome.sourcesWithResults += 1 }
                    else { outcome.emptySourceNames.append(sourceName) }
                    if appendedCount > 0 {
                        // 流式结果：先到先出，不等全站搜完。节流在
                        // 调用方（ViewModel 合并上屏），这里只保证
                        // 有新增才回调、总量封顶后不再增长。
                        await onPartialResults(outcome.videos)
                    }
                case .failure(let message):
                    outcome.failedCount += 1
                    if outcome.firstError == nil { outcome.firstError = message }
                case .timedOut:
                    outcome.timedOutCount += 1
                }
                // 总量触顶：停剩余站源立即收尾，不再为注定截断的
                // 结果继续占用网关/连接与页面刷新。
                if outcome.videos.count >= Self.searchTotalResultLimit {
                    group.cancelAll()
                    break
                }
                if await shouldStop(outcome.videos) {
                    group.cancelAll()
                    break
                }
                fillLanes()
            }
        }
        // 本轮成功耗时批量入历史（取消/触顶提前收尾也记
        // 已完成站的样本），下一轮首波据此选站。
        if !latencySamples.isEmpty {
            let samples = latencySamples
            await MainActor.run {
                SourceVerificationStore.shared.recordSearchLatencies(
                    configURL: configURL, samples: samples)
            }
        }
        CrashLogStore.breadcrumb(
            "搜索结束 完成\(outcome.completedSourceCount)"
                + "/\(sources.count) 有结果\(outcome.sourcesWithResults)站"
                + " 结果\(outcome.videos.count)条"
                + " 失败\(outcome.failedCount)"
                + " 超时\(outcome.timedOutCount)"
                + (Task.isCancelled ? " 已取消" : ""))
        for chunkStart in stride(from: 0, to: outcome.emptySourceNames.count, by: 20) {
            let chunk = outcome.emptySourceNames[chunkStart..<min(chunkStart + 20, outcome.emptySourceNames.count)]
            CrashLogStore.breadcrumb("搜索空站 \(chunk.joined(separator: ","))")
        }
        return outcome
    }

    /// 全站搜的调度排序（不再截断站数）：主页源最先，其余在线影视源
    /// 与网盘源按 2:1 交错排队——网盘聚合靠前露面，但一类慢站
    /// （网盘/分享目录）堵不满并发窗口，快站结果先流式到达。
    /// `limit` 非 nil 时保留旧的名额分配口径（仅测试/显式限量调用），
    /// 全局与勾选搜索都传 nil 搜全部。
    static func prioritizedSearchSources(
        _ sources: [SourceBean],
        homeSource: SourceBean?,
        limit: Int? = nil,
        verificationRanks: [String: Int] = [:],
        searchSignals: [String: SourceSearchSignal] = [:]
    ) -> [SourceBean] {
        // 同 key 只搜一次：结果按 sourceKey 归属，重复 key 的第二站
        // 结果点开会落到第一站，搜了也是错位；保留首个合格站。
        var seenKeys = Set<String>()
        let eligible = sources.enumerated().filter {
            $0.element.isSearchable && $0.element.isSupportedInSwift && ($0.element.type == 3 || $0.element.isHttpApi)
                && seenKeys.insert($0.element.key).inserted
        }
        let homeKey = homeSource?.key
        var selected: [SourceBean] = []
        if let home = eligible.first(where: { $0.element.key == homeKey })?.element {
            selected.append(home)
        }

        let remaining = eligible.filter { $0.element.key != homeKey }
        // TG搜/盘搜等搜索聚合站与内置网盘源同队优先：它们 quickSearch
        // 常为 0，按普通站排序会被快搜站整批插队（见 isSearchAggregator）。
        let panSources = remaining.filter {
            $0.element.isSearchOnly || $0.element.isSearchAggregator
        }.sorted { left, right in
            let leftPriority = panSearchPriority(left.element)
            let rightPriority = panSearchPriority(right.element)
            if leftPriority != rightPriority {
                return leftPriority < rightPriority
            }
            return left.offset < right.offset
        }
        let regularSources = remaining.filter {
            !$0.element.isSearchOnly && !$0.element.isSearchAggregator
        }.sorted { left, right in
            if left.element.isQuickSearchEnabled != right.element.isQuickSearchEnabled {
                return left.element.isQuickSearchEnabled
            }
            return left.offset < right.offset
        }

        // 分享目录与网盘聚合不同：它们可提供首页，但仍依赖网盘登录。
        // 若配置将大量分享目录排在前面，按 2:1 交错普通影视与分享目录，
        // 避免窗口前排全部落到同一类需要登录的资源上。
        let shareCatalogs = regularSources.filter(\.element.isCloudShareCatalog)
        let streamingSources = regularSources.filter { !$0.element.isCloudShareCatalog }
        var balancedRegularSources: [SourceBean] = []
        for index in 0..<max(shareCatalogs.count, (streamingSources.count + 1) / 2) {
            for streamingIndex in (index * 2)..<(index * 2 + 2) where streamingIndex < streamingSources.count {
                balancedRegularSources.append(streamingSources[streamingIndex].element)
            }
            if index < shareCatalogs.count { balancedRegularSources.append(shareCatalogs[index].element) }
        }

        guard let limit else {
            // 全站搜：全部合格站都进队列，在线影视与网盘按 2:1 交错，
            // 网盘聚合（pan 队首）至多排在第 4 位开跑，不被在线站淹没，
            // 网盘慢站也只占窗口的约 1/3。
            var regularIndex = 0
            var panIndex = 0
            while regularIndex < balancedRegularSources.count || panIndex < panSources.count {
                for _ in 0..<2 where regularIndex < balancedRegularSources.count {
                    selected.append(balancedRegularSources[regularIndex])
                    regularIndex += 1
                }
                if panIndex < panSources.count {
                    selected.append(panSources[panIndex].element)
                    panIndex += 1
                }
            }
            // 首波优先站排队首，其余站保持交错原序紧随
            // 后台继续搜：全站口径与结果量不变，只改顺序。
            return promoteSearchFirstWave(
                selected, homeKey: homeKey,
                ranks: verificationRanks, signals: searchSignals)
        }

        let maximumCount = max(1, limit)
        var available = maximumCount - selected.count
        guard available > 0 else { return Array(selected.prefix(maximumCount)) }

        // 限量口径最多先给网盘源 1/3；极小 limit 下仍保证至少有一个网盘入口。
        let initialPanCount = panSources.isEmpty ? 0 : min(panSources.count, max(1, available / 3))
        selected.append(contentsOf: panSources.prefix(initialPanCount).map(\.element))
        available = maximumCount - selected.count
        selected.append(contentsOf: balancedRegularSources.prefix(available))
        available = maximumCount - selected.count
        if available > 0 {
            selected.append(
                contentsOf: panSources.dropFirst(initialPanCount).prefix(available).map(\.element)
            )
        }
        return deprioritizeUnverified(selected, ranks: verificationRanks)
    }

    /// 检测等级 2/3（抽查为空/超时/失败）稳定排到队尾，队首
    /// （主页源）不动；其余保持原调度顺序。
    static func deprioritizeUnverified(
        _ sources: [SourceBean], ranks: [String: Int]
    ) -> [SourceBean] {
        guard !ranks.isEmpty, sources.count > 1 else { return sources }
        let head = Array(sources.prefix(1))
        let rest = Array(sources.dropFirst())
        return head
            + rest.filter { (ranks[$0.key] ?? 1) < 2 }
            + rest.filter { (ranks[$0.key] ?? 1) >= 2 }
    }

    /// 首波评分：播放成功历史最重，其次搜索聚合/主页，
    /// 再 quickSearch 标记与历史耗时（越快越高，未知中性
    /// 不奖不罚，免得新站永远进不了首波、也免得已知慢站
    /// 靠未知加分插队）。旧等级 ≥2 仍沉底（现无生产者，
    /// 保留语义）。同分按原交错顺序，保证网盘队内优先序。
    static func searchFirstWaveScore(
        _ source: SourceBean, homeKey: String?,
        ranks: [String: Int],
        signals: [String: SourceSearchSignal]
    ) -> Double {
        if (ranks[source.key] ?? 1) >= 2 { return -1000 }
        var score = 0.0
        let signal = signals[source.key]
        if signal?.played == true || ranks[source.key] == 0 { score += 100 }
        if source.isSearchOnly || source.isSearchAggregator { score += 50 }
        // 主页源与播放成功同档：用户当前主站首波必在。
        if source.key == homeKey { score += 100 }
        if source.isQuickSearchEnabled { score += 30 }
        if let latencyMs = signal?.latencyMs {
            // 0 秒 +40、5 秒 +20、10 秒起 0。
            score += max(0, 40 - latencyMs / 250)
        } else {
            score += 10
        }
        return score
    }

    /// 把首波站（评分前 `searchFirstWaveCount` 名）提到队首，
    /// 其余站保持原序。网盘聚合/纯搜索站首波至多 3 站：
    /// 它们结果量大但上游扇出慢，堵满首波会重演交错排序
    /// 要防的「一类慢站占满窗口」。站数不超过首波数时
    /// 全部同批开跑，保持原序不重排。
    static func promoteSearchFirstWave(
        _ sources: [SourceBean], homeKey: String?,
        ranks: [String: Int] = [:],
        signals: [String: SourceSearchSignal] = [:]
    ) -> [SourceBean] {
        guard sources.count > searchFirstWaveCount else {
            return deprioritizeUnverified(sources, ranks: ranks)
        }
        let ranked = sources.enumerated().sorted { left, right in
            let leftScore = searchFirstWaveScore(
                left.element, homeKey: homeKey, ranks: ranks, signals: signals)
            let rightScore = searchFirstWaveScore(
                right.element, homeKey: homeKey, ranks: ranks, signals: signals)
            if leftScore != rightScore { return leftScore > rightScore }
            return left.offset < right.offset
        }
        var firstWave: [SourceBean] = []
        var panCount = 0
        for entry in ranked where firstWave.count < searchFirstWaveCount {
            let source = entry.element
            if source.isSearchOnly || source.isSearchAggregator {
                if panCount >= 3 { continue }
                panCount += 1
            }
            firstWave.append(source)
        }
        let firstWaveKeys = Set(firstWave.map(\.key))
        return firstWave + sources.filter { !firstWaveKeys.contains($0.key) }
    }

    /// 首波诊断描述：站名[依据]，依据=播（播放成功）/聚合/
    /// 主页/快（quickSearch）/耗时Xs 或 耗时未知。
    static func searchFirstWaveDescription(
        _ firstWave: [SourceBean], homeKey: String?,
        signals: [String: SourceSearchSignal]
    ) -> String {
        firstWave.map { source in
            var basis: [String] = []
            let signal = signals[source.key]
            if signal?.played == true { basis.append("播") }
            if source.isSearchOnly || source.isSearchAggregator { basis.append("聚合") }
            if source.key == homeKey { basis.append("主页") }
            if source.isQuickSearchEnabled { basis.append("快") }
            if let latencyMs = signal?.latencyMs {
                basis.append(String(format: "耗时%.1fs", latencyMs / 1000))
            } else {
                basis.append("耗时未知")
            }
            return "\(source.name)[\(basis.joined(separator: "+"))]"
        }.joined(separator: ",")
    }

    private static func panSearchPriority(_ source: SourceBean) -> Int {
        if source.key == SourceBean.cloudPanKey { return 0 }
        if source.key == SourceBean.kkPanSearchKey { return 1 }
        // TG搜/盘搜在其他壳结果靠前且快，排在普通网盘分享目录之前。
        if source.searchAggregatorKind == "tgsou" { return 2 }
        if source.searchAggregatorKind == "pansou" { return 3 }
        return 4
    }

    /// 单源搜索超时竞速：超时/失败都如实回传，不再一律吞成空结果。
    /// 超时从该源真正进车道开跑起算，Swift 侧排队等待不计入；
    /// Spider 车道与网关并发同为 8 路对齐，进车道即进网关执行。
    /// 不用 withTaskGroup：其作用域会等被取消的子任务真正结束才返回，
    /// 子任务若卡在不响应取消的等待里（网关单会话队列/门控排队），
    /// 超时形同虚设，整轮搜索无限转圈（二次搜索卡死真机报告）。
    /// 改非结构化竞速：先到者胜出立即返回，败者只发取消不等它收尾。
    private func searchWithTimeout(source: SourceBean, keyword: String) async -> SourceSearchResult {
        let race = SearchTimeoutRace()
        let startedAt = Date()
        let result = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                race.setContinuation(continuation)
                let searchTask = Task { [self] in
                    do {
                        race.finish(.success(try await search(sourceBean: source, keyword: keyword), source.name))
                    } catch is CancellationError {
                        race.finish(.failure("搜索已取消"))
                    } catch {
                        race.finish(.failure(error.localizedDescription))
                    }
                }
                let timeoutTask = Task {
                    do {
                        try await Task.sleep(nanoseconds: Self.searchTimeoutNanoseconds(for: source))
                    } catch {
                        return
                    }
                    race.finish(.timedOut)
                }
                race.attach(searchTask: searchTask, timeoutTask: timeoutTask)
            }
        } onCancel: {
            race.finish(.failure("搜索已取消"))
        }
        // 单站定性面包屑：失败/超时/慢成功记站名+耗时+条数。
        // 旧版只计数，TG搜搜不到时诊断里看不出是排队、超时、
        // 上游报错还是真空结果（2026-12-19 Arcane 对比）。
        let elapsed = Int(Date().timeIntervalSince(startedAt))
        switch result {
        // 聚合站（TG搜/盘搜）成功必记条数：旧口径快成功
        // 有结果不记，诊断里 TG搜未见无法区分没开跑/
        // 已成功/被取消；普通站仍只记慢成功与空结果。
        case .success(let videos, _) where elapsed >= 10
            || videos.isEmpty && source.type == 3
            || source.isSearchAggregator || source.isSearchOnly:
            CrashLogStore.breadcrumb(
                "搜索单站 \(source.name) 成功 \(videos.count)条 耗时\(elapsed)s")
        case .failure(let message) where message != "搜索已取消":
            CrashLogStore.breadcrumb(
                "搜索单站 \(source.name) 失败 耗时\(elapsed)s \(String(message.prefix(80)))")
        case .timedOut:
            CrashLogStore.breadcrumb(
                "搜索单站 \(source.name) 超时 耗时\(elapsed)s")
        default:
            break
        }
        return result
    }

    /// 超时竞速的先到者裁决：只 resume 一次，胜出即取消败者但不等待。
    private final class SearchTimeoutRace: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<SourceSearchResult, Never>?
        private var tasks: [Task<Void, Never>] = []
        private var finishedResult: SourceSearchResult?

        func setContinuation(_ continuation: CheckedContinuation<SourceSearchResult, Never>) {
            lock.lock()
            if let finishedResult {
                lock.unlock()
                continuation.resume(returning: finishedResult)
                return
            }
            self.continuation = continuation
            lock.unlock()
        }

        func attach(searchTask: Task<Void, Never>, timeoutTask: Task<Void, Never>) {
            lock.lock()
            if finishedResult != nil {
                lock.unlock()
                searchTask.cancel()
                timeoutTask.cancel()
                return
            }
            tasks = [searchTask, timeoutTask]
            lock.unlock()
        }

        func finish(_ result: SourceSearchResult) {
            lock.lock()
            guard finishedResult == nil else {
                lock.unlock()
                return
            }
            finishedResult = result
            let continuation = self.continuation
            self.continuation = nil
            let tasks = self.tasks
            self.tasks = []
            lock.unlock()
            tasks.forEach { $0.cancel() }
            continuation?.resume(returning: result)
        }
    }

    /// Spider 源走网关，搜索执行预算 40 秒（网关侧同下限）：网盘
    /// 聚合类蜘蛛上游偶有十几秒，预算留足避免排队+超时误杀；
    /// TG搜搜不到的真因是 config.tgsou 缺键抛错（见 catvod-runner
    /// 兼容配置），不是慢站掐断。普通 HTTP 源 12 秒不变。
    static func searchTimeoutNanoseconds(for source: SourceBean) -> UInt64 {
        (source.type == 3 || source.isSearchOnly) ? 40_000_000_000 : 12_000_000_000
    }

    /// type=3 剧集在播放前调用 Spider playerContent；其他类型保持原地址。
    func resolvePlayback(sourceBean: SourceBean, flag: String, episodeID: String) async throws -> SpiderPlaybackResult {
        if sourceBean.type == 3 {
            return try await SpiderGatewayService.shared.player(
                source: sourceBean,
                flag: flag,
                id: episodeID
            )
        }
        return SpiderPlaybackResult(url: episodeID, headers: [:], qualityOptions: [])
    }
    
    /// 对源返回结果做本地关键词过滤，规避部分接口返回推荐/无关内容。
    private func filterSearchResults(_ videos: [Movie.Video], keyword: String) -> [Movie.Video] {
        let tokens = keyword
            .split(whereSeparator: \.isWhitespace)
            .map { normalizeSearchText(String($0)) }
            .filter { !$0.isEmpty }
        
        guard !tokens.isEmpty else { return videos }
        
        return videos.filter { video in
            let searchableText = normalizeSearchText([
                video.name,
                video.note,
                video.actor,
                video.director,
                video.type,
                video.area,
                video.year
            ].joined(separator: " "))
            guard !searchableText.isEmpty else { return false }
            return tokens.allSatisfy { searchableText.contains($0) }
        }
    }
    
    private func normalizeSearchText(_ text: String) -> String {
        let folded = text.folding(
            options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
            locale: .current
        )
        let scalars = folded.unicodeScalars.filter { scalar in
            !CharacterSet.whitespacesAndNewlines.contains(scalar) &&
            !CharacterSet.punctuationCharacters.contains(scalar) &&
            !CharacterSet.symbols.contains(scalar)
        }
        return String(String.UnicodeScalarView(scalars)).lowercased()
    }
    
    // MARK: - Extend 解析
    
    /// 解析 extend 参数（对应 Android 端 getFixUrl）
    /// 如果 extend 是 HTTP URL，则下载其内容作为 extend 值
    /// 如果 extend 是普通字符串，则直接返回
    private func resolveExtend(_ extend: String) async -> String {
        guard !extend.isEmpty else { return "" }
        
        // 非 HTTP URL 直接返回
        guard extend.hasPrefix("http://") || extend.hasPrefix("https://") else {
            return extend
        }

        // TTL 内复用已下载的 extend 内容，避免重复网络请求
        if let cached = await ExtendContentCache.shared.cachedContent(for: extend) {
            return cached
        }

        // 从 HTTP URL 加载 extend 内容
        do {
            let content = try await network.getString(from: extend)
            let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
            // 如果内容过长（>2500），回退到使用原始 URL
            if trimmed.count > 2500 { return extend }
            await ExtendContentCache.shared.store(trimmed, for: extend)
            return trimmed
        } catch {
            return extend
        }
    }

    private func buildURL(base: String, queryItems: [URLQueryItem]) throws -> String {
        let trimmedBase = base.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: trimmedBase) else {
            throw SourceError.invalidApiUrl(base)
        }
        
        let mergedQueryItems = Self.mergingQueryItems(
            existing: components.queryItems ?? [],
            incoming: queryItems
        )
        components.queryItems = mergedQueryItems
        
        guard let url = components.url else {
            throw SourceError.invalidApiUrl(base)
        }
        return url.absoluteString
    }

    /// 请求参数覆盖配置 URL 中的同名默认值，避免产生 `ac=list&ac=class`。
    static func mergingQueryItems(
        existing: [URLQueryItem],
        incoming: [URLQueryItem]
    ) -> [URLQueryItem] {
        let replacedNames = Set(incoming.map(\.name))
        return existing.filter { !replacedNames.contains($0.name) } + incoming
    }
}

enum SourceError: LocalizedError {
    case emptyApi
    case parseError(String)
    case unsupportedType(String)
    case invalidApiUrl(String)
    
    var errorDescription: String? {
        switch self {
        case .emptyApi: return "接口地址为空"
        case .parseError(let msg): return "数据解析错误: \(msg)"
        case .unsupportedType(let type): return "暂不支持 \(type) 类型的数据源，请切换其他源"
        case .invalidApiUrl(let url):
            return "无效的接口地址: \(SensitiveURLRedactor.redact(url))"
        }
    }
}
