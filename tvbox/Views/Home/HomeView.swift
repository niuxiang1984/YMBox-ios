import SwiftUI
import SwiftData
#if os(iOS)
import UIKit
#endif

/// 首页双布局：沉浸（默认，Hero 轮播 + 继续观看 + 源分类货架）/ 普通（分类 Tab + 网格）。
/// 布局持久化键 home_layout_mode = immersive / normal。
struct HomeView: View {
    @StateObject private var viewModel = HomeViewModel()
    @StateObject private var apiConfig = ApiConfig.shared
    /// 站点选择请求（站点图标在首页左上）。
    @ObservedObject private var dockStore = DockVisibilityStore.shared
    @EnvironmentObject var appState: AppState
    @Environment(\.modelContext) private var modelContext
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Query(sort: \VodCollect.updateTime, order: .reverse)
    private var allFavorites: [VodCollect]
    /// 接口隔离：只显示当前接口的收藏（旧全局记录迁移认领后同口径）。
    private var favorites: [VodCollect] {
        allFavorites.filter {
            $0.configId == apiConfig.currentConfigId
        }
    }

    @AppStorage("home_layout_mode") private var layoutMode = "immersive"
    /// 仅绑定以便种子色变化时重绘（值本身不直接使用）。
    @AppStorage("ym_seed_color_hex") private var seedColorHex = ""

    /// 程序化导航路径：继续观看/分类卡/全部按钮每次点击真实入栈，
    /// 返回自动出栈，避免值型链接激活态残留导致二次点击无反应。
    @State private var navigationPath = NavigationPath()
    /// Hero 底色放独立 ObservableObject：跟手滑动逐帧回传
    /// 插值色时只有背景层观察重绘，整首页 body 不逐帧重算
    /// （旧 @State 逐帧变更是横滑卡帧主因之一）。
    @StateObject private var heroBackdrop = HeroBackdropModel()
    /// Hero 横滑/吸附滑动进行中：期间暂停背景雾气漂移，
    /// 不与大海报跟手滑动抢帧（Hero 回调驱动）。
    @State private var heroSliding = false
    @State private var scrollOffset: CGFloat = 0
    /// GeometryReader 实测屏高：顶栏文字/图标切换量
    /// （「继续观看」过屏幕中线）靠它算。
    @State private var homeScreenHeight: CGFloat = 0
    /// 首页全部弹层合并为单个枚举 sheet(item:)：多个 sheet 并列挂同一锚点
    /// 会互相盖呈现锚点，出现点搜索/站点无反应。
    @State private var activeSheet: HomeSheet?
    /// 站点胶囊展开态：常态只显壹米图标，站点弹窗打开时
    /// 胶囊拉长显图标+站点名，关弹窗恢复图标（用户口径）。
    private var siteCapsuleExpanded: Bool {
        if case .sitePicker = activeSheet { return true }
        return false
    }
    @State private var pendingSettingsAfterSitePicker = false
    /// 三点弹层里点网盘推送/本地视频：先关当前 sheet，
    /// onDismiss 后再开目标 sheet（单锚点防吞呈现）。
    @State private var pendingSheet: HomeSheet?
    /// 下拉刷新（Rex 时序，用户 2026-12-12 真机描述）：下拉只
    /// 放大海报盖屏顶、Logo 以下只下移；按住拉到阈值只轻震
    /// 一下提示，不刷新、不出指示器；松手才轻震两下、海报
    /// 还原、弹出花瓣缓冲图标并开始刷新，Logo 以下保持下移，
    /// 刷新完成后才回弹。
    @State private var isPullRefreshing = false
    /// 本次下拉已过阈值并震动提示（防重复震；松手时以当时
    /// 是否仍达阈值决定是否刷新）。
    @State private var pullTriggered = false
    /// 滚动手势按住中（UIKit isDragging，松手判定用）。
    @State private var isScrollDragging = false
    /// 松手时下拉位移：刷新期间内容保持在此下移位置。
    @State private var holdOffset: CGFloat = 0
    /// 刷新代次：超时/完成只结算一次。
    @State private var refreshGeneration = 0

    private var isImmersive: Bool { layoutMode != "normal" }
    static var isPadDevice: Bool {
        #if os(iOS)
        return UIDevice.current.userInterfaceIdiom == .pad
        #else
        return false
        #endif
    }
    private var favoriteKeys: Set<String> {
        Set(favorites.map { HomeFavoriteKey.of(sourceKey: $0.sourceKey, vodId: $0.vodId) })
    }
    /// 卡片点击口径（用户 2026-12-13）：只有首页推荐站
    /// （豆瓣推荐目录，无详情 id）卡片点击按片名搜索；其它
    /// 资源站点卡片直接进该站点资源详情页。Hero/货架/普通
    /// 网格/分类列表同口径，长按菜单不变。
    private var homeTapToSearch: Bool {
        apiConfig.homeSourceBean?.isRecommendationCatalog ?? false
    }
    private var hasNoSubscription: Bool {
        apiConfig.configUrl.isEmpty && apiConfig.sourceBeanList.isEmpty
    }

