import Foundation
import SwiftUI

/// 搜索 ViewModel
@MainActor
class SearchViewModel: ObservableObject {
    /// 搜索关键词输入。
    @Published var keyword: String = ""
    /// 当前结果列表。didSet 只递增版本号供页面缓存派生数据，
    /// 绝不在此做聚合：旧版每次 partial 都在主线程对全量结果跑
    /// SearchResultGroup.aggregate（逐条正则去尾缀+folding），
    /// 而 groupedResults 全仓无任何消费者；全站搜结果上千时
    /// 每 0.15 秒重扫全表是真机搜索卡死的主因。
    @Published var results: [Movie.Video] = [] {
        didSet { resultsRevision += 1 }
    }
    /// results 版本号：页面据此只在结果真正变化时重算派生列表，
    /// 而非每次 body 渲染（打字/收藏/资源检查都会触发渲染）。
    @Published private(set) var resultsRevision = 0
    @Published var resourceKind: ResourceKindFilter = .all
    /// 搜索加载状态，用于控制进度指示器。
    @Published var isSearching = false
    /// 本轮进度（已返回站数/参与站数），页面显示且可据此取消。
    @Published private(set) var completedSourceCount = 0
    @Published private(set) var totalSourceCount = 0
    /// 本地搜索历史（最近在前）。
    @Published var searchHistory: [String] = []
    /// 搜索失败或空结果提示。
    @Published var errorMessage: String?
    /// 热搜榜（豆瓣当日热门，对齐 Android；当日缓存，失败回退旧缓存）。
    @Published private(set) var hotSearch: [String] = []
    /// 输入建议（爱奇艺 suggest，对齐 Android；空输入时清空、显示热搜）。
    @Published private(set) var suggest: [String] = []
    
    /// 源数据服务（负责多源并发搜索）。
    private let sourceService = SourceService.shared
    /// 搜索请求序号（用于丢弃过期异步结果）。
    private var latestSearchRequestId: UUID = UUID()
    /// 当前搜索任务；新搜索会取消旧任务，避免后台继续占用连接。
    private var searchTask: Task<Void, Never>?
    /// 整轮搜索看门狗：总时限按站数缩放但封顶 420 秒（见
    /// SourceService.searchWatchdogNanoseconds），另加无进展
    /// 停滞判定——单站超时竞速保证任一车道至多 25 秒必有站点
    /// 返回，45 秒零进展即真卡死（网关/主线程被堵），立即取消
    /// 并保留已到结果可重试，不必杀 App。
    private var searchWatchdogTask: Task<Void, Never>?
    private static let stallTimeout: TimeInterval = 45
    /// 最近一次站点返回（进度/partial）时刻，停滞判定基准。
    private var lastProgressAt: Date?
    /// 流式上屏节流：首批立即显示，之后至多约 3 次/秒；节流窗
    /// 内到达的尾批存 pending 由 flush 任务补上屏（旧版直接丢弃
    /// 靠最终 outcome 补齐，整轮卡住时尾批结果永远不上屏）。
    private static let partialThrottle: TimeInterval = 0.35
    private var lastPartialAt: Date?
    private var pendingPartialResults: [Movie.Video]?
    private var partialFlushTask: Task<Void, Never>?
    private var suggestTask: Task<Void, Never>?
    
    /// 初始化时同步加载本地历史记录，确保搜索页首次渲染即可展示。
    init(keyword: String = "") {
        self.keyword = keyword
        loadSearchHistory()
        fetchHotSearch()
    }

    /// 提交搜索并取消尚未完成的旧请求。`sources` 非 nil 时只搜指定站源
    /// （首页搜索设置勾选），nil 时搜全部可搜索站源；两条路径共用同一条
    /// 双车道限并发/单站超时/流式结果/错误回传路径，不再截断站数。
    func submitSearch(sources: [SourceBean]? = nil) {
        let requestId = UUID()
        latestSearchRequestId = requestId
        searchTask?.cancel()
        partialFlushTask?.cancel()
        partialFlushTask = nil
        pendingPartialResults = nil
        lastPartialAt = nil
        completedSourceCount = 0
        totalSourceCount = 0
        lastProgressAt = Date()
        searchTask = Task { [weak self] in
            await self?.search(sources: sources, requestId: requestId)
        }
        let sourceCount = sources?.count ?? ApiConfig.shared.getSearchableSources().count
        totalSourceCount = sourceCount
        let watchdogSeconds = TimeInterval(
            SourceService.searchWatchdogNanoseconds(sourceCount: sourceCount)
        ) / 1_000_000_000
        startWatchdog(requestId: requestId,
                      deadline: Date().addingTimeInterval(watchdogSeconds))
    }

