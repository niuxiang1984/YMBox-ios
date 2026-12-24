import Foundation

/// Spider Gateway 运行时连接（仅内置引擎；外部 Gateway
/// 设置入口已删除，用户 2026-12-12）。
enum SpiderGatewaySettings {
    private struct RuntimeGateway {
        let baseURL: String
        let token: String
    }

    private static let runtimeLock = NSLock()
    private nonisolated(unsafe) static var runtimeGateway: RuntimeGateway?

    static var connection: (baseURL: String, token: String) {
        runtimeLock.lock()
        let embeddedGateway = runtimeGateway
        runtimeLock.unlock()
        if let embeddedGateway {
            return (embeddedGateway.baseURL, embeddedGateway.token)
        }
        return ("", "")
    }

    static var baseURL: String {
        connection.baseURL
    }

    static var isConfigured: Bool {
        guard let url = URL(string: baseURL), let scheme = url.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }

    static var token: String {
        connection.token
    }

    static func useEmbeddedGateway(at value: String?, token: String? = nil) {
        let trimmedURL = value?
            .trimmingCharacters(in: CharacterSet(charactersIn: " /")) ?? ""
        let trimmedToken = token?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        runtimeLock.lock()
        if trimmedURL.isEmpty || trimmedToken.isEmpty {
            runtimeGateway = nil
        } else {
            runtimeGateway = RuntimeGateway(baseURL: trimmedURL, token: trimmedToken)
        }
        runtimeLock.unlock()
    }
}

struct SpiderPlaybackQualityOption: Equatable {
    let name: String
    let url: String
}

enum SpiderPlaybackNotice: String {
    case quarkOriginalSizeLimit = "quark-original-size-limit"

    var message: String {
        "夸克限制该文件的原画播放，已改用可用画质。"
    }
}

struct SpiderPlaybackResult: Equatable {
    let url: String
    let headers: [String: String]
    let qualityOptions: [SpiderPlaybackQualityOption]
    var subtitles: [SourceSubtitle] = []
    var notice: SpiderPlaybackNotice? = nil
    /// 解析侧诊断（如百度直链探活每形态状态/胜出形态），
    /// 进 AppDiagnosticStore 播放段；不含凭据（网关侧已打码）。
    var diagnostic: String? = nil
    /// 解析侧要求本地代理转发（百度探活全拒：AE 直连被拒，
    /// 改 127.0.0.1 代理带头+Range 转发）。
    var localProxy: Bool = false
    /// playerContent 返回的当前集/当前歌封面（如聚合音乐
    /// artwork）；音频模式与锁屏优先于详情 vod_pic。
    var artworkURL: URL? = nil
}

/// type=3 的远程执行客户端。响应体使用 Spider 标准 JSON。
final class SpiderGatewayService {
    static let shared = SpiderGatewayService()

    private let network = NetworkManager.shared
    /// 详情/播放/首页等高优先调用与搜索的准入门控（见 SpiderInvokePriorityGate）。
    private let priorityGate = SpiderInvokePriorityGate()
    private let healGate = EngineHealGate()
    /// 最近一次成功 prepare 的 bundle：心跳/前台自愈没有调用方
    /// bundle 时靠它走 restart 端点（旧版传 nil 只 ensureStarted，
    /// 线程活着时是空转，自愈假成功、队列永远不清）。
    private let bundleLock = NSLock()
    private var lastBundleURL: String?
    /// 最近一次引擎应答时刻：隔夜/长后台后首个请求先健康
    /// 检查，监听 socket 已死时先真重启再发请求，不再让
    /// 搜索/详情各自撞 cannotConnect 后才自愈（且旧自愈
    /// 连 restart 端点都够不着，永远救不回）。
    private var lastEngineOKAt: Date?
    /// 目录请求单飞：启动恢复与设置页/回前台心跳可能并发
    /// 撞冷启动目录，两份 catalog 同求值同一 bundle 是
    /// 启动期内存峰值与会话竞态来源（2026-12-19 刚进
    /// App 闪退，面包屑停在目录请求引擎）。同 bundle 共用
    /// 一份在途结果，不同 bundle 排队等前一份结束。
    private let catalogLock = NSLock()
    private var catalogInFlight: (id: UUID, bundle: String, task: Task<AppConfigData, Error>)?

    private init() {}

    private func rememberBundle(_ bundleURL: String?) {
        guard let bundleURL, !bundleURL.isEmpty,
              bundleURL != SourceBean.cloudPanBundleURL else { return }
        bundleLock.lock()
        lastBundleURL = bundleURL
        bundleLock.unlock()
    }

    private var rememberedBundle: String? {
        bundleLock.lock()
        defer { bundleLock.unlock() }
        return lastBundleURL
    }

    /// 接口切换后旧 bundle 不再是心跳/自愈的重启目标：
    /// JSON 接口不走 catalog，若不清掉，回前台心跳会把
    /// 上一个 CatVod 接口（如 luyett）重启回来顶掉新接口。
    func forgetRememberedBundle() {
        bundleLock.lock()
        lastBundleURL = nil
        bundleLock.unlock()
    }

    /// 站点是否属于当前接口。切换接口后旧搜索/详情的在途
    /// invoke 必须在这里拦下，否则网关会把旧 bundle 会话
    /// 复活、顶掉新接口（切换后新接口失效，2026-12-19）。
    /// 内置网盘聚合与配置未加载时放行。
    private func isCurrentSource(_ source: SourceBean) async -> Bool {
        if source.key == SourceBean.cloudPanKey
            || source.key == SourceBean.kkPanSearchKey {
            return true
        }
        let sources = await MainActor.run { ApiConfig.shared.sourceBeanList }
        if sources.isEmpty { return true }
        return sources.contains {
            $0.key == source.key && $0.api == source.api
                && $0.jar == source.jar && $0.ext == source.ext
        }
    }

