import Foundation
import SwiftUI
import Combine

struct HomeRecommendationSection: Identifiable, Codable {
    let sort: MovieSort.SortData
    var filters: [String: String]
    var contributingSorts: [MovieSort.SortData] = []
    var videos: [Movie.Video] = []
    var isLoading = true
    var errorMessage: String?
    /// 是否已尝试加载（懒加载分区未滚动到时为 false，显示骨架而非空态）。
    var hasLoaded = true
    var id: String { sort.id }
    var isMixed: Bool { !contributingSorts.isEmpty }
    var isPopular: Bool {
        guard !isMixed else { return false }
        let popular = HomeViewModel.popularFilters(for: sort)
        return !popular.isEmpty && popular.allSatisfy { filters[$0.key] == $0.value }
    }
    /// 源分类直出：分区标题就是源声明的分类名，不再本地归组改名。
    var title: String { sort.name }
    var subtitle: String { isPopular ? "按当前来源提供的热度排序" : "" }
}

/// 首页 ViewModel
@MainActor
class HomeViewModel: ObservableObject {
    /// 分类列表（包含手动注入的"推荐"分类）。
    @Published var sorts: [MovieSort.SortData] = []
    /// 当前选中的分类。
    @Published var selectedSort: MovieSort.SortData?
    /// 源分类直出（不含合成“推荐”与 my0 推荐分类），普通布局 Tab 与沉浸分区共用。
    var categorySorts: [MovieSort.SortData] {
        sorts.filter { !$0.isRecommendation && $0.id != Self.recommendationSortID }
    }
    /// 热门推荐分类只作 Hero 轮播数据源（20 张），不作下方分区；
    /// homeContent 列表为空时取「热门推荐/推荐」分类的已载数据兜底。
    var heroVideos: [Movie.Video] {
        if !homeVideos.isEmpty { return homeVideos }
        if let hot = recommendationSections.first(where: {
            Self.isHotRecommendationName($0.sort.name) && !$0.videos.isEmpty
        }) {
            return hot.videos
        }
        return recommendationSections.first(where: { !$0.videos.isEmpty })?.videos ?? []
    }

    static func isHotRecommendationName(_ name: String) -> Bool {
        name == "热门推荐" || name == "推荐"
    }
    static let recommendationSortID = "my0"

    /// 首页推荐内容（对应"推荐"分类）。
    @Published var homeVideos: [Movie.Video] = []
    /// 普通分类的视频列表（分页加载）。
    @Published var categoryVideos: [Movie.Video] = []
    /// 页面加载状态（分类加载与分页共用）。
    @Published var isLoading = false
    /// 当前分类的分页页码。
    @Published var currentPage = 1
    /// 是否还有下一页。
    @Published var hasMore = true
    /// 错误提示文案。
    @Published var errorMessage: String?
    @Published private(set) var selectedFilters: [String: String] = [:]
    @Published private(set) var recommendationSections: [HomeRecommendationSection] = []
    @Published private(set) var isLoadingRecommendations = false
    @Published private(set) var recommendationFilters: [String: String] = [:]
    @Published private(set) var sourceRecoveryMessage: String?
    private var lastSuccessfulSource: SourceBean?
    private var unavailableSource: SourceBean?
    /// 当前生效筛选：仅源声明的 filters（合成年份/地区/类型维度已删除）。
    var activeFilters: [String: String] {
        selectedSort?.isRecommendation == true ? [:] : selectedFilters
    }
    var filteredHomeVideos: [Movie.Video] { homeVideos }
    /// 下方分区不展示热门推荐分类：它以 Hero 轮播大海报形式展示，
    /// 其余分类（站点本身）正常显示。但过滤后一个分区都不剩时
    /// （源只有热门推荐/my0 分类）回退展示全部，不能过滤成空白。
    var visibleRecommendationSections: [HomeRecommendationSection] {
        let filtered = recommendationSections.filter {
            !$0.sort.isRecommendation && $0.sort.id != Self.recommendationSortID
                && !Self.isHotRecommendationName($0.sort.name)
        }
        return filtered.isEmpty ? recommendationSections : filtered
    }
    var displayedVideos: [Movie.Video] {
        selectedSort?.isRecommendation == true
            ? Self.uniqueVideos(homeVideos + recommendationSections.flatMap(\.videos))
            : categoryVideos
    }
    /// 只展示当前分类源声明的筛选项；推荐态无筛选。
    var browseFilters: [MovieSort.SortFilter] {
        guard let sort = selectedSort, !sort.isRecommendation else { return [] }
        return sort.filters.filter { !$0.values.isEmpty }
    }
    private func recommendationSourceFilters(for sort: MovieSort.SortData) -> [String: String] {
        guard currentSource()?.type != 0 else { return [:] }
        return Self.popularFilters(for: sort)
    }
    typealias SortLoader = @MainActor (SourceBean) async throws -> (sorts: [MovieSort.SortData], homeVideos: [Movie.Video])
    typealias ListLoader = @MainActor (SourceBean, MovieSort.SortData, Int, [String: String]) async throws -> [Movie.Video]
    private let sortLoader: SortLoader
    private let listLoader: ListLoader
    private let currentSource: @MainActor () -> SourceBean?
    private let fallbackSources: @MainActor () -> [SourceBean]
    private let selectHomeSource: @MainActor (SourceBean) -> Void
    @Published private(set) var isLoadingHome = false
    @Published private(set) var homeLoadMessage: String?
    private var homeBudget: HomeLoadBudget?
    private let homeBudgetSeconds: Double
    private let homeRequestSeconds: Double
    private let snapshotStore: HomeSnapshotStore
    private var loadedSource: SourceBean?
    private var homeRequestID = UUID()
    private var recommendationRequestID = UUID()
    private var refreshRequestID = UUID()
    