    /// 看门狗轮询（5 秒一检）：无进展停滞或总时限到期即取消本轮，
    /// 保留已上屏结果并给出可重试提示。搜索正常结束/被取消时由
    /// search 的 defer 或 cancelSearch 停掉本任务。
    private func startWatchdog(requestId: UUID, deadline: Date) {
        searchWatchdogTask?.cancel()
        searchWatchdogTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard let self, !Task.isCancelled,
                      requestId == self.latestSearchRequestId,
                      self.isSearching else { return }
                let now = Date()
                let stalled = self.lastProgressAt.map {
                    now.timeIntervalSince($0) > Self.stallTimeout
                } ?? false
                if stalled || now >= deadline {
                    self.tripWatchdog(stalled: stalled)
                    return
                }
            }
        }
    }

    private func tripWatchdog(stalled: Bool) {
        // 先轮换 requestId：被取消的 search 迟到返回时其 defer/
        // 最终赋值都因 id 不匹配被丢弃，不会覆盖这里的提示与结果。
        latestSearchRequestId = UUID()
        searchTask?.cancel()
        searchTask = nil
        partialFlushTask?.cancel()
        partialFlushTask = nil
        // 节流窗里未上屏的尾批先补上，再停搜索。
        if let pending = pendingPartialResults, pending.count > results.count {
            results = pending
        }
        pendingPartialResults = nil
        isSearching = false
        let keepNote = results.isEmpty ? "" : "，已保留现有结果"
        errorMessage = stalled
            ? "搜索长时间无响应，已停止\(keepNote)，请重试"
            : "搜索超时，已停止\(keepNote)，请重试"
    }

    /// 执行搜索。requestId 由 submitSearch 统一发放，旧任务迟到运行
    /// 不得再改写 latestSearchRequestId/isSearching 污染新一轮状态。
    func search(sources: [SourceBean]? = nil, requestId: UUID? = nil) async {
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let requestId = requestId ?? UUID()
        if requestId != latestSearchRequestId {
            // 直接调用（非 submitSearch）时才登记为最新一轮；
            // submitSearch 已登记的旧任务迟到则直接放弃。
            guard !Task.isCancelled else { return }
            latestSearchRequestId = requestId
        }
        guard !Task.isCancelled else { return }
        defer {
            if requestId == latestSearchRequestId {
                isSearching = false
                searchWatchdogTask?.cancel()
                searchWatchdogTask = nil
            }
        }

        isSearching = true
        errorMessage = nil
        results = []
        lastPartialAt = nil
        pendingPartialResults = nil
        completedSourceCount = 0
        lastProgressAt = Date()
        resourceKind = .all

        // 搜索一旦触发就先落历史，保持行为与移动端常见搜索体验一致。
        addToHistory(trimmed)

        let outcome = await sourceService.searchAllOutcome(
            keyword: trimmed, sources: sources,
            onPartialResults: { [weak self] partialResults in
                guard let self, requestId == self.latestSearchRequestId else { return }
                self.handlePartialResults(partialResults, requestId: requestId)
            },
            onProgress: { [weak self] completed, total in
                guard let self, requestId == self.latestSearchRequestId else { return }
                self.completedSourceCount = completed
                self.totalSourceCount = total
                self.lastProgressAt = Date()
            }
        )
        guard requestId == latestSearchRequestId, !Task.isCancelled else { return }
        partialFlushTask?.cancel()
        partialFlushTask = nil
        pendingPartialResults = nil
        completedSourceCount = outcome.completedSourceCount
        totalSourceCount = outcome.searchedSourceCount
        // 最终结果与已上屏相同则不重复赋值，避免整表再 diff 一遍。
        if outcome.videos.count != results.count {
            self.results = outcome.videos
        }
        // 错误不吞：无站源/超时/失败与真无结果分开，首个错误保留给空态显示；
        // 真无结果时 errorMessage 留 nil，由页面按关键词/精准设置组织文案。
        errorMessage = Self.errorMessage(for: outcome)
    }

    /// 流式结果节流上屏：首批立即显示，之后至多约 3 次/秒；
    /// 窗口内到达的批次只更新 pending，由 flush 任务在窗口结束
    /// 时补上屏——整轮随后卡住/被看门狗取消时尾批也不丢。
    private func handlePartialResults(_ partialResults: [Movie.Video], requestId: UUID) {
        lastProgressAt = Date()
        pendingPartialResults = partialResults
        let now = Date()
        guard let lastPartialAt else {
            publishPendingPartialResults()
            return
        }
        let elapsed = now.timeIntervalSince(lastPartialAt)
        if elapsed >= Self.partialThrottle {
            publishPendingPartialResults()
            return
        }
        guard partialFlushTask == nil else { return }
        let delay = Self.partialThrottle - elapsed
        partialFlushTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self, !Task.isCancelled,
                  requestId == self.latestSearchRequestId else { return }
            self.partialFlushTask = nil
            self.publishPendingPartialResults()
        }
    }

    private func publishPendingPartialResults() {
        guard let pending = pendingPartialResults else { return }
        pendingPartialResults = nil
        lastPartialAt = Date()
        if pending.count != results.count {
            results = pending
        }
    }

    static func errorMessage(for outcome: SourceService.SearchOutcome) -> String? {
        if outcome.searchedSourceCount == 0 {
            return "没有可用的搜索站点，请到首页「搜索设置」里勾选"
        }
        if outcome.videos.isEmpty {
            if outcome.timedOutCount > 0, outcome.failedCount == 0 {
                return "搜索超时（\(outcome.timedOutCount) 个站点未响应），请重试"
            }
            if let firstError = outcome.firstError {
                return outcome.timedOutCount > 0
                    ? "\(firstError)（另有 \(outcome.timedOutCount) 个站点超时）"
                    : firstError
            }
            return nil
        }
        // 有结果但部分站源失败/超时/被截断：保留提示，不假装全部成功。
        var notes: [String] = []
        if outcome.timedOutCount > 0 || outcome.failedCount > 0 {
            let parts = [
                outcome.timedOutCount > 0 ? "\(outcome.timedOutCount) 个站点超时" : nil,
                outcome.failedCount > 0 ? "\(outcome.failedCount) 个站点失败" : nil
            ].compactMap { $0 }
            notes.append("部分来源未返回：" + parts.joined(separator: "，"))
        }
        if outcome.truncated {
            notes.append("结果较多，已截断显示")
        }
        return notes.isEmpty ? nil : notes.joined(separator: "；")
    }

    /// 清空当前搜索，并立即取消慢源任务。
    func clearSearch() {
        cancelSearch()
        keyword = ""
        results = []
        completedSourceCount = 0
        totalSourceCount = 0
        errorMessage = nil
    }

    /// 停止所有慢源请求，保留已经到达的结果。`userInitiated` 为
    /// 页面「取消」按钮：有结果时给出已取消提示并保留重试入口；
    /// 页面离开/清空输入走默认路径，不留提示。
    func cancelSearch(userInitiated: Bool = false) {
        latestSearchRequestId = UUID()
        searchTask?.cancel()
        searchTask = nil
        searchWatchdogTask?.cancel()
        searchWatchdogTask = nil
        partialFlushTask?.cancel()
        partialFlushTask = nil
        if let pending = pendingPartialResults, pending.count > results.count {
            results = pending
        }
        pendingPartialResults = nil
        isSearching = false
        if userInitiated, !results.isEmpty {
            errorMessage = "已取消搜索，保留现有结果"
        }
    }

    /// 在指定源搜索。走与全站搜相同的单站超时竞速/上限路径，
    /// 不再直连无超时请求（旧版单站挂起可无限转圈且不可取消）。
    func searchInSource(_ source: SourceBean) async {
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let requestId = UUID()
        latestSearchRequestId = requestId
        defer {
            if requestId == latestSearchRequestId {
                isSearching = false
                searchWatchdogTask?.cancel()
                searchWatchdogTask = nil
            }
        }

        isSearching = true
        errorMessage = nil
        completedSourceCount = 0
        totalSourceCount = 1
        lastProgressAt = Date()
        startWatchdog(requestId: requestId, deadline: Date().addingTimeInterval(60))

        let outcome = await sourceService.searchAllOutcome(
            keyword: trimmed, sources: [source]
        )
        guard requestId == latestSearchRequestId, !Task.isCancelled else { return }
        completedSourceCount = outcome.completedSourceCount
        totalSourceCount = outcome.searchedSourceCount
        self.results = outcome.videos
        errorMessage = Self.errorMessage(for: outcome)
    }
    
    // MARK: - 搜索历史
    
    /// 从本地读取历史。
    private func loadSearchHistory() {
        searchHistory = UserDefaults.standard.stringArray(forKey: HawkConfig.SEARCH_HISTORY) ?? []
    }
    
    /// 新增历史项并去重，最多保留 20 条。
    private func addToHistory(_ keyword: String) {
        searchHistory.removeAll { $0 == keyword }
        searchHistory.insert(keyword, at: 0)
        if searchHistory.count > 20 {
            searchHistory = Array(searchHistory.prefix(20))
        }
        UserDefaults.standard.set(searchHistory, forKey: HawkConfig.SEARCH_HISTORY)
    }
    
    /// 清空历史。
    func clearHistory() {
        searchHistory = []
        UserDefaults.standard.removeObject(forKey: HawkConfig.SEARCH_HISTORY)
    }
    
    /// 删除单条历史。
    func removeFromHistory(_ keyword: String) {
        searchHistory.removeAll { $0 == keyword }
        UserDefaults.standard.set(searchHistory, forKey: HawkConfig.SEARCH_HISTORY)
    }
}

