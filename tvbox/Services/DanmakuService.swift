import Foundation

/// 一条弹幕（B 站 XML / dandanplay JSON 统一形态）。
struct DanmakuItem: Identifiable, Equatable, Sendable {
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

/// 弹幕请求失败分型：播放页状态文案据此如实显示，不把
/// 反爬网页/HTTP 错误误报成「暂无弹幕」。
enum DanmakuFailure: Equatable, Error, Sendable {
    /// 没有任何可用 API（手填/配置为空且内置源表为空时）。
    case noAPI
    /// API 地址本身无效（非 http/https 或无 host）。
    case badURL
    /// HTTP 非 2xx（body 非网页）。
    case http(status: Int, host: String)
    /// 返回 HTML 网页（反爬挑战/拦截页），status 为 HTTP 码（2xx 时 nil）。
    case html(status: Int?, host: String)
    /// 响应不是可识别的弹幕/搜索数据。
    case badBody(host: String)
    /// 网络层错误（超时/断网/DNS 等），文案已人话化。
    case network(String)

    var text: String {
        switch self {
        case .noAPI:
            return "未配置弹幕 API"
        case .badURL:
            return "弹幕 API 地址无效"
        case .http(let status, let host):
            return "弹幕请求失败 HTTP \(status)（\(host)）"
        case .html(let status, let host):
            if let status {
                return "弹幕接口被拦截 HTTP \(status)（\(host)）"
            }
            return "弹幕接口返回网页，疑似反爬拦截（\(host)）"
        case .badBody(let host):
            return "弹幕接口返回异常内容（\(host)）"
        case .network(let message):
            return "弹幕请求失败：\(message)"
        }
    }
}

/// 弹幕加载状态（播放器空态文案据此如实显示）。
enum DanmakuLoadStatus: Equatable {
    case idle
    case loading
    case loaded(Int)
    /// 接口正常响应但没匹配到本集。
    case noMatch
    /// 匹配到本集但弹幕内容解析为 0 条。
    case parseZero
    case failed(DanmakuFailure)

    /// 播放器状态文案（idle 不显示）。
    var text: String? {
        switch self {
        case .idle: return nil
        case .loading: return "弹幕加载中…"
        case .loaded(let count): return "弹幕已加载 \(count) 条"
        case .noMatch: return "未匹配到本集弹幕"
        case .parseZero: return "已匹配本集，弹幕解析为 0 条"
        case .failed(let failure): return failure.text
        }
    }

    /// 问题态（无匹配/解析 0 条/失败）：控制栏隐藏时也常显，
    /// 否则用户只看到「没弹幕」无从判断断在哪一环。
    var isProblem: Bool {
        switch self {
        case .noMatch, .parseZero, .failed: return true
        case .idle, .loading, .loaded: return false
        }
    }
}

/// 一次弹幕抓取的结局（多源兜底时按此聚合最终状态）。
enum DanmakuFetchOutcome: Equatable, Sendable {
    case loaded([DanmakuItem])
    case noMatch
    case parseZero
    case failed(DanmakuFailure)
}

/// 一档弹幕查询（借鉴 Arcane：TMDB 校正标题 + 季/集号映射
/// 优先，站内原题兜底；逐档试，命中即停）。
struct DanmakuQuery: Equatable, Sendable {
    let name: String
    let episode: String
    /// 诊断标注（哪一档）。
    let label: String
}

/// 一次自动匹配的完整报告：结局 + 逐源溯源（诊断导出用：
/// 每源请求结果/响应条数/失败原因/耗时、重试、缓存命中、
/// 最终来源）+ 最终来源标注。
struct DanmakuFetchReport: Sendable {
    let outcome: DanmakuFetchOutcome
    let trace: [String]
    let source: String
}

/// 单源一次请求结果（并行竞速/主接口形态共用）。
struct DanmakuSourceResult: Sendable {
    let label: String
    let outcome: DanmakuFetchOutcome
    let elapsed: TimeInterval
}

/// 弹幕服务：对齐 Android DanmakuApi + DandanplayApi 口径。
/// API 优先级：设置手填 > 配置顶层 `danmaku` 字段 > 内置多源；
/// 手填/配置接口搜不到或失败时继续走内置多源兜底（Android 同序）。
/// 地址形态：含 {name}/{episode} 占位或以 /danmaku 结尾走远程搜索
/// （POST 表单 name/episode，返回弹幕文件 URL 再拉内容）；其余先按
/// dandanplay 风格 {base}/api/v2/search/episodes → comment 匹配，
/// base 的 token 路径段（如 /87654321）必须保留、不能剥掉，
/// 剥掉后请求落到无 token 路径，源站直接拦截/404；
/// dandanplay 形态失败再按远程搜索形态（Android getSearchUrl
/// 补 /danmaku）试一次，覆盖两种配置口径。
@MainActor
final class DanmakuLoader: ObservableObject {
    @Published private(set) var items: [DanmakuItem] = []
    @Published private(set) var status: DanmakuLoadStatus = .idle {
        didSet {
            AppDiagnosticStore.shared.danmakuSection =
                "状态 \(status.text ?? "空闲") · API \(Self.primaryAPIURL().map(AppDiagnosticStore.maskedURL) ?? "内置多源")"
        }
    }

    private var task: Task<Void, Never>?
    private var loadedKey = ""
    /// 在线搜索手动选中的弹幕只作用当前集：同 key 的自动加载
    /// 不覆盖，切集（key 变）后恢复自动匹配（对齐 Android）。
    private var manualOverride = false