    /// 标记上次加载是否因网络错误失败（用于网络恢复自动重试）。
    private var lastLoadFailedDueToNetwork = false
    private var networkRestoredCancellable: AnyCancellable?
    /// 当前分类请求。切换分类时主动取消，避免旧请求占用连接或覆盖新状态。
    private var categoryLoadTask: Task<Void, Never>?
    /// 分类请求代次。即使上游忽略取消，也只有最新一代可以回写界面。
    private var categoryRequestID = UUID()
    
    init(
        currentSource: @escaping @MainActor () -> SourceBean? = { ApiConfig.shared.homeSourceBean },
        fallbackSources: @escaping @MainActor () -> [SourceBean] = { ApiConfig.shared.sourceBeanList.filter { $0.isHomeEligible } },
        selectHomeSource: @escaping @MainActor (SourceBean) -> Void = { ApiConfig.shared.setHomeSource($0) },
        sortLoader: @escaping SortLoader = { try await SourceService.shared.getSort(sourceBean: $0, maxRetries: 0) },
        // 猫源冷启动要拉起内嵌 Node 引擎并下载 bundle，单请求 6 秒
        // 会在首页数据回来前掐断并触发换源恢复，表现为首页不显示；
        // 放宽到单请求 15 秒、总预算 35 秒（与网关 20 秒调用超时对齐）。
        homeBudgetSeconds: Double = 35,
        homeRequestSeconds: Double = 15,
        snapshotStore: HomeSnapshotStore? = nil,
        listLoader: @escaping ListLoader = { source, sort, page, filters in
            try await SourceService.shared.getList(sourceBean: source, sortData: sort, page: page, filters: filters)
        }
    ) {
        self.homeBudgetSeconds = homeBudgetSeconds
        self.homeRequestSeconds = homeRequestSeconds
        self.snapshotStore = snapshotStore ?? HomeSnapshotStore()
        self.currentSource = currentSource
        self.fallbackSources = fallbackSources
        self.selectHomeSource = selectHomeSource
        self.sortLoader = sortLoader
        self.listLoader = listLoader
        setupNetworkRestoredAutoRetry()
    }
    
    private func beginHomeLoad() -> HomeLoadBudget {
        homeBudget?.cancel()
        let budget = HomeLoadBudget(seconds: homeBudgetSeconds, requestSeconds: homeRequestSeconds)
        homeBudget = budget
        isLoadingHome = true
        homeLoadMessage = nil
        return budget
    }

    private func finishHomeLoad(_ budget: HomeLoadBudget) {
        guard homeBudget === budget else { return }
        if budget.isExpired {
            homeLoadMessage = "本次加载等待过久，已停止自动尝试。可刷新重试或切换来源。"
            sourceRecoveryMessage = nil
        } else if homeLoadMessage == "正在显示上次内容，后台更新中…" {
            homeLoadMessage = nil
        }
        budget.cancel()
        homeBudget = nil
        isLoadingHome = false
        isLoadingRecommendations = false
        if categoryLoadTask == nil { isLoading = false }
    }

