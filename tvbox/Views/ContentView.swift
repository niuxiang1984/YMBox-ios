import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// 根视图 - 对应 Android 版 HomeActivity 的 TabView 导航
struct ContentView: View {
    /// 首次配置页点击“最近使用”时，当前要写入的输入框目标。
    private enum ApiInputTarget {
        case vod
        case live
    }
    
    /// 全局状态（配置加载、分栏状态等）。
    @EnvironmentObject var appState: AppState
    /// 网络连接状态。
    @EnvironmentObject var networkMonitor: NetworkMonitor
    /// 设置页 ViewModel。根视图复用它处理首次配置与多仓库选择。
    @StateObject private var settingsVM = SettingsViewModel.shared
    /// 当前主标签索引。初值按设置页「默认启动页」：点播=首页(0)，直播 iOS=2 / macOS=1。
    @State private var selectedTab = ContentView.initialTab()
    /// 子页面（详情等全屏页）经 preference 请求隐藏悬浮 dock。
    @State private var dockHiddenByPage = false
    /// 上滑收缩（用户 2026-12-13 首页、2026-12-17 设置页）：
    /// 上滑过阈值 dock 缩到左边圆钮，点按展开；回顶自动
    /// 展开。按 tab 分开记，首页滚下去切到设置不串状态。
    @State private var dockMinimizedTabs: Set<Int> = []
    @State private var dockExpandOverrideTabs: Set<Int> = []
    @ObservedObject private var dockVisibility = DockVisibilityStore.shared
    /// iPad 顶部 dock 宽度按屏宽算，旋转时由背景量测更新。
    @State private var padScreenWidth: CGFloat = 0
    /// iPad 自绘 tab 容器已访问页（首页/记录/我的保活，
    /// 同系统 TabView 切页不丢导航栈/滚动位置；直播/搜索
    /// 为全屏动作页，只在选中时挂载，退出即卸载停播/取消）。
    @State private var padVisitedTabs: Set<Int> = [ContentView.initialTab()]
    /// iPad 根层兜底底色：首页 Hero 取色经 preference 上行。
    /// 详情页隐藏/恢复系统栏后，TabView 内容框可能短暂/持续
    /// 不覆盖贴底一条（Home 指示条区），露出窗口默认白底成
    /// 白条；根层按当前取色铺满屏底兜住。仅 iPad 使用。
    @State private var padHeroTint: HomeHeroTint?
    /// 真实主题（App 外观设置解析后）：dock 玻璃强制深色环境会把
    /// 内部 Color.primary 恒解析为白，未选中图标/文字须在根视图
    /// 按此单独算色（浅色纯黑、深色纯白，用户 2026-12-12）。
    @Environment(\.colorScheme) private var colorScheme

    private static func initialTab() -> Int {
        // 导航栏隐藏直播时，默认启动页为直播也回退首页，避免落到无入口的页面。
        guard AppSettings.defaultStartPageIsLive, !AppSettings.hideLiveTab else { return 0 }
        #if os(iOS)
        return 2
        #else
        return 1
        #endif
    }
    /// 已配置用户主动修改接口时显示输入页。
    @State private var showSetup = false
    /// 首次配置页历史回填目标输入框。
    @State private var setupInputTarget: ApiInputTarget = .vod
    /// 种子色（首页批次写入）；绑定它使种子色变化时根视图重绘，tint 随 AppTheme.primary 更新。
    @AppStorage(AppTheme.seedColorStorageKey) private var seedColorHex: String = AppTheme.defaultSeedColorHex
    /// 由绑定值直接算色：静态 AppTheme.primary 在原生 TabView tint 上曾不刷新（换蓝后 dock 仍红）。
    private var seedColor: Color { Color(hex: AppTheme.normalizedSeedColorHex(seedColorHex) ?? AppTheme.defaultSeedColorHex) }
    /// 导航栏隐藏直播（偏好设置）：隐藏底栏/侧栏直播入口。
    @AppStorage(HawkConfig.PREF_HIDE_LIVE_TAB) private var hideLiveTab = false
    
    var body: some View {
        // 读取种子色绑定，确保种子色变化时根视图重绘（tint/点缀随 AppTheme.primary 更新）。
        let _ = seedColorHex
        return Group {
            if appState.shouldShowMainInterface && !showSetup {
                mainTabView
            } else {
                setupView
            }
        }
        .tint(seedColor)
        .onChange(of: seedColorHex) { _, _ in
            // 原生 dock 选中色走 UITabBar appearance，SwiftUI
            // tint 动态变更不落到实例（换蓝 dock 仍红实测）；
            // 状态落定后直刷现有 tab bar，不重建 TabView。
            #if os(iOS)
            TVBoxAppDelegate.refreshSeedTint()
            #endif
        }
        .onChange(of: hideLiveTab) { _, hidden in
            // 隐藏直播时若正停在直播页，回首页，避免落到无入口的页面。
            #if os(iOS)
            if hidden, selectedTab == 2 { selectedTab = 0 }
            #else
            if hidden, selectedTab == 1 { selectedTab = 0 }
            #endif
        }
        .overlay(multiRepoSelectionOverlay)
        .overlay(alignment: .top) {
            networkStatusBanner
        }
        .task {
            await appState.restoreSavedConfigurationIfNeeded()
        }
    }
    
    @ViewBuilder
    private var multiRepoSelectionOverlay: some View {
        // 若配置地址解析出“多仓库入口”，在根层统一弹窗，避免被子页面导航遮挡。
        if let pending = settingsVM.pendingMultiRepoSelection {
            SelectionModal(
                title: "选择\(pending.target.title)仓库",
                icon: "list.bullet.rectangle.portrait.fill",
                items: pending.options,
                selectedItem: nil,
                itemTitle: { $0.name },
                onSelect: { option in
                    Task {
                        await settingsVM.selectPendingMultiRepoOption(option)
                        if settingsVM.configSuccess {
                            appState.applyLoadedConfigState()
                            showSetup = false
                        }
                    }
                },
                onCancel: {
                    settingsVM.cancelPendingMultiRepoSelection()
                }
            )
        }
    }
    