    var body: some View {
        NavigationStack(path: $navigationPath) {
            GeometryReader { geometry in
                // Hero 几何按上一包口径：原生 toolbar/tab bar 占掉的
                // 安全区不算进容器高折减（见 legacyContainerSize），
                // 否则 Hero 按 0.58 算矮约 60、羽化终点上移。
                let containerSize = geometry.legacyContainerSize
                // 屏高：GeometryReader 全局底边 + 底部安全区（原生
                // tab bar/Home 指示条），「继续观看」过屏幕中线
                // 切换量用。
                let screenHeight = geometry.frame(in: .global).maxY
                    + geometry.safeAreaInsets.bottom
                ZStack(alignment: .top) {
                    HeroBackdropBackground(
                        model: heroBackdrop,
                        immersive: isImmersive,
                        hasHero: !viewModel.heroVideos.isEmpty,
                        progress: isImmersive ? heroBackdropProgress(containerSize: containerSize) : 0,
                        // 下拉/刷新保持/回弹/Hero 横滑期间暂停
                        // 雾气漂移，不与逐帧重绘抢帧（90 秒
                        // 周期无感）：三团大半径径向渐变 20fps
                        // 重栅格是横滑偶发掉帧的背景开销。
                        // 详情已 push（播放/光碟动画都在详情
                        // 层）时首页雾效 CA 仍在合成器跑，
                        // pageIsActive 手机端恒 true 挡不住，
                        // 按导航栈非空暂停（审计 2026-12-20）。
                        mistPaused: !navigationPath.isEmpty
                            || activeSheet != nil
                            || (isImmersive
                            && (pullDistance > 0.5 || isPullRefreshing
                                || holdOffset > 0.5 || heroSliding)),
                        dark: colorScheme == .dark
                    )
                        .ignoresSafeArea()
                        .id(seedColorHex)
                    content(containerSize: containerSize)
                        // 进详情/分类/历史或弹窗/搜索覆盖时，
                        // 首页轮播/骨架/花瓣全停，只显示页运行。
                        .environment(\.pageIsActive,
                                     navigationPath.isEmpty
                                        && activeSheet == nil)
                        // 无 Hero 时底色是浅色主题底，分区文字不能再用白色，
                        // 否则浅色模式下标题白底白字看不见。
                        .environment(\.homeHeroTextColor,
                                     isImmersive && !viewModel.heroVideos.isEmpty
                                        ? heroTextColor(containerSize: containerSize) : nil)
                    VStack(spacing: 8) {
                        // 顶栏恒走自绘 overlay，不进原生 toolbar：
                        // 原生栏给站点钮加系统内边距，收起态不是纯圆、
                        // 图标偏心，展开宽度被固定值撑长，收回时系统
                        // 变形还把图标从屏外左侧飞入（2026-12-13 录屏）。
                        topBar(containerSize: containerSize)
                        statusBanner
                        // 花瓣缓冲图标松手开始刷新时才弹出，按住下拉
                        // 期间不出现（用户 2026-12-12 纠正口径）。
                        if isImmersive, isPullRefreshing {
                            YimiPetalLoadingView(size: 40, progress: nil)
                                .environment(\.pageIsActive,
                                             navigationPath.isEmpty
                                                && activeSheet == nil)
                                .allowsHitTesting(false)
                        }
                    }
                    .padding(.top, 8)
                    #if os(iOS)
                    // 搜索全屏挂顶栏层，与外层 sheet 分锚点：sheet 与
                    // fullScreenCover 挂同一视图会互相吞呈现，真机表现为
                    // 点搜索按钮无反应（2026-12-12 报告）。
                    .fullScreenCover(item: searchCoverBinding) { request in
                        // 首页卡片进搜索与 dock 搜索共用 SearchView，
                        // 顶栏搜索胶囊/返回钮同清透玻璃（clear）。
                        // 左缘右滑关闭挂在 SearchView 栈根页内，不挂
                        // cover 根：挂根上时手势是整栈祖先，详情页
                        // 右滑会同时触发 pop 与 dismiss 整层搜索，
                        // 直接落回首页（2026-12-13 报告）。
                        SearchView(initialKeyword: request.keyword, searchOnAppear: request.searchOnAppear, onClose: { activeSheet = nil })
                    }
                    #endif
                }
                .onChange(of: screenHeight, initial: true) { _, height in
                    if homeScreenHeight != height {
                        homeScreenHeight = height
                    }
                }
            }
            .environment(\.homePushAction, HomePushAction(
                pushVideo: { navigationPath.append($0) },
                pushRoute: { navigationPath.append($0) },
                pushHistory: { navigationPath.append(HomeHistoryRoute.history) }
            ))
            .enableSwipeBack()
            .navigationDestination(for: Movie.Video.self) { video in
                if video.isFolder {
                    FolderListView(video: video)
                } else {
                    DetailView(video: video)
                }
            }
            .navigationDestination(for: HomeHistoryRoute.self) { _ in
                HistoryView()
            }
            .navigationDestination(for: HomeCategoryRoute.self) { route in
                CategoryListView(sort: route.sort, initialFilters: route.filters,
                                 tapToSearch: homeTapToSearch) { video in
                    searchSimilar(video)
                }
            }
            #if os(iOS)
            // 隐藏系统导航栏走自绘 overlay 顶栏（理由见 overlay
            // 处注释）：空栏不占安全区/命中区，Hero 延伸到状态
            // 栏下，站点圆钮/胶囊的尺寸与收放锚点全由自绘决定。
            .toolbar(.hidden, for: .navigationBar)
            #endif
        }
        .task(id: apiConfig.configUrl) {
            await viewModel.refreshIfNeeded()
            syncSelectionWithLayout()
            // 不做站源检测（自动/手动均已去掉，费电占网关）；
            // 搜索排序只认实际播放成功记录。
        }
        // 接口隔离迁移挂 committed/isLoaded 变化：旧版挂
        // configUrl 时 committed 未跟上被内部守卫挡掉，加载
        // 成功不重触发，旧记录长期停在空 configId 被过滤。
        // 认领幂等，重复触发无副作用。
        .task(id: "\(apiConfig.committedConfigId)|\(apiConfig.isLoaded)") {
            guard apiConfig.isLoaded else { return }
            CacheStore.shared.migrateLegacyToCurrentConfig(
                context: modelContext)
            FollowStore.shared.migrateLegacyToCurrentConfig()
        }
        .onChange(of: layoutMode) { _, _ in syncSelectionWithLayout() }
        .onChange(of: dockStore.sitePickerRequest) { _, _ in
            activeSheet = .sitePicker
        }
        .onChange(of: scrollOffset) { _, _ in
            // 按住下拉过阈值：只轻震一下提示已达触发点，不刷新、
            // 不出花瓣图标；松手才开始刷新。每次下拉只震一次。
            guard isImmersive, isScrollDragging, !pullTriggered, !isPullRefreshing,
                  pullDistance >= Self.pullRefreshThreshold else { return }
            pullTriggered = true
            #if os(iOS)
            HapticManager.shared.lightImpact(intensity: 0.8)
            #endif
        }
        .onChange(of: viewModel.categorySorts.map(\.id)) { _, _ in syncSelectionWithLayout() }
        .sheet(item: sheetBinding, onDismiss: {
            if let pendingSheet {
                self.pendingSheet = nil
                activeSheet = pendingSheet
            } else if pendingSettingsAfterSitePicker {
                pendingSettingsAfterSitePicker = false
                activeSheet = .settings
            }
        }) { sheet in
            switch sheet {
            case .sitePicker:
                SitePickerSheet(
                    onSelectSite: { site in
                        ApiConfig.shared.setHomeSource(site)
                        appState.currentSourceKey = site.key
                        Task { await viewModel.refresh() }
                    },
                    onSwitchSubscription: {
                        appState.currentSourceKey = ApiConfig.shared.homeSourceBean?.key ?? ""
                        Task { await viewModel.refresh() }
                    },
                    onOpenConfigManagement: {
                        pendingSettingsAfterSitePicker = true
                        activeSheet = nil
                    }
                )
            case .cloudDrive:
                // 接口「配置|中心」：点网址标题/扫码配置卡片打开
                // 猫源引擎自带 /website 站源配置页（WebView）。
                ConfigCenterWebView()
            case .searchSettings:
                HomeSearchSettingsSheet(
                    onCloudDrivePush: {
                        pendingSheet = .cloudPush
                        activeSheet = nil
                    },
                    onLocalVideo: {
                        pendingSheet = .localVideo
                        activeSheet = nil
                    })
            case .cloudPush:
                CloudDrivePushView()
            case .localVideo:
                LocalVideoView()
            case .settings:
                SettingsView()
                    .environmentObject(appState)
            case .search:
                // 搜索走 fullScreenCover 全屏呈现（见下方），sheet 内不渲染。
                Color.clear
            case .filter:
                HomeFilterSheet(filters: viewModel.browseFilters, selections: viewModel.activeFilters) { selections in
                    viewModel.applyFilters(selections)
                }
            }
        }
    }

