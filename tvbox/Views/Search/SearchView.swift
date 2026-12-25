import SwiftUI
import SwiftData

/// 搜索页 - 对齐 Android SearchScreen：
/// 玻璃返回钮 + 胶囊搜索框；空闲态为搜索历史卡 + 热搜榜/搜索建议卡；
/// 结果为左侧站源栏 + 右侧全部内容列表（每条资源独立成行，不做同剧聚合
/// 集中到一张卡片，同 YMBox RailResults）。在线/网盘分类保留在结果区上方；
/// 网盘聚合源始终参与搜索。
struct SearchView: View {
    @StateObject private var viewModel: SearchViewModel
    @StateObject private var resourceChecks = ResourceListViewModel()
    /// 精准搜索开关（首页搜索设置弹层写入）：开启时只保留片名与关键词完全一致的结果。
    @AppStorage("search_precise") private var preciseSearch = false
    /// 选定站源 key（逗号分隔，首页弹层写入）；非空时只搜这些站源（网盘聚合源除外，始终保留）。
    @AppStorage("search_selected_source_keys") private var selectedSourceKeysRaw = ""
    @AppStorage(AppTheme.seedColorStorageKey) private var seedColorHex: String = AppTheme.defaultSeedColorHex
    @State private var submittedKeyword = ""
    @State private var hasSubmitted = false
    @State private var selectedSource: String?
    @State private var siteQuery = ""
    /// 结果派生数据缓存（可见条目/站源分组/行/可见站栏）：只在
    /// 结果版本/分类/选站/站栏过滤/精准开关变化时重算。旧版这些
    /// 全是 body 计算属性，打字、收藏变化、资源检查状态更新等
    /// 任何渲染都对上千条结果重跑过滤/分组/flatMap，主线程被
    /// 渲染反复占满是真机搜索卡死的另一主因。
    @State private var derived = DerivedResults()
    /// 精准搜索的片名归一化缓存（resourceID → 归一化片名）：
    /// folding 逐条重算在结果上千时不可接受，缓存后每条只算一次。
    @State private var preciseNameCache: [String: String] = [:]
    @State private var didSubmitInitialSearch = false
    private let searchOnAppear: Bool
    private let embeddedInNavigationStack: Bool
    /// 返回动作：搜索是 dock tab 时 dismiss 无效，必须切回首页 tab；
    /// 首页 cover 呈现时清 activeSheet。nil 时走 dismiss。
    private let onClose: (() -> Void)?

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Query(sort: \VodCollect.updateTime, order: .reverse)
    private var allFavorites: [VodCollect]
    @StateObject private var apiConfig = ApiConfig.shared
    /// 接口隔离：只显示当前接口的收藏（旧全局记录迁移认领后同口径）。
    private var favorites: [VodCollect] {
        allFavorites.filter {
            $0.configId == apiConfig.currentConfigId
        }
    }

    init(initialKeyword: String = "", searchOnAppear: Bool = false,
         embeddedInNavigationStack: Bool = false,
         onClose: (() -> Void)? = nil) {
        _viewModel = StateObject(wrappedValue: SearchViewModel(keyword: initialKeyword))
        self.searchOnAppear = searchOnAppear
        self.embeddedInNavigationStack = embeddedInNavigationStack
        self.onClose = onClose
    }

    private var favoriteKeys: Set<String> {
        Set(favorites.map { HomeFavoriteKey.of(sourceKey: $0.sourceKey, vodId: $0.vodId) })
    }