    // MARK: - 主界面
    
    /// 主体导航容器：iOS 使用自绘悬浮胶囊底栏，macOS 使用 NavigationSplitView 侧栏（不变）。
    private var mainTabView: some View {
        #if os(iOS)
        iosMainView
        #else
        NavigationSplitView(columnVisibility: $appState.splitViewVisibility) {
            List(selection: $selectedTab) {
                Label("首页", systemImage: "house.fill")
                    .tag(0)
                if !hideLiveTab {
                    Label("直播", systemImage: "tv.fill")
                        .tag(1)
                }
                Label("搜索", systemImage: "magnifyingglass")
                    .tag(2)
                Label("收藏", systemImage: "heart.fill")
                    .tag(3)
                Label("历史", systemImage: "clock.fill")
                    .tag(5)
                Label("下载", systemImage: "arrow.down.circle.fill")
                    .tag(6)
                Label("设置", systemImage: "gearshape.fill")
                    .tag(4)
            }
            .navigationTitle("壹米影视")
            .listStyle(.sidebar)
        } detail: {
            switch selectedTab {
            case 0: configurationContent { HomeView() }
            case 1: configurationContent { LiveView() }
            case 2: configurationContent { SearchView(onClose: { selectedTab = 0 }) }
            case 3:
                NavigationStack {
                    FavoritesView()
                }
            case 4: SettingsView()
            case 5:
                NavigationStack {
                    HistoryView()
                }
            case 6:
                NavigationStack {
                    DownloadsView(manager: .shared)
                }
            default: configurationContent { HomeView() }
            }
        }
        .modifier(HomeWindowTitleModifier(isHidden: selectedTab == 0))
        #endif
    }
    
    #if os(iOS)
    // MARK: - iOS 底栏（五槽：首页 / 记录 / 直播 / 追剧 / 我的）

    /// 搜索不占 Tab，入口在首页。页间不做左右滑切（与各页
    /// NavigationStack 返回手势冲突）。
    /// 路径分流照搬 YMMusic（用户 2026-12-12 真机视频：自绘胶囊
    /// 折射变形/回弹与 YMMusic 差距大）：iOS 26 用系统 TabView
    /// Tab API，滑动融合/图标弹跳全是系统液态玻璃；低版本用
    /// YMMusic GlassTabBar 自绘回退（见下方 YMMusicGlassTabBar，
    /// 已去掉 glassEffectID 融合/拉伸/bounce 模仿件）。
    @ViewBuilder
    private var iosMainView: some View {
        // iPad 对齐 Rex（2026-12-18 截图）：导航改顶部居中
        // 胶囊 dock，底部无 dock；手机保留底部 dock（无 Rex
        // 手机截图参照，不臆测）。
        if UIDevice.current.userInterfaceIdiom == .pad {
            padTopDockView
        } else {
            phoneDockView
        }
    }