    func stopHomeLoading() {
        homeBudget?.cancel()
        homeBudget = nil
        homeRequestID = UUID()
        recommendationRequestID = UUID()
        refreshRequestID = UUID()
        isLoadingHome = false
        isLoadingRecommendations = false
        if categoryLoadTask == nil { isLoading = false }
        for index in recommendationSections.indices { recommendationSections[index].isLoading = false }
        sourceRecoveryMessage = nil
        homeLoadMessage = "已停止加载，已加载的内容仍可浏览"
    }

    /// 保留普通页面返回时的选择；设置页更换来源后必须重新加载分类。
    func refreshIfNeeded() async {
        guard sorts.isEmpty || loadedSource != currentSource() else { return }
        await refresh()
    }

    /// 加载分类列表
    func loadSorts() async {
        let budget = beginHomeLoad()
        defer { finishHomeLoad(budget) }
        let requestID = UUID()
        homeRequestID = requestID
        recommendationRequestID = UUID()
        isLoadingRecommendations = false
        sourceRecoveryMessage = nil
        unavailableSource = nil
        guard let source = currentSource() else {
            sorts = []
            selectedSort = nil
            homeVideos = []
            recommendationSections = []
            recommendationFilters = [:]
            selectedFilters = [:]
            isLoading = false
            errorMessage = "请先在设置中配置首页来源"
            return
        }
        if loadedSource != source {
            if loadedSource != nil { selectedSort = .home() }
            selectedFilters = [:]
            recommendationFilters = [:]
            homeVideos = []
            recommendationSections = []
            sorts = []
        }
        if homeVideos.isEmpty, recommendationSections.isEmpty, let cached = snapshotStore.snapshot(for: source) {
            sorts = cached.sorts
            homeVideos = cached.videos
            recommendationSections = cached.sections
            loadedSource = source
            selectedSort = .home()
            homeLoadMessage = "正在显示上次内容，后台更新中…"
        }
        if selectedSort == nil { selectedSort = .home() }
        isLoading = true
        defer { if homeRequestID == requestID, categoryLoadTask == nil { isLoading = false } }
        errorMessage = nil
        
        do {
            // 首页存在多个同类影视源；首轮失败时立即切换，避免在失效域名上重复等待。
            let result = try await budget.run { try await self.sortLoader(source) }
            guard homeRequestID == requestID, currentSource() == source, !Task.isCancelled else { return }
            guard !result.sorts.isEmpty || !result.homeVideos.isEmpty else {
                throw SourceError.parseError("接口没有返回分类或影片")
            }
            applySortResult(result, source: source)
            lastLoadFailedDueToNetwork = false
        } catch {
            guard homeRequestID == requestID, currentSource() == source, !Task.isCancelled else { return }
            if budget.isFinished { return }
            if !displayedVideos.isEmpty {
                homeLoadMessage = "暂时无法更新，已保留上次内容，可稍后刷新"
                return
            }
            await recoverUnavailableSource(source, homeRequest: requestID, reason: error.localizedDescription, budget: budget)
            lastLoadFailedDueToNetwork = errorMessage != nil && error.isNetworkConnectionError
            return
        }
        
        isLoading = false
        if errorMessage == nil, selectedSort?.isRecommendation == true { await loadRecommendations(budget: budget) }
    }

    private func applySortResult(
        _ result: (sorts: [MovieSort.SortData], homeVideos: [Movie.Video]),
        source: SourceBean
    ) {
        // 上游没有首页影片时，从分类补充内容，仍可进入推荐页。
        var allSorts = [MovieSort.SortData.home()]
        allSorts.append(contentsOf: result.sorts.filter { !$0.isRecommendation && $0.id != Self.recommendationSortID })

        sorts = allSorts
        if loadedSource != source || !result.homeVideos.isEmpty {
            homeVideos = Self.uniqueVideos(result.homeVideos)
        }
        if loadedSource != source { recommendationSections = [] }
        errorMessage = nil

        // 切源后尽量保留同名分类；若新源不存在该分类，则进入首个可用分类。
        selectedSort = Self.preferredSort(previous: selectedSort, available: allSorts, sameSource: loadedSource == source)
        if loadedSource != source {
            selectedFilters = [:]
            recommendationFilters = [:]
        }
        selectedFilters = selectedFilters.filter { key, value in
            browseFilters.contains { $0.key == key && $0.values.contains { $0.v == value } }
        }
        loadedSource = source
    }