    /// sheet 绑定：搜索除外（走 fullScreenCover），避免双呈现。
    private var sheetBinding: Binding<HomeSheet?> {
        Binding(
            get: {
                if case .search = activeSheet { return nil }
                return activeSheet
            },
            set: { newValue in
                if newValue == nil { activeSheet = nil }
            }
        )
    }

    /// 搜索全屏呈现绑定：activeSheet 为 .search 时映射出请求。
    private var searchCoverBinding: Binding<HomeSearchRequest?> {
        Binding(
            get: {
                if case .search(let request) = activeSheet { return request }
                return nil
            },
            set: { newValue in
                if newValue == nil { activeSheet = nil }
            }
        )
    }

    /// 上滑过渡进度（Rex 双主题）：底色、海报淡出、dock tint
    /// 共用同一进度连续渐变（HeroCarouselView 统一定义）；文字/
    /// 图标色不随进度插值，只在「继续观看」过屏幕中线时直接
    /// 切换（见 textSwitchOffset）。
    private func heroBackdropProgress(containerSize: CGSize) -> Double {
        HeroCarouselView.scrollTransitionProgress(
            scrollOffset: scrollOffset,
            containerWidth: containerSize.width,
            containerHeight: containerSize.height)
    }

    /// 下拉距离（停顶为 0，下拉为正）。
    private var pullDistance: CGFloat { max(0, -scrollOffset) }
    /// 下拉刷新阈值（Rex 几何口径）：圆点中心到继续观看卡片
    /// 原位置距离的一半。当前布局：圆点底距 10 + 半径 2.5 +
    /// 继续观看顶距 4 + 分区标题行约 22 + 标题与卡间距 8
    /// ≈ 46.5，一半 ≈ 23。无继续观看时首个分区标题/卡片
    /// 几何相同，等效口径不变。真机可微调此值。
    private static let pullRefreshThreshold: CGFloat = 23
    /// 海报下拉放大位移：始终跟随滚动视图的真实下拉位移。
    /// 松手后海报随 UIKit 回弹同步还原（不等待刷新完成，
    /// Logo 以下仍由 contentHoldOffset 保持下移），全程海报
    /// 顶贴屏幕顶。旧实现松手瞬间把此值归零、靠 Hero 内
    /// 0.25s easeOut 单独动画还原，与 UIKit 回弹曲线/时长
    /// 不一致：海报还原跑在回弹前面时海报顶离开屏幕顶、
    /// 裁剪区又瞬间收缩，顶部露出取色底（用户真机报告）。
    private var heroPullDistance: CGFloat { pullDistance }
    /// 内容保持下移补偿：松手后滚动视图自然弹回（pullDistance
    /// 归零），以 holdOffset-pullDistance 抵消，Logo/圆点/以下
    /// 内容停在松手位置；刷新完成 holdOffset spring 归零回弹。
    private var contentHoldOffset: CGFloat {
        guard holdOffset > 0 else { return 0 }
        return max(0, holdOffset - pullDistance)
    }

    /// Hero 以下空态种类（分区为空且非加载/无错误时）。
    private func belowHeroEmptyKind(
        sections: [HomeRecommendationSection]
    ) -> HomeBelowHeroView.EmptyKind {
        guard sections.isEmpty,
              !viewModel.isLoadingHome, !viewModel.isLoading,
              viewModel.errorMessage == nil else { return .none }
        return viewModel.heroVideos.isEmpty ? .wholePage : .sectionsOnly
    }

    /// 开始下拉刷新：20s 超时兜底回弹，刷新失败/超时不卡死
    /// （超时后刷新在后台继续，内容先回弹）。
    private func startPullRefresh() {
        isPullRefreshing = true
        refreshGeneration += 1
        let generation = refreshGeneration
        Task {
            await viewModel.refresh()
            finishPullRefresh(generation: generation)
        }
        Task {
            try? await Task.sleep(nanoseconds: 20_000_000_000)
            finishPullRefresh(generation: generation)
        }
    }

