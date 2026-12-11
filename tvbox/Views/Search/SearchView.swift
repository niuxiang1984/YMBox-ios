import SwiftUI
import SwiftData

/// 搜索页 - 对齐 Android SearchScreen：
/// 玻璃返回钮 + 胶囊搜索框（尾部 ⋮ 切卡片/列表视图）；空闲态为搜索历史卡 +
/// 热搜榜/搜索建议卡；结果按站源组织（卡片视图=站源筛选胶囊+每站横滑货架，
/// 列表视图=左侧站源栏+右侧横版行）。iOS 独有的同剧聚合、资源抽检与
/// 在线/网盘分类保留在结果区上方；网盘聚合源始终参与搜索。
struct SearchView: View {
    @StateObject private var viewModel: SearchViewModel
    @StateObject private var resourceChecks = ResourceListViewModel()
    @State private var onlyPlayable = false
    /// 精准搜索开关（首页搜索设置弹层写入）：开启时只保留片名与关键词完全一致的结果。
    @AppStorage("search_precise") private var preciseSearch = false
    /// 选定站源 key（逗号分隔，首页弹层写入）；非空时只搜这些站源（网盘聚合源除外，始终保留）。
    @AppStorage("search_selected_source_keys") private var selectedSourceKeysRaw = ""
    /// 结果布局（对齐 Android：horizontal=卡片视图，vertical=列表视图，默认列表）。
    @AppStorage("search_result_layout") private var resultLayout = "vertical"
    @AppStorage(AppTheme.seedColorStorageKey) private var seedColorHex: String = AppTheme.defaultSeedColorHex
    @State private var submittedKeyword = ""
    @State private var hasSubmitted = false
    @State private var selectedSource: String?
    @State private var siteQuery = ""
    @State private var scopedSearchTask: Task<Void, Never>?
    @State private var didSubmitInitialSearch = false
    private let searchOnAppear: Bool
    private let embeddedInNavigationStack: Bool

    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Query(sort: \VodCollect.updateTime, order: .reverse)
    private var favorites: [VodCollect]

    init(initialKeyword: String = "", searchOnAppear: Bool = false,
         embeddedInNavigationStack: Bool = false) {
        _viewModel = StateObject(wrappedValue: SearchViewModel(keyword: initialKeyword))
        self.searchOnAppear = searchOnAppear
        self.embeddedInNavigationStack = embeddedInNavigationStack
    }