    /// 只使用上游明确声明的热度筛选，不向不支持的接口猜测参数。
    nonisolated static func popularFilters(for sort: MovieSort.SortData) -> [String: String] {
        for filter in sort.filters where ["by", "sort", "order", "orderby"].contains(filter.key.lowercased()) || filter.name.contains("排序") {
            if let hot = filter.values.first(where: { value in
                !value.v.isEmpty && (["热门", "热度", "人气", "点击", "播放", "最热"].contains { value.n.contains($0) }
                    || ["hits", "hits_day", "hits_week", "hits_month", "hot", "popularity"].contains(value.v.lowercased()))
            }) { return [filter.key: hot.v] }
        }
        return [:]
    }

    /// 源分类直出的分区顺序：保持源声明顺序（不含推荐/my0）。
    static func recommendationCategories(from sorts: [MovieSort.SortData]) -> [MovieSort.SortData] {
        var seen = Set<String>()
        return sorts.filter { !$0.isRecommendation && $0.id != recommendationSortID && seen.insert($0.id).inserted }
    }

    /// 旧“其他”混合分区 ID，仅保留常量兼容历史快照解码，不再生成该分区。
    static let othersSectionID = "__tvbox_home_others__"

    /// 每次最多三路分类请求；小分页额外补一页，总量有界且不执行播放/网盘转存。
    func loadRecommendations(budget suppliedBudget: HomeLoadBudget? = nil) async {
        guard let source = currentSource(), loadedSource == source else { return }
        let budget = suppliedBudget ?? beginHomeLoad()
        defer { if suppliedBudget == nil { finishHomeLoad(budget) } }
        let requestID = UUID()
        recommendationRequestID = requestID
        // 源分类直出：每个源分类一个分区，保持源顺序。首屏先载前 4 个，
        // 其余懒加载（滚动到时 loadSectionIfNeeded），避免多分类源请求爆炸。
        let eagerCount = 4
        let previousSections = recommendationSections
        let plans = Self.recommendationCategories(from: sorts).enumerated().map { index, sort in
            var plan = HomeRecommendationSection(sort: sort, filters: recommendationSourceFilters(for: sort))
            if let previous = previousSections.first(where: { $0.id == plan.id && $0.filters == plan.filters }) {
                plan.videos = previous.videos
            }
            plan.isLoading = index < eagerCount
            plan.hasLoaded = index < eagerCount || !plan.videos.isEmpty
            return plan
        }
        recommendationSections = plans
        isLoadingRecommendations = !plans.isEmpty
        defer {
            if recommendationRequestID == requestID { isLoadingRecommendations = false }
        }
        let loader = listLoader
        await withTaskGroup(of: HomeRecommendationSection.self) { group in
            var iterator = Array(plans.prefix(eagerCount)).makeIterator()
            func enqueue(_ plan: HomeRecommendationSection) {
                group.addTask { @MainActor in
                    var section = plan
                    do {
                        try Task.checkCancellation()
                        let preview = try await self.categoryPreview(source: source, sort: plan.sort, filters: plan.filters, budget: budget)
                        section.filters = preview.filters
                        section.videos = Self.uniqueVideos(preview.videos)
                        if !section.videos.isEmpty, section.videos.count < 12 {
                            do {
                                try Task.checkCancellation()
                                guard self.recommendationRequestID == requestID, self.currentSource() == source else {
                                    throw CancellationError()
                                }
                                let pageFilters = section.filters
                                let more = try await budget.run { try await loader(source, plan.sort, 2, pageFilters) }
                                section.videos = Self.uniqueVideos(section.videos + more)
                            } catch is CancellationError { throw CancellationError() }
                            catch { section.errorMessage = "部分内容未能加载，可重试或进入分类查看更多" }
                        }
                        section.videos = Array(section.videos.prefix(24))
                    } catch is CancellationError {
                        section.errorMessage = "加载已取消，请重试"
                    } catch {
                        section.errorMessage = "暂时无法加载，请重试或切换来源"
                    }
                    section.isLoading = false
                    section.hasLoaded = true
                    return section
                }
            }
            for _ in 0..<3 { if let plan = iterator.next() { enqueue(plan) } }
            for await loadedSection in group {
                var section = loadedSection
                guard recommendationRequestID == requestID, currentSource() == source, !Task.isCancelled else {
                    group.cancelAll()
                    break
                }
                if let index = recommendationSections.firstIndex(where: { $0.id == section.id }) {
                    if section.videos.isEmpty, section.errorMessage != nil {
                        section.videos = recommendationSections[index].videos
                    }
                    recommendationSections[index] = section
                }
                if let plan = iterator.next() { enqueue(plan) }
            }
        }
        guard recommendationRequestID == requestID else { return }
        for index in recommendationSections.indices where recommendationSections[index].isLoading {
            recommendationSections[index].isLoading = false
            recommendationSections[index].hasLoaded = false
        }
        guard !Task.isCancelled, currentSource() == source else { return }
        if !homeVideos.isEmpty || recommendationSections.contains(where: { !$0.videos.isEmpty }) {
            lastSuccessfulSource = source
            if recommendationFilters.isEmpty {
                snapshotStore.save(source: source, sorts: sorts, videos: homeVideos, sections: recommendationSections)
            }
        } else if selectedSort?.isRecommendation == true,
                  recommendationSections.allSatisfy({ $0.hasLoaded }) {
            // 还有懒加载分区未尝试时不判源失效，滚动到时再逐个加载。
            guard !budget.isFinished else { return }
            await recoverUnavailableSource(source, homeRequest: homeRequestID, recommendationRequest: requestID,
                                           reason: "来源未返回影片，首页和分类内容均不可用", budget: budget)
        }
    }