    private func finishPullRefresh(generation: Int) {
        guard generation == refreshGeneration, isPullRefreshing else { return }
        isPullRefreshing = false
        // 刷新完成：Logo 以下内容 spring 回弹到原位。
        withAnimation(reduceMotion ? .easeOut(duration: 0.2)
                                   : .spring(response: 0.45, dampingFraction: 0.82)) {
            holdOffset = 0
        }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 600_000_000)
            if pullDistance == 0 { pullTriggered = false }
        }
    }

    /// 滚动按住/松手（UIKit isDragging）：松手时仍达阈值才
    /// 开始刷新——轻震两下（间隔 100ms）、记录保持位置、弹出
    /// 花瓣图标；推回阈值内松手不刷新无双震。新一轮按住取消
    /// 保持、重置震动提示标记。
    private func handleScrollDragging(_ dragging: Bool) {
        isScrollDragging = dragging
        if dragging {
            if holdOffset > 0 {
                withAnimation(.easeOut(duration: 0.2)) { holdOffset = 0 }
            }
            if !isPullRefreshing, pullDistance < Self.pullRefreshThreshold {
                pullTriggered = false
            }
        } else if isImmersive, !isPullRefreshing,
                  pullDistance >= Self.pullRefreshThreshold {
            pullTriggered = true
            holdOffset = pullDistance
            #if os(iOS)
            HapticManager.shared.lightImpact(intensity: 0.8)
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 100_000_000)
                HapticManager.shared.lightImpact(intensity: 0.8)
            }
            #endif
            startPullRefresh()
        } else if !isPullRefreshing {
            // 未达阈值松手（含拉过又推回）：不刷新，重置提示标记。
            pullTriggered = false
        }
    }

    /// 文字/图标色切换滚动量：「继续观看」标题中心过屏幕中线
    /// 的滚动量（无继续观看时首个分区标题同位置，等效兜底）。
    private func textSwitchOffset(containerSize: CGSize) -> CGFloat {
        HeroCarouselView.homeTextSwitchOffset(
            containerWidth: containerSize.width,
            containerHeight: containerSize.height,
            screenHeight: homeScreenHeight)
    }

    /// 分区主文字色（Rex 双主题）：浅色「继续观看」过屏幕中线
    /// 时白→黑直接切换、滚回切回，不随滚动插值（用户
    /// 2026-12-13）；深色一直白色不变。底色渐变本身不动。
    private func chromePrimaryColor(containerSize: CGSize) -> Color {
        guard isImmersive, !viewModel.heroVideos.isEmpty else { return .primary }
        return HeroCarouselView.scrollTextColor(
            scrollOffset: scrollOffset,
            switchOffset: textSwitchOffset(containerSize: containerSize),
            dark: colorScheme == .dark)
    }

    /// 顶栏文字/图标色：与分区内容同切换点同口径（沉浸且有
    /// Hero 时「继续观看」过中线白→黑直接切换）；无 Hero/普通
    /// 布局底色为主题底，浅色纯黑、深色纯白。
    private func topBarChromeColor(containerSize: CGSize) -> Color {
        guard isImmersive, !viewModel.heroVideos.isEmpty else {
            return colorScheme == .dark ? .white : .black
        }
        return chromePrimaryColor(containerSize: containerSize)
    }

    /// 分区文字色与顶栏同源同切换点，整页同位置切换（内容规格仍 YMBox）。
    private func heroTextColor(containerSize: CGSize) -> Color {
        chromePrimaryColor(containerSize: containerSize)
    }

    /// 沉浸选中“推荐”，普通选中首个源分类（Tab 直出）。
    private func syncSelectionWithLayout() {
        if isImmersive {
            if viewModel.selectedSort?.isRecommendation != true {
                viewModel.selectSort(.home())
            }
        } else if viewModel.selectedSort?.isRecommendation != false,
                  let first = viewModel.categorySorts.first {
            viewModel.selectSort(first)
        }
    }

    // MARK: - 顶栏（Rex：44 高玻璃胶囊/圆钮，距边 16、间距 8）

    private func topBar(containerSize: CGSize) -> some View {
        // 玻璃本体统一深色外观（深/浅主题一样），胶囊内文字图标
        // 与分区内容同口径（用户 2026-12-13）：浅色「继续观看」
        // 过屏幕中线时白→黑直接切换、深色恒白。colorScheme 在
        // HomeView 根层读取，不受玻璃强制深色环境覆盖；壹米
        // 图标为图片不染色，保持不变。
        let chrome = topBarChromeColor(containerSize: containerSize)
        return HStack(spacing: 8) {
            // 站点图标在左上（用户 2026-12-18：iPad 也改
            // 回左上，dock 内不再放站点图标）；右上三点保留。
            Button { activeSheet = .sitePicker } label: {
                HStack(spacing: 0) {
                    // 图标槽恒 44×44 且贴左缘：收起态整钮即
                    // 44×44 纯圆、图标居中；展开只在槽右侧
                    // 长出站名，图标中心全程不动，收放同锚点，
                    // 不再有收回时图标从屏外左侧飞入。
                    // App 内用透明底电视图标（桌面图标为俏皮大眼睛）。
                    // 对齐 YimiMusic 首页左上平台图标口径（40 图标
                    // /48 圆钮、四边约 4 空隙）：本站点圆钮 44，
                    // 图标框 38，电视本体高约 35.5，与圆钮上下
                    // 各留约 4 空隙（旧 24 太小，用户 2026-12-17）。
                    Image("YMBoxIcon")
                        .resizable()
                        .scaledToFit()
                        .frame(width: 38, height: 38)
                        .frame(width: 44, height: 44)
                    if siteCapsuleExpanded {
                        // 胶囊按内容宽：站名多宽胶囊多宽（上限
                        // 150，过长省略），不再固定 210/190 撑长。
                        Text(apiConfig.homeSourceBean?.name ?? "选择站点")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(chrome)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(maxWidth: 150, alignment: .leading)
                            // 宽度动画中保持内容宽不被压缩，
                            // 靠胶囊裁切逐段显露/收起。
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.trailing, 4)
                            .transition(.opacity)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(chrome)
                            .frame(width: 18, height: 18)
                            .padding(.trailing, 12)
                            .transition(.opacity)
                    }
                }
                .frame(height: 44)
                // 收放中站名/下拉只在胶囊形内淡入淡出并被
                // 胶囊裁切，不溢出玻璃面外。
                .clipShape(Capsule())
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .glassCapsule(interactive: true, clear: true)
            .animation(reduceMotion ? .easeOut(duration: 0.2)
                       : .spring(response: 0.45, dampingFraction: 0.9),
                       value: siteCapsuleExpanded)
            .accessibilityLabel("当前站点：\(apiConfig.homeSourceBean?.name ?? "未选择")，点按切换")

            Spacer(minLength: 0)

            // 右上角双钮同装一个真玻璃胶囊（Android actions 胶囊，各 40×40）。
            HStack(spacing: 0) {
                topBarIconButton(systemName: "ellipsis", rotated: true, label: "搜索设置", chrome: chrome) {
                    activeSheet = .searchSettings
                }
            }
            .frame(height: 44)
            .glassCapsule(interactive: true, clear: true)
        }
        .padding(.horizontal, 16)
        .frame(height: 44)
        // Rex 同款：顶栏两组胶囊进同一玻璃容器，共享折射采样。
        .glassContainer(spacing: 8)
    }

    private func topBarIconButton(systemName: String, rotated: Bool, label: String,
                                  chrome: Color,
                                  action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(chrome)
                .rotationEffect(.degrees(rotated ? 90 : 0))
                .frame(width: 44, height: 44)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    // MARK: - 状态条（仅源失效恢复；加载/更新不再弹提示，骨架屏承接）

    @ViewBuilder
    private var statusBanner: some View {
        if let message = viewModel.sourceRecoveryMessage {
            HStack(spacing: 8) {
                Text(message).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(2)
                Spacer(minLength: 0)
                if !viewModel.isLoading {
                    Button("重试原来源") { Task { await viewModel.retryUnavailableSource() } }
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(AppTheme.primary)
                        .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 36)
            .glassCapsule()
            .padding(.horizontal, 16)
        }
    }

    // MARK: - 内容分发

    @ViewBuilder
    private func content(containerSize: CGSize) -> some View {
        if hasNoSubscription && viewModel.sorts.isEmpty && !viewModel.isLoadingHome {
            noSubscriptionState
        } else if isImmersive {
            immersiveContent(containerSize: containerSize)
        } else {
            normalContent
        }
    }

    private var noSubscriptionState: some View {
        VStack(spacing: 14) {
            Spacer()
            Image(systemName: "antenna.radiowaves.left.and.right")
                .font(.system(size: 44)).foregroundStyle(.secondary)
            Text("尚未配置订阅接口")
                .font(.system(size: 17, weight: .semibold))
            Text("添加订阅后即可浏览站点与影片")
                .font(.system(size: 13)).foregroundStyle(.secondary)
            Button {
                activeSheet = .settings
            } label: {
                Text("添加订阅")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 28)
                    .frame(height: 44)
                    .background(AppTheme.primary, in: Capsule())
            }
            .buttonStyle(.plain)
            Spacer()
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 64)
    }

    // MARK: - 沉浸布局

    private func immersiveContent(containerSize: CGSize) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                GeometryReader { proxy in
                    Color.clear.preference(
                        key: HomeScrollOffsetKey.self,
                        value: -proxy.frame(in: .named("homeScroll")).minY)
                }
                .frame(height: 0)

                if !viewModel.heroVideos.isEmpty {
                    HeroCarouselView(
                        videos: Array(viewModel.heroVideos.prefix(20)),
                        containerHeight: containerSize.height,
                        containerWidth: containerSize.width,
                        scrollOffset: scrollOffset,
                        pullDistance: heroPullDistance,
                        contentHoldOffset: contentHoldOffset,
                        textSwitchOffset: textSwitchOffset(
                            containerSize: containerSize),
                        onColorChange: { color, duration in
                            // 只写独立模型：背景层单独观察重绘，
                            // 整首页 body 不随跟手逐帧重算。
                            heroBackdrop.update(color: color,
                                                animationDuration: duration)
                        },
                        // 首页推荐站大海报按片名搜索；资源站
                        // 大海报直接进该资源详情（2026-12-13）。
                        onTap: { video in
                            if homeTapToSearch
                                || ConfigCenterLink.isConfigCenterItem(
                                    name: video.name, remark: video.note) {
                                searchSimilar(video)
                            } else {
                                navigationPath.append(video)
                            }
                        },
                        onSlideStateChange: { sliding in
                            // 停顶时红绿雾本就暂停/不可见，
                            // 不为横滑翻 heroSliding 触发整首页
                            // body + 背景层重算（起滑一顿）；
                            // 上滑后雾可见才暂停漂移。
                            let effective = sliding && scrollOffset > 8
                            if heroSliding != effective {
                                heroSliding = effective
                            }
                        }
                    )
                    // Rex 下拉：放大只作用海报图层（Hero 内部），
                    // Logo/圆点不放大只下移；松手海报随滚动回弹
                    // 同步还原（不单独动画抢跑，防顶部露底）。
                } else if viewModel.isLoadingHome || viewModel.isLoading {
                    heroSkeleton(containerSize: containerSize)
                } else if let error = viewModel.errorMessage {
                    wholePageError(error, fill: false)
                        .padding(.top, 96)
                }

                // 「推荐」分类只作 Hero 轮播（20 张），下方分区不再重复展示。
                // 松手后刷新期间保持下移，刷新完成回弹（contentHoldOffset）。
                // 分区抽成 Equatable 子视图：下拉/回弹逐帧只有
                // offset 在变，分区数据不变时跳过整片货架 body
                // 重算（旧实现每帧重建全部卡片，是回弹卡顿主因）。
                let belowSections = viewModel.visibleRecommendationSections
                HomeBelowHeroView(
                    sections: belowSections,
                    favoriteKeys: favoriteKeys,
                    containerWidth: containerSize.width,
                    containerHeight: containerSize.height,
                    emptyKind: belowHeroEmptyKind(sections: belowSections),
                    onConfigCenter: { activeSheet = .cloudDrive },
                    onRetrySection: { viewModel.retrySection($0) },
                    onSectionAppear: { viewModel.loadSectionIfNeeded($0) },
                    onToggleFavorite: toggleFavorite,
                    onSearchSimilar: searchSimilar,
                    tapToSearch: homeTapToSearch,
                    onReload: { Task { await viewModel.refresh() } }
                )
                .equatable()
                .offset(y: contentHoldOffset)
            }
            .padding(.bottom, 24)
            // 上滑偏移 UIKit KVO 直读（PreferenceKey 真机读数停在 0，
            // 变色/纯白底不生效，2026-12-12 报告）；macOS 保留下方偏好读数。
            .trackScrollOffset({ offset in
                // 量化 0.5pt：KVO 亚像素回调逐帧发布会整页
                // body 重算（iPad 大屏卡顿面），视觉无差。
                let quantized = (offset * 2).rounded() / 2
                if quantized != scrollOffset {
                    scrollOffset = quantized
                }
                DockVisibilityStore.shared.setHomeScrolledPast(offset > 240)
            }, onDragging: { handleScrollDragging($0) })
        }
        .coordinateSpace(name: "homeScroll")
        #if !os(iOS)
        // iOS 偏移只认 UIKit KVO 探针：PreferenceKey 读数真机
        // 不可靠且会与探针竞写同一状态，下拉位移被覆盖时
        // 阈值判定与松手刷新都会失灵。macOS 无探针保留偏好读数。
        .onPreferenceChange(HomeScrollOffsetKey.self) { scrollOffset = $0 }
        #endif
        .ignoresSafeArea(.container, edges: .top)
        // iPad 底部白条：scroll edge 材质须挂滚动视图本体
        // 才生效（挂 TabView 容器传不进来，b0ff985 实证无效）。
        .padBottomScrollEdgeHidden(isPad: Self.isPadDevice)
        #if os(iOS)
        // 悬浮底栏避让：最后一行货架可完整滚出底栏上方。
        .safeAreaInset(edge: .bottom) {
            Color.clear.frame(height: DockLayout.bottomInset(legacy: 96))
        }
        #endif
    }

    private func heroSkeleton(containerSize: CGSize) -> some View {
        VStack(alignment: .leading, spacing: 22) {
            Rectangle()
                .fill(Color.primary.opacity(0.08))
                .frame(height: HeroCarouselView.layout(
                    containerWidth: containerSize.width,
                    containerHeight: containerSize.height).height)
                .overlay(HomeLoadingDots())
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 12) {
                HomeSectionHeader(title: "正在加载")
                HStack(alignment: .top, spacing: HomeGrid.shelfSpacing) {
                    ForEach(0..<3, id: \.self) { _ in
                        VodCardSkeleton().frame(width: HomeGrid.shelfCardWidth)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 16)
            }
        }
    }

    // MARK: - 普通布局

    private var normalContent: some View {
        VStack(spacing: 0) {
            // 自绘顶栏悬浮（顶距 8 + 高 44），内容预留 52 避让；
            // iPad 顶部 dock 高 48+顶距 8，预留 64。
            Color.clear.frame(height: Self.isPadDevice ? 64 : 52)
            categoryTabBar
            Divider()
            normalGrid
        }
        .padBottomScrollEdgeHidden(isPad: Self.isPadDevice)
        #if os(iOS)
        .safeAreaInset(edge: .bottom) {
            Color.clear.frame(height: DockLayout.bottomInset(legacy: 96))
        }
        #endif
    }

    private var categoryTabBar: some View {
        HStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 18) {
                        ForEach(viewModel.categorySorts) { sort in
                            categoryTab(sort)
                                .id(sort.id)
                        }
                    }
                    .padding(.horizontal, 16)
                }
                .onChange(of: viewModel.selectedSort?.id) { _, newID in
                    guard let newID else { return }
                    if reduceMotion {
                        proxy.scrollTo(newID, anchor: .center)
                    } else {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            proxy.scrollTo(newID, anchor: .center)
                        }
                    }
                }
            }
            if !viewModel.browseFilters.isEmpty {
                Button { activeSheet = .filter } label: {
                    ZStack(alignment: .topTrailing) {
                        Image(systemName: "line.3.horizontal.decrease")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(viewModel.activeFilters.isEmpty ? .primary : AppTheme.primary)
                            .frame(width: 44, height: 52)
                        if !viewModel.activeFilters.isEmpty {
                            Circle().fill(AppTheme.primary)
                                .frame(width: 7, height: 7)
                                .offset(x: -8, y: 12)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("筛选")
            }
        }
        .frame(height: 52)
    }

    private func categoryTab(_ sort: MovieSort.SortData) -> some View {
        let isSelected = viewModel.selectedSort?.id == sort.id
        return Button {
            // 配置中心分类 Tab：点进引擎配置页。
            if ConfigCenterLink.isConfigCenterCategory(name: sort.name) {
                activeSheet = .cloudDrive
            } else {
                viewModel.selectSort(sort)
            }
        } label: {
            Text(ConfigCenterLink.displayName(forCategory: sort.name))
                .font(.system(size: 15, weight: isSelected ? .semibold : .regular))
                .foregroundStyle(isSelected ? AppTheme.primary : .primary.opacity(0.75))
                .lineLimit(1)
                .frame(height: 49)
                .overlay(alignment: .bottom) {
                    Capsule()
                        .fill(isSelected ? AppTheme.primary : Color.clear)
                        .frame(height: 3)
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }

    /// 普通模式网格按实测宽度定列：手机竖屏四列均分，
    /// 横屏/iPad 固定宽自适应列（见 `HomeGrid.normalModeColumns`）。
    private var normalGrid: some View {
        GeometryReader { proxy in
            normalGridContent(columns: HomeGrid.normalModeColumns(
                isPad: Self.isPadDevice,
                availableWidth: proxy.size.width))
        }
    }

    @ViewBuilder
    private func normalGridContent(columns: [GridItem]) -> some View {
        if viewModel.categorySorts.isEmpty {
            if viewModel.isLoadingHome || viewModel.isLoading {
                ScrollView {
                    HomeGridSkeleton(columns: columns)
                        .padding(.top, 14)
                }
            } else if let error = viewModel.errorMessage {
                wholePageError(error)
            } else {
                emptyState(text: "暂无分类")
            }
        } else if viewModel.isLoading && viewModel.categoryVideos.isEmpty {
            ScrollView {
                VStack(spacing: 14) {
                    if let first = viewModel.browseFilters.first {
                        inlineFilterRow(first)
                    }
                    HomeGridSkeleton(columns: columns)
                }
                .padding(.vertical, 12)
            }
        } else if let error = viewModel.errorMessage, viewModel.categoryVideos.isEmpty {
            wholePageError(error)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let first = viewModel.browseFilters.first {
                        inlineFilterRow(first)
                    }
                    if viewModel.categoryVideos.isEmpty {
                        emptyState(text: viewModel.activeFilters.isEmpty
                                   ? "该分类暂无内容" : "暂无符合筛选条件的影片")
                            .padding(.top, 40)
                    } else {
                        LazyVGrid(columns: columns, spacing: HomeGrid.rowSpacing) {
                            ForEach(viewModel.categoryVideos, id: \.resourceID) { video in
                                HomeVideoCardLink(
                                    video: video,
                                    isFavorite: favoriteKeys.contains(HomeFavoriteKey.of(video)),
                                    onToggleFavorite: toggleFavorite,
                                    onSearchSimilar: searchSimilar,
                                    tapToSearch: homeTapToSearch
                                )
                                .onAppear {
                                    Task { await viewModel.loadMoreIfNeeded(currentItem: video) }
                                }
                            }
                        }
                        .padding(.horizontal, HomeGrid.horizontalPadding)
                    }
                    gridFooter
                }
                .padding(.vertical, 12)
            }
            .id(viewModel.selectedSort?.id)
            .refreshable { await viewModel.refresh() }
        }
    }

    private func inlineFilterRow(_ filter: MovieSort.SortFilter) -> some View {
        HomeInlineFilterRow(
            filter: filter,
            selectedValue: viewModel.activeFilters[filter.key] ?? ""
        ) { value in
            viewModel.selectFilter(key: filter.key, value: value)
        }
    }

    @ViewBuilder
    private var gridFooter: some View {
        if viewModel.isLoading && !viewModel.categoryVideos.isEmpty {
            HomeLoadingDots().frame(maxWidth: .infinity).padding(.vertical, 6)
        } else if let error = viewModel.errorMessage, !viewModel.categoryVideos.isEmpty {
            HStack(spacing: 12) {
                Text(error).font(.system(size: 13)).foregroundStyle(.secondary).lineLimit(1)
                Button("重试加载更多") { Task { await viewModel.retryCategoryPage() } }
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(AppTheme.primary)
                    .buttonStyle(.plain)
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 16)
        } else if !viewModel.hasMore && !viewModel.categoryVideos.isEmpty {
            Text("已显示全部内容")
                .font(.system(size: 12)).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
        }
    }

    // MARK: - 通用状态

    private func wholePageError(_ error: String, fill: Bool = true) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle")
                .font(.largeTitle).foregroundStyle(AppTheme.primary)
            Text(error)
                .font(.system(size: 14)).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            if let source = apiConfig.homeSourceBean, !source.isSupportedInSwift {
                Text("当前源类型: \(source.typeDescription)")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
            }
            HStack(spacing: 12) {
                Button("重试") { Task { await viewModel.refresh() } }
                    .buttonStyle(.borderedProminent)
                    .tint(AppTheme.primary)
                Button("切换站点") { activeSheet = .sitePicker }
                    .buttonStyle(.bordered)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: fill ? .infinity : nil)
        .padding(.vertical, fill ? 0 : 40)
    }

    private func emptyState(text: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "film.stack")
                .font(.largeTitle).foregroundStyle(.secondary)
            Text(text).font(.system(size: 14)).foregroundStyle(.secondary)
            Button("重新加载") { Task { await viewModel.refresh() } }
                .buttonStyle(.bordered)
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - 长按菜单动作

    private func toggleFavorite(_ video: Movie.Video) {
        if favoriteKeys.contains(HomeFavoriteKey.of(video)) {
            CacheStore.shared.removeCollect(vodId: video.id, sourceKey: video.sourceKey, context: modelContext)
        } else {
            CacheStore.shared.addCollect(video, context: modelContext)
        }
    }

    private func searchSimilar(_ video: Movie.Video) {
        // 配置中心「扫码配置」条目拦截：打开引擎配置页，
        // 不按片名搜索。
        if ConfigCenterLink.isConfigCenterItem(name: video.name,
                                               remark: video.note) {
            activeSheet = .cloudDrive
            return
        }
        activeSheet = .search(HomeSearchRequest(keyword: video.name, searchOnAppear: true))
    }
}

