import SwiftUI
import SwiftData
#if os(iOS)
import UIKit
#endif

/// 「全部 ›」进入的独立分类列表页：复用 3 列网格与分页，
/// 顶部第一组筛选内联胶囊行 + 漏斗弹层（仅源声明 filters）。
struct CategoryListView: View {
    let sort: MovieSort.SortData
    /// 首页推荐站分类列表同首页口径点击搜索；资源站直进详情。
    var tapToSearch = false
    var onSearchSimilar: ((Movie.Video) -> Void)? = nil
    @Query(sort: \VodCollect.updateTime, order: .reverse)
    private var allFavorites: [VodCollect]
    @StateObject private var apiConfig = ApiConfig.shared
    /// 接口隔离：只显示当前接口的收藏（旧全局记录迁移认领后同口径）。
    private var favorites: [VodCollect] {
        allFavorites.filter {
            $0.configId == apiConfig.currentConfigId
        }
    }
    @Environment(\.modelContext) private var modelContext
    private var favoriteKeys: Set<String> {
        Set(favorites.map { HomeFavoriteKey.of(sourceKey: $0.sourceKey, vodId: $0.vodId) })
    }

    @StateObject private var viewModel: CategoryListViewModel
    @State private var showFilterSheet = false
    /// iPad 顶部 dock 隐藏登记（同详情页口径）；手机
    /// 不登记，保持原 dock 显隐（只改 iPad）。
    @State private var dockToken = UUID()
    private var isPadDevice: Bool {
        #if os(iOS)
        return UIDevice.current.userInterfaceIdiom == .pad
        #else
        return false
        #endif
    }

    init(sort: MovieSort.SortData, initialFilters: [String: String] = [:],
         tapToSearch: Bool = false,
         onSearchSimilar: ((Movie.Video) -> Void)? = nil) {
        self.sort = sort
        self.tapToSearch = tapToSearch
        self.onSearchSimilar = onSearchSimilar
        _viewModel = StateObject(wrappedValue: CategoryListViewModel(sort: sort, filters: initialFilters))
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let first = sort.filters.first(where: { !$0.values.isEmpty }) {
                    HomeInlineFilterRow(
                        filter: first,
                        selectedValue: viewModel.filters[first.key] ?? ""
                    ) { value in
                        viewModel.selectFilter(key: first.key, value: value)
                    }
                }
                content
                    .environment(\.pageIsActive, !showFilterSheet)
            }
            .padding(.vertical, 12)
        }
        .background(FlowingLightBackground(paused: showFilterSheet))
        .navigationTitle(ConfigCenterLink.displayName(forCategory: sort.name))
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        #endif
        .toolbar {
            if sort.filters.contains(where: { !$0.values.isEmpty }) {
                ToolbarItem(placement: .automatic) {
                    Button { showFilterSheet = true } label: {
                        Image(systemName: viewModel.filters.isEmpty
                              ? "line.3.horizontal.decrease.circle"
                              : "line.3.horizontal.decrease.circle.fill")
                            .foregroundStyle(AppTheme.primary)
                            .frame(width: 40, height: 40)
                            .glassCircle()
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("筛选")
                }
            }
        }
        .sheet(isPresented: $showFilterSheet) {
            HomeFilterSheet(filters: sort.filters, selections: viewModel.filters) { selections in
                viewModel.applyFilters(selections)
            }
        }
        .onAppear {
            if isPadDevice { DockVisibilityStore.shared.hide(dockToken) }
        }
        .onDisappear {
            if isPadDevice { DockVisibilityStore.shared.show(dockToken) }
        }
        .task { await viewModel.loadFirstPageIfNeeded() }
        .refreshable { await viewModel.refresh() }
    }

    private func toggleFavorite(_ video: Movie.Video) {
        if favoriteKeys.contains(HomeFavoriteKey.of(video)) {
            CacheStore.shared.removeCollect(vodId: video.id, sourceKey: video.sourceKey, context: modelContext)
        } else {
            CacheStore.shared.addCollect(video, context: modelContext)
        }
    }

    @ViewBuilder
    private var content: some View {
        if viewModel.isLoading && viewModel.videos.isEmpty {
            HomeGridSkeleton()
        } else if let error = viewModel.errorMessage, viewModel.videos.isEmpty {
            VStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.largeTitle).foregroundStyle(AppTheme.primary)
                Text(error)
                    .font(.system(size: 14)).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button("重试") { Task { await viewModel.refresh() } }
                    .buttonStyle(.glassCapsuleProminent)
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 32)
            .padding(.top, 60)
        } else if viewModel.videos.isEmpty {
            VStack(spacing: 12) {
                Image(systemName: "film.stack")
                    .font(.largeTitle).foregroundStyle(.secondary)
                Text(viewModel.filters.isEmpty ? "该分类暂无内容" : "暂无符合筛选条件的影片")
                    .font(.system(size: 14)).foregroundStyle(.secondary)
                if !viewModel.filters.isEmpty {
                    Button("清除筛选") { viewModel.applyFilters([:]) }
                        .foregroundStyle(AppTheme.primary)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 60)
        } else {
            LazyVGrid(columns: HomeGrid.columns, spacing: HomeGrid.rowSpacing) {
                ForEach(viewModel.videos, id: \.resourceID) { video in
                    HomeVideoCardLink(
                        video: video,
                        isFavorite: favoriteKeys.contains(HomeFavoriteKey.of(video)),
                        onToggleFavorite: toggleFavorite,
                        onSearchSimilar: onSearchSimilar,
                        tapToSearch: tapToSearch
                    )
                    .onAppear {
                        Task { await viewModel.loadMoreIfNeeded(currentItem: video) }
                    }
                }
            }
            .padding(.horizontal, HomeGrid.horizontalPadding)

            if viewModel.isLoading {
                HomeLoadingDots().frame(maxWidth: .infinity).padding(.vertical, 8)
            } else if let error = viewModel.errorMessage {
                HStack(spacing: 12) {
                    Text(error).font(.system(size: 13)).foregroundStyle(.secondary).lineLimit(1)
                    Button("重试") { Task { await viewModel.retryNextPage() } }
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(AppTheme.primary)
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 16)
            } else if !viewModel.hasMore {
                Text("已显示全部内容")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
            }
        }
    }
}