    private var favoriteKeys: Set<String> {
        Set(favorites.map { HomeFavoriteKey.of(sourceKey: $0.sourceKey, vodId: $0.vodId) })
    }
    private var isCardLayout: Bool { resultLayout == "horizontal" }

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
        .onDisappear {
            scopedSearchTask?.cancel()
            viewModel.cancelSearch()
            resourceChecks.cancelChecking()
        }
        .onChange(of: viewModel.isSearching) { _, searching in
            if searching { resourceChecks.cancelChecking() }
            else if onlyPlayable { resourceChecks.startChecking(viewModel.results) }
        }
        .onChange(of: viewModel.results.map(\.resourceID)) { _, _ in
            resourceChecks.retainResults(viewModel.results)
        }
        .onChange(of: resultLayout) { _, _ in selectedSource = nil }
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
        scopedSearchTask?.cancel()
        let selected = selectedSourceKeys
        guard !selected.isEmpty else {
            viewModel.submitSearch()
            return
        }
        let sources = ApiConfig.shared.sourceBeanList.filter {
            $0.isSearchable && (selected.contains($0.key) || $0.isSearchOnly)
        }
        guard sources.contains(where: { selected.contains($0.key) }) else {
            // 选定 key 全部失效时只剩网盘聚合源仍搜它；连网盘都没有则走空态文案。
            if sources.isEmpty {
                viewModel.cancelSearch()
                viewModel.results = []
                recordSearchHistory(keyword)
                return
            }
            viewModel.submitSearch()
            return
        }
        viewModel.cancelSearch()
        viewModel.isSearching = true
        viewModel.errorMessage = nil
        viewModel.results = []
        viewModel.resourceKind = .all
        recordSearchHistory(keyword)
        scopedSearchTask = Task { @MainActor in
            var collected: [Movie.Video] = []
            await withTaskGroup(of: [Movie.Video].self) { group in
                for source in sources {
                    group.addTask {
                        await Self.searchWithTimeout(source: source, keyword: keyword)
                    }
                }
                for await videos in group {
                    if Task.isCancelled { group.cancelAll(); break }
                    guard !videos.isEmpty else { continue }
                    collected.append(contentsOf: videos)
                    viewModel.results = collected
                }
            }
            guard !Task.isCancelled else { return }
            viewModel.results = collected
            viewModel.isSearching = false
        }
    }

    private static func searchWithTimeout(source: SourceBean, keyword: String) async -> [Movie.Video] {
        await withTaskGroup(of: [Movie.Video].self) { group in
            group.addTask {
                (try? await SourceService.shared.search(sourceBean: source, keyword: keyword)) ?? []
            }
            group.addTask {
                let seconds: UInt64 = source.isSearchOnly ? 25 : 12
                try? await Task.sleep(nanoseconds: seconds * 1_000_000_000)
                return []
            }
            let result = await group.next() ?? []
            group.cancelAll()
            return result
        }
    }

    private func recordSearchHistory(_ keyword: String) {
        var history = viewModel.searchHistory
        history.removeAll { $0 == keyword }
        history.insert(keyword, at: 0)
        if history.count > 20 { history = Array(history.prefix(20)) }
        viewModel.searchHistory = history
        UserDefaults.standard.set(history, forKey: HawkConfig.SEARCH_HISTORY)
    }

    /// 精准搜索（对齐 Android exactMatch）：归一化后片名与关键词完全一致才保留；
    /// 分组内任一资源完全一致即保留该组。
    private func matchesPreciseSetting(_ group: SearchResultGroup) -> Bool {
        guard preciseSearch else { return true }
        let needle = Self.normalizedForPrecise(submittedKeyword)
        guard !needle.isEmpty else { return true }
        if Self.normalizedForPrecise(group.title) == needle { return true }
        return group.resources.contains { Self.normalizedForPrecise($0.name) == needle }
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
            AnimatedMistBackground().ignoresSafeArea()
            VStack(spacing: 0) {
                topBar
                content
            }
        }
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .navigationBar)
        #endif
        .navigationDestination(for: SearchResultGroup.self) { selected in
            let current = viewModel.groupedResults.first {
                $0.resources.contains { $0.resourceID == selected.resources.first?.resourceID }
            } ?? selected
            ResourceListView(group: current, viewModel: resourceChecks,
                             initialStatus: onlyPlayable ? .playable : .all,
                             initialKind: viewModel.resourceKind)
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
            ProgressView()
                .tint(AppTheme.primary)
            Text("正在搜索影视与网盘资源…")
                .font(.system(size: 14))
                .foregroundStyle(.secondary)
            Text("网盘资源通常需要 10–20 秒")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    private func emptyText(_ text: String) -> some View {
        VStack {
            Spacer()
            Text(text)
                .font(.system(size: 15))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - 顶栏（玻璃返回钮 + 胶囊搜索框 + 布局菜单）

    private var topBar: some View {
        HStack(spacing: 8) {
            #if os(iOS)
            Button { dismiss() } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 40, height: 40)
                    .glassCapsule()
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("返回")
            #endif
            searchField
        }
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .padding(.bottom, 6)
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(.secondary)
            TextField("搜索片名、演员", text: $viewModel.keyword)
                .textFieldStyle(.plain)
                .font(.system(size: 15))
                .submitLabel(.search)
                .onSubmit { submitSearch() }
                #if os(iOS)
                .autocapitalization(.none)
                .autocorrectionDisabled()
                #endif
            if !viewModel.keyword.isEmpty {
                Button {
                    scopedSearchTask?.cancel()
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
                        viewModel.clearSearch()
                        hasSubmitted = false
                        selectedSource = nil
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 26, height: 26)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清空")
            }
            Menu {
                Button {
                    resultLayout = "horizontal"
                } label: {
                    Label("卡片视图", systemImage: isCardLayout ? "checkmark" : "rectangle.grid.2x2")
                }
                Button {
                    resultLayout = "vertical"
                } label: {
                    Label("列表视图", systemImage: isCardLayout ? "list.bullet" : "checkmark")
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 30, height: 30)
                    .contentShape(Circle())
            }
            .accessibilityLabel("搜索结果展示方式")
        }
        .padding(.horizontal, 12)
        .frame(height: 40)
        .glassCapsule()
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

    // MARK: - 结果组织（按站源，聚合分组保留）

    /// 结果中出现的站源（按首现顺序，即到达顺序），网盘聚合源带标记。
    private struct SourceSection: Identifiable {
        let key: String
        let name: String
        let isCloud: Bool
        var groups: [SearchResultGroup]
        var id: String { key }
    }

    private func sourceSections(groups: [SearchResultGroup]) -> [SourceSection] {
        let beans = Dictionary(uniqueKeysWithValues: ApiConfig.shared.sourceBeanList.map { ($0.key, $0) })
        var order: [String] = []
        var byKey: [String: [SearchResultGroup]] = [:]
        for video in viewModel.results {
            if byKey[video.sourceKey] == nil { order.append(video.sourceKey); byKey[video.sourceKey] = [] }
        }
        for group in groups {
            for key in Set(group.resources.map(\.sourceKey)) {
                if byKey[key] == nil { order.append(key); byKey[key] = [] }
                byKey[key]?.append(group)
            }
        }
        return order.compactMap { key in
            guard let sectionGroups = byKey[key], !sectionGroups.isEmpty else { return nil }
            let bean = beans[key]
            return SourceSection(key: key, name: bean?.name ?? key,
                                 isCloud: bean?.isSearchOnly ?? (key == SourceBean.cloudPanKey),
                                 groups: sectionGroups)
        }
    }

    private var searchResults: some View {
        TimelineView(.periodic(from: .now, by: 5)) { context in
            resultsContent(at: context.date)
        }
    }

    private func resultsContent(at date: Date) -> some View {
        let cloudKeys = Set(ApiConfig.shared.sourceBeanList.filter(\.isSearchOnly).map(\.key))
        let groups = resourceChecks.sortedGroups(viewModel.filteredGroups, kind: viewModel.resourceKind,
            cloudSourceKeys: cloudKeys, at: date).filter { group in
            (!onlyPlayable || playableCount(in: group, at: date) > 0)
                && matchesPreciseSetting(group)
        }
        let sections = sourceSections(groups: groups)
        return VStack(spacing: 0) {
            if viewModel.isSearching {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在补充更多来源及网盘资源…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.top, 6)
            }
            resultControls(groups: groups)
            if groups.isEmpty {
                emptyText(preciseSearch
                    ? "未找到与「\(submittedKeyword)」完全一致的结果"
                    : (onlyPlayable ? "尚无抽检通过的资源" : "当前没有这类资源"))
            } else if isCardLayout {
                cardResults(sections: sections, at: date)
            } else {
                listResults(sections: sections, groups: groups, at: date)
            }
        }
    }

    /// iOS 独有控件行：资源计数、在线/网盘分类、抽检开关（紧凑一行起）。
    private func resultControls(groups: [SearchResultGroup]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("\(groups.count) 部影视 · \(groups.reduce(0) { $0 + $1.resources.count }) 个资源")
                    .font(.system(size: 14, weight: .semibold))
                Spacer()
                Toggle("只看抽检可用", isOn: $onlyPlayable)
                    .font(.system(size: 13))
                    .tint(AppTheme.primary)
                    .fixedSize()
                    .onChange(of: onlyPlayable) { _, enabled in
                        if enabled && !viewModel.isSearching { resourceChecks.startChecking(viewModel.results) }
                    }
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
                if resourceChecks.isChecking {
                    ProgressView().controlSize(.small)
                    Text("\(resourceChecks.completedCount)/\(resourceChecks.totalCount)")
                        .font(.caption).foregroundStyle(.secondary)
                    Button("停止") { resourceChecks.cancelChecking() }
                        .font(.system(size: 13))
                } else {
                    Button("检查资源") { resourceChecks.startChecking(viewModel.results, refresh: true) }
                        .font(.system(size: 13))
                        .disabled(viewModel.isSearching)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 4)
    }

    // MARK: 卡片视图（站源筛选胶囊 + 每站横滑货架）

    private func cardResults(sections: [SourceSection], at date: Date) -> some View {
        let shown = selectedSource == nil ? sections : sections.filter { $0.key == selectedSource }
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 24) {
                if sections.count > 1 {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            sourceChip(name: "全部", key: nil)
                            ForEach(sections) { section in
                                sourceChip(name: section.name, key: section.key)
                            }
                        }
                        .padding(.horizontal, 16)
                    }
                    .padding(.top, 12)
                }
                ForEach(shown) { section in
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(alignment: .center, spacing: 8) {
                            Text(section.name)
                                .font(.system(size: 20, weight: .semibold))
                                .lineLimit(1)
                            if section.isCloud { cloudBadge }
                            Spacer()
                            NavigationLink {
                                sourceAllView(section: section, at: date)
                            } label: {
                                HStack(spacing: 2) {
                                    Text("全部").font(.system(size: 14))
                                    Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold))
                                }
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(Color.primary.opacity(0.06), in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 16)
                        ScrollView(.horizontal, showsIndicators: false) {
                            LazyHStack(alignment: .top, spacing: 12) {
                                ForEach(section.groups) { group in
                                    groupCard(group, at: date)
                                        .frame(width: 110)
                                }
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 2)
                        }
                    }
                }
            }
            .padding(.bottom, 16)
        }
        .scrollDismissesKeyboard(.immediately)
    }

    private func sourceChip(name: String, key: String?) -> some View {
        let isSelected = selectedSource == key
        return Button {
            selectedSource = (key != nil && isSelected) ? nil : key
        } label: {
            Text(name)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(isSelected ? Color.white : Color.primary)
                .lineLimit(1)
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(isSelected ? AppTheme.primary : Color.primary.opacity(0.06), in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private var cloudBadge: some View {
        Text("网盘")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(AppTheme.primary, in: Capsule())
    }

    private func groupCard(_ group: SearchResultGroup, at date: Date) -> some View {
        NavigationLink(value: group) {
            VStack(alignment: .leading, spacing: 4) {
                VodCardView(video: group.poster)
                let count = playableCount(in: group, at: date)
                Text(count > 0 ? "\(count) 个抽检可用" : "待确认播放")
                    .font(.caption)
                    .foregroundStyle(count > 0 ? Color.green : Color.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
            }
        }
        #if os(iOS)
        .buttonStyle(VodCardPressStyle())
        #else
        .buttonStyle(.plain)
        #endif
        .contextMenu { groupMenu(group) }
    }

    @ViewBuilder
    private func groupMenu(_ group: SearchResultGroup) -> some View {
        let video = group.poster
        Button { toggleFavorite(video) } label: {
            Label(favoriteKeys.contains(HomeFavoriteKey.of(video)) ? "取消收藏" : "加入收藏",
                  systemImage: favoriteKeys.contains(HomeFavoriteKey.of(video)) ? "heart.slash" : "heart")
        }
        Button { searchWord(group.title) } label: {
            Label("搜索相似内容", systemImage: "magnifyingglass")
        }
    }

    private func sourceAllView(section: SourceSection, at date: Date) -> some View {
        ScrollView {
            LazyVGrid(columns: HomeGrid.columns, spacing: HomeGrid.rowSpacing) {
                ForEach(section.groups) { group in
                    groupCard(group, at: date)
                }
            }
            .padding(.horizontal, HomeGrid.horizontalPadding)
            .padding(.vertical, 12)
        }
        .background { AnimatedMistBackground().ignoresSafeArea() }
        .navigationTitle(section.name)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }

    // MARK: 列表视图（左侧站源栏 + 右侧横版行）

    private func listResults(sections: [SourceSection], groups: [SearchResultGroup], at date: Date) -> some View {
        let visibleSites = siteQuery.trimmingCharacters(in: .whitespaces).isEmpty
            ? sections
            : sections.filter { $0.name.localizedCaseInsensitiveContains(siteQuery) }
        let rows = selectedSource == nil
            ? groups
            : (sections.first { $0.key == selectedSource }?.groups ?? [])
        return HStack(alignment: .top, spacing: 0) {
            ScrollView {
                LazyVStack(spacing: 4) {
                    railFilterField
                    railItem(name: "全部", icon: "square.grid.2x2", isSelected: selectedSource == nil) {
                        selectedSource = nil
                    }
                    ForEach(visibleSites) { section in
                        railItem(name: section.name, icon: section.isCloud ? "externaldrive" : nil,
                                 isSelected: selectedSource == section.key) {
                            selectedSource = section.key
                        }
                    }
                }
                .padding(.leading, 12)
                .padding(.trailing, 10)
                .padding(.top, 8)
                .padding(.bottom, 12)
            }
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
                    ForEach(rows) { group in
                        groupRow(group, sections: sections, at: date)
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
                .foregroundStyle(.secondary)
            TextField("过滤", text: $siteQuery)
                .textFieldStyle(.plain)
                .font(.system(size: 14, weight: .medium))
                .submitLabel(.search)
                #if os(iOS)
                .autocapitalization(.none)
                .autocorrectionDisabled()
                #endif
            if !siteQuery.isEmpty {
                Button { siteQuery = "" } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清空过滤")
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 44)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 16))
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

    private func groupRow(_ group: SearchResultGroup, sections: [SourceSection], at date: Date) -> some View {
        let video = group.poster
        let meta = [group.year, video.area, video.type]
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            .joined(separator: " · ")
        let siteNames = sections.filter { section in
            group.resources.contains { $0.sourceKey == section.key }
        }.map(\.name)
        return NavigationLink(value: group) {
            HStack(spacing: 0) {
                CachedAsyncImage(url: URL.posterURL(from: video.pic)) { image in
                    image.resizable().aspectRatio(contentMode: .fill)
                } placeholder: {
                    ZStack {
                        Color(hex: VodCardView.placeholderPalette[0])
                        Text(String(group.title.prefix(1)))
                            .font(.system(size: 26, weight: .bold))
                            .foregroundStyle(.white)
                    }
                }
                .frame(width: 68, height: 96)
                .clipped()
                VStack(alignment: .leading, spacing: 4) {
                    Text(group.title)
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
                        let count = playableCount(in: group, at: date)
                        Text(count > 0 ? "\(count) 个抽检可用" : "待确认播放")
                            .font(.system(size: 11))
                            .foregroundStyle(count > 0 ? Color.green : Color.secondary)
                    }
                    if selectedSource == nil, !siteNames.isEmpty {
                        Text(siteNames.joined(separator: " / "))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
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
        }
        .buttonStyle(.plain)
        .contextMenu { groupMenu(group) }
    }

    private func playableCount(in group: SearchResultGroup, at date: Date) -> Int {
        resourceChecks.playableCount(in: group.resources, kind: viewModel.resourceKind,
                                     cloudSourceKeys: Set(ApiConfig.shared.sourceBeanList.filter(\.isSearchOnly).map(\.key)), at: date)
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