    @ViewBuilder
    private var phoneDockView: some View {
        // dock 四槽（首页/记录/直播/我的，追剧移入记录页）
        // + role .search 独立圆钮共五项，不再溢出英文
        // Search/More（用户 2026-12-13 口径）；iOS 26 原生
        // 上滑收缩左侧圆钮、搜索圆钮右侧，低版本自绘同形态。
        // 照搬 YimiMusic 源码形态（用户 2026-12-13）：iOS 26
        // 原生 TabView（搜索为普通 Tab 中文「搜索」，不用
        // role .search 英文标签），低版本 GlassTabBar 自绘。
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            nativeTabView
        } else {
            legacyTabView
        }
        #else
        legacyTabView
        #endif
    }

    /// iPad 顶部 dock：位置/大小跟 Rex（顶部居中、宽约
    /// 屏宽 34% 钳 330–460、高 48、顶距 8），样式用回
    /// 我们自己的 dock（用户 2026-12-18）：首页/记录/
    /// 直播/我的/搜索图标+文字、选中种子色 pill、玻璃
    /// 材质与文字图标色随系统深浅主题（浅黑/深白），
    /// 不写死白字黑罩。站点图标在首页左上，不进 dock。
    /// 底部无 dock，内容直达屏底；直播/搜索全屏页与
    /// 详情/分类页隐藏，不收缩。记录/设置页顶部留 60。
    private var padTopDockView: some View {
        // 不用系统 TabView 承载 iPad 形态（2026-12-18 真机
        // 实证）：每页 .toolbar(.hidden, for: .tabBar) 后系统
        // 栏仍占约 58pt 安全区且可点击（无 tabItem 故图标
        // 不可见，只剩浅色材质白条，点按位置对应 dock 槽位
        // 还能切页），内容框被压短、继续观看卡片文字被切。
        // scrollEdgeEffectHidden/toolbarBackground/根背景取色
        // 三层遮盖均已证伪——栏本体在，遮不住占位与命中。
        // 改自绘容器：无系统栏，内容直达屏底；首页/记录/我的
        // 访问后保活（导航栈/滚动不丢），直播/搜索只在选中
        // 时挂载（退出卸载，onDisappear 停播/取消搜索同旧）。
        ZStack {
            padTabPage(0) {
                configurationContent { HomeView() }
            }
            padTabPage(1) {
                RecordsView()
                    .safeAreaInset(edge: .top) {
                        Color.clear.frame(height: 60)
                    }
            }
            if !hideLiveTab, selectedTab == 2 {
                configurationContent {
                    LiveView(onExit: { selectedTab = 0 })
                }
                .environment(\.pageIsActive,
                             settingsVM.pendingMultiRepoSelection == nil)
            }
            padTabPage(4) {
                SettingsView()
                    .safeAreaInset(edge: .top) {
                        Color.clear.frame(height: 60)
                    }
            }
            if selectedTab == 5 {
                configurationContent { SearchView(onClose: { selectedTab = 0 }) }
                    .environment(\.pageIsActive,
                                 settingsVM.pendingMultiRepoSelection == nil)
            }
        }
        .background {
            (padHeroTint?.color
                ?? AnimatedMistBackground.heroEndpointColor(
                    dark: colorScheme == .dark))
                .ignoresSafeArea()
        }
        .onPreferenceChange(HomeHeroTintPreferenceKey.self) { tint in
            // 取色随上滑连续变化：变化量小不更新根状态，
            // 免滚动期整树重绘；兜底色差 0.02 内无感。
            guard let tint else { padHeroTint = nil; return }
            if let current = padHeroTint,
               abs(current.red - tint.red) < 0.02,
               abs(current.green - tint.green) < 0.02,
               abs(current.blue - tint.blue) < 0.02 {
                return
            }
            padHeroTint = tint
        }
        .onPreferenceChange(DockHiddenPreferenceKey.self) { hidden in
            dockHiddenByPage = hidden
        }
        // 背景量测屏宽（旋转更新 dock 宽），不占命中区，
        // 首页右上角三点不被 overlay 挡住。
        .background {
            GeometryReader { geometry in
                Color.clear
                    .onAppear { padScreenWidth = geometry.size.width }
                    .onChange(of: geometry.size.width) { _, width in
                        padScreenWidth = width
                    }
            }
        }
        .overlay(alignment: .top) {
            if selectedTab != 2 && selectedTab != 5
                && !dockHiddenByPage && !dockVisibility.isHidden {
                padTopDock(screenWidth: padScreenWidth)
                    .padding(.top, 8)
                    .transition(.move(edge: .top)
                        .combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.35, dampingFraction: 0.85),
                   value: selectedTab)
        .onChange(of: selectedTab) { _, tab in
            padVisitedTabs.insert(tab)
            HapticManager.shared.selection()
        }
    }

    /// iPad 保活页：首次选中才挂载（懒加载同 TabView），
    /// 之后常驻 ZStack 只切透明度/命中，切页不丢导航栈与
    /// 滚动位置；未选中页不吃点击、不进无障碍树。
    @ViewBuilder
    private func padTabPage<Content: View>(
        _ tab: Int,
        @ViewBuilder content: () -> Content
    ) -> some View {
        if padVisitedTabs.contains(tab) {
            content()
                .environment(\.pageIsActive, selectedTab == tab && settingsVM.pendingMultiRepoSelection == nil)
                .opacity(selectedTab == tab ? 1 : 0)
                .allowsHitTesting(selectedTab == tab)
                .accessibilityHidden(selectedTab != tab)
                .zIndex(selectedTab == tab ? 1 : 0)
        }
    }

    private func padTopDock(screenWidth: CGFloat) -> some View {
        let dockWidth = min(max(screenWidth * 0.34, 330), 460)
        // 我们自己的 dock 形态（同手机低版本 GlassTabBar）：
        // 图标+文字、选中种子色、未选中浅黑/深白随主题、
        // 选中淡色 pill、YMMusicDockSurface 玻璃随主题；
        // 仅几何按 Rex 顶部胶囊（高 48 = 内容 40 + 内缩
        // 4×2，图标/文字相应缩小）。搜索在 dock 内。
        return YMMusicGlassTabBar(
            items: padDockItems,
            selection: $selectedTab,
            unselectedColor: colorScheme == .dark ? .white : .black,
            contentHeight: 40,
            iconSize: 19,
            titleSize: 10
        )
        .frame(width: dockWidth, height: 48)
    }

    private var padDockItems: [YMMusicGlassTabBar.Item] {
        var items: [YMMusicGlassTabBar.Item] = [
            .init(tab: 0, title: "首页", icon: "house"),
            .init(tab: 1, title: "记录", icon: "clock.arrow.circlepath"),
        ]
        if !hideLiveTab {
            items.append(.init(tab: 2, title: "直播", icon: "tv"))
        }
        items.append(.init(tab: 4, title: "我的", icon: "person"))
        items.append(.init(tab: 5, title: "搜索", icon: "magnifyingglass"))
        return items
    }

    #if compiler(>=6.2)
    /// iOS 26 原生路径（同 YMMusic iOS26TabView）：Tab API +
    /// tabBarMinimizeBehavior(.never) 常展开。透明度即系统液态
    /// 玻璃默认，与当前自绘 clear 玻璃观感接近，不设
    /// UITabBarAppearance 背景以免杀掉玻璃。选中色经 tint 走
    /// 种子色（根视图 AppStorage 监听种子色变化重绘，实时生效）；
    /// 未选中图标/文字由启动时 UITabBar.appearance()
    /// .unselectedItemTintColor = .label 显式设为浅色纯黑、
    /// 深色纯白（见 tvboxApp，只染色不动玻璃背景）。
    /// 详情/分类/直播页各自 .toolbar(.hidden, for: .tabBar)
    /// 隐藏原生栏，返回自动恢复；播放器/音频/搜索为
    /// fullScreenCover 全屏覆盖，不受影响。直播点击即切换
    /// （不再松手才进，同 YMMusic），进入后栏隐藏、经页内
    /// 退出回首页。重复点击当前 tab 由系统弹回导航栈根。
    @available(iOS 26.0, *)
    private var nativeTabView: some View {
        TabView(selection: $selectedTab) {
            Tab("首页", systemImage: "house", value: 0) {
                configurationContent { HomeView() }
                    .environment(\.pageIsActive, selectedTab == 0 && settingsVM.pendingMultiRepoSelection == nil)
            }
            Tab("记录", systemImage: "clock.arrow.circlepath", value: 1) {
                RecordsView()
                    .environment(\.pageIsActive, selectedTab == 1 && settingsVM.pendingMultiRepoSelection == nil)
            }
            if !hideLiveTab {
                Tab("直播", systemImage: "tv", value: 2) {
                    configurationContent {
                        LiveView(onExit: { selectedTab = 0 })
                    }
                    .environment(\.pageIsActive, selectedTab == 2 && settingsVM.pendingMultiRepoSelection == nil)
                }
            }
            Tab("我的", systemImage: "person", value: 4) {
                SettingsView()
                    .environment(\.pageIsActive, selectedTab == 4 && settingsVM.pendingMultiRepoSelection == nil)
                    .safeAreaInset(edge: .bottom) {
                        Color.clear.frame(height: DockLayout.bottomInset(legacy: 96))
                    }
            }
            // 搜索独立成 dock 右侧单独圆钮（role .search 系统
            // 分离呈现，dock 本体随之缩短，Rex/YimiMusic 形态）；
            // 右上只留三点按钮。
            Tab("搜索", systemImage: "magnifyingglass", value: 5, role: .search) {
                configurationContent { SearchView(onClose: { selectedTab = 0 }) }
                    .environment(\.pageIsActive, selectedTab == 5 && settingsVM.pendingMultiRepoSelection == nil)
            }
        }
        // 上滑收缩：滚动时 dock 缩到左边成一个圆钮（系统
        // minimize，YimiMusic 同口径），回顶/点按恢复展开。
        // 注意 minimize 只支持 iPhone，iPad 上系统忽略此行
        // （用户 2026-12-17 实测设置页 dock 不收、挡最后一
        // 行）；iPad 设置页改走下滑隐藏系统栏 + 内容底部
        // 留白，见 settingsDockAutoHide / DockLayout。
        .tabBarMinimizeBehavior(.onScrollDown)
        // 隐藏底部 scroll edge 材质（用户 2026-12-17 iPad
        // 截图：开 App 时没有，进详情/其它页再回首页，
        // dock 底下贴底多出一条白色长条）。详情/分类/直播
        // 页各自 .toolbar(.hidden, for: .tabBar) 隐藏系统栏，
        // 返回恢复时系统给底栏补上 scroll edge 渐变材质，
        // 整条压在取色底上成白条；首页底色本就整页铺满、
        // dock 玻璃自带折射，不需要这层边缘材质。只关底部
        // 一边，dock 本体玻璃/收缩不变。
        .scrollEdgeEffectHidden(true, for: .bottom)
        .tint(seedColor)
        .onChange(of: selectedTab) { _, _ in
            HapticManager.shared.selection()
            // 切 tab 时 SwiftUI 可能把烘焙旧色的 item 图标
            // 回写（图标不跟主题、文字跟，2026-12-19 实测），
            // 顺手重刷 template 染色，防选中图标回旧色。
            TVBoxAppDelegate.refreshSeedTint()
        }
    }
    #endif

    /// 低版本（iOS 17-25）路径：系统 TabView 承载页面（保活、
    /// 命中、呈现锚点交 UIKit），每页隐藏系统 tabBar，YMMusic
    /// GlassTabBar 悬浮 overlay。详情页经 DockVisibilityStore
    /// 隐藏、直播页选中隐藏，返回恢复。
    private var legacyTabView: some View {
        TabView(selection: $selectedTab) {
            configurationContent { HomeView() }
                .environment(\.pageIsActive, selectedTab == 0 && settingsVM.pendingMultiRepoSelection == nil)
                .tag(0)
                .toolbar(.hidden, for: .tabBar)
            RecordsView()
                .environment(\.pageIsActive, selectedTab == 1 && settingsVM.pendingMultiRepoSelection == nil)
                .tag(1)
                .toolbar(.hidden, for: .tabBar)
            if !hideLiveTab {
                // 直播为全屏动作页：选中即进入、底栏隐藏，退出经 onExit 回首页。
                configurationContent {
                    LiveView(onExit: { selectedTab = 0 })
                }
                .environment(\.pageIsActive, selectedTab == 2 && settingsVM.pendingMultiRepoSelection == nil)
                .tag(2)
                .toolbar(.hidden, for: .tabBar)
            }
            // 我的直达设置；底部留白避开悬浮底栏。
            SettingsView()
                .environment(\.pageIsActive, selectedTab == 4 && settingsVM.pendingMultiRepoSelection == nil)
                .safeAreaInset(edge: .bottom) {
                    Color.clear.frame(height: DockLayout.bottomInset(legacy: 96))
                }
                .tag(4)
                .toolbar(.hidden, for: .tabBar)
            configurationContent { SearchView(onClose: { selectedTab = 0 }) }
                .environment(\.pageIsActive, selectedTab == 5 && settingsVM.pendingMultiRepoSelection == nil)
                .tag(5)
                .toolbar(.hidden, for: .tabBar)
        }
        .onPreferenceChange(DockHiddenPreferenceKey.self) { hidden in
            dockHiddenByPage = hidden
        }
        .onReceive(dockVisibility.$homeScrolledPast) { past in
            updateDockMinimized(tab: 0, scrolledPast: past)
        }
        .onReceive(dockVisibility.$settingsScrolledPast) { past in
            updateDockMinimized(tab: 4, scrolledPast: past)
        }
        .overlay(alignment: .bottom) {
            if selectedTab != 2 && !dockHiddenByPage && !dockVisibility.isHidden {
                HStack(spacing: 8) {
                    if dockMinimizedTabs.contains(selectedTab) {
                        Button {
                            dockExpandOverrideTabs.insert(selectedTab)
                            withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                                dockMinimizedTabs.remove(selectedTab)
                            }
                        } label: {
                            Image(systemName: dockItems.first(where: { $0.tab == selectedTab })?.icon ?? "house")
                                .font(.system(size: 20, weight: .semibold))
                                .foregroundStyle(seedColor)
                                .frame(width: 64, height: 64)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .glassCapsule(interactive: true, clear: true)
                        .accessibilityLabel("展开底栏")
                        Spacer()
                        searchRoundButton
                    } else {
                        floatingTabBar
                        searchRoundButton
                    }
                }
                    // YMMusic FloatingChrome 口径：左右边距 12、底距 6。
                    .padding(.horizontal, 12)
                    .padding(.bottom, 6)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: selectedTab)
        .onChange(of: selectedTab) { _, _ in
            HapticManager.shared.selection()
        }
    }

    /// 某 tab 滚动过阈值/回顶时更新其 dock 收缩态；点按圆钮
    /// 手动展开后（override），回顶前不再自动收缩。
    private func updateDockMinimized(tab: Int, scrolledPast past: Bool) {
        if !past {
            dockExpandOverrideTabs.remove(tab)
            if dockMinimizedTabs.contains(tab) {
                withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                    dockMinimizedTabs.remove(tab)
                }
            }
        } else if !dockExpandOverrideTabs.contains(tab),
                  !dockMinimizedTabs.contains(tab) {
            withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                dockMinimizedTabs.insert(tab)
            }
        }
    }

    /// dock 整套搬 YMMusic `GlassTabBar`（用户 2026-12-12）：
    /// 56 内容高 + 4 内缩 = 64 总高，选中 pill 为槽宽-8 的淡色
    /// 胶囊（深白 0.10 / 浅黑 0.075），点击 spring 滑动、横拖
    /// 跟指实时切换；选中图标/文字为主题种子色（用户纠正
    /// 2026-12-12：主题红则选中红，同 YMMusic accent 口径），
    /// 未选中按用户口径浅色纯黑 /
    /// 深色纯白。五槽适配，直播隐藏时四槽。
    private var floatingTabBar: some View {
        YMMusicGlassTabBar(
            items: dockItems,
            selection: $selectedTab,
            unselectedColor: colorScheme == .dark ? .white : .black
        )
    }

    /// 搜索单独圆钮（dock 右侧，不进 dock 胶囊；上滑收缩时
    /// dock 缩左、圆钮留右）。
    private var searchRoundButton: some View {
        Button {
            withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                selectedTab = 5
            }
        } label: {
            VStack(spacing: 3) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 23, weight: .semibold))
                Text("搜索")
                    .font(.system(size: 10, weight: .semibold))
            }
            .foregroundStyle(selectedTab == 5 ? seedColor
                             : (colorScheme == .dark ? Color.white : Color.black))
            .frame(width: 64, height: 64)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassCapsule(interactive: true, clear: true)
        .accessibilityLabel("搜索")
    }

    private var dockItems: [YMMusicGlassTabBar.Item] {
        var items: [YMMusicGlassTabBar.Item] = [
            .init(tab: 0, title: "首页", icon: "house"),
            .init(tab: 1, title: "记录", icon: "clock.arrow.circlepath"),
        ]
        if !hideLiveTab {
            items.append(.init(tab: 2, title: "直播", icon: "tv"))
        }
        items.append(.init(tab: 4, title: "我的", icon: "person"))
        return items
    }
    #endif

    /// 已保存接口的用户先进入主界面，等配置恢复成功再创建依赖来源的页面。
    @ViewBuilder
    private func configurationContent<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        if appState.isConfigLoaded {
            content()
        } else {
            ConfigRestoreView(error: appState.configLoadError, isLoading: appState.isLoadingConfig) {
                Task { await appState.retryConfig() }
            } edit: {
                showSetup = true
            }
        }
    }

    // MARK: - 首次配置页面
    
    /// 首次启动或未加载配置时的引导页面。
    ///
    /// 形态对齐 Android 壳子：无独立欢迎页，首页空态（64 图标 +「尚未配置订阅接口」+
    /// 「添加订阅」）进入「配置管理」页——顶栏标题 24 粗体、胶囊分段（点播/直播）、
    /// 圆角 28 玻璃卡、描边输入框、保存按钮；背景为 YMMusic 流光（FlowingLightBackground），
    /// 不再整屏种子红。Android 的点播/直播是分开添加的两个订阅，这里合并为同一页
    /// 分段切换输入目标，加载逻辑不变：点播必填、直播可空（跟随点播源）。
    private var setupView: some View {
        ZStack {
            FlowingLightBackground()

            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    setupTopBar
                    setupSegmentedControl
                        .padding(.top, 8)
                    if !appState.shouldShowMainInterface {
                        setupEmptyState
                    }
                    setupFormCard
                        .padding(.top, 24)
                    if let error = settingsVM.configError {
                        setupErrorBanner(error)
                            .padding(.top, 12)
                    }
                    if !settingsVM.apiHistory.isEmpty {
                        setupHistory
                            .padding(.top, 24)
                    }
                    Spacer(minLength: 50)
                }
                .padding(.horizontal, 16)
                .frame(maxWidth: 560)
                .frame(maxWidth: .infinity)
            }
        }
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: setupInputTarget)
    }

    /// 顶栏：已配置用户从「修改接口」进入时左侧 40 玻璃圆返回键（Android TopBarActionBox），
    /// 标题「配置管理」24 粗体（Android headlineSmall）。
    private var setupTopBar: some View {
        HStack(spacing: 12) {
            if appState.shouldShowMainInterface {
                Button {
                    showSetup = false
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 40, height: 40)
                        .glassCapsule()
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("返回")
            }
            Text("配置管理")
                .font(.system(size: 24, weight: .bold))
                .foregroundStyle(.primary)
            Spacer()
        }
        .padding(.top, 12)
        .frame(minHeight: 40)
    }

    /// 胶囊分段：点播 / 直播（Android 配置管理页 CapsuleSegmentedButton，
    /// 此处不含 TMDB 段——首次配置只收点播与直播接口）。切换即切换输入目标，
    /// 历史记录回填也随之指向当前段。
    private var setupSegmentedControl: some View {
        HStack(spacing: 4) {
            setupSegment(target: .vod, title: "点播", icon: "play.circle")
            setupSegment(target: .live, title: "直播", icon: "tv")
        }
    }

    private func setupSegment(target: ApiInputTarget, title: String, icon: String) -> some View {
        let isSelected = setupInputTarget == target
        return Button {
            setupInputTarget = target
        } label: {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .semibold))
                Text(title)
                    .font(.system(size: 14, weight: .semibold))
            }
            .foregroundStyle(isSelected ? Color.white : Color.black)
            .frame(maxWidth: .infinity)
            .frame(height: 40)
            .background {
                if isSelected {
                    Capsule().fill(AppTheme.primary)
                } else {
                    Capsule().fill(Color.white)
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }

    /// 首次进入的空态：64 图标 +「尚未配置订阅接口」14 次级色，间距 12
    /// （Android 首页空态 / 配置管理空态 LoadStateBox 同规格）。
    private var setupEmptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "doc.text")
                .font(.system(size: 64, weight: .light))
                .foregroundStyle(.secondary)
            Text("尚未配置订阅接口")
                .font(.system(size: 14))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 36)
    }

    /// 添加订阅卡：圆角 28 玻璃卡（Android SubscribeCard 同规格），
    /// 内含「添加订阅 / 添加直播源」标题、描边链接输入框、说明与保存按钮
    /// （Android AddSubscribeDialog 的标题、链接字段与保存文案）。
    private var setupFormCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(setupInputTarget == .vod ? "添加订阅" : "添加直播源")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.primary)

            Text("接口名称")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)

            TextField("选填，留空按地址显示", text: $settingsVM.configNameInput)
                .textFieldStyle(.plain)
                .font(.system(size: 16))
                .foregroundStyle(.primary)
                .submitLabel(.done)
                .padding(.horizontal, 14)
                .frame(height: 56)
                .background(
                    RoundedRectangle(cornerRadius: 16)
                        .stroke(AppTheme.primary.opacity(0.55), lineWidth: 1.5)
                )

            Text("链接")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)

            HStack(spacing: 10) {
                TextField(
                    setupInputTarget == .vod ? "请输入点播接口地址" : "请输入直播接口地址（可留空）",
                    text: setupInputTarget == .vod ? $settingsVM.vodApiUrl : $settingsVM.liveApiUrl
                )
                .textFieldStyle(.plain)
                .font(.system(size: 16))
                .foregroundStyle(.primary)
                #if os(iOS)
                .autocapitalization(.none)
                .keyboardType(.URL)
                #endif
                .submitLabel(.done)

                Button {
                    if let text = readPasteboardText() {
                        switch setupInputTarget {
                        case .vod:
                            settingsVM.vodApiUrl = text
                        case .live:
                            settingsVM.liveApiUrl = text
                        }
                    }
                } label: {
                    Image(systemName: "doc.on.clipboard")
                        .font(.system(size: 17))
                        .foregroundStyle(AppTheme.primary)
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("粘贴")
            }
            .padding(.horizontal, 14)
            .frame(height: 56)
            .background(
                RoundedRectangle(cornerRadius: 16)
                    .stroke(AppTheme.primary.opacity(0.55), lineWidth: 1.5)
            )

            Text(
                setupInputTarget == .vod
                    ? "保存后自动解析配置；直播源可在「直播」段填写，也可留空跟随点播源"
                    : "支持配置 JSON / m3u / txt 直播源；留空跟随点播源"
            )
            .font(.system(size: 12))
            .foregroundStyle(.secondary)

            HStack {
                Spacer()
                Button {
                    Task {
                        // 填了单独直播地址则不跟随，留空跟随点播源。
                        settingsVM.liveFollowVod = settingsVM.liveApiUrl
                            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        await settingsVM.loadConfig()
                        if settingsVM.configSuccess {
                            appState.applyLoadedConfigState()
                            showSetup = false
                        }
                    }
                } label: {
                    HStack(spacing: 8) {
                        if settingsVM.isLoadingConfig {
                            YimiPetalLoadingView(size: 20)
                        }
                        Text(settingsVM.isLoadingConfig ? "正在解析配置..." : "保存")
                            .font(.system(size: 15, weight: .semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 28)
                    .frame(height: 44)
                    .background(AppTheme.primary, in: Capsule())
                    .opacity(
                        settingsVM.isLoadingConfig
                            || settingsVM.vodApiUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            ? 0.45 : 1
                    )
                }
                .buttonStyle(.plain)
                .disabled(
                    settingsVM.isLoadingConfig
                    || settingsVM.vodApiUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                )
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .glassCard(cornerRadius: 28)
    }

    /// 错误提示：保留原有 configError 文案，改玻璃卡形态与页面一致。
    private func setupErrorBanner(_ error: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.circle.fill")
            Text(error)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .font(.system(size: 12))
        .foregroundStyle(AppTheme.primary)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .glassCard(cornerRadius: 16)
    }

    /// 最近使用：点击回填到当前分段的输入框（原有逻辑不变），
    /// 行形态对齐 Android 订阅卡（圆角 28、左右 16 / 上下 14、14 次级色链接）。
    private var setupHistory: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("最近使用")
                .font(.system(size: 14))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 4)

            ForEach(settingsVM.apiHistory.prefix(3), id: \.self) { url in
                Button {
                    switch setupInputTarget {
                    case .vod:
                        settingsVM.vodApiUrl = url
                    case .live:
                        settingsVM.liveApiUrl = url
                    }
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "clock.arrow.2.circlepath")
                            .font(.system(size: 17))
                            .foregroundStyle(.secondary)
                            .frame(width: 40, height: 40)
                            .glassCapsule()
                        Text(SensitiveURLRedactor.redact(url))
                            .font(.system(size: 14))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 14)
                    .glassCard(cornerRadius: 28)
                    .contentShape(RoundedRectangle(cornerRadius: 28))
                }
                .buttonStyle(.plain)
            }
        }
    }
    
    /// 网络断开时在顶部显示提示条。
    @ViewBuilder
    private var networkStatusBanner: some View {
        if !networkMonitor.isConnected {
            HStack(spacing: 8) {
                Image(systemName: "wifi.slash")
                    .font(.system(size: 13, weight: .semibold))
                Text("网络连接已断开")
                    .font(.system(size: 13, weight: .medium))
                if appState.isRetryingConfig {
                    YimiPetalLoadingView(size: 18)
                }
            }
            .foregroundColor(.white)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(
                Capsule()
                    .fill(AppTheme.primary.opacity(0.85))
            )
            .shadow(color: .black.opacity(0.3), radius: 8, y: 4)
            .padding(.top, 8)
            .transition(.move(edge: .top).combined(with: .opacity))
            .animation(.easeInOut(duration: 0.3), value: networkMonitor.isConnected)
        }
    }
    
    private func readPasteboardText() -> String? {
        #if os(iOS)
        UIPasteboard.general.string
        #else
        // macOS 下通过 NSPasteboard 读取纯文本。
        NSPasteboard.general.string(forType: .string)
        #endif
    }
}