    /// 懒加载单个分区（滚动到时调用）；已加载/加载中/已报错不重复请求。
    func loadSectionIfNeeded(_ sectionID: String) {
        guard let index = recommendationSections.firstIndex(where: { $0.id == sectionID }),
              !recommendationSections[index].hasLoaded,
              !recommendationSections[index].isLoading,
              recommendationSections[index].errorMessage == nil,
              let source = currentSource(), loadedSource == source else { return }
        recommendationSections[index].isLoading = true
        let plan = recommendationSections[index]
        Task { await loadSection(plan, source: source) }
    }

    /// 分区错误重试（只重载该分区）。
    func retrySection(_ sectionID: String) {
        guard let index = recommendationSections.firstIndex(where: { $0.id == sectionID }),
              !recommendationSections[index].isLoading,
              let source = currentSource(), loadedSource == source else { return }
        recommendationSections[index].errorMessage = nil
        recommendationSections[index].hasLoaded = false
        loadSectionIfNeeded(sectionID)
    }

    private func loadSection(_ plan: HomeRecommendationSection, source: SourceBean) async {
        let budget = HomeLoadBudget(seconds: homeBudgetSeconds, requestSeconds: homeRequestSeconds)
        defer { budget.cancel() }
        var section = plan
        do {
            let preview = try await categoryPreview(source: source, sort: plan.sort, filters: plan.filters, budget: budget)
            section.filters = preview.filters
            section.videos = Self.uniqueVideos(preview.videos)
            if !section.videos.isEmpty, section.videos.count < 12 {
                let pageFilters = section.filters
                if let more = try? await budget.run({ try await self.listLoader(source, plan.sort, 2, pageFilters) }) {
                    section.videos = Self.uniqueVideos(section.videos + more)
                }
            }
            section.videos = Array(section.videos.prefix(24))
        } catch is CancellationError {
            section.hasLoaded = false
        } catch {
            section.errorMessage = "暂时无法加载，请重试或切换来源"
            section.hasLoaded = true
        }
        section.isLoading = false
        guard currentSource() == source,
              let index = recommendationSections.firstIndex(where: { $0.id == section.id }),
              recommendationSections[index].isLoading else { return }
        if section.videos.isEmpty, section.errorMessage != nil {
            section.videos = recommendationSections[index].videos
        }
        recommendationSections[index] = section
        if !section.videos.isEmpty {
            lastSuccessfulSource = source
            snapshotStore.save(source: source, sorts: sorts, videos: homeVideos, sections: recommendationSections)
        }
    }

    @discardableResult
    func openRecommendation(_ section: HomeRecommendationSection) -> Task<Void, Never>? {
        guard let sort = sorts.first(where: { $0.id == section.sort.id }) else { return nil }
        selectedSort = sort
        selectedFilters = section.filters
        return reloadSelectedCategory()
    }

    static func preferredSort(previous: MovieSort.SortData?, available: [MovieSort.SortData], sameSource: Bool) -> MovieSort.SortData? {
        guard let previous else { return available.first }
        if sameSource, let sameID = available.first(where: { $0.id == previous.id }) { return sameID }
        return available.first { $0.name == previous.name } ?? available.first
    }