    static func isCatVodBundleURL(_ value: String) -> Bool {
        // 本地导入相对标识 local-bundle://<名>.js?sha256=…，
        // 加载时按当前容器拼路径，不存绝对路径。文件名在
        // authority 位，URL 解析口径不稳，先按标识解析。
        if LocalBundleStore.isLocalReference(value) { return true }
        guard let url = URL(string: value) else { return false }
        let scheme = url.scheme?.lowercased() ?? ""
        let path = url.path.lowercased()
        // 本地猫源包 file://...js|.zip（旧记录形态）。
        if scheme == "file" {
            return path.hasSuffix(".js") || path.hasSuffix(".zip")
        }
        guard ["http", "https"].contains(scheme) else {
            return false
        }
        return path.hasSuffix(".js") || path.hasSuffix(".js.md5")
    }

    func catalog(bundleURL: String) async throws -> AppConfigData {
        catalogLock.lock()
        if let inFlight = catalogInFlight {
            catalogLock.unlock()
            if inFlight.bundle == bundleURL {
                CrashLogStore.breadcrumb("猫源目录复用在途请求")
                return try await inFlight.task.value
            }
            CrashLogStore.breadcrumb("猫源目录等待在途请求")
            _ = try? await inFlight.task.value
            catalogLock.lock()
            if catalogInFlight?.id == inFlight.id {
                catalogInFlight = nil
            }
            catalogLock.unlock()
            return try await catalog(bundleURL: bundleURL)
        }
        let task = Task { try await self.performCatalog(bundleURL: bundleURL) }
        let catalogID = UUID()
        catalogInFlight = (catalogID, bundleURL, task)
        catalogLock.unlock()
        defer {
            catalogLock.lock()
            if catalogInFlight?.id == catalogID {
                catalogInFlight = nil
            }
            catalogLock.unlock()
        }
        return try await task.value
    }

    private var isCatalogInFlight: Bool {
        catalogLock.lock()
        defer { catalogLock.unlock() }
        return catalogInFlight != nil
    }

    private func performCatalog(bundleURL: String) async throws -> AppConfigData {
        CrashLogStore.breadcrumb("猫源目录开始")
        // 本地包相对标识先落当前容器（命名文件缺失时 SHA
        // 副本恢复）；请求仍传相对标识，站点 jar 不带绝对路径。
        LocalBundleStore.prepareForLoading(bundleURL)
        CrashLogStore.breadcrumb("猫源目录拉起引擎")
        try await prepareGatewayIfNeeded(
            bundleURL: bundleURL,
            replacingBundleAllowlist: true
        )
        CrashLogStore.breadcrumb("猫源目录引擎就绪")
        guard SpiderGatewaySettings.isConfigured else { throw SpiderGatewayError.notConfigured }
        let connection = SpiderGatewaySettings.connection
        let endpoint = connection.baseURL + "/v1/catvod/catalog"
        let headers = connection.token.isEmpty
            ? nil
            : ["Authorization": "Bearer \(connection.token)"]
        CrashLogStore.breadcrumb("猫源目录请求引擎")
        let response: String
        do {
            response = try await catalogRequest(
                endpoint: endpoint, bundleURL: bundleURL,
                headers: headers)
        } catch NetworkError.serverError(_, let message) {
            throw SpiderGatewayError.remote(message)
        }
        CrashLogStore.breadcrumb("猫源目录响应 \(response.utf8.count / 1024)KB")
        guard let data = response.data(using: .utf8),
              let config = try? JSONDecoder().decode(AppConfigData.self, from: data),
              config.hasUsableContent else {
            CrashLogStore.breadcrumb("猫源目录响应解码失败")
            throw SpiderGatewayError.invalidResponse
        }
        CrashLogStore.breadcrumb("猫源目录完成 站数\(config.sites?.count ?? 0)")
        return config
    }

    /// 目录请求：看门狗按网关冷启动预算放宽（求值/start +
    /// /config 45 秒 + 网关暖会话重试一次），旧 40 秒会在
    /// 网关重试成功前先掐断报接口加载失败。回前台监听重建
    /// 竞态的连接类错误自动重试一次（重新 prepare 拿新端口），
    /// 不再直接落错误页；网关已明确返回的超时不重试（已等满
    /// 预算且网关内部已重试过）。
    private func catalogRequest(
        endpoint: String, bundleURL: String,
        headers: [String: String]?
    ) async throws -> String {
        do {
            return try await network.postJSON(
                to: endpoint,
                body: CatVodCatalogRequest(bundle: bundleURL),
                headers: headers,
                maxRetries: 0,
                longTimeout: true,
                watchdogSeconds: 150
            )
        } catch let error as URLError where [
            .cannotConnectToHost, .networkConnectionLost,
        ].contains(error.code) {
            CrashLogStore.breadcrumb("猫源目录连接失败自动重试")
            try await Task.sleep(nanoseconds: 600_000_000)
            try await prepareGatewayIfNeeded(bundleURL: bundleURL)
            let connection = SpiderGatewaySettings.connection
            return try await network.postJSON(
                to: connection.baseURL + "/v1/catvod/catalog",
                body: CatVodCatalogRequest(bundle: bundleURL),
                headers: connection.token.isEmpty
                    ? nil
                    : ["Authorization": "Bearer \(connection.token)"],
                maxRetries: 0,
                longTimeout: true,
                watchdogSeconds: 150
            )
        }
    }

    struct ConfigCenterStatus: Decodable {
        let listening: Bool
        let host: String?
        let port: Int?
        let error: String?
        let degraded: Bool?
    }

    /// 进配置页前确保引擎 /website 真正监听：降级会话（监听被关）
    /// 会带监听重启，监听失败带具体错误返回供页面显示。
    func ensureConfigCenterListening(bundleURL: String) async throws -> ConfigCenterStatus {
        LocalBundleStore.prepareForLoading(bundleURL)
        try await prepareGatewayIfNeeded(bundleURL: bundleURL)
        guard SpiderGatewaySettings.isConfigured else { throw SpiderGatewayError.notConfigured }
        let connection = SpiderGatewaySettings.connection
        let headers = connection.token.isEmpty
            ? nil
            : ["Authorization": "Bearer \(connection.token)"]
        let response: String
        do {
            response = try await network.postJSON(
                to: connection.baseURL + "/v1/catvod/config-center",
                body: CatVodCatalogRequest(bundle: bundleURL),
                headers: headers,
                maxRetries: 0,
                longTimeout: true
            )
        } catch NetworkError.serverError(_, let message) {
            throw SpiderGatewayError.remote(message)
        }
        guard let data = response.data(using: .utf8),
              let status = try? JSONDecoder().decode(ConfigCenterStatus.self, from: data) else {
            throw SpiderGatewayError.invalidResponse
        }
        return status
    }