#if os(macOS)
/// 首页保留侧栏和窗口控件，只隐藏系统自动生成的标题。
private struct HomeWindowTitleModifier: ViewModifier {
    let isHidden: Bool

    func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            content.toolbar(removing: isHidden ? .title : nil)
        } else {
            content.background(LegacyWindowTitleVisibility(isHidden: isHidden))
        }
    }
}

/// macOS 14 尚未提供默认工具栏标题项的 SwiftUI 开关。
private struct LegacyWindowTitleVisibility: NSViewRepresentable {
    let isHidden: Bool

    func makeNSView(context: Context) -> TitleView { TitleView() }

    func updateNSView(_ view: TitleView, context: Context) {
        view.isTitleHidden = isHidden
        view.applyVisibility()
    }

    static func dismantleNSView(_ view: TitleView, coordinator: ()) {
        view.window?.titleVisibility = .visible
    }

    final class TitleView: NSView {
        var isTitleHidden = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            applyVisibility()
        }

        func applyVisibility() {
            window?.titleVisibility = isTitleHidden ? .hidden : .visible
        }
    }
}
#endif


/// 配置恢复状态显示在首页内部，不再短暂展示首次使用表单。
struct ConfigRestoreView: View {
    @AppStorage(AppTheme.seedColorStorageKey) private var seedColorHex: String = AppTheme.defaultSeedColorHex
    private var seedColor: Color { Color(hex: AppTheme.normalizedSeedColorHex(seedColorHex) ?? AppTheme.defaultSeedColorHex) }
    let error: String?
    let isLoading: Bool
    let retry: () -> Void
    let edit: () -> Void