/// 分类列表分页状态（独立于首页 VM，不扰动首页选中分类）。
@MainActor
final class CategoryListViewModel: ObservableObject {
    let sort: MovieSort.SortData
    @Published private(set) var videos: [Movie.Video] = []
    @Published private(set) var filters: [String: String]
    @Published private(set) var isLoading = false
    @Published private(set) var hasMore = true
    @Published private(set) var errorMessage: String?
    private var currentPage = 0
    private var requestID = UUID()

    init(sort: MovieSort.SortData, filters: [String: String] = [:]) {
        self.sort = sort
        self.filters = filters.filter { key, value in
            sort.filters.contains { $0.key == key && $0.values.contains { $0.v == value } }
        }
    }

    func loadFirstPageIfNeeded() async {
        guard currentPage == 0, !isLoading else { return }
        await load(page: 1)
    }

    func refresh() async {
        requestID = UUID()
        isLoading = false
        hasMore = true
        errorMessage = nil
        await load(page: 1)
    }

    func retryNextPage() async {
        guard !isLoading else { return }
        errorMessage = nil
        hasMore = true
        await load(page: max(1, currentPage + 1))
    }

    func loadMoreIfNeeded(currentItem: Movie.Video) async {
        guard hasMore, !isLoading, videos.last?.resourceID == currentItem.resourceID else { return }
        await load(page: currentPage + 1)
    }

    func selectFilter(key: String, value: String) {
        guard (filters[key] ?? "") != value else { return }
        filters[key] = value.isEmpty ? nil : value
        Task { await refresh() }
    }

    func applyFilters(_ selections: [String: String]) {
        let declared = selections.filter { key, value in
            !value.isEmpty && sort.filters.contains { $0.key == key && $0.values.contains { $0.v == value } }
        }
        guard declared != filters else { return }
        filters = declared
        Task { await refresh() }
    }

    private func load(page: Int) async {
        guard let source = ApiConfig.shared.homeSourceBean else {
            errorMessage = "请先配置首页来源"
            return
        }
        let id = UUID()
        requestID = id
        isLoading = true
        defer { if requestID == id { isLoading = false } }
        // 只发送源声明过的筛选值。
        let declaredFilters = source.type == 0 ? [:] : filters
        do {
            let result = try await SourceService.shared.getList(
                sourceBean: source, sortData: sort, page: page, filters: declaredFilters)
            guard requestID == id else { return }
            if page == 1 {
                videos = Self.unique(result)
            } else {
                let existing = Set(videos.map(\.resourceID))
                let new = result.filter { !existing.contains($0.resourceID) }
                videos.append(contentsOf: Self.unique(new))
                if new.isEmpty { hasMore = false; return }
            }
            currentPage = page
            hasMore = !result.isEmpty
            errorMessage = nil
        } catch is CancellationError {
            // 刷新/切筛选的正常取消。
        } catch {
            guard requestID == id else { return }
            hasMore = false
            errorMessage = error.localizedDescription
        }
    }

    private static func unique(_ videos: [Movie.Video]) -> [Movie.Video] {
        var seen = Set<String>()
        return videos.filter { seen.insert($0.resourceID).inserted }
    }
}