    func home(source: SourceBean) async throws -> (sorts: [MovieSort.SortData], homeVideos: [Movie.Video]) {
        let object = try await invoke(source: source, action: "home", arguments: [
            "filter": .bool(true)
        ])
        let sorts = parseSorts(object)
        var videos = parseVideos(object, sourceKey: source.key)
        CrashLogStore.breadcrumb(
            "蜘蛛home 站\(source.name) 分类\(sorts.count) 列表\(videos.count)"
            + (videos.isEmpty ? " 原始[\(Self.rawShape(object))]" : ""))
        // CatVod 协议 homeContent 只回 class/filters、列表走
        // homeVideoContent 的蜘蛛不少（网盘聚合站即此类），
        // 其它壳 home 后必调 homeVod，我们此前从不调，首页
        // 列表恒空。列表为空时补调一次；无此路由的蜘蛛回
        // 404/空，静默忽略不拖垮 home 本身。
        if videos.isEmpty {
            // 8 秒上限：homeVod 慢/挂不能拖垮已有分类的 home。
            let vodObject = await withTaskGroup(of: [String: Any]?.self) { group in
                group.addTask { try? await self.invoke(source: source, action: "homeVod", arguments: [:]) }
                group.addTask {
                    try? await Task.sleep(nanoseconds: 8_000_000_000)
                    return nil
                }
                let first = await group.next() ?? nil
                group.cancelAll()
                return first
            }
            if let vodObject {
                videos = parseVideos(vodObject, sourceKey: source.key)
                CrashLogStore.breadcrumb(
                    "蜘蛛homeVod 站\(source.name) 列表\(videos.count)")
            }
        }
        return (sorts, videos)
    }

    func category(
        source: SourceBean,
        tid: String,
        page: Int,
        filters: [String: String]?
    ) async throws -> [Movie.Video] {
        let extend = (filters ?? [:]).mapValues(AnyCodableValue.string)
        // filter 恒 true（与 home 同口径）：它是「回不回筛选
        // 声明」，不是站点 filterable 属性。旧版传站点标记，
        // filterable=0 的网盘聚合站收到 filter=false，部分
        // 蜘蛛模板据此直接回空列表（2026-12-20 玩偶/木偶/
        // 二小/至臻分区暂无内容、Arcane 同站有内容）。
        // 多回一份 filters 声明无害，parseVideos 不读它。
        let object = try await invoke(source: source, action: "category", arguments: [
            "tid": .string(tid),
            "page": .string(String(page)),
            "filter": .bool(true),
            "extend": .dict(extend)
        ])
        let videos = parseVideos(object, sourceKey: source.key)
        CrashLogStore.breadcrumb(
            "蜘蛛category 站\(source.name) tid=\(tid) 页\(page) "
            + "extend键\((filters ?? [:]).keys.sorted().joined(separator: ",")) "
            + "列表\(videos.count)"
            + (videos.isEmpty ? " 原始[\(Self.rawShape(object))]" : ""))
        return videos
    }

    func detail(source: SourceBean, id: String, verifyResource: Bool = false) async throws -> VodInfo? {
        let object = try await invoke(source: source, action: "detail", arguments: [
            "ids": .array([.string(id)]),
            "verifyResource": .bool(verifyResource)
        ])
        // detail 形态：协议 list[0]；聚合蜘蛛偶直接回
        // vod 对象本身或 data 包裹，只认 list 时整条
        // 详情丢弃显示无内容。
        let first = (object["list"] as? [[String: Any]])?.first
            ?? ((object["data"] as? [String: Any])?["list"] as? [[String: Any]])?.first
            ?? (object["vod_id"] != nil ? object : nil)
        guard let first,
              let data = try? JSONSerialization.data(withJSONObject: first),
              var video = try? JSONDecoder().decode(Movie.Video.self, from: data) else {
            CrashLogStore.breadcrumb(
                "蜘蛛detail空 站\(source.name) 原始[\(Self.rawShape(object))]")
            return nil
        }
        video.sourceKey = source.key
        let playFrom = VodInfo.playField(
            in: first, keys: ["vod_play_from", "vod_play_froms", "play_from"])
        let playURL = VodInfo.playField(
            in: first, keys: ["vod_play_url", "vod_play_urls", "play_url"])
        let info = VodInfo.from(video: video, playFrom: playFrom, playUrl: playURL)
        if info.playFlags.isEmpty {
            // 只记形态不记地址：下份诊断能分清是蜘蛛
            // 回空、字段变体还是集段解析丢弃。
            CrashLogStore.breadcrumb(
                "蜘蛛detail无集 站\(source.name) 键\(first.keys.sorted().joined(separator: ",")) "
                + "from长\(playFrom.count) url长\(playURL.count) id长\(id.count)")
        }
        return info
    }

    func search(source: SourceBean, keyword: String, page: Int = 1) async throws -> [Movie.Video] {
        // quick 是搜索模式不是站点属性：全站搜/换源搜都是完整搜索
        // 必须传 false。旧版传站点 quickSearch 标记，quickSearch=1
        // 的站收到 quick=true 按快搜口径直接回空/只回少量（CatVod
        // 蜘蛛 search(wd, quick, pg) 常见 if(quick) return 空），
        // 同接口 Arcane 全站搜几百条多站有结果，我们只剩少数站
        // 有结果（2026-12-20 云初令 173 条/11 站 vs Arcane 689）。
        // quickSearch 标记只用于调度排序与快搜资格，不进 payload。
        let object = try await invoke(source: source, action: "search", arguments: [
            "keyword": .string(keyword),
            "quick": .bool(false),
            "page": .string(String(page))
        ])
        let videos = parseVideos(object, sourceKey: source.key)
        if videos.isEmpty {
            CrashLogStore.breadcrumb(
                "蜘蛛search空 站\(source.name) 原始[\(Self.rawShape(object))]")
        }
        return videos
    }