    var body: some View {
        VStack(spacing: 18) {
            if error == nil {
                Image("YMBoxIcon").resizable().scaledToFit().frame(width: 64, height: 64)
            } else {
                Image(systemName: "wifi.exclamationmark")
                    .font(.system(size: 42)).foregroundStyle(AppTheme.primary)
            }
            if let error, !isLoading {
                Text("暂时无法加载已保存的接口").font(.headline)
                Text(error).font(.callout).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center).textSelection(.enabled)
                HStack(spacing: 16) {
                    Button("重试", action: retry).buttonStyle(.borderedProminent).tint(seedColor)
                    Button("修改接口", action: edit).buttonStyle(.bordered)
                }
            } else {
                YimiPetalLoadingView(size: 40, label: "正在加载首页…")
                Text("正在恢复已保存的接口").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(FlowingLightBackground())
    }
}


/// 全屏子页面请求隐藏悬浮 dock 的 preference（详情页置 true）。
/// 注意：preference 无法穿透 NavigationStack 的 UIKit 托管边界上行到
/// TabView，真机详情页 dock 照样出现；实际隐藏走 DockVisibilityStore
/// 共享状态，preference 只作同层级兜底。
struct DockHiddenPreferenceKey: PreferenceKey {
    static var defaultValue: Bool { false }
    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = value || nextValue()
    }
}