// MARK: - 热搜 / 建议（对齐 Android SearchViewModel）

extension SearchViewModel {
    private static var hotCacheKey: String { "search_hot_cache" }
    private static var hotDayKey: String { "search_hot_day" }

    /// 拉取豆瓣当日热门作热搜榜：当日缓存命中直接用，失败回退旧缓存。
    func fetchHotSearch() {
        let today = Self.dayFormatter.string(from: Date())
        let defaults = UserDefaults.standard
        if defaults.string(forKey: Self.hotDayKey) == today,
           let cached = defaults.string(forKey: Self.hotCacheKey) {
            let titles = Self.parseHotTitles(cached)
            if !titles.isEmpty { hotSearch = titles; return }
        }
        Task { @MainActor [weak self] in
            let year = Calendar.current.component(.year, from: Date())
            let url = "https://movie.douban.com/j/new_search_subjects?sort=U&range=0,10&tags=&playable=1&start=0&year_range=\(year),\(year)"
            if let body = await Self.fetchText(url, referer: "https://movie.douban.com/") {
                let titles = Self.parseHotTitles(body)
                if !titles.isEmpty {
                    defaults.set(body, forKey: Self.hotCacheKey)
                    defaults.set(today, forKey: Self.hotDayKey)
                    self?.hotSearch = titles
                    return
                }
            }
            if let cached = defaults.string(forKey: Self.hotCacheKey) {
                self?.hotSearch = Self.parseHotTitles(cached)
            }
        }
    }