    var body: some View {
        Group {
            if embeddedInNavigationStack {
                searchContent
            } else {
                NavigationStack { searchContent }
            }
        }
        .task {
            guard searchOnAppear, !didSubmitInitialSearch else { return }
            didSubmitInitialSearch = true
            submitSearch()
        }
        .task(id: viewModel.keyword) {
            // 建议防抖：多字 120ms、单字不延迟（口径同 Android）。
            let text = viewModel.keyword.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty {
                viewModel.clearSuggest()
                return
            }
            if text.count > 1 {
                try? await Task.sleep(nanoseconds: 120_000_000)
                guard !Task.isCancelled else { return }
            }
            viewModel.fetchSuggest(text)
        }
        .onAppear {
            refreshDerived()
            // 配置已加载时再校验勾选失效 key（未加载时列表为空，不能误清）。
            let beans = ApiConfig.shared.sourceBeanList
            if !beans.isEmpty {
                ApiConfig.pruneSearchSelectedSourceKeys(
                    validKeys: Set(beans.filter(\.isSearchable).map(\.key))
                )
            }
        }
        .onDisappear {
            viewModel.cancelSearch()
            // 资源检查不在此取消：点卡片直达详情时本页也会 disappear，
            // 检查转后台继续（3 路并发、单资源 12 秒超时），结果留作
            // 返回后再次点开的 initialInfo 复用；新搜索开始时才取消。
        }
        .onChange(of: viewModel.isSearching) { _, searching in
            if searching { resourceChecks.cancelChecking() }
        }
        // 旧版 onChange 值是 results.map(\.resourceID)，每次渲染都
        // 为上千条结果拼字符串数组；改盯版本号，变化时才重算派生。
        .onChange(of: viewModel.resultsRevision) { _, _ in
            refreshDerived()
            resourceChecks.retainResults(viewModel.results)
        }
        .onChange(of: viewModel.resourceKind) { _, _ in refreshDerived() }
        .onChange(of: selectedSource) { _, _ in refreshDerived() }
        .onChange(of: siteQuery) { _, _ in refreshDerived() }
        .onChange(of: preciseSearch) { _, _ in refreshDerived() }
        .onChange(of: submittedKeyword) { _, _ in refreshDerived() }
    }

    // MARK: - 搜索提交（精准 / 选定站源与首页设置一致）