/// dock 隐藏共享状态：详情页 onAppear 登记 token、onDisappear 注销，
/// ContentView 观察集合非空即隐藏。token 集合防多详情叠栈/弹窗
/// 覆盖时计数错乱。
final class DockVisibilityStore: ObservableObject {
    static let shared = DockVisibilityStore()
    @Published private(set) var hiddenTokens: Set<UUID> = []
    /// 首页是否上滑过收缩阈值（只在跨阈值时翻转，不逐帧发）。
    @Published private(set) var homeScrolledPast = false
    func setHomeScrolledPast(_ past: Bool) {
        if homeScrolledPast != past { homeScrolledPast = past }
    }
    /// 设置页（根页+各子页）是否下滑过收缩阈值，用户
    /// 2026-12-17：iPad 设置 dock 不随滑动收起、最后一行
    /// 被挡。低版本自绘 dock 据此缩圆钮；iOS 26 iPad 系统
    /// 栏不收缩（minimize 只支持 iPhone），据此隐藏/恢复。
    @Published private(set) var settingsScrolledPast = false
    func setSettingsScrolledPast(_ past: Bool) {
        if settingsScrolledPast != past { settingsScrolledPast = past }
    }
    var isHidden: Bool { !hiddenTokens.isEmpty }
    /// iPad 顶部 dock 左侧图标请求首页打开站点选择。
    @Published private(set) var sitePickerRequest = 0
    func requestSitePicker() { sitePickerRequest += 1 }
    func hide(_ token: UUID) { hiddenTokens.insert(token) }
    func show(_ token: UUID) { hiddenTokens.remove(token) }
}