    /// 手填/配置声明的 API（手填优先）；空或地址无效视为未声明，
    /// 落到内置多源（对齐 Android getValidApiUrl 校验口径）。
    static func primaryAPIURL() -> String? {
        let custom = (UserDefaults.standard.string(forKey: HawkConfig.DANMAKU_API) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if DanmakuService.isValidAPIURL(custom) { return custom }
        let config = ApiConfig.shared.danmakuApi
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if DanmakuService.isValidAPIURL(config) { return config }
        return nil
    }

    /// 按片名/集名加载；同 key 重复调用不重拉，切集自动重拉。
    /// correctedTitle/season/episodeNumber 为 TMDB 校正标题与
    /// 季集映射（详情页传入，TMDB 迟到时 key 变化自动以校正
    /// 档重拉）；取不到传空/0，只走站内标题档。
    func load(title: String, episode: String,
              correctedTitle: String = "", season: Int = 0,
              episodeNumber: Int = 0, enabled: Bool) {
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard enabled, !name.isEmpty else {
            task?.cancel()
            items = []
            status = .idle
            loadedKey = ""
            manualOverride = false
            return
        }
        let primary = Self.primaryAPIURL()
        let key = "\(primary ?? "builtin")|\(name)|\(episode)"
            + "|\(correctedTitle)|\(season)|\(episodeNumber)"
        guard key != loadedKey else { return }
        // 手动选中的弹幕不被同集的 TMDB 校正档迟到重拉覆盖；
        // 切集/换片（片名或集名变）才恢复自动匹配。
        if manualOverride {
            let parts = loadedKey.split(separator: "|",
                                        omittingEmptySubsequences: false)
            if parts.count >= 3, String(parts[1]) == name,
               String(parts[2]) == episode {
                return
            }
        }
        loadedKey = key
        manualOverride = false
        task?.cancel()
        // 不清空旧弹幕：新一集/校正档加载中与失败时保留旧
        // 弹幕继续显示（借鉴 Arcane），成功才整批替换；旧版
        // 起手清空+失败清空，一次接口抖动整集没弹幕。
        status = .loading
        let queries = DanmakuService.queries(
            title: name, episode: episode,
            correctedTitle: correctedTitle, season: season,
            episodeNumber: episodeNumber)
        // 请求开始即写诊断档序：中途导出也能看清在查什么。
        AppDiagnosticStore.shared.danmakuSection +=
            " · 查询档 " + queries.map {
                "\($0.label)[\($0.name)/\($0.episode)]"
            }.joined(separator: " > ")
        // 完全异步不阻塞播放：AE 播放页已门控到起播后才调
        // load，这里只留 0.5s 缓冲让首帧先占带宽（缓存命中
        // 不延迟，见 fetch），抓取+匹配+解析
        // 在 detached utility 任务里跑。接口失败自动重试 2 次
        // （4s/8s 间隔）：旧版失败后 loadedKey 占位，同集再无
        // 重试入口，一次抖动整集没弹幕（时好时不好主因之一）。
        task = Task.detached(priority: .utility) { [weak self] in
            var traces: [String] = []
            var report: DanmakuFetchReport?
            for attempt in 0...2 {
                let current = await DanmakuService.fetch(
                    primary: primary, queries: queries,
                    initialDelay: attempt == 0 ? 0.5 : 0)
                traces += current.trace
                report = current
                guard case .failed = current.outcome, attempt < 2,
                      !Task.isCancelled else { break }
                let wait = 4 * (attempt + 1)
                traces.append("接口失败，\(wait)s 后自动重试 \(attempt + 1)/2")
                try? await Task.sleep(
                    nanoseconds: UInt64(wait) * 1_000_000_000)
                if Task.isCancelled { return }
            }
            guard !Task.isCancelled, let self, let report else { return }
            let outcome = report.outcome
            await MainActor.run {
            guard self.loadedKey == key else { return }
            // 失败/无匹配/解析 0 条都保留旧弹幕不清空，状态
            // 如实上报，诊断注明保留条数与查询档序。
            switch outcome {
            case .loaded(let loaded):
                self.items = loaded
                self.status = .loaded(loaded.count)
            case .noMatch:
                self.status = .noMatch
            case .parseZero:
                self.status = .parseZero
            case .failed(let failure):
                self.status = .failed(failure)
            }
            // 匹配过程全量进诊断：每源请求结果/条数/失败原因/
            // 重试/缓存命中/最终来源，导出即可定位断点。
            AppDiagnosticStore.shared.danmakuSection +=
                " · 查询档 " + queries.map {
                    "\($0.label)[\($0.name)/\($0.episode)]"
                }.joined(separator: " > ")
                + (self.items.isEmpty ? ""
                   : " · 当前弹幕 \(self.items.count) 条")
                + "\n" + traces.joined(separator: "\n")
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
        status = loaded.isEmpty ? .parseZero : .loaded(loaded.count)
    }

    var isManualOverride: Bool { manualOverride }
}

enum DanmakuService {
    /// 内置 dandanplay 源（对齐 Android DandanplayApi 默认启用表，
    /// 顺序一致；末尾保留旧版单内置源作最后兜底）。
    /// 单源被反爬/下线时逐个换源，总预算见 builtinBudget。
    static let builtinSources: [(label: String, base: String)] = [
        ("ecs", "http://ecs.dysobo.cn:9321/87654321"),
        ("快源", "http://43.143.108.212/87654321"),
        ("阿里云", "http://47.107.188.112:6008/87654321"),
        ("量大", "http://38.207.186.41/87654321"),
        ("luosen", "https://dm.ljiaovm.com/luosen"),
        ("内置", "https://logvardanmu.konfan.cn/87654321"),
    ]

    /// 内置多源总预算（在线搜索串行口径；自动匹配已并行竞速）。
    private static let builtinBudget: TimeInterval = 15
    private static let primaryTimeout: TimeInterval = 8
    private static let commentTimeout: TimeInterval = 10

    static func isValidAPIURL(_ value: String) -> Bool {
        guard !value.isEmpty, let url = URL(string: value),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else { return false }
        return true
    }

    // MARK: 自动匹配（手填/配置优先，内置多源兜底）

    /// 逐档查询（TMDB 校正档在前）：先查成功缓存（命中免
    /// 请求免延迟），每档先手填/配置接口、再内置多源并行
    /// 竞速，任一档命中即停。已确认失败的源（网络/HTTP/拦截）
    /// 后续档跳过，不逐档重复耗超时；无匹配的源保留（可能
    /// 只是该档标题不对）。全程逐源记溯源进诊断。
    static func fetch(primary: String?, queries: [DanmakuQuery],
                      initialDelay: TimeInterval = 0)
        async -> DanmakuFetchReport {
        var trace: [String] = []
        // 成功缓存：切集往返/换内核/重进播放页免重复请求
        // （旧版无缓存，每次全源重查，源站抖动即时好时不好）。
        for query in queries {
            if let hit = cache.get(cacheKey(primary: primary, query: query)) {
                trace.append("缓存命中 \(query.label)[\(query.name)/"
                    + "\(query.episode)] \(hit.items.count) 条"
                    + " · 原来源 \(hit.source)")
                trace.append("最终来源: 缓存（\(hit.source)）")
                return DanmakuFetchReport(outcome: .loaded(hit.items),
                                          trace: trace,
                                          source: "缓存·\(hit.source)")
            }
        }
        if initialDelay > 0 {
            try? await Task.sleep(
                nanoseconds: UInt64(initialDelay * 1_000_000_000))
        }
        var sawParseZero = false
        var sawNoMatch = false
        var lastFailure: DanmakuFailure?
        var primaryDead = false
        var deadSources: Set<String> = []

        func record(_ outcome: DanmakuFetchOutcome) -> [DanmakuItem]? {
            switch outcome {
            case .loaded(let items): return items
            case .parseZero: sawParseZero = true
            case .noMatch: sawNoMatch = true
            case .failed(let failure):
                if failure != .network("已取消") { lastFailure = failure }
            }
            return nil
        }
        func note(_ result: DanmakuSourceResult) {
            trace.append("\(result.label): \(describe(result.outcome))"
                + " · \(String(format: "%.1f", result.elapsed))s")
        }
        func finish(_ items: [DanmakuItem], source: String,
                    query: DanmakuQuery) -> DanmakuFetchReport {
            cache.put(cacheKey(primary: primary, query: query),
                      items: items, source: source)
            trace.append("最终来源: \(source)（\(query.label)）")
            return DanmakuFetchReport(outcome: .loaded(items),
                                      trace: trace, source: source)
        }

        for (index, query) in queries.enumerated() {
            if Task.isCancelled {
                trace.append("最终: 已取消")
                return DanmakuFetchReport(
                    outcome: .failed(.network("已取消")),
                    trace: trace, source: "无")
            }
            trace.append("档\(index + 1) \(query.label)"
                + "[\(query.name)/\(query.episode)]")
            if let primary {
                if primaryDead {
                    trace.append("主接口已失败，后续档跳过")
                } else {
                    let results = await fetchPrimary(
                        api: primary, name: query.name,
                        episode: query.episode)
                    // 两种形态都失败才判主接口死（一种形态
                    // 无匹配说明接口活着，后续档还要试）。
                    if results.allSatisfy({
                        if case .failed = $0.outcome { return true }
                        return false
                    }) {
                        primaryDead = true
                    }
                    for result in results {
                        note(result)
                        if let items = record(result.outcome) {
                            return finish(items, source: result.label,
                                          query: query)
                        }
                    }
                }
            }
            // 内置多源并行竞速：先命中者胜、其余取消，不再
            // 串行逐源等死源超时（单源搜索 6s、评论 6s）。
            let sources = builtinSources.filter {
                $0.base != primary && !deadSources.contains($0.label)
            }
            if sources.isEmpty {
                trace.append("内置源全部已失败，跳过")
                continue
            }
            let race = await raceBuiltin(sources: sources, query: query)
            for result in race.results {
                note(result)
                if case .failed = result.outcome {
                    deadSources.insert(result.label)
                }
                _ = record(result.outcome)
            }
            if race.cancelledCount > 0 {
                trace.append("其余 \(race.cancelledCount) 源竞速落败已取消")
            }
            if let winner = race.winner {
                return finish(winner.items,
                              source: "内置·\(winner.label)", query: query)
            }
        }

        let outcome: DanmakuFetchOutcome
        if sawParseZero {
            outcome = .parseZero
        } else if sawNoMatch {
            outcome = .noMatch
        } else if let lastFailure {
            outcome = .failed(lastFailure)
        } else {
            outcome = .failed(.noAPI)
        }
        trace.append("最终: \(describe(outcome))")
        return DanmakuFetchReport(outcome: outcome, trace: trace,
                                  source: "无")
    }

    /// 内置源并行竞速一轮：逐源记结果，首个命中即取消其余。
    private static func raceBuiltin(
        sources: [(label: String, base: String)], query: DanmakuQuery
    ) async -> (winner: (label: String, items: [DanmakuItem])?,
                results: [DanmakuSourceResult], cancelledCount: Int) {
        await withTaskGroup(of: DanmakuSourceResult.self) { group in
            for source in sources {
                group.addTask {
                    let start = Date()
                    let outcome = await fetchDandanplay(
                        base: source.base, name: query.name,
                        episode: query.episode, timeout: 6,
                        richFallback: false, commentLimit: 6)
                    return DanmakuSourceResult(
                        label: source.label, outcome: outcome,
                        elapsed: Date().timeIntervalSince(start))
                }
            }
            var results: [DanmakuSourceResult] = []
            var winner: (label: String, items: [DanmakuItem])?
            for await result in group {
                results.append(result)
                if case .loaded(let items) = result.outcome {
                    winner = (result.label, items)
                    group.cancelAll()
                    break
                }
            }
            return (winner, results, sources.count - results.count)
        }
    }

    /// 结局一句话（溯源行用）：命中带条数、失败带原因。
    static func describe(_ outcome: DanmakuFetchOutcome) -> String {
        switch outcome {
        case .loaded(let items): return "命中 \(items.count) 条"
        case .noMatch: return "无匹配"
        case .parseZero: return "匹配到集但解析 0 条"
        case .failed(let failure): return "失败（\(failure.text)）"
        }
    }

    // MARK: 成功缓存（内存，30 分钟，上限 24 集）

    private static let cache = DanmakuCache()

    private static func cacheKey(primary: String?,
                                 query: DanmakuQuery) -> String {
        "\(primary ?? "builtin")|\(query.name)|\(query.episode)"
    }

    /// 清缓存（测试/换接口后）。
    static func resetCache() { cache.clear() }

    /// 查询分级（借鉴 Arcane）：TMDB 校正标题 + 季/集号映射
    /// 优先——弹幕源多按「片名 第二季」分番、集号以 TMDB
    /// 映射为准（站内集名常带偏移/番外/更新标记）；校正档
    /// 无命中再退站内清洗题、原题。无 TMDB 信息时只剩后两档，
    /// 与旧行为一致。
    static func queries(title: String, episode: String,
                        correctedTitle: String, season: Int,
                        episodeNumber: Int) -> [DanmakuQuery] {
        let corrected = cleanTitle(correctedTitle)
        let mappedEpisode = episodeNumber > 0
            ? "第\(episodeNumber)集" : episode
        var out: [DanmakuQuery] = []
        func add(_ name: String, _ episode: String, _ label: String) {
            let trimmed = name.trimmingCharacters(
                in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  !out.contains(where: {
                      $0.name == trimmed && $0.episode == episode
                  }) else { return }
            out.append(DanmakuQuery(name: trimmed, episode: episode,
                                    label: label))
        }
        if season >= 2 {
            add(corrected + " " + seasonSuffix(season), mappedEpisode,
                "TMDB校正·季集映射")
        }
        add(corrected, mappedEpisode, "TMDB校正·集号映射")
        add(corrected, episode, "TMDB校正")
        add(cleanTitle(title), episode, "站内清洗题")
        add(title, episode, "站内原题")
        return out
    }

    /// 标题清洗：去尾部括号组（年份/更新标记）、季/集后缀与
    /// 尾部年份，弹幕源番剧名通常不带这些。
    static func cleanTitle(_ title: String) -> String {
        var value = title.trimmingCharacters(in: .whitespacesAndNewlines)
        for pattern in [
            #"[\[【(（][^\]】)）]*[\]】)）]\s*$"#,
            #"\s*第[一二三四五六七八九十百\d]+季.*$"#,
            #"(?i)\s*Season\s*\d+.*$"#,
            #"(?i)\s*S\d{1,2}E\d+.*$"#,
            #"\s*第[一二三四五六七八九十\d]+[集话期].*$"#,
            #"\s*(?:19|20)\d{2}\s*$"#,
        ] {
            value = value.replacingOccurrences(
                of: pattern, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return value
    }

    /// 季号后缀（第二季/第十二季），与弹幕源分番命名对齐。
    static func seasonSuffix(_ season: Int) -> String {
        let digits = ["零", "一", "二", "三", "四",
                      "五", "六", "七", "八", "九"]
        let numeral: String
        switch season {
        case 1...9: numeral = digits[season]
        case 10: numeral = "十"
        case 11...19: numeral = "十" + digits[season - 10]
        case 20...99:
            numeral = digits[season / 10] + "十"
                + (season % 10 == 0 ? "" : digits[season % 10])
        default: numeral = "\(season)"
        }
        return "第\(numeral)季"
    }

    /// 手填/配置接口按形态试：占位//danmaku 只走远程搜索；
    /// 其余先 dandanplay、失败或无匹配再远程搜索补 /danmaku。
    private static func fetchPrimary(api: String, name: String,
                                     episode: String)
        async -> [DanmakuSourceResult] {
        func timed(_ label: String,
                   _ work: () async -> DanmakuFetchOutcome)
            async -> DanmakuSourceResult {
            let start = Date()
            let outcome = await work()
            return DanmakuSourceResult(
                label: label, outcome: outcome,
                elapsed: Date().timeIntervalSince(start))
        }
        if api.contains("{name}") || api.contains("{episode}") || isSearchAPI(api) {
            return [await timed("主接口·远程搜索") {
                await fetchRemote(api: api, name: name, episode: episode,
                                  timeout: primaryTimeout)
            }]
        }
        let dandanplay = await timed("主接口·dandanplay") {
            await fetchDandanplay(
                base: api, name: name, episode: episode,
                timeout: primaryTimeout, richFallback: true)
        }
        if case .loaded = dandanplay.outcome { return [dandanplay] }
        if Task.isCancelled { return [dandanplay] }
        let remote = await timed("主接口·远程补试") {
            await fetchRemote(
                api: searchURL(api), name: name, episode: episode,
                timeout: primaryTimeout)
        }
        return [dandanplay, remote]
    }

    /// Android getSearchUrl：末段已是 danmaku 或路径多于一段时
    /// 原样 POST；单段（裸域名/token）补 /danmaku。
    static func searchURL(_ api: String) -> String {
        var url = api.trimmingCharacters(in: .whitespacesAndNewlines)
        while url.hasSuffix("/") { url.removeLast() }
        guard let parsed = URL(string: url) else { return url }
        let segments = parsed.path.split(separator: "/")
        if segments.last?.lowercased() == "danmaku" { return url }
        if segments.count > 1 { return url }
        return url + "/danmaku"
    }

    private static func isSearchAPI(_ api: String) -> Bool {
        var url = api.trimmingCharacters(in: .whitespacesAndNewlines)
        while url.hasSuffix("/") { url.removeLast() }
        return url.lowercased().hasSuffix("/danmaku")
    }

    // MARK: 远程搜索形态

    private static func fetchRemote(api: String, name: String, episode: String,
                                    timeout: TimeInterval) async -> DanmakuFetchOutcome {
        do {
            let body: String
            if api.contains("{name}") || api.contains("{episode}") {
                let filled = api
                    .replacingOccurrences(of: "{name}", with: encode(name))
                    .replacingOccurrences(of: "{episode}", with: encode(episode))
                body = try await requestText(urlString: filled, timeout: timeout)
            } else {
                // 无占位的搜索接口：POST 表单 name/episode（Android 口径）。
                body = try await requestText(
                    urlString: api, timeout: timeout, method: "POST",
                    formBody: "name=\(encode(name))&episode=\(encode(episode))")
            }
            // 响应本身可能就是弹幕内容，也可能只是弹幕文件 URL/候选列表。
            let direct = parse(body)
            if !direct.isEmpty { return .loaded(direct.sorted { $0.time < $1.time }) }
            guard let fileURL = extractURL(from: body) else {
                return isJSONBody(body) ? .noMatch
                    : .failed(.badBody(host: host(of: api)))
            }
            let content = try await requestText(urlString: fileURL,
                                                timeout: commentTimeout)
            let items = parse(content)
            return items.isEmpty ? .parseZero
                : .loaded(items.sorted { $0.time < $1.time })
        } catch is CancellationError {
            return .failed(.network("已取消"))
        } catch let failure as DanmakuFailure {
            return .failed(failure)
        } catch {
            return .failed(.network(error.localizedDescription))
        }
    }

    private static func extractURL(from body: String) -> String? {
        let text = body.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("http") { return text }
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) else { return nil }
        func url(in dict: [String: Any]) -> String? {
            guard let value = (dict["url"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                  !value.isEmpty else { return nil }
            return value
        }
        if let dict = json as? [String: Any] {
            if let found = url(in: dict) { return found }
            for key in ["data", "list", "results"] {
                for row in (dict[key] as? [[String: Any]]) ?? [] {
                    if let found = url(in: row) { return found }
                }
            }
        }
        if let array = json as? [[String: Any]] {
            for row in array {
                if let found = url(in: row) { return found }
            }
        }
        return nil
    }

    // MARK: dandanplay 风格（base 含 token 路径，整段保留）

    private static func fetchDandanplay(base rawBase: String, name: String,
                                        episode: String, timeout: TimeInterval,
                                        richFallback: Bool,
                                        commentLimit: TimeInterval = commentTimeout)
        async -> DanmakuFetchOutcome {
        var base = rawBase.trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasSuffix("/") { base.removeLast() }
        do {
            let body = try await requestText(
                urlString: "\(base)/api/v2/search/episodes?anime=\(encode(name))",
                timeout: timeout)
            guard isJSONBody(body) else {
                return .failed(.badBody(host: host(of: base)))
            }
            if let match = matchEpisode(inSearchBody: body, name: name, episode: episode) {
                return try await loadComment(base: base, episodeID: match,
                                             limit: commentLimit)
            }
            guard richFallback else { return .noMatch }
            // 手填/配置接口的 anime→bangumi 兜底（内置源不走，省预算）。
            let animeBody = try await requestText(
                urlString: "\(base)/api/v2/search/anime?keyword=\(encode(name))",
                timeout: timeout)
            guard let animeID = firstAnimeID(in: animeBody) else { return .noMatch }
            let bangumiBody = try await requestText(
                urlString: "\(base)/api/v2/bangumi/\(animeID)", timeout: timeout)
            guard let match = matchEpisode(inSearchBody: bangumiBody,
                                           name: name, episode: episode)
            else { return .noMatch }
            return try await loadComment(base: base, episodeID: match,
                                             limit: commentLimit)
        } catch is CancellationError {
            return .failed(.network("已取消"))
        } catch let failure as DanmakuFailure {
            return .failed(failure)
        } catch {
            return .failed(.network(error.localizedDescription))
        }
    }

    private static func loadComment(base: String, episodeID: String,
                                    limit: TimeInterval = commentTimeout)
        async throws -> DanmakuFetchOutcome {
        let body = try await requestText(
            urlString: "\(base)/api/v2/comment/\(episodeID)?format=json",
            timeout: limit)
        var items = parse(body)
        if items.isEmpty {
            // 个别 token 源只认 XML：json 解析 0 条再试 xml 一次。
            let xml = try await requestText(
                urlString: "\(base)/api/v2/comment/\(episodeID)?format=xml",
                timeout: limit)
            items = parse(xml)
        }
        return items.isEmpty ? .parseZero
            : .loaded(items.sorted { $0.time < $1.time })
    }

    /// 在 search/episodes 或 bangumi 响应里匹配目标集，返回 episodeId。
    /// 先按片名归一化选番剧（完全相同优先），再在该番剧内按集号匹配，
    /// 不跨番剧乱抓同号集；电影无集数取首集兜底（Android 同口径）。
    static func matchEpisode(inSearchBody body: String, name: String,
                             episode: String) -> String? {
        guard let data = body.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        struct Group {
            let title: String
            let isMovie: Bool
            let episodes: [[String: Any]]
        }
        var groups: [Group] = []
        func collect(_ dict: [String: Any], title: String) {
            guard let episodes = dict["episodes"] as? [[String: Any]],
                  !episodes.isEmpty else { return }
            let type = (dict["type"] as? String)
                ?? (dict["typeDescription"] as? String) ?? ""
            groups.append(Group(title: title, isMovie: type == "电影",
                                episodes: episodes))
        }
        collect(json, title: "")
        if let bangumi = json["bangumi"] as? [String: Any] {
            collect(bangumi,
                    title: stringValue(bangumi, ["animeTitle", "title", "name"]) ?? "")
        }
        for key in ["animes", "anime", "data"] {
            for anime in (json[key] as? [[String: Any]]) ?? [] {
                let title = stringValue(anime, ["animeTitle", "title", "name"]) ?? ""
                collect(anime, title: title)
                if let bangumi = anime["bangumi"] as? [String: Any] {
                    collect(bangumi, title: title)
                }
            }
        }
        guard !groups.isEmpty else { return nil }
        let wanted = normalizeTitle(name)
        // 番剧排序：归一化完全相同 > 互为包含（如查询带
        // 「第二季」而源内番名只到片名，或反之）> 其余；
        // 同档保持源内顺序（sorted 稳定），不跨番乱抓同号集。
        func titleScore(_ title: String) -> Int {
            let candidate = normalizeTitle(title)
            guard !wanted.isEmpty, !candidate.isEmpty else { return 0 }
            if candidate == wanted { return 2 }
            if candidate.contains(wanted) || wanted.contains(candidate) {
                return 1
            }
            return 0
        }
        let ordered = groups.sorted {
            titleScore($0.title) > titleScore($1.title)
        }
        let target = extractNumber(episode)
        for group in ordered {
            var firstID: String?
            for item in group.episodes {
                guard let id = stringValue(item, ["episodeId", "id"]),
                      !id.isEmpty else { continue }
                if firstID == nil { firstID = id }
                let title = (stringValue(item, ["episodeTitle", "title", "name"]) ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !episode.isEmpty, title == episode { return id }
                if target > 0 {
                    let numberText = stringValue(
                        item, ["episodeNumber", "number", "sort"]) ?? ""
                    if Int(Double(numberText) ?? -1) == target { return id }
                    if extractNumber(title) == target { return id }
                }
            }
            // 无集号（电影/单集）或电影番剧：取首集；有集号对不上
            // 不猜，继续看下一番剧组，最终无匹配如实上报。
            if target <= 0 || group.isMovie { return firstID }
        }
        return nil
    }

    /// 标题归一化（对齐 Android normalizeTitle）：去空白标点转小写。
    static func normalizeTitle(_ title: String) -> String {
        let stripped = title.replacingOccurrences(
            of: "[\\s·•:：\\-_/\\\\|()（）\\[\\]【】.,，。！？!?\"“”‘’・]+",
            with: "", options: .regularExpression)
        return stripped.lowercased()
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

    // MARK: 在线弹幕搜索（对齐 Android searchList/loadSearchResult）

    struct SearchFailure: Error {
        let message: String
    }

    /// 搜索候选列表：手填/配置接口优先（远程形态按候选解析、
    /// dandanplay 形态按各集 comment 地址，非占位/非 /danmaku
    /// 接口 dandanplay 失败或无结果再补远程搜索形态，与自动
    /// 匹配 fetchPrimary 同口径），无结果再逐个试内置源。
    /// 错误聚合：任一源正常响应为空即如实返回空（「未查询到」），
    /// 内置源真实失败优先于主接口失败上报——主接口形态不对的
    /// 404 不能掩盖内置源的空结果/真实错误；只有内置源全程
    /// 没机会响应时才抛主接口失败。
    static func searchList(name: String, episode: String) async throws -> [DanmuSearchResult] {
        let primary = await MainActor.run { DanmakuLoader.primaryAPIURL() }
        var sawEmptyResponse = false
        var primaryFailure: DanmakuFailure?
        var builtinFailure: DanmakuFailure?

        func attempt(_ results: [DanmuSearchResult]) -> [DanmuSearchResult]? {
            if !results.isEmpty { return results }
            sawEmptyResponse = true
            return nil
        }

        if let primary {
            do {
                if let found = attempt(try await searchPrimary(
                    api: primary, name: name, episode: episode)) {
                    return found
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch let failure as DanmakuFailure {
                primaryFailure = failure
            }
        }
        let deadline = Date().addingTimeInterval(builtinBudget)
        for source in builtinSources where source.base != primary {
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0.5 { break }
            do {
                let body = try await requestText(
                    urlString: "\(source.base)/api/v2/search/episodes?anime=\(encode(name))",
                    timeout: min(5, remaining))
                guard isJSONBody(body) else {
                    builtinFailure = .badBody(host: host(of: source.base))
                    continue
                }
                if let found = attempt(parseBuiltinSearchList(body, base: source.base)) {
                    return found
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch let failure as DanmakuFailure {
                builtinFailure = failure
            }
        }
        if sawEmptyResponse { return [] }
        if let builtinFailure { throw SearchFailure(message: builtinFailure.text) }
        if let primaryFailure { throw SearchFailure(message: primaryFailure.text) }
        throw SearchFailure(message: DanmakuFailure.noAPI.text)
    }

    /// 主接口搜索按形态试（与 fetchPrimary 同口径）：占位//danmaku
    /// 只走远程搜索；其余先 dandanplay 形态，失败（如单段 token
    /// 接口 dm.211.li/<token> 对 /api/v2/... 回 404）或无结果再
    /// 补远程搜索形态 searchURL POST name/episode（单段补
    /// /danmaku）。旧版只试 dandanplay 形态，这类远程搜索型配置
    /// 在线搜索必 404，自动匹配却能通。
    private static func searchPrimary(api: String, name: String,
                                      episode: String) async throws -> [DanmuSearchResult] {
        if api.contains("{name}") || api.contains("{episode}") {
            let filled = api
                .replacingOccurrences(of: "{name}", with: encode(name))
                .replacingOccurrences(of: "{episode}", with: encode(episode))
            let body = try await requestText(urlString: filled, timeout: primaryTimeout)
            return parseSearchList(body)
        }
        if isSearchAPI(api) {
            return try await searchRemoteList(api: api, name: name, episode: episode)
        }
        var base = api
        while base.hasSuffix("/") { base.removeLast() }
        do {
            let body = try await requestText(
                urlString: "\(base)/api/v2/search/episodes?anime=\(encode(name))",
                timeout: primaryTimeout)
            guard isJSONBody(body) else {
                throw DanmakuFailure.badBody(host: host(of: base))
            }
            let results = parseBuiltinSearchList(body, base: base)
            if !results.isEmpty { return results }
            // dandanplay 形态正常响应但无候选：再试远程形态，
            // 远程失败不抹掉这次空响应（上层据此报「未查询到」
            // 并继续内置兜底，而不是误报请求失败）。
            do {
                return try await searchRemoteList(
                    api: searchURL(api), name: name, episode: episode)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                return []
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch is DanmakuFailure {
            // dandanplay 形态失败：补远程搜索形态；远程有结果/
            // 空响应都以远程为准，远程也失败则抛远程失败分型
            // （该配置真正该走的形态的错误），上层再走内置兜底。
            return try await searchRemoteList(
                api: searchURL(api), name: name, episode: episode)
        }
    }

    /// 远程搜索形态候选列表：POST 表单 name/episode（Android
    /// newCall 口径），响应按候选 url 列表解析。
    private static func searchRemoteList(api: String, name: String,
                                         episode: String) async throws -> [DanmuSearchResult] {
        let body = try await requestText(
            urlString: api, timeout: primaryTimeout, method: "POST",
            formBody: "name=\(encode(name))&episode=\(encode(episode))")
        return parseSearchList(body)
    }

    /// 加载候选弹幕内容（内置 comment JSON / 远程 XML·JSON 统一解析）。
    static func loadSearchResult(_ result: DanmuSearchResult) async throws -> [DanmakuItem] {
        guard !result.url.isEmpty else {
            throw SearchFailure(message: "弹幕地址为空")
        }
        do {
            let body = try await requestText(urlString: result.url,
                                             timeout: commentTimeout)
            var items = parse(body)
            if items.isEmpty, let fileURL = extractURL(from: body) {
                items = parse(try await requestText(urlString: fileURL,
                                                    timeout: commentTimeout))
            }
            guard !items.isEmpty else {
                throw SearchFailure(message: "弹幕文件解析为 0 条")
            }
            return items.sorted { $0.time < $1.time }
        } catch let failure as SearchFailure {
            throw failure
        } catch is CancellationError {
            throw CancellationError()
        } catch let failure as DanmakuFailure {
            throw SearchFailure(message: failure.text)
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
            } else if let time = doubleValue(row, ["time", "t"]),
                      time.isFinite, time >= 0, time <= 86_400 {
                let rawMode = doubleValue(row, ["mode", "type"]) ?? 1
                let mode = rawMode.isFinite
                    ? min(max(Int(rawMode), 1), 9) : 1
                items.append(DanmakuItem(
                    id: items.count, time: time,
                    mode: mode,
                    colorRGB: colorValue(row["color"]),
                    text: String(content.prefix(200))))
            }
            if items.count >= 30_000 { break }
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
        guard parts.count >= 2, let time = Double(parts[0]), time.isFinite, time >= 0, time <= 86_400
        else { return nil }
        let mode = Int(parts[1]) ?? 1
        var color: Int?
        if parts.count >= 4 {
            color = parseColor(parts[3]) ?? parseColor(parts[2])
        }
        return DanmakuItem(id: id, time: time, mode: min(max(mode, 1), 9), colorRGB: color, text: String(text.prefix(200)))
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

    // MARK: 请求（失败分型：HTTP 码/反爬网页/网络错误分开报）

    private static func requestText(urlString: String, timeout: TimeInterval,
                                    method: String = "GET",
                                    formBody: String? = nil) async throws -> String {
        guard let url = URL(string: urlString),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            throw DanmakuFailure.badURL
        }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = method
        // 裸 "Mozilla/5.0" 易被 WAF 当爬虫拦，给完整 Safari UA。
        request.setValue(
            "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) "
                + "AppleWebKit/605.1.15 (KHTML, like Gecko) "
                + "Version/17.0 Mobile/15E148 Safari/604.1",
            forHTTPHeaderField: "User-Agent")
        request.setValue("application/json, text/xml, */*",
                         forHTTPHeaderField: "Accept")
        if let formBody {
            request.setValue("application/x-www-form-urlencoded",
                             forHTTPHeaderField: "Content-Type")
            request.httpBody = formBody.data(using: .utf8)
        }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch let error as URLError {
            throw DanmakuFailure.network(networkMessage(error))
        }
        let text = decodeText(data)
        let host = url.host ?? urlString
        if let http = response as? HTTPURLResponse,
           !(200..<300).contains(http.statusCode) {
            if isHTMLBody(text) {
                throw DanmakuFailure.html(status: http.statusCode, host: host)
            }
            throw DanmakuFailure.http(status: http.statusCode, host: host)
        }
        // 200 返回反爬挑战页：不能当空结果/无匹配吞掉。
        if isHTMLBody(text) {
            throw DanmakuFailure.html(status: nil, host: host)
        }
        guard let text else {
            throw DanmakuFailure.badBody(host: host)
        }
        return text
    }

    private static func networkMessage(_ error: URLError) -> String {
        switch error.code {
        case .timedOut: return "请求超时"
        case .notConnectedToInternet: return "网络未连接"
        case .cannotFindHost, .dnsLookupFailed: return "域名解析失败"
        case .cannotConnectToHost: return "无法连接服务器"
        case .secureConnectionFailed, .serverCertificateUntrusted,
             .serverCertificateHasBadDate, .serverCertificateHasUnknownRoot:
            return "HTTPS 证书异常"
        default: return "网络错误（\(error.code.rawValue)）"
        }
    }

    /// UTF-8 优先，个别老源 GB18030 兜底，避免整包解析失败。
    private static func decodeText(_ data: Data) -> String? {
        if let text = String(data: data, encoding: .utf8) { return text }
        let gb18030 = String.Encoding(rawValue:
            CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        return String(data: data, encoding: gb18030)
    }

    static func isHTMLBody(_ text: String?) -> Bool {
        guard let text else { return false }
        let head = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        return head.hasPrefix("<!doctype html") || head.hasPrefix("<html")
    }

    private static func isJSONBody(_ body: String) -> Bool {
        let head = body.trimmingCharacters(in: .whitespacesAndNewlines)
        return head.hasPrefix("{") || head.hasPrefix("[")
    }

    private static func host(of urlString: String) -> String {
        URL(string: urlString)?.host ?? urlString
    }

    // MARK: 工具

    private static func encode(_ text: String) -> String {
        text.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? text
    }

    /// 集号提取：第N集/话/期优先（避开「第1季第5集」的季号），
    /// 其次 EP/E 后数字，最后首段数字；无数字返回 -1。
    /// 旧版把所有数字拼起来（第1季第5集→15），必然匹配不到。
    static func extractNumber(_ text: String) -> Int {
        for pattern in [#"第\s*(\d+)\s*[集话期]"#,
                        #"(?i)(?:ep|e)\s*(\d+)"#,
                        #"(\d+)"#] {
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(
                    in: text, range: NSRange(text.startIndex..., in: text)),
                  match.numberOfRanges > 1,
                  let range = Range(match.range(at: 1), in: text),
                  let number = Int(text[range]) else { continue }
            return number
        }
        return -1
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

/// 弹幕成功缓存（内存）：键含接口+查询名+集名，30 分钟过期，
/// 上限 24 集淘汰最旧。只缓存成功，不缓存失败/无匹配——
/// 源站恢复后下一次加载即可命中，不被负缓存挡住。
private final class DanmakuCache: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String: (items: [DanmakuItem], source: String,
                                   date: Date)] = [:]

    func get(_ key: String) -> (items: [DanmakuItem], source: String)? {
        lock.lock()
        defer { lock.unlock() }
        guard let entry = entries[key] else { return nil }
        guard Date().timeIntervalSince(entry.date) < 1_800 else {
            entries[key] = nil
            return nil
        }
        return (entry.items, entry.source)
    }

    func put(_ key: String, items: [DanmakuItem], source: String) {
        lock.lock()
        defer { lock.unlock() }
        entries[key] = (items, source, Date())
        while entries.count > 24,
              let oldest = entries.min(by: { $0.value.date < $1.value.date }) {
            entries[oldest.key] = nil
        }
    }

    func clear() {
        lock.lock()
        entries.removeAll()
        lock.unlock()
    }
}