    /// 输入变化时拉建议（调用方负责 120ms 防抖与单字不延迟，口径同 Android）。
    func fetchSuggest(_ text: String) {
        suggestTask?.cancel()
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { suggest = []; return }
        suggestTask = Task { @MainActor [weak self] in
            let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? trimmed
            let body = await Self.fetchText("https://suggest.video.iqiyi.com/?if=mobile&key=\(encoded)", timeout: 2)
            guard !Task.isCancelled, let body else { return }
            self?.suggest = Self.parseSuggest(body)
        }
    }

    func clearSuggest() {
        suggestTask?.cancel()
        suggest = []
    }

    private static var dayFormatter: DateFormatter {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.locale = Locale(identifier: "zh_CN")
        return formatter
    }

    private static func fetchText(_ urlString: String, referer: String? = nil, timeout: TimeInterval = 10) async -> String? {
        guard let url = URL(string: urlString) else { return nil }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")
        if let referer { request.setValue(referer, forHTTPHeaderField: "Referer") }
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? false
        else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func parseHotTitles(_ json: String) -> [String] {
        guard let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let items = object["data"] as? [[String: Any]] else { return [] }
        return items.prefix(20).compactMap { item in
            (item["title"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        }
    }

    private static func parseSuggest(_ json: String) -> [String] {
        guard let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let items = object["data"] as? [[String: Any]] else { return [] }
        return items.prefix(20).compactMap { item in
            let name = item["name"] as? String ?? ""
            let title = item["title"] as? String ?? ""
            if !name.isEmpty { return name }
            return title.isEmpty ? nil : title
        }
    }
}