#if os(iOS)
/// YMMusic `GlassTabBar` 整套搬运（用户 2026-12-12 直接搬过来）：
/// 导航胶囊常展开，每槽等宽；选中 pill 淡色胶囊，点击以
/// spring(response 0.35, damping 0.82) 滑动，横拖时 pill 跟指
/// 并实时切换，松手落位。选中图标/文字为主题种子色
/// AppTheme.primary（同 YMMusic accent 角色）；未选中色由
/// 调用方按浅黑/深白口径传入（YMMusic
/// 原为 primary 0.8）。适配点：tab 为 Int 五槽；直播槽是全屏
/// 动作页，拖动经过时不实时切入（dock 会消失打断手势），
/// 松手落在直播槽才进入。
///
/// 仅低版本（iOS 17-25）使用：iOS 26 已改系统 TabView
/// 原生路径（见 nativeTabView）。此前在自绘 dock 上模仿
/// 系统液态的 glassEffectID 融合/拉伸回弹/bounce 已整套
/// 删除（用户 2026-12-12 真机视频：折射变形严重、回弹
/// 生硬），参数与 YMMusic GlassTabBar 原样一致；透明度
/// 沿用当前包观感（表面 YMMusicDockSurface 低版本配方、
/// pill 深白 0.10 / 浅黑 0.075）。
struct YMMusicGlassTabBar: View {
    struct Item: Identifiable {
        let tab: Int
        let title: String
        let icon: String
        var id: Int { tab }
    }