/// Hero 以下内容（继续观看 + 分类货架 + 空态），Equatable
/// 隔离下拉/回弹逐帧重绘：父视图每帧因 scrollOffset/
/// holdOffset 重算时，本视图输入（分区数据/收藏/容器宽/
/// 空态）不变即跳过 body，全部货架卡片不重建；下移/回弹
/// 只剩外层 offset 图层变换。回调闭包不参与等值比较——
/// 它们捕获的 viewModel 为引用、@State 经存储共享，旧闭包
/// 仍有效；favoriteKeys 参与比较，收藏变化必重建闭包。
/// ContinueWatchingRow 自带 @Query，记录变化仍独立刷新；
/// homeHeroTextColor 环境变化由环境依赖单独失效。
private struct HomeBelowHeroView: View, Equatable {
    enum EmptyKind: Equatable { case none, wholePage, sectionsOnly }

    let sections: [HomeRecommendationSection]
    let favoriteKeys: Set<String>
    let containerWidth: CGFloat
    let containerHeight: CGFloat
    let emptyKind: EmptyKind
    var onConfigCenter: () -> Void
    var onRetrySection: (String) -> Void
    var onSectionAppear: (String) -> Void
    var onToggleFavorite: (Movie.Video) -> Void
    var onSearchSimilar: (Movie.Video) -> Void
    var tapToSearch: Bool
    var onReload: () -> Void