    /// 空分类占位不代表来源可用；失败时只切换到实际返回影片的来源。
    private func recoverUnavailableSource(
        _ failedSource: SourceBean,
        homeRequest: UUID,
        recommendationRequest: UUID? = nil,
        reason: String,
        budget: HomeLoadBudget
    ) async {
        guard homeRequestID == homeRequest, currentSource() == failedSource, !Task.isCancelled else { return }
        isLoading = true
        sourceRecoveryMessage = "\(failedSource.name)暂时没有可用首页，正在尝试其他来源…"
        let fallback = await firstAvailableFallback(excluding: failedSource, budget: budget)
        guard homeRequestID == homeRequest, currentSource() == failedSource, !Task.isCancelled,
              recommendationRequest == nil || recommendationRequestID == recommendationRequest else { return }
        isLoading = false
        guard !budget.isFinished else { return }
        guard let fallback else {
            sourceRecoveryMessage = nil
            errorMessage = "\(failedSource.name)暂时无法提供首页内容。\(reason)。请重试或切换其他来源。"
            if sorts.isEmpty { sorts = [.home()] }
            selectedSort = .home()
            return
        }
        selectHomeSource(fallback.source)
        selectedSort = .home()
        applySortResult(fallback.result, source: fallback.source)
        unavailableSource = failedSource
        sourceRecoveryMessage = "\(failedSource.name)暂时不可用，已切换到\(fallback.source.name)"
        lastLoadFailedDueToNetwork = false
        lastSuccessfulSource = fallback.source
        await loadRecommendations(budget: budget)
    }

    func retryUnavailableSource() async {
        guard let source = unavailableSource else { return }
        selectHomeSource(source)
        await refresh()
    }

    private typealias FallbackResult = (source: SourceBean, result: (sorts: [MovieSort.SortData], homeVideos: [Movie.Video]))

    private func firstAvailableFallback(excluding failedSource: SourceBean, budget: HomeLoadBudget) async -> FallbackResult? {
        var tried = Set([failedSource.key])
        let configuredSources = fallbackSources()
        // 只恢复当前配置仍包含的来源，不能跳回上一个接口的同名站点。
        if let previous = lastSuccessfulSource, configuredSources.contains(previous), tried.insert(previous.key).inserted {
            if let result = try? await loadFallback(previous, budget: budget) { return result }
        }
        guard !Task.isCancelled else { return nil }
        let candidates = configuredSources.filter { tried.insert($0.key).inserted }
        // 可用来源可能位于配置末尾；限制并发数，而不是截断候选列表。
        // firstSuccessfulSource 最多同时检查三个来源，找到影片后取消其余请求。
        return await firstSuccessfulSource(in: candidates, budget: budget)
    }

    private func firstSuccessfulSource(in candidates: [SourceBean], budget: HomeLoadBudget) async -> FallbackResult? {
        await withTaskGroup(of: FallbackResult?.self) { group in
            var iterator = candidates.makeIterator()
            func enqueue(_ source: SourceBean) {
                group.addTask { try? await self.loadFallback(source, budget: budget) }
            }
            for _ in 0..<3 { if let source = iterator.next() { enqueue(source) } }
            for await fallback in group {
                if Task.isCancelled || budget.isFinished { group.cancelAll(); break }
                if let fallback {
                    group.cancelAll()
                    return fallback
                }
                if let source = iterator.next() { enqueue(source) }
            }
            return nil
        }
    }

    private func loadFallback(_ source: SourceBean, budget: HomeLoadBudget) async throws -> FallbackResult {
        try Task.checkCancellation()
        var result = try await budget.run { try await self.sortLoader(source) }
        try Task.checkCancellation()
        if result.homeVideos.isEmpty {
            // 推荐展示数量不应限制来源可用性检查。
            for sort in Self.recommendationCategories(from: result.sorts) {
                try Task.checkCancellation()
                guard !budget.isFinished else { throw HomeLoadBudget.Failure.timedOut }
                let filters = source.type == 0 ? [:] : Self.popularFilters(for: sort)
                if let preview = try? await categoryPreview(source: source, sort: sort, filters: filters, budget: budget), !preview.videos.isEmpty {
                    result.homeVideos = Array(Self.uniqueVideos(preview.videos).prefix(24))
                    break
                }
            }
        }
        try Task.checkCancellation()
        guard !result.homeVideos.isEmpty else {
            throw SourceError.parseError("来源未返回可用影片")
        }
        return (source, result)
    }