    private var selectedSourceKeys: Set<String> {
        Set(selectedSourceKeysRaw.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty })
    }

    /// 无可用搜索站点：无可搜索站源，或选定站源全部失效且无网盘聚合源兜底。
    private var sitesEmpty: Bool {
        let searchable = ApiConfig.shared.sourceBeanList.filter(\.isSearchable)
        if searchable.isEmpty { return true }
        let selected = selectedSourceKeys
        guard !selected.isEmpty else { return false }
        return !searchable.contains { selected.contains($0.key) || $0.isSearchOnly }
    }

    private func submitSearch() {
        let keyword = viewModel.keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return }
        submittedKeyword = keyword
        hasSubmitted = true
        selectedSource = nil
        viewModel.clearSuggest()
        let selected = selectedSourceKeys
        guard !selected.isEmpty else {
            viewModel.submitSearch()
            return
        }
        // 勾选站源 + 网盘聚合源（始终保留），与全站搜索共用 ViewModel 的
        // 双车道限并发/单站超时/流式结果/错误回传路径，不再自起扇出吞错误。
        // 未勾选（selected 为空）走全站搜：所有可搜站都搜，不再优先 12 个。
        // 勾选 key 若已全部失效（换配置未及时清理），只剩网盘源仍搜它；
        // 连网盘都没有时 outcome 为 0 站源，空态明确提示无可用站点。
        let sources = ApiConfig.shared.sourceBeanList.filter {
            $0.isSearchable && (selected.contains($0.key) || $0.isSearchOnly)
        }
        viewModel.submitSearch(sources: sources)
    }

    /// 精准搜索（对齐 Android exactMatch）：归一化后片名与关键词完全一致才保留。
    /// needle 由调用方整表只算一次（旧版逐条重算），片名归一化走缓存。
    private func matchesPreciseSetting(_ video: Movie.Video, needle: String) -> Bool {
        guard preciseSearch, !needle.isEmpty else { return true }
        if let cached = preciseNameCache[video.resourceID] {
            return cached == needle
        }
        let normalized = Self.normalizedForPrecise(video.name)
        if preciseNameCache.count > 4000 { preciseNameCache.removeAll() }
        preciseNameCache[video.resourceID] = normalized
        return normalized == needle
    }

    private static func normalizedForPrecise(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .filter { !$0.isWhitespace && !$0.isPunctuation }
    }

    private func searchWord(_ word: String) {
        viewModel.keyword = word
        submitSearch()
    }

    private func toggleFavorite(_ video: Movie.Video) {
        if favoriteKeys.contains(HomeFavoriteKey.of(video)) {
            CacheStore.shared.removeCollect(vodId: video.id, sourceKey: video.sourceKey, context: modelContext)
        } else {
            CacheStore.shared.addCollect(video, context: modelContext)
        }
    }

    // MARK: - 页面骨架

    private var searchContent: some View {
        let _ = seedColorHex
        return ZStack {
            FlowingLightBackground()
            VStack(spacing: 0) {
                topBar
                content
            }
        }
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .navigationBar)
        #endif
        .enableSwipeBack()
        // 左缘右滑关闭全屏搜索只挂栈根页（本页）：push 进详情后
        // 本页不在命中链上，详情右滑只走 interactivePop 回本页
        // （搜索词/结果/滚动原样保留），不再连带 dismiss 整层
        // cover 落回首页。嵌进外层栈时不启用，返回走外层栈。
        .edgeSwipeToDismiss(enabled: !embeddedInNavigationStack, action: onClose)
    }

    /// 搜索结果行点击直达详情，不再经资源检查列表中间页；
    /// 点击同时后台启动该资源检查（不阻塞跳转），已就绪的详情直接作 initialInfo。
    @ViewBuilder
    private func detailDestination(_ video: Movie.Video) -> some View {
        if video.isFolder {
            FolderListView(video: video)
        } else {
            let state = resourceChecks.states[video.resourceID]
            DetailView(video: video, initialInfo: state?.detail,
                       initialInfoCheckedAt: state?.checkedAt)
        }
    }

    @ViewBuilder
    private var content: some View {
        if !viewModel.results.isEmpty {
            searchResults
        } else if viewModel.isSearching {
            searchingState
        } else if sitesEmpty && hasSubmitted {
            emptyText("未选择搜索站点，请到首页「搜索设置」里勾选")
        } else if hasSubmitted, let error = viewModel.errorMessage {
            // 超时/失败/无站源：显示首个错误，与真无结果区分，可直接重试。
            emptyText(error, retry: true)
        } else if hasSubmitted {
            emptyText(preciseSearch
                ? "未找到与「\(submittedKeyword)」完全一致的结果"
                : "「\(submittedKeyword)」暂无搜索结果")
        } else {
            idleContent
        }
    }

    private var searchingState: some View {
        VStack(spacing: 10) {
            Spacer()
            YimiPetalLoadingView(size: 32)
                .tint(AppTheme.primary)
            Text("正在搜索影视与网盘资源…")
                .font(.system(size: 14))
                .foregroundStyle(.secondary)
            Text(viewModel.totalSourceCount > 0
                ? "已完成 \(viewModel.completedSourceCount)/\(viewModel.totalSourceCount) 个站点 · 网盘资源通常需要 10–20 秒"
                : "网盘资源通常需要 10–20 秒")
                .font(.caption)
                .foregroundStyle(.secondary)
            Button("取消搜索") {
                viewModel.cancelSearch(userInitiated: true)
                hasSubmitted = false
            }
            .font(.system(size: 14, weight: .medium))
            .foregroundStyle(AppTheme.primary)
            .padding(.top, 8)
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    private func emptyText(_ text: String, retry: Bool = false) -> some View {
        VStack(spacing: 12) {
            Spacer()
            Text(text)
                .font(.system(size: 15))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            if retry {
                Button("重试") { submitSearch() }
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 22)
                    .padding(.vertical, 8)
                    .background(AppTheme.primary, in: Capsule())
            }
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - 顶栏（玻璃返回钮 + 胶囊搜索框 + 布局菜单）

    /// 玻璃顶栏文字图标色：trueGlass 强制深色环境，按真实主题
    /// 显式解析（浅色纯黑、深色纯白，同首页顶栏 chrome 口径）。
    private var chrome: Color { colorScheme == .dark ? .white : .black }
    private var chromeSecondary: Color {
        colorScheme == .dark ? Color.white.opacity(0.6) : Color.black.opacity(0.55)
    }

    private var topBar: some View {
        HStack(spacing: 8) {
            #if os(iOS)
            Button { if let onClose { onClose() } else { dismiss() } } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(chrome)
                    .frame(width: 40, height: 40)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            // 真液态玻璃（clear 折射为主，不再 regular 灰面）；
            // 玻璃挂在按钮外层，interactive 按压形变才完整。
            .glassCircle(interactive: true, clear: true)
            .accessibilityLabel("返回")
            #endif
            searchField
        }
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .padding(.bottom, 6)
        // 返回钮与搜索框进同一玻璃容器，共享折射采样。
        .glassContainer(spacing: 8)
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(chromeSecondary)
            TextField("搜索片名、演员", text: $viewModel.keyword,
                      prompt: Text("搜索片名、演员").foregroundStyle(chromeSecondary))
                .textFieldStyle(.plain)
                .font(.system(size: 15))
                .foregroundStyle(chrome)
                .submitLabel(.search)
                .onSubmit { submitSearch() }
                #if os(iOS)
                .autocapitalization(.none)
                .autocorrectionDisabled()
                #endif
            if !viewModel.keyword.isEmpty {
                Button {
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
                        viewModel.clearSearch()
                        hasSubmitted = false
                        selectedSource = nil
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(chromeSecondary)
                        .frame(width: 26, height: 26)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清空")
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 40)
        // 真液态玻璃 clear：折射为主、面色透，不再 regular 灰面
        // （用户 2026-12-13：自绘太灰，改玻璃搜索框）。
        .glassCapsule(interactive: true, clear: true)
    }

    // MARK: - 空闲态（历史卡 + 热搜/建议卡）

    private var idleContent: some View {
        ScrollView {
            VStack(spacing: 12) {
                historyCard
                hotCard
            }
            .padding(.horizontal, 12)
            .padding(.top, 20)
            .padding(.bottom, 16)
        }
        .scrollDismissesKeyboard(.immediately)
    }

    private func idleCard<Content: View>(title: String, icon: String,
                                         @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 32, height: 32)
                    .background(AppTheme.primary, in: RoundedRectangle(cornerRadius: 10))
                Text(title)
                    .font(.system(size: 16, weight: .semibold))
                Spacer()
            }
            content()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 28))
    }

    private var historyCard: some View {
        idleCard(title: "搜索历史", icon: "clock.arrow.circlepath") {
            if viewModel.searchHistory.isEmpty {
                Text("暂无搜索历史")
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
            } else {
                FlowLayout(spacing: 8) {
                    ForEach(viewModel.searchHistory, id: \.self) { word in
                        wordChip(word)
                            .contextMenu {
                                Button(role: .destructive) {
                                    viewModel.removeFromHistory(word)
                                } label: {
                                    Label("删除这条记录", systemImage: "trash")
                                }
                            }
                    }
                }
                .padding(.top, 2)
                .padding(.bottom, 4)
            }
        }
        .overlay(alignment: .topTrailing) {
            if !viewModel.searchHistory.isEmpty {
                Button { viewModel.clearHistory() } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 15))
                        .foregroundStyle(.secondary)
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清空搜索历史")
                .padding(.top, 4)
                .padding(.trailing, 6)
            }
        }
    }

    private var hotCard: some View {
        let showingSuggest = !viewModel.keyword.trimmingCharacters(in: .whitespaces).isEmpty
        return idleCard(title: showingSuggest ? "搜索建议" : "热搜榜", icon: "flame.fill") {
            if showingSuggest && !viewModel.suggest.isEmpty {
                FlowLayout(spacing: 8) {
                    ForEach(viewModel.suggest, id: \.self) { word in
                        wordChip(word)
                    }
                }
                .padding(.top, 2)
                .padding(.bottom, 4)
            } else if viewModel.hotSearch.isEmpty {
                Text("暂无热搜数据")
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(stride(from: 0, to: viewModel.hotSearch.count, by: 2)), id: \.self) { rowStart in
                        HStack(spacing: 12) {
                            hotItem(rank: rowStart + 1)
                            if rowStart + 1 < viewModel.hotSearch.count {
                                hotItem(rank: rowStart + 2)
                            } else {
                                Spacer().frame(maxWidth: .infinity)
                            }
                        }
                    }
                }
                .padding(.top, 2)
            }
        }
    }

    private func hotItem(rank: Int) -> some View {
        let title = viewModel.hotSearch[rank - 1]
        return Button { searchWord(title) } label: {
            HStack(spacing: 10) {
                Text("\(rank)")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(rank <= 3 ? AppTheme.primary : Color.secondary)
                    .frame(width: 20, alignment: .leading)
                Text(title)
                    .font(.system(size: 14))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func wordChip(_ word: String) -> some View {
        Button { searchWord(word) } label: {
            Text(word)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .overlay(Capsule().strokeBorder(Color.primary.opacity(0.25), lineWidth: 1))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    // MARK: - 结果组织（左侧站源栏 + 右侧全部内容，每条资源独立成行）

    /// 结果中出现的站源（按首现顺序，即到达顺序），网盘聚合源带标记。
    private struct SourceSection: Identifiable {
        let key: String
        let name: String
        let isCloud: Bool
        var videos: [Movie.Video]
        var id: String { key }
    }

    /// 派生结果缓存载体，见 derived 的说明。
    private struct DerivedResults {
        var videos: [Movie.Video] = []
        var sections: [SourceSection] = []
        var visibleSites: [SourceSection] = []
        var rows: [(siteName: String, video: Movie.Video)] = []
    }

    /// 重算派生缓存。只由结果版本/分类/选站/过滤/精准变化触发，
    /// 不在 body 渲染路径上；结果量已由 SourceService 封顶 3000。
    private func refreshDerived() {
        let videos = computeVisibleVideos()
        let sections = sourceSections(videos: videos)
        let query = siteQuery.trimmingCharacters(in: .whitespaces)
        let visibleSites = query.isEmpty
            ? sections
            : sections.filter { $0.name.localizedCaseInsensitiveContains(query) }
        // 右侧显示全部内容：全部=所有站源逐条展开，选站=该站全部条目。
        let rows: [(siteName: String, video: Movie.Video)] = selectedSource == nil
            ? sections.flatMap { section in section.videos.map { (section.name, $0) } }
            : (sections.first { $0.key == selectedSource }
                .map { section in section.videos.map { (section.name, $0) } } ?? [])
        derived = DerivedResults(videos: videos, sections: sections,
                                 visibleSites: visibleSites, rows: rows)
    }

    /// 全部结果逐条展开（不聚合）：精准 + 在线/网盘分类逐条过滤。
    private func computeVisibleVideos() -> [Movie.Video] {
        let cloudKeys = Set(ApiConfig.shared.sourceBeanList.filter(\.isSearchOnly).map(\.key))
        let needle = preciseSearch ? Self.normalizedForPrecise(submittedKeyword) : ""
        var seen = Set<String>()
        return viewModel.results.filter {
            matchesPreciseSetting($0, needle: needle)
                && viewModel.resourceKind.includes($0, cloudSourceKeys: cloudKeys)
                && seen.insert($0.resourceID).inserted
        }
    }

    private func sourceSections(videos: [Movie.Video]) -> [SourceSection] {
        // 配置里可能有重复 key，uniquingKeysWith 取首个，避免 uniqueKeysWithValues 直接崩溃。
        let beans = Dictionary(
            ApiConfig.shared.sourceBeanList.map { ($0.key, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var order: [String] = []
        var byKey: [String: [Movie.Video]] = [:]
        for video in videos {
            if byKey[video.sourceKey] == nil { order.append(video.sourceKey); byKey[video.sourceKey] = [] }
            byKey[video.sourceKey]?.append(video)
        }
        return order.compactMap { key in
            guard let sectionVideos = byKey[key], !sectionVideos.isEmpty else { return nil }
            let bean = beans[key]
            return SourceSection(key: key, name: bean?.name ?? key,
                                 isCloud: bean?.isSearchOnly ?? (key == SourceBean.cloudPanKey),
                                 videos: sectionVideos)
        }
    }

    private var searchResults: some View {
        resultsContent
    }

    private var resultsContent: some View {
        let videos = derived.videos
        // 收藏集合整页只算一次传给各行（旧版每行菜单各算一遍）。
        let favorites = favoriteKeys
        return VStack(spacing: 0) {
            if viewModel.isSearching {
                // 已有部分结果时同样可取消（旧版取消钮只在无结果的
                // 搜索中页，partial 一到就消失，卡住只能杀 App）。
                HStack(spacing: 8) {
                    YimiPetalLoadingView(size: 20)
                    Text(viewModel.totalSourceCount > 0
                        ? "正在补充更多来源… 已完成 \(viewModel.completedSourceCount)/\(viewModel.totalSourceCount) 个站点"
                        : "正在补充更多来源及网盘资源…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button { viewModel.cancelSearch(userInitiated: true) } label: { Text("取消").font(.system(size: 15, weight: .semibold)).lineLimit(1).fixedSize(horizontal: true, vertical: false).padding(.horizontal, 14).frame(height: 40).glassCapsule(interactive: true, clear: true, forceDark: false) }.buttonStyle(.plain)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(AppTheme.primary)
                }
                .padding(.horizontal, 16)
                .padding(.top, 6)
            }
            if !viewModel.isSearching, let error = viewModel.errorMessage {
                HStack(spacing: 8) {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("重试") { submitSearch() }
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(AppTheme.primary)
                }
                .padding(.horizontal, 16)
                .padding(.top, 6)
            }
            resultControls(videos: videos)
            if videos.isEmpty {
                emptyText(preciseSearch
                    ? "未找到与「\(submittedKeyword)」完全一致的结果"
                    : "当前没有这类资源")
            } else {
                listResults(favoriteKeys: favorites)
            }
        }
    }

    /// 控件行：资源计数、在线/网盘分类。
    private func resultControls(videos: [Movie.Video]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("\(videos.count) 个资源")
                    .font(.system(size: 14, weight: .semibold))
                Spacer()
            }
            HStack(spacing: 8) {
                ForEach(ResourceKindFilter.allCases) { kind in
                    Button { viewModel.resourceKind = kind } label: {
                        BrowseChip(title: kind.rawValue, icon: kind.icon,
                                   isSelected: viewModel.resourceKind == kind)
                    }
                    .buttonStyle(.plain)
                }
                Spacer()
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 4)
    }

    // MARK: 列表视图（左侧站源栏 + 右侧全部内容行）

    private func listResults(favoriteKeys: Set<String>) -> some View {
        let visibleSites = derived.visibleSites
        let rows = derived.rows
        return HStack(alignment: .top, spacing: 0) {
            // 原生 List（用户 2026-12-13 原生化 4）：系统复用/滚动
            // 性能，样式调回现样（无分隔线、无底色、行距 4）。
            List {
                railFilterField
                    .modifier(RailRowStyle())
                railItem(name: "全部", icon: "square.grid.2x2", isSelected: selectedSource == nil) {
                    selectedSource = nil
                }
                .modifier(RailRowStyle())
                ForEach(visibleSites) { section in
                    railItem(name: section.name, icon: section.isCloud ? "externaldrive" : nil,
                             isSelected: selectedSource == section.key) {
                        selectedSource = section.key
                    }
                    .modifier(RailRowStyle())
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .environment(\.defaultMinListRowHeight, 0)
            .frame(width: 140)
            Divider().padding(.top, 8).padding(.bottom, 12)
            ScrollView {
                LazyVStack(spacing: 10) {
                    if rows.isEmpty {
                        Text("该站点暂无结果")
                            .font(.system(size: 14))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 32)
                    }
                    ForEach(rows, id: \.video.resourceID) { row in
                        videoRow(row.video,
                                 siteName: selectedSource == nil ? row.siteName : nil,
                                 isFavorite: favoriteKeys.contains(HomeFavoriteKey.of(row.video)))
                    }
                }
                .padding(.leading, 10)
                .padding(.trailing, 12)
                .padding(.top, 8)
                .padding(.bottom, 12)
            }
            .scrollDismissesKeyboard(.immediately)
        }
    }

    private var railFilterField: some View {
        HStack(spacing: 6) {
            Image(systemName: "line.3.horizontal.decrease")
                .font(.system(size: 14))
                .foregroundStyle(chromeSecondary)
            TextField("过滤", text: $siteQuery,
                      prompt: Text("过滤").foregroundStyle(chromeSecondary))
                .textFieldStyle(.plain)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(chrome)
                .submitLabel(.search)
                #if os(iOS)
                .autocapitalization(.none)
                .autocorrectionDisabled()
                #endif
            if !siteQuery.isEmpty {
                Button { siteQuery = "" } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(chromeSecondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清空过滤")
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 44)
        // 与顶栏搜索胶囊/返回钮同清透玻璃（首页卡片进搜索
        // 与 dock 搜索共用本页，用户 2026-12-13 要求一致）。
        .glassCapsule(interactive: true, clear: true)
    }

    private func railItem(name: String, icon: String?, isSelected: Bool,
                          action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let icon {
                    Image(systemName: icon).font(.system(size: 13))
                }
                Text(name)
                    .font(.system(size: 14, weight: .medium))
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .foregroundStyle(isSelected ? Color.white : Color.primary)
            .padding(.leading, 10)
            .padding(.trailing, 8)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(isSelected ? AppTheme.primary : Color.primary.opacity(0.05),
                        in: RoundedRectangle(cornerRadius: 16))
            .contentShape(RoundedRectangle(cornerRadius: 16))
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func videoMenu(_ video: Movie.Video, isFavorite: Bool) -> some View {
        Button { toggleFavorite(video) } label: {
            Label(isFavorite ? "取消收藏" : "加入收藏",
                  systemImage: isFavorite ? "heart.slash" : "heart")
        }
        Button { searchWord(video.name) } label: {
            Label("搜索相似内容", systemImage: "magnifyingglass")
        }
    }

    /// 右侧内容行（同 YMBox SearchResultRow：68×96 海报 + 片名/备注/meta，
    /// 全部视图时右下角带来源名签）。点击直达详情，资源检查后台启动不阻塞。
    private func videoRow(_ video: Movie.Video, siteName: String?, isFavorite: Bool) -> some View {
        let meta = [video.year, video.area, video.type]
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            .joined(separator: " · ")
        return NavigationLink {
            detailDestination(video)
        } label: {
            HStack(spacing: 0) {
                // 行海报 68×96pt（@3x 为 204×288px）：解码档位与
                // 显示尺寸匹配，不用默认 420px 白白多解码/占缓存。
                CachedAsyncImage(url: URL.posterURL(from: video.pic), maxPixelSize: 288) { image in
                    image.resizable().aspectRatio(contentMode: .fill)
                } placeholder: {
                    NeutralImagePlaceholder()
                }
                .frame(width: 68, height: 96)
                .clipped()
                VStack(alignment: .leading, spacing: 4) {
                    Text(video.name)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if !video.note.isEmpty {
                        Text(video.note)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    HStack(spacing: 8) {
                        if !meta.isEmpty {
                            Text(meta)
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 0)
                        if let siteName {
                            Text(siteName)
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
            }
            .frame(height: 96)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 16))
            .clipShape(RoundedRectangle(cornerRadius: 16))
            .contentShape(RoundedRectangle(cornerRadius: 16))
            .contextMenu { videoMenu(video, isFavorite: isFavorite) }
        }
        .simultaneousGesture(TapGesture().onEnded {
            CrashLogStore.breadcrumb(
                "搜索点卡进详情 folder=\(video.isFolder) tag=\(video.tag) tid长\(video.tid.count) id长\(video.id.count)")
            if !video.isFolder {
                resourceChecks.startChecking([video])
            }
        })
        .buttonStyle(.plain)
    }

}

/// 搜索来源栏原生 List 行样式：去分隔线/底色，边距对齐旧自绘栏
/// （左 12 右 10、行距 4 由上下各 2 拼）。
private struct RailRowStyle: ViewModifier {
    func body(content: Content) -> some View {
        content
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: 2, leading: 12, bottom: 2, trailing: 10))
    }
}

/// 流式布局（历史/建议词芯片换行）。
struct FlowLayout: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrangement(proposal: proposal, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let result = arrangement(proposal: ProposedViewSize(width: bounds.width, height: bounds.height), subviews: subviews)
        for (index, position) in result.positions.enumerated() {
            subviews[index].place(at: CGPoint(x: bounds.minX + position.x, y: bounds.minY + position.y), proposal: .unspecified)
        }
    }

    private func arrangement(proposal: ProposedViewSize, subviews: Subviews) -> (size: CGSize, positions: [CGPoint]) {
        let maxWidth = proposal.width ?? .infinity
        var positions: [CGPoint] = []
        var currentX: CGFloat = 0
        var currentY: CGFloat = 0
        var lineHeight: CGFloat = 0
        var maxX: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if currentX + size.width > maxWidth && currentX > 0 {
                currentX = 0
                currentY += lineHeight + spacing
                lineHeight = 0
            }
            positions.append(CGPoint(x: currentX, y: currentY))
            lineHeight = max(lineHeight, size.height)
            currentX += size.width + spacing
            maxX = max(maxX, currentX)
        }
        return (CGSize(width: maxX, height: currentY + lineHeight), positions)
    }
}