    let items: [Item]
    @Binding var selection: Int
    let unselectedColor: Color
    /// 内容高/图标/文字尺寸：手机原 56/23/10 不变；iPad
    /// 顶部 dock 按 Rex 胶囊高 48 缩为 40/19/10。
    var contentHeight: CGFloat = 56
    var iconSize: CGFloat = 23
    var titleSize: CGFloat = 10

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(AppTheme.seedColorStorageKey) private var seedColorHex: String = AppTheme.defaultSeedColorHex
    private var seedColor: Color { Color(hex: AppTheme.normalizedSeedColorHex(seedColorHex) ?? AppTheme.defaultSeedColorHex) }

    /// Finger x (in content space) while actively dragging the pill; nil at rest.
    @State private var dragX: CGFloat?
    @State private var isDragging = false

    private let innerInset: CGFloat = 4
    private var settle: Animation {
        reduceMotion ? .easeOut(duration: 0.15) : .spring(response: 0.35, dampingFraction: 0.82)
    }

    var body: some View {
        GeometryReader { geo in
            let count = max(items.count, 1)
            let cellW = max(geo.size.width, 1) / CGFloat(count)
            let selectedIndex = items.firstIndex { $0.tab == selection } ?? 0
            let restX = cellW * (CGFloat(selectedIndex) + 0.5)
            let pillX = isDragging
                ? min(max(dragX ?? restX, cellW / 2), geo.size.width - cellW / 2)
                : restX

            ZStack(alignment: .leading) {
                selectionPill
                    .frame(width: cellW - 8, height: contentHeight)
                    .position(x: pillX, y: geo.size.height / 2)

                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                    Button {
                        if selection != item.tab {
                            withAnimation(settle) { selection = item.tab }
                        }
                    } label: {
                        itemLabel(item)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selection == item.tab ? .isSelected : [])
                    .frame(width: cellW, height: contentHeight)
                    .position(x: cellW * (CGFloat(index) + 0.5), y: contentHeight / 2)
                }
            }
            .contentShape(Rectangle())
            .simultaneousGesture(dragGesture(cellW: cellW, count: count))
        }
        .frame(height: contentHeight)
        .padding(innerInset)
        .modifier(YMMusicDockSurface())
    }

    private func itemLabel(_ item: Item) -> some View {
        let isSelected = selection == item.tab
        return VStack(spacing: 3) {
            Image(systemName: item.icon)
                .font(.system(size: iconSize, weight: .semibold))
                .symbolVariant(.fill)
            Text(item.title)
                .font(.system(size: titleSize, weight: .semibold))
        }
        .foregroundStyle(isSelected ? seedColor : unselectedColor)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
    }

    /// The sliding indicator — YMMusic 原淡色填充
    /// （深白 0.10 / 浅黑 0.075），靠 spring 位置滑动。
    private var selectionPill: some View {
        Capsule(style: .continuous)
            .fill(colorScheme == .dark
                  ? Color.white.opacity(0.10)
                  : Color.black.opacity(0.075))
    }

    private func index(for x: CGFloat, cellW: CGFloat, count: Int) -> Int {
        min(max(Int(x / cellW), 0), count - 1)
    }

    private func dragGesture(cellW: CGFloat, count: Int) -> some Gesture {
        DragGesture(minimumDistance: 8)
            .onChanged { value in
                // Wait for a clear horizontal intent before "lifting" the pill,
                // so a plain tap slides rather than teleporting to the finger.
                guard abs(value.translation.width) > abs(value.translation.height), !items.isEmpty else { return }
                if !isDragging && abs(value.translation.width) < 8 { return }
                isDragging = true
                dragX = value.location.x
                let tab = items[index(for: value.location.x, cellW: cellW, count: count)].tab
                // 直播是全屏动作页：拖动经过不实时切入，松手落位才进。
                if tab != selection && tab != 2 { selection = tab }
            }
            .onEnded { value in
                guard isDragging, !items.isEmpty else { return }
                let tab = items[index(for: value.location.x, cellW: cellW, count: count)].tab
                withAnimation(settle) { selection = tab; dragX = nil; isDragging = false }
            }
    }
}
#endif
