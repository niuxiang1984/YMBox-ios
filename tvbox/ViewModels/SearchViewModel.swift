import Foundation
import SwiftUI

/// 搜索 ViewModel
@MainActor
class SearchViewModel: ObservableObject {
    /// 搜索关键词输入。
    @Published var keyword: String = ""
    /// 当前结果列表。
    @Published var results: [Movie.Video] = [] {
        didSet { groupedResults = SearchResultGroup.aggregate(results) }
    }
    @Published private(set) var groupedResults: [SearchResultGroup] = []
    @Published var resourceKind: ResourceKindFilter = .all
    var filteredGroups: [SearchResultGroup] {
        let cloudKeys = Set(ApiConfig.shared.sourceBeanList.filter(\.isSearchOnly).map(\.key))
        return groupedResults.filter { group in
            group.resources.contains { resourceKind.includes($0, cloudSourceKeys: cloudKeys) }
        }
    }
    /// 搜索加载状态，用于控制进度指示器。
    @Published var isSearching = false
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
    /// 整轮搜索总时限看门狗：单源超时已竞速兜底，这里再防整轮
    /// 极端情况下无限转圈，到时保留已到结果并报错可重试。时限按
    /// 站数缩放（全站搜站数不限），不再固定 60 秒腰斩慢站排队。
    private var searchWatchdogTask: Task<Void, Never>?
    /// 上次流式结果上屏时刻：全站搜 partial 可达数十次，合并刷新
    /// 避免列表反复重排；首批结果立即上屏，尾批由最终 outcome 兜底。
    private var lastPartialAt: Date?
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
        searchWatchdogTask?.cancel()
        searchTask = Task { [weak self] in
            await self?.search(sources: sources, requestId: requestId)
        }
        let sourceCount = sources?.count ?? ApiConfig.shared.getSearchableSources().count
        let watchdogNanoseconds = SourceService.searchWatchdogNanoseconds(sourceCount: sourceCount)
        searchWatchdogTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: watchdogNanoseconds)
            guard let self, !Task.isCancelled,
                  requestId == self.latestSearchRequestId, self.isSearching else { return }
            self.latestSearchRequestId = UUID()
            self.searchTask?.cancel()
            self.searchTask = nil
            self.isSearching = false
            self.errorMessage = "搜索超时，请重试"
        }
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
        resourceKind = .all

        // 搜索一旦触发就先落历史，保持行为与移动端常见搜索体验一致。
        addToHistory(trimmed)

        let outcome = await sourceService.searchAllOutcome(
            keyword: trimmed, sources: sources
        ) { [weak self] partialResults in
            guard let self, requestId == self.latestSearchRequestId else { return }
            // 流式上屏合并：首批立即显示，之后至多约 6 次/秒刷新，
            // 全站搜数十站陆续返回不反复重排列表；被合并掉的尾批
            // 由下方最终 outcome 一次性补齐，不丢结果。
            let now = Date()
            if let lastPartialAt = self.lastPartialAt,
               now.timeIntervalSince(lastPartialAt) < 0.15 {
                return
            }
            self.lastPartialAt = now
            self.results = partialResults
        }
        guard requestId == latestSearchRequestId, !Task.isCancelled else { return }
        self.results = outcome.videos
        // 错误不吞：无站源/超时/失败与真无结果分开，首个错误保留给空态显示；
        // 真无结果时 errorMessage 留 nil，由页面按关键词/精准设置组织文案。
        errorMessage = Self.errorMessage(for: outcome)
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
        // 有结果但部分站源失败/超时：保留提示，不假装全部成功。
        if outcome.timedOutCount > 0 || outcome.failedCount > 0 {
            let parts = [
                outcome.timedOutCount > 0 ? "\(outcome.timedOutCount) 个站点超时" : nil,
                outcome.failedCount > 0 ? "\(outcome.failedCount) 个站点失败" : nil
            ].compactMap { $0 }
            return "部分来源未返回：" + parts.joined(separator: "，")
        }
        return nil
    }

    /// 清空当前搜索，并立即取消慢源任务。
    func clearSearch() {
        cancelSearch()
        keyword = ""
        results = []
        errorMessage = nil
    }

    /// 页面离开或用户清空输入时停止所有慢源请求，同时保留已经到达的结果。
    func cancelSearch() {
        latestSearchRequestId = UUID()
        searchTask?.cancel()
        searchTask = nil
        searchWatchdogTask?.cancel()
        searchWatchdogTask = nil
        isSearching = false
    }
    
    /// 在指定源搜索
    func searchInSource(_ source: SourceBean) async {
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let requestId = UUID()
        latestSearchRequestId = requestId
        defer {
            if requestId == latestSearchRequestId { isSearching = false }
        }

        isSearching = true
        errorMessage = nil

        do {
            let videos = try await sourceService.search(sourceBean: source, keyword: trimmed)
            guard requestId == latestSearchRequestId else { return }
            self.results = videos
        } catch {
            guard requestId == latestSearchRequestId else { return }
            errorMessage = error.localizedDescription
        }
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