    func player(source: SourceBean, flag: String, id: String, verifyResource: Bool = false) async throws -> SpiderPlaybackResult {
        // vipFlags 对齐 Android PlayLoader：配置顶层 flags 原样
        // 传给 playerContent，蜘蛛据此决定 VIP 线路是否走解析；
        // 此前传空数组，VIP 线路可能返回未解析/防盗链地址。
        let vipFlags = await MainActor.run { ApiConfig.shared.vipFlags }
        let object = try await invoke(source: source, action: "player", arguments: [
            "flag": .string(flag),
            "id": .string(id),
            "vipFlags": .array(vipFlags.map(AnyCodableValue.string)),
            "verifyResource": .bool(verifyResource)
        ])
        if object["verification"] as? String == "needs-playback" {
            throw SpiderGatewayError.playbackVerificationRequired
        }
        let parse = flexibleInt(object["parse"])
        let jx = flexibleInt(object["jx"])
        guard parse != 1, jx != 1 else { throw SpiderGatewayError.parseNotSupported }

        let url = Self.normalizedPlaybackURL(from: object)
        guard !url.isEmpty else {
            throw SpiderGatewayError.emptyPlayerURL
        }
        // 请求头全形态（对齐 Android SourceHelper.extractPlayHeaders
        // + mergeSiteHeaders）：header/headers 对象或 JSON 字符串、
        // 顶层 user-agent/referer/cookie、配置站点 header 补齐。
        // 此前只认 header 对象且值须全 String，任一形态不符整表
        // 丢弃，真机诊断 UA无/Ref无/Cookie无 即此。
        let headers = Self.playbackHeaders(from: object, siteHeader: source.header)
        return SpiderPlaybackResult(
            url: url,
            headers: headers,
            qualityOptions: Self.playbackQualityOptions(from: object),
            subtitles: SourceSubtitleParser.parse(from: object, mediaURL: URL(string: url),
                                            mediaHeaders: headers),
            notice: Self.playbackNotice(from: object),
            diagnostic: Self.playbackDiagnostic(from: object),
            localProxy: Self.playbackLocalProxy(from: object),
            artworkURL: Self.playbackArtworkURL(from: object)
        )
    }

    /// 当前集封面：artwork 字符串，或 {url/pic/image} 对象；
    /// 只认 http(s)，空/相对地址视为无（回退详情海报）。
    static func playbackArtworkURL(from object: [String: Any]) -> URL? {
        func url(_ raw: String?) -> URL? {
            guard var value = raw?.trimmingCharacters(
                in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
            if value.hasPrefix("//") { value = "https:" + value }
            guard let parsed = URL(string: value),
                  ["http", "https"].contains(parsed.scheme?.lowercased() ?? "")
            else { return nil }
            return parsed
        }
        if let string = object["artwork"] as? String { return url(string) }
        if let dict = object["artwork"] as? [String: Any] {
            for key in ["url", "pic", "image", "src"] {
                if let found = url(dict[key] as? String) { return found }
            }
        }
        return nil
    }

    /// 播放地址规范化（对齐 Android normalizePlayerResult）：
    /// url 数组为 [名称, 地址, 名称, 地址...] 成对形态，取首个
    /// http(s) 地址而非首元素（名称）；// 补 http:；video://
    /// 剥前缀；字符串形态的 JSON 数组同样展开。
    static func normalizedPlaybackURL(from object: [String: Any]) -> String {
        func clean(_ raw: String) -> String {
            var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if value.hasPrefix("//") { value = "http:" + value }
            if value.hasPrefix("video://") { value = String(value.dropFirst(8)) }
            // TVBox 风格 url|headers 后缀：KSPlayer 不解析，
            // 剥掉竖线后段（头已由 header 字段透传）。
            if let pipe = value.firstIndex(of: "|"),
               value[..<pipe].contains("://") {
                value = String(value[..<pipe])
            }
            return value
        }
        func pick(_ values: [String]) -> String {
            let cleaned = values.map(clean).filter { !$0.isEmpty }
            return cleaned.first(where: {
                $0.hasPrefix("http://") || $0.hasPrefix("https://")
                    || $0.hasPrefix("proxy://") || $0.hasPrefix("file://")
            }) ?? cleaned.first ?? ""
        }
        if let string = object["url"] as? String {
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("["), trimmed.hasSuffix("]"),
               let data = trimmed.data(using: .utf8),
               let array = try? JSONSerialization.jsonObject(with: data) as? [Any] {
                return pick(array.compactMap { $0 as? String })
            }
            return clean(trimmed)
        }
        if let values = object["url"] as? [Any] {
            return pick(values.compactMap { $0 as? String })
        }
        return ""
    }

    /// 解析结果请求头全形态合并：header + headers（后者覆盖
    /// 同名不分大小写）、顶层 user-agent/referer/cookie，
    /// 最后配置站点 header 补缺（解析头优先，Android 同口径）。
    static func playbackHeaders(from object: [String: Any],
                                siteHeader: [String: String] = [:]) -> [String: String] {
        var headers: [String: String] = [:]
        func merge(_ values: [String: String], overwrite: Bool) {
            for (name, value) in values {
                let existing = headers.keys.first {
                    $0.caseInsensitiveCompare(name) == .orderedSame
                }
                if let existing {
                    if overwrite {
                        headers.removeValue(forKey: existing)
                        headers[name] = value
                    }
                } else {
                    headers[name] = value
                }
            }
        }
        merge(sanitizedHeaders(object["header"]), overwrite: true)
        merge(sanitizedHeaders(object["headers"]), overwrite: true)
        for (field, name) in [("user-agent", "User-Agent"),
                              ("referer", "Referer"),
                              ("referrer", "Referer"),
                              ("cookie", "Cookie")] {
            if let value = object[field] as? String,
               !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                merge([name: value.trimmingCharacters(in: .whitespacesAndNewlines)],
                      overwrite: false)
            }
        }
        merge(sanitizedHeaders(siteHeader), overwrite: false)
        return headers
    }

    static func playbackNotice(from object: [String: Any]) -> SpiderPlaybackNotice? {
        guard let value = object["playbackNotice"] as? String else { return nil }
        return SpiderPlaybackNotice(rawValue: value)
    }