    /// 排序是可选增强；它不可用时保留年份/地区条件，只移除热门排序。
    private func categoryPreview(source: SourceBean, sort: MovieSort.SortData, filters: [String: String], budget: HomeLoadBudget) async throws -> (videos: [Movie.Video], filters: [String: String]) {
        let popular = Self.popularFilters(for: sort)
        let defaultOrder = filters.filter { popular[$0.key] != $0.value }
        do {
            let videos = try await budget.run { try await self.listLoader(source, sort, 1, filters) }
            if !videos.isEmpty || defaultOrder == filters { return (videos, filters) }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if defaultOrder == filters { throw error }
        }
        try Task.checkCancellation()
        return (try await budget.run { try await self.listLoader(source, sort, 1, defaultOrder) }, defaultOrder)
    }

    /// 网络恢复时，若上次因网络错误导致首页为空，自动重新加载。
    private func setupNetworkRestoredAutoRetry() {
        networkRestoredCancellable = NetworkMonitor.shared.networkRestoredPublisher
            .sink { [weak self] in
                guard let self else { return }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    guard self.lastLoadFailedDueToNetwork || (self.sorts.isEmpty && self.homeVideos.isEmpty) else { return }
                    await self.refresh()
                }
            }
    }
    
    /// 选择分类
    @discardableResult
    func selectSort(_ sort: MovieSort.SortData) -> Task<Void, Never>? {
        guard selectedSort?.id != sort.id else { return nil }
        if isLoadingHome { stopHomeLoading() }
        cancelCategoryLoad()
        // 切分类时先重置分页状态，避免旧分类残留数据闪烁。
        selectedSort = sort
        selectedFilters = [:]
        errorMessage = nil
        categoryVideos = []
        currentPage = 1
        hasMore = true
        
        if sort.isRecommendation {
            // 未载分区滚动到时懒加载；仅无分区时整组加载。
            guard recommendationSections.isEmpty else { return nil }
            return Task { await loadRecommendations() }
        } else {
            return beginCategoryLoad(page: 1, sort: sort)
        }
    }

    @discardableResult
    func selectFilter(key: String, value: String) -> Task<Void, Never>? {
        guard let sort = selectedSort, !sort.isRecommendation,
              let filter = browseFilters.first(where: { $0.key == key }),
              value.isEmpty || filter.values.contains(where: { $0.v == value }),
              (selectedFilters[key] ?? "") != value else { return nil }
        selectedFilters[key] = value.isEmpty ? nil : value
        return reloadSelectedCategory()
    }

    /// 筛选弹层“确定”：整组替换（仅保留源声明项）后只重载一次。
    @discardableResult
    func applyFilters(_ selections: [String: String]) -> Task<Void, Never>? {
        guard let sort = selectedSort, !sort.isRecommendation else { return nil }
        let declared = selections.filter { key, value in
            !value.isEmpty && sort.filters.contains { $0.key == key && $0.values.contains { $0.v == value } }
        }
        guard declared != selectedFilters else { return nil }
        selectedFilters = declared
        return reloadSelectedCategory()
    }

    @discardableResult
    func clearFilters() -> Task<Void, Never>? {
        guard !selectedFilters.isEmpty else { return nil }
        selectedFilters = [:]
        return reloadSelectedCategory()
    }

    private func reloadSelectedCategory() -> Task<Void, Never>? {
        guard let sort = selectedSort, !sort.isRecommendation else { return nil }
        cancelCategoryLoad()
        categoryVideos = []
        currentPage = 1
        hasMore = true
        errorMessage = nil
        return beginCategoryLoad(page: 1, sort: sort)
    }

    func retryCategoryPage() async {
        guard !isLoading, let sort = selectedSort else { return }
        errorMessage = nil
        hasMore = true
        await loadCategoryVideos(page: categoryVideos.isEmpty ? 1 : currentPage + 1, sort: sort)
    }

    private func cancelCategoryLoad() {
        categoryRequestID = UUID()
        categoryLoadTask?.cancel()
        categoryLoadTask = nil
        isLoading = false
    }

    @discardableResult
    private func beginCategoryLoad(
        page: Int,
        sort: MovieSort.SortData
    ) -> Task<Void, Never>? {
        guard !sort.isRecommendation,
              let source = currentSource() else { return nil }
        // 分页触发可能由多个卡片同时到达列表尾部，只保留第一个。
        if page > 1, isLoading { return nil }

        categoryLoadTask?.cancel()
        let requestID = UUID()
        categoryRequestID = requestID
        isLoading = true

        // 只把接口声明过的条件发给来源；合成的年份/地区选项在本地匹配。
        let filters = currentSource()?.type == 0 ? [:] : selectedFilters.filter { key, value in
            sort.filters.contains { $0.key == key && $0.values.contains { $0.v == value } }
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performCategoryLoad(
                page: page,
                sort: sort,
                source: source,
                requestID: requestID,
                filters: filters
            )
        }
        categoryLoadTask = task
        return task
    }
    
    /// 加载分类视频列表
    private func loadCategoryVideos(page: Int, sort: MovieSort.SortData) async {
        guard let task = beginCategoryLoad(page: page, sort: sort) else { return }
        await task.value
    }

    private func performCategoryLoad(
        page: Int,
        sort: MovieSort.SortData,
        source: SourceBean,
        requestID: UUID,
        filters: [String: String]
    ) async {
        defer {
            if categoryRequestID == requestID {
                isLoading = false
                categoryLoadTask = nil
            }
        }

        do {
            let videos = try await listLoader(source, sort, page, filters)
            try Task.checkCancellation()
            
            // 分类或数据源切换过程中，丢弃旧请求结果。
            guard categoryRequestID == requestID,
                  selectedSort?.id == sort.id,
                  currentSource() == source else { return }
            
            if !videos.isEmpty { lastSuccessfulSource = source }
            if page == 1 {
                categoryVideos = Self.uniqueVideos(videos)
            } else {
                let existingIDs = Set(categoryVideos.map(\.id))
                let newVideos = videos.filter { !existingIDs.contains($0.id) }
                categoryVideos.append(contentsOf: Self.uniqueVideos(newVideos))
                // 接口忽略页码并重复返回同一页时，及时停止继续触底请求。
                if newVideos.isEmpty {
                    hasMore = false
                    return
                }
            }
            currentPage = page
            hasMore = !videos.isEmpty
        } catch is CancellationError {
            // 切换分类是正常取消，不展示错误。
        } catch {
            guard categoryRequestID == requestID,
                  selectedSort?.id == sort.id else { return }
            hasMore = false
            errorMessage = error.localizedDescription
        }
    }

    private static func uniqueVideos(_ videos: [Movie.Video]) -> [Movie.Video] {
        var seen = Set<String>()
        return videos.filter { video in
            let key = video.id.trimmingCharacters(in: .whitespacesAndNewlines)
            // 空 ID 无法安全判重，保留交给视图展示。
            return key.isEmpty || seen.insert(key).inserted
        }
    }
    
    /// 加载下一页
    func loadMore() async {
        guard let lastItem = categoryVideos.last else { return }
        await loadMoreIfNeeded(currentItem: lastItem)
    }
    
    /// 当最后一个元素出现时触发加载下一页
    func loadMoreIfNeeded(currentItem: Movie.Video) async {
        guard selectedSort?.isRecommendation != true else { return }
        guard hasMore, !isLoading else { return }
        guard categoryVideos.last?.id == currentItem.id else { return }
        guard let sort = selectedSort else { return }
        
        let nextPage = currentPage + 1
        await loadCategoryVideos(page: nextPage, sort: sort)
    }
    
    /// 刷新
    func refresh() async {
        let requestID = UUID()
        refreshRequestID = requestID
        cancelCategoryLoad()
        // 全量刷新时重置分页与错误态，再重新拉分类与当前分类内容。
        currentPage = 1
        hasMore = true
        categoryVideos = []
        errorMessage = nil
        await loadSorts()
        guard refreshRequestID == requestID, !Task.isCancelled else { return }
        // 用户已在推荐加载期间进入分类时，不重复覆盖正在浏览的分页结果。
        guard categoryLoadTask == nil, categoryVideos.isEmpty else { return }
        
        guard let sort = selectedSort else { return }
        if sort.isRecommendation { return }
        
        if let matchedSort = sorts.first(where: { $0.id == sort.id }) {
            selectedSort = matchedSort
            await loadCategoryVideos(page: 1, sort: matchedSort)
        } else if let firstCategory = sorts.first(where: { !$0.isRecommendation }) {
            selectedSort = firstCategory
            await loadCategoryVideos(page: 1, sort: firstCategory)
        }
    }
}