    static func == (lhs: HomeBelowHeroView, rhs: HomeBelowHeroView) -> Bool {
        guard lhs.containerWidth == rhs.containerWidth,
              lhs.containerHeight == rhs.containerHeight,
              lhs.emptyKind == rhs.emptyKind,
              lhs.favoriteKeys == rhs.favoriteKeys,
              lhs.tapToSearch == rhs.tapToSearch,
              lhs.sections.count == rhs.sections.count else { return false }
        return zip(lhs.sections, rhs.sections).allSatisfy { a, b in
            a.sort == b.sort && a.filters == b.filters
                && a.contributingSorts == b.contributingSorts
                && a.videos == b.videos
                && a.isLoading == b.isLoading
                && a.errorMessage == b.errorMessage
                && a.hasLoaded == b.hasLoaded
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ContinueWatchingRow(containerWidth: containerWidth,
                                containerHeight: containerHeight)
                .padding(.top, 4)
                .padding(.bottom, 6)

            ForEach(sections) { section in
                // 配置中心分类（标题为 127.0.0.1:9988/website）：
                // 点标题或「全部」都进引擎配置页，不进分类列表。
                let isConfigCenter = ConfigCenterLink
                    .isConfigCenterCategory(name: section.title)
                HomeRecommendationSectionView(
                    section: section,
                    more: isConfigCenter ? onConfigCenter : {},
                    retry: { onRetrySection(section.id) },
                    favoriteKeys: favoriteKeys,
                    onToggleFavorite: onToggleFavorite,
                    onSearchSimilar: onSearchSimilar,
                    tapToSearch: tapToSearch,
                    allRoute: isConfigCenter ? nil
                        : HomeCategoryRoute(sort: section.sort, filters: section.filters),
                    onTitleTap: isConfigCenter ? onConfigCenter : nil
                )
                .onAppear { onSectionAppear(section.id) }
            }

            switch emptyKind {
            case .none:
                EmptyView()
            case .wholePage:
                // 数据为空且无错误时也不能整页空白：给空态与重试入口。
                VStack(spacing: 12) {
                    Image(systemName: "film.stack")
                        .font(.largeTitle).foregroundStyle(.secondary)
                    Text("暂无首页内容")
                        .font(.system(size: 14)).foregroundStyle(.secondary)
                    Button("重新加载", action: onReload)
                        .buttonStyle(.bordered)
                }
                .frame(maxWidth: .infinity)
                .padding(.top, 160)
            case .sectionsOnly:
                Text("暂无分类内容")
                    .font(.system(size: 13)).foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - 路由与请求

/// 首页弹层（单锚点枚举，见 activeSheet）。
enum HomeSheet: Identifiable {
    case sitePicker
    case cloudDrive
    case searchSettings
    case cloudPush
    case localVideo
    case settings
    case filter
    case search(HomeSearchRequest)

    var id: String {
        switch self {
        case .sitePicker: return "sitePicker"
        case .cloudDrive: return "cloudDrive"
        case .searchSettings: return "searchSettings"
        case .cloudPush: return "cloudPush"
        case .localVideo: return "localVideo"
        case .settings: return "settings"
        case .filter: return "filter"
        case .search(let request): return "search-\(request.id.uuidString)"
        }
    }
}

/// iPad 继续观看标题右侧「›」目标（Rex 口径）：进历史列表。
enum HomeHistoryRoute: Hashable {
    case history
}

struct HomeCategoryRoute: Hashable {
    let sort: MovieSort.SortData
    var filters: [String: String] = [:]
}

struct HomeSearchRequest: Identifiable {
    let id = UUID()
    let keyword: String
    let searchOnAppear: Bool
}

private struct HomeScrollOffsetKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

/// Hero 底色模型（独立观察域）：跟手滑动逐帧插值色只
/// 触发背景层重绘，不进 HomeView 的 @State 逐帧重算整页。
final class HeroBackdropModel: ObservableObject {
    @Published private(set) var color: Color?
    @Published private(set) var animationDuration: Double = 0.42

    func update(color: Color?, animationDuration: Double) {
        if self.animationDuration != animationDuration {
            self.animationDuration = animationDuration
        }
        if self.color != color { self.color = color }
    }
}

/// 首页背景层（单独观察 HeroBackdropModel）：底色 + 上滑
/// 进度插值 + dock tint preference 都在此层算，逐帧变色
/// 只重绘这一层。
private struct HeroBackdropBackground: View {
    @ObservedObject var model: HeroBackdropModel
    let immersive: Bool
    let hasHero: Bool
    let progress: Double
    let mistPaused: Bool
    let dark: Bool

    var body: some View {
        AnimatedMistBackground(
            heroColor: immersive ? model.color : nil,
            heroProgress: progress,
            // 上滑后终点背景上加 YMMusic 两团雾随进度淡入。
            scrollMists: immersive,
            mistPaused: mistPaused,
            heroColorAnimationDuration: model.animationDuration
        )
        .equatable()
        // 当前整页底色上行，dock 玻璃 tint 同步海报色。
        .preference(key: HomeHeroTintPreferenceKey.self, value: tint)
    }

    private var tint: HomeHeroTint? {
        guard immersive, hasHero, let color = model.color else { return nil }
        let resolved = AnimatedMistBackground.blend(
            color,
            AnimatedMistBackground.heroEndpointColor(dark: dark),
            fraction: progress)
        let (r, g, b) = AnimatedMistBackground.components(of: resolved)
        // 量化到根状态阈值同档：跟手变色时 preference 值
        // 多数步不变，不逐帧向根视图传播。
        func q(_ v: Double) -> Double { (v * 50).rounded() / 50 }
        return HomeHeroTint(red: q(r), green: q(g), blue: q(b))
    }
}