    /// 解析诊断透传：限长、去控制字符（防任意蜘蛛塞长串/
    /// 换行伪造诊断段）；网关侧已保证不含 token/Cookie。
    static func playbackDiagnostic(from object: [String: Any]) -> String? {
        guard let value = object["diagnostic"] as? String else { return nil }
        let cleaned = value.unicodeScalars
            .filter { !CharacterSet.controlCharacters.contains($0) }
            .map(String.init).joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        return String(cleaned.prefix(600))
    }

    static func playbackLocalProxy(from object: [String: Any]) -> Bool {
        if let value = object["localProxy"] as? Bool { return value }
        if let value = object["localProxy"] as? NSNumber {
            return value.boolValue
        }
        return false
    }

    static func playbackQualityOptions(from object: [String: Any]) -> [SpiderPlaybackQualityOption] {
        guard let values = object["qualityOptions"] as? [[String: Any]] else { return [] }
        var seenURLs = Set<String>()
        return values.compactMap { value in
            guard let name = (value["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !name.isEmpty,
                  let url = (value["url"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !url.isEmpty,
                  seenURLs.insert(url).inserted else {
                return nil
            }
            return SpiderPlaybackQualityOption(name: name, url: url)
        }
    }

    private func invoke(
        source: SourceBean,
        action: String,
        arguments: [String: AnyCodableValue]
    ) async throws -> [String: Any] {
        guard source.api.hasPrefix("csp_") || source.api.hasPrefix("/spider/") else {
            throw SpiderGatewayError.unsupportedAPI(source.api)
        }
        guard let jar = source.jar, !jar.isEmpty else { throw SpiderGatewayError.missingJar }
        guard await isCurrentSource(source) else {
            throw SpiderGatewayError.remote("接口已切换，旧站点请求已取消")
        }
        // 入口捕获接口身份：排队/自愈期间切接口时旧请求
        // 不许带新 configId+新 cookie 跑旧站源。
        let capturedConfigId = ApiConfig.mirroredCurrentConfigId
        // 搜索为低优先：有详情/播放/首页调用在途时，新搜索先在 Swift 侧排队，
        // 不再往单会话引擎里塞请求饿死详情；已发出的搜索无法抢占，只能等其超时/完成。
        let isHighPriority = action != "search"
        // 排队看门狗：高优先假死时搜索不再无限排队，20 秒
        // 超时报错可重试（取消挂起等待）。
        if isHighPriority {
            try await priorityGate.acquire(isHighPriority: true)
        } else {
            try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { [priorityGate] in
                try await priorityGate.acquire(isHighPriority: false)
            }
            group.addTask {
                try await Task.sleep(nanoseconds: 20_000_000_000)
                throw URLError(.timedOut)
            }
            _ = try await group.next()
            group.cancelAll()
            }
        }
        defer { priorityGate.release(isHighPriority: isHighPriority) }
        LocalBundleStore.prepareForLoading(jar)
#if os(iOS)
        let connection: (baseURL: String, token: String)
        if source.api.hasPrefix("csp_") {
            // Android JAR 无内置运行环境，外部 Gateway 入口已删。
            throw SpiderGatewayError.androidJarOnMobile
        } else {
            try await prepareGatewayIfNeeded(bundleURL: jar)
            connection = SpiderGatewaySettings.connection
        }
#else
        try await prepareGatewayIfNeeded(bundleURL: jar)
        guard SpiderGatewaySettings.isConfigured else { throw SpiderGatewayError.notConfigured }
        let connection = SpiderGatewaySettings.connection
#endif

        // 请求前健康检查：距上次引擎应答超过 90 秒（隔夜
        // 后台/长挂起）先探活，死了先真重启再发本请求。
        // 并发首批共用 healGate 一次探活/重启。
        if action != "player", engineStale {
            _ = await healGate.heal { [self] in
                if await self.engineHealth().ok {
                    self.markEngineOK()
                    return true
                }
                return await self.restartEngineSession(bundleURL: jar)
            }
        }

        guard ApiConfig.mirroredCurrentConfigId == capturedConfigId else {
            throw SpiderGatewayError.remote("接口已切换，旧站点请求已取消")
        }
        let request = SpiderInvokeRequest(
            version: 1,
            action: action,
            site: .init(
                key: source.key,
                api: source.api,
                jar: jar,
                ext: source.ext ?? "",
                quickSearch: source.isQuickSearchEnabled
            ),
            arguments: .dict(arguments),
            configId: capturedConfigId,
            committedConfigId: ApiConfig.mirroredCommittedConfigId,
            allowCrossWarehouseRescue:
                CloudDriveCredentialStore.crossWarehouseRescueEnabled,
            cloudConfig: CloudDriveCredentialStore.gatewayValues(
                for: capturedConfigId)
        )
        // 预检重启可能换了监听端口，连接信息重读。
        let liveConnection = SpiderGatewaySettings.connection.baseURL.isEmpty
            ? connection : SpiderGatewaySettings.connection
        let endpoint = liveConnection.baseURL + "/v1/spider/invoke"
        let headers = liveConnection.token.isEmpty
            ? nil
            : ["Authorization": "Bearer \(liveConnection.token)"]
        let response: String
        do {
            response = try await network.postJSON(
                to: endpoint,
                body: request,
                headers: headers,
                maxRetries: 0,
                longTimeout: true
            )
        } catch NetworkError.serverError(_, let message) {
            throw SpiderGatewayError.remote(message)
        } catch let error as URLError where [
            .cannotConnectToHost, .networkConnectionLost, .timedOut,
        ].contains(error.code) {
            // 引擎断连自愈：连不上（worker 崩溃/会话被杀）直接
            // 自愈；超时先看心跳——队列堵死（陈旧 invoke 积压）
            // 时详情/首页也只报 timedOut，旧版只认连不上，看门狗
            // 永远救不回，只能杀 App。心跳健康且队列低才是单站
            // 慢，不重启。并发断连共用一次自愈（旧版每站各重试
            // 两次，93 站搜索中途断连即重试风暴把刚拉起的引擎
            // 再压死，剩余站全 Could not connect）。播放不重试
            // 防重复消费一次性地址；搜索超时不自愈（单站慢常态，
            // 批间心跳兜底）。
            // player 解析连不上网关（回前台监听死）同样自愈
            // 重试一次：地址尚未发出，无一次性地址重复消费；
            // 旧版排除 player 导致解析连环失败触发自动换线
            // （2026-12-20 后台133s回前台，夸克→极速→百度
            // 连环换线，心跳5秒后才修复）。超时仍不重试。
            if action == "player", error.code == .timedOut {
                throw error
            }
            if error.code == .timedOut {
                guard isHighPriority else { throw error }
                let health = await engineHealth()
                guard !health.ok || health.queuedInvokes > 12 else { throw error }
            }
            let healed = await healGate.heal { [self] in
                await self.restartEngineSession(bundleURL: jar)
            }
            guard healed else { throw error }
            let healedConnection = SpiderGatewaySettings.connection
            response = try await network.postJSON(
                to: healedConnection.baseURL + "/v1/spider/invoke",
                body: request,
                headers: healedConnection.token.isEmpty
                    ? nil : ["Authorization": "Bearer \(healedConnection.token)"],
                maxRetries: 0,
                longTimeout: true
            )
        }
        markEngineOK()
        guard let data = response.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw SpiderGatewayError.invalidResponse
        }
        if let message = object["message"] as? String, object["code"] != nil {
            throw SpiderGatewayError.remote(message)
        }
        return object
    }

    /// 引擎心跳：GET /health 2 秒内应答且队列不堵即健康；
    /// 不应答或排队 invoke 积压（陈旧请求堵死单 worker）走
    /// 共用自愈。搜索分批批间、回前台时调用。
    func heartbeatOrHeal() async {
        // 冷启动目录求值期间事件循环忙，/health 迟答不等于
        // 引擎死了；此时 repair/restart 会与目录会话竞态。
        guard !isCatalogInFlight else {
            CrashLogStore.breadcrumb("引擎心跳跳过 目录在途")
            return
        }
        var health = await engineHealth()
        guard health.configured else { return }
        if !health.ok {
            // 回前台 resume 重监听可能还没落地（JS 轮询
            // 0.5 秒一拍 + bundle 监听重建），首探连不上
            // 不等于引擎死。隔 2.5 秒复查一次，仍死才
            // 自愈，避免 repair 与 resume 双路重建竞态
            // （2026-12-19 暂停熄屏唤醒闪退）。
            CrashLogStore.breadcrumb("引擎心跳首探失败 复查中")
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            health = await engineHealth()
            if health.ok {
                CrashLogStore.breadcrumb("引擎心跳复查恢复")
            }
        }
        if health.ok, health.queuedInvokes <= 12 { return }
        CrashLogStore.breadcrumb(
            "引擎心跳自愈 ok=\(health.ok) 队列=\(health.queuedInvokes)")
        _ = await healGate.heal { [self] in
            await self.restartEngineSession(bundleURL: nil)
        }
    }

    private func engineHealth() async -> (configured: Bool, ok: Bool, queuedInvokes: Int) {
        let connection = SpiderGatewaySettings.connection
        guard !connection.baseURL.isEmpty,
              let url = URL(string: connection.baseURL + "/health") else {
            return (false, false, 0)
        }
        var request = URLRequest(url: url, timeoutInterval: 2)
        // 回环请求不用连接池复用：后台挂起后池中半开 socket
        // 会让首个请求假死到超时。
        request.setValue("close", forHTTPHeaderField: "Connection")
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 2
        config.waitsForConnectivity = false
        guard let data = try? await URLSession(configuration: config).data(for: request).0,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["status"] as? String == "ok" else {
            return (true, false, 0)
        }
        let catVod = object["catVod"] as? [String: Any]
        let queued = (catVod?["queuedInvokes"] as? NSNumber)?.intValue ?? 0
        return (true, true, queued)
    }

    /// 重启引擎 CatVod 会话：优先网关 restart 端点（只换
    /// worker 会话、清陈旧队列，配置中心凭据在持久目录不丢）；
    /// 网关本身连不上时退回 ensureStarted 拉起。成功与否以
    /// 重启后 /health 实测为准——旧版 ensureStarted 线程活着
    /// 时直接返回陈旧 URL 且报成功，自愈假成功后重试照样死。
    private var engineStale: Bool {
        bundleLock.lock()
        defer { bundleLock.unlock() }
        guard let lastEngineOKAt else { return true }
        return Date().timeIntervalSince(lastEngineOKAt) > 90
    }

    private func markEngineOK() {
        bundleLock.lock()
        lastEngineOKAt = Date()
        bundleLock.unlock()
    }

    private func restartEngineSession(bundleURL: String?) async -> Bool {
        guard !isCatalogInFlight else {
            CrashLogStore.breadcrumb("引擎自愈跳过 目录在途")
            return false
        }
        let bundle = bundleURL ?? rememberedBundle
        // ReelFlow 式监听修复优先：健康检查连不上多半是后台
        // 挂起杀了 loopback socket、引擎与接口包状态还活着。
        // 先经原生桥只重建监听（不重加载接口包、不清状态），
        // 恢复即止；修不好才走下面的会话重启。
        #if os(iOS)
        if !(await engineHealth().ok) {
            MobileSpiderGateway.shared.requestLifecycle("repair")
            let repairDeadline = Date().addingTimeInterval(6)
            while Date() < repairDeadline {
                try? await prepareGatewayIfNeeded(bundleURL: bundle)
                if await engineHealth().ok {
                    markEngineOK()
                    CrashLogStore.breadcrumb("网关监听修复恢复")
                    return true
                }
                try? await Task.sleep(nanoseconds: 400_000_000)
            }
        }
        #endif
        if let bundle {
            do {
                try await prepareGatewayIfNeeded(bundleURL: bundle)
                let connection = SpiderGatewaySettings.connection
                _ = try await network.postJSON(
                    to: connection.baseURL + "/v1/catvod/restart",
                    body: CatVodCatalogRequest(bundle: bundle),
                    headers: connection.token.isEmpty
                        ? nil : ["Authorization": "Bearer \(connection.token)"],
                    maxRetries: 0,
                    longTimeout: true
                )
                if await engineHealth().ok {
                    markEngineOK()
                    return true
                }
            } catch {
                // 监听已死时 restart 端点本身连不上，走原生信号真重启。
            }
        }
        // 兜底：通知 JS 重建监听（HTTP 通道已死，只能走
        // 原生桥），轮询健康直到恢复（命令轮询 0.5 秒一拍，
        // 含重监听预留 15 秒）。会话状态仍保留。
        #if os(iOS)
        MobileSpiderGateway.shared.requestEngineRestart()
        #endif
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            try? await prepareGatewayIfNeeded(bundleURL: bundle)
            if await engineHealth().ok {
                markEngineOK()
                return true
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        return false
    }

    private func prepareGatewayIfNeeded(
        bundleURL: String? = nil,
        replacingBundleAllowlist: Bool = false
    ) async throws {
        rememberBundle(bundleURL)
#if os(macOS)
        _ = try await EmbeddedSpiderGateway.shared.ensureStarted(
            allowedBundleURL: bundleURL,
            replacingAllowlist: replacingBundleAllowlist
        )
#elseif os(iOS)
        _ = try await MobileSpiderGateway.shared.ensureStarted(
            allowedBundleURL: bundleURL,
            replacingAllowlist: replacingBundleAllowlist
        )
#endif
    }

    /// 回包原始形态（诊断）：区分蜘蛛真回空 vs 字段形态没认出
    /// 被解析丢弃。只记键名与各候选数组条数、code/msg 前缀，
    /// 不记内容本身。
    static func rawShape(_ object: [String: Any]) -> String {
        func count(_ value: Any?) -> Int? {
            if let array = value as? [Any] { return array.count }
            if let dict = value as? [String: Any] {
                if let nested = dict["list"] as? [Any] { return nested.count }
                if let nested = dict["vod_list"] as? [Any] { return nested.count }
                return dict.count
            }
            return nil
        }
        var parts = ["键\(object.keys.sorted().joined(separator: ","))"]
        for key in ["list", "vod_list", "data", "results", "class", "categories"] {
            if let n = count(object[key]) { parts.append("\(key)\(n)") }
        }
        if let code = object["code"] { parts.append("code=\(code)") }
        let message = (object["msg"] as? String) ?? (object["message"] as? String) ?? ""
        if !message.isEmpty { parts.append("msg=\(String(message.prefix(60)))") }
        return parts.joined(separator: " ")
    }

    private func parseSorts(_ object: [String: Any]) -> [MovieSort.SortData] {
        // class 是协议字段；个别蜘蛛回 categories/type 数组，
        // 只认 class 时分类整表丢弃、首页只剩推荐分区。
        let values = (object["class"] as? [[String: Any]])
            ?? (object["categories"] as? [[String: Any]])
            ?? (object["type"] as? [[String: Any]])
            ?? []
        guard !values.isEmpty else { return [] }
        return SourceService.categoriesWithFilters(
            SourceService.leafCategories(from: values),
            object: object,
            parentIDs: SourceService.parentIDs(from: values)
        )
    }

    private func parseVideos(_ object: [String: Any], sourceKey: String) -> [Movie.Video] {
        // 协议字段 list；vod_list/data/results 与 data.list
        // 嵌套形态在部分蜘蛛/聚合站出现，只认 list 时整站
        // 结果被丢弃表现为回空（2026-12-20 搜索少站排查）。
        func dicts(_ value: Any?) -> [[String: Any]]? {
            if let array = value as? [[String: Any]] { return array }
            if let dict = value as? [String: Any] {
                if let nested = dict["list"] as? [[String: Any]] { return nested }
                if let nested = dict["vod_list"] as? [[String: Any]] { return nested }
                let values = dict.values.compactMap { $0 as? [String: Any] }
                return values.isEmpty ? nil : values
            }
            return nil
        }
        guard let values = dicts(object["list"])
            ?? dicts(object["vod_list"])
            ?? dicts(object["data"])
            ?? dicts(object["results"]) else { return [] }
        // 先截断再逐条重序列化解码：单站异常返回上万条时，
        // 5 路 spider 并发全量解析是内存/CPU 峰值（HTTP 路径
        // 已有同口径 1000 截断，spider 路径此前漏了）。
        return values.prefix(1000).compactMap { item in
            guard let data = try? JSONSerialization.data(withJSONObject: item),
                  var video = try? JSONDecoder().decode(Movie.Video.self, from: data) else { return nil }
            video.sourceKey = sourceKey
            return video
        }
    }

    private func flexibleInt(_ value: Any?) -> Int {
        if let value = value as? Int { return value }
        if let value = value as? NSNumber { return value.intValue }
        if let value = value as? String { return Int(value) ?? 0 }
        return 0
    }

    /// 请求头值全形态：对象（值任意标量转字符串）、JSON
    /// 字符串、[名称, 值, ...] 成对数组、[[名称, 值], ...]。
    /// Android appendJsonHeaders 认对象与 JSON 字符串且
    /// optString 强转；只认 [String: String] 会整表丢弃。
    static func sanitizedHeaders(_ value: Any?) -> [String: String] {
        var pairs: [(String, String)] = []
        func appendObject(_ object: [String: Any]) {
            for (name, raw) in object {
                if let text = raw as? String {
                    pairs.append((name, text))
                } else if let number = raw as? NSNumber {
                    pairs.append((name, number.stringValue))
                }
            }
        }
        switch value {
        case let object as [String: Any]:
            appendObject(object)
        case let text as String:
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if let data = trimmed.data(using: .utf8),
               let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                appendObject(object)
            }
        case let array as [Any]:
            for item in array {
                if let pair = item as? [Any], pair.count >= 2,
                   let name = pair[0] as? String,
                   let text = pair[1] as? String {
                    pairs.append((name, text))
                }
            }
            if pairs.isEmpty {
                let strings = array.compactMap { $0 as? String }
                var index = 0
                while index + 1 < strings.count {
                    pairs.append((strings[index], strings[index + 1]))
                    index += 2
                }
            }
        default:
            break
        }
        // trim 后可能重名，uniquingKeysWith 取首个避免崩溃。
        return Dictionary(pairs.prefix(32).compactMap { name, value in
            let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedValue = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedName.isEmpty, !trimmedValue.isEmpty,
                  trimmedName.count <= 64,
                  trimmedValue.count <= 8_192,
                  !trimmedName.contains("\r"), !trimmedName.contains("\n"),
                  !trimmedValue.contains("\r"), !trimmedValue.contains("\n") else {
                return nil
            }
            return (trimmedName, trimmedValue)
        }, uniquingKeysWith: { first, _ in first })
    }
}

private struct SpiderInvokeRequest: Encodable {
    struct Site: Encodable {
        let key: String
        let api: String
        let jar: String
        let ext: String
        let quickSearch: Bool
    }

    let version: Int
    let action: String
    let site: Site
    let arguments: AnyCodableValue
    /// 接口隔离标识 + 当前接口凭据（随请求刷新，换接口
    /// 内置网盘不吃上一接口 cookie）。committedConfigId
    /// 是此前成功加载的接口标识，网关认领封存旧池的门：
    /// 与 configId 相等才封存，未确认只合并读取。
    let configId: String
    let committedConfigId: String
    /// 跨仓救援开关（默认关，用户确认后才开，见
    /// CloudDriveCredentialStore.crossWarehouseRescueEnabled）。
    let allowCrossWarehouseRescue: Bool
    let cloudConfig: [String: String]
}

private struct CatVodCatalogRequest: Encodable {
    let bundle: String
    let configId: String
    /// 此前成功加载的接口标识（网关认领封存门，见
    /// SpiderInvokeRequest 同名字段）。
    let committedConfigId: String
    let allowCrossWarehouseRescue: Bool
    let cloudConfig: [String: String]

    init(bundle: String) {
        self.bundle = bundle
        let captured = ApiConfig.mirroredCurrentConfigId
        self.configId = captured
        self.committedConfigId = ApiConfig.mirroredCommittedConfigId
        self.allowCrossWarehouseRescue =
            CloudDriveCredentialStore.crossWarehouseRescueEnabled
        self.cloudConfig = CloudDriveCredentialStore.gatewayValues(
            for: captured)
    }
}

/// 引擎自愈门控：并发断连只跑一次自愈，其余等同一结果；
/// 自愈失败 10 秒内不重复尝试，防重试风暴压死新会话。
final class EngineHealGate: @unchecked Sendable {
    private let lock = NSLock()
    private var inFlight: Task<Bool, Never>?
    private var lastFailureAt: Date?

    func heal(_ operation: @escaping @Sendable () async -> Bool) async -> Bool {
        lock.lock()
        if let inFlight {
            lock.unlock()
            return await inFlight.value
        }
        if let lastFailureAt, Date().timeIntervalSince(lastFailureAt) < 10 {
            lock.unlock()
            return false
        }
        let task = Task { await operation() }
        inFlight = task
        lock.unlock()
        let result = await task.value
        lock.lock()
        inFlight = nil
        if !result { lastFailureAt = Date() }
        lock.unlock()
        return result
    }
}

/// Spider 调用优先级门控：高优先（详情/播放/首页/分类）不设上限直接放行，
/// 低优先（搜索）在有高优先在途时排队等待，任务取消时立即退出队列。
/// 只解决「新搜索继续塞队」；已发出到引擎单会话队列的搜索无法抢占。
final class SpiderInvokePriorityGate: @unchecked Sendable {
    private let lock = NSLock()
    private var highPriorityActive = 0
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []
    private var cancelledIDs: Set<UUID> = []

    func acquire(isHighPriority: Bool) async throws {
        if isHighPriority {
            lock.lock()
            highPriorityActive += 1
            lock.unlock()
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.lock()
                if cancelledIDs.remove(id) != nil {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                } else if highPriorityActive == 0 {
                    lock.unlock()
                    continuation.resume()
                } else {
                    waiters.append((id: id, continuation: continuation))
                    lock.unlock()
                }
            }
        } onCancel: { [self] in
            lock.lock()
            if let index = waiters.firstIndex(where: { $0.id == id }) {
                let waiter = waiters.remove(at: index)
                lock.unlock()
                waiter.continuation.resume(throwing: CancellationError())
            } else {
                cancelledIDs.insert(id)
                lock.unlock()
            }
        }
        try Task.checkCancellation()
    }

    func release(isHighPriority: Bool) {
        guard isHighPriority else { return }
        lock.lock()
        highPriorityActive = max(0, highPriorityActive - 1)
        guard highPriorityActive == 0, !waiters.isEmpty else {
            lock.unlock()
            return
        }
        let pending = waiters
        waiters = []
        lock.unlock()
        pending.forEach { $0.continuation.resume() }
    }
}

enum SpiderGatewayError: LocalizedError {
    case notConfigured
    case androidJarOnMobile
    case invalidGatewayURL
    case insecureGatewayURL
    case missingJar
    case unsupportedAPI(String)
    case invalidResponse
    case emptyPlayerURL
    case parseNotSupported
    case playbackVerificationRequired
    case remote(String)

    var errorDescription: String? {
        switch self {
        case .notConfigured: return "请先在设置中配置 Spider Gateway"
        case .androidJarOnMobile: return "该接口使用 Android 专用 JAR，手机内置引擎支持 CatVod .js / .js.md5 接口"
        case .invalidGatewayURL: return "Spider Gateway 地址必须是 HTTP 或 HTTPS URL"
        case .insecureGatewayURL: return "远程 Spider Gateway 必须使用 HTTPS；HTTP 仅允许本机回环地址"
        case .missingJar: return "该 Spider 源没有配置运行包地址"
        case .unsupportedAPI(let api): return "Spider Gateway 不支持 API：\(api)"
        case .invalidResponse: return "Spider Gateway 返回了无效响应"
        case .emptyPlayerURL: return "Spider 没有返回可播放地址"
        case .parseNotSupported: return "该播放地址需要网页解析，当前版本暂不支持"
        case .playbackVerificationRequired: return "网盘资源需要登录后播放确认"
        case .remote(let message): return "Spider 执行失败：\(message)"
        }
    }
}
