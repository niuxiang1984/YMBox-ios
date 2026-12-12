import SwiftUI
#if os(macOS)
import AppKit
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
    @StateObject private var settingsVM = SettingsViewModel()
    /// 当前主标签索引。初值按设置页「默认启动页」：点播=首页(0)，直播 iOS=2 / macOS=1。
    @State private var selectedTab = ContentView.initialTab()
    /// 子页面（详情等全屏页）经 preference 请求隐藏悬浮 dock。
    @State private var dockHiddenByPage = false
    @ObservedObject private var dockVisibility = DockVisibilityStore.shared
    /// 首页当前整页底色（preference 上行）：dock 玻璃 tint 同步
    /// 海报色（Rex 口径），仅首页 tab 生效。
    @State private var homeHeroTint: HomeHeroTint?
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
    /// 导航栏隐藏直播（偏好设置）：隐藏底栏/侧栏直播入口。
    @AppStorage(HawkConfig.PREF_HIDE_LIVE_TAB) private var hideLiveTab = false
    #if os(iOS)
    /// 底栏选中指示胶囊滑动动画命名空间。
    @Namespace private var tabIndicatorNamespace
    #endif
    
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
        .tint(AppTheme.primary)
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
            case 2: configurationContent { SearchView() }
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
    // MARK: - iOS 悬浮玻璃胶囊底栏（对齐项20/21/23）

    /// 五槽：首页 / 记录 / 直播（正中动作项）/ 追剧 / 我的（直达设置）。
    /// 页容器用系统 TabView 承载（保活、命中、呈现锚点交 UIKit），
    /// 每页隐藏系统 tabBar，悬浮玻璃底栏以 overlay 浮在其上；
    /// 旧版自绘 ZStack 五页叠放会让隐形页的 NavigationStack 拦截命中/
    /// 盖住呈现锚点，表现为首页点卡/点搜索进不去。
    /// 页间左右滑切与各页 NavigationStack 返回手势冲突，故不做滑切，
    /// 只靠底栏点击切换。搜索不再占 Tab，入口在首页。
    private var iosMainView: some View {
        TabView(selection: $selectedTab) {
            configurationContent { HomeView() }
                .tag(0)
                .toolbar(.hidden, for: .tabBar)
            RecordsView()
                .tag(1)
                .toolbar(.hidden, for: .tabBar)
            if !hideLiveTab {
                // 直播为全屏动作页：选中即进入、底栏隐藏，退出经 onExit 回首页。
                configurationContent {
                    LiveView(onExit: { selectedTab = 0 })
                }
                .tag(2)
                .toolbar(.hidden, for: .tabBar)
            }
            FollowView(isActive: selectedTab == 3)
                .tag(3)
                .toolbar(.hidden, for: .tabBar)
            // 我的直达设置；底部留白避开悬浮底栏。
            SettingsView()
                .safeAreaInset(edge: .bottom) {
                    Color.clear.frame(height: 96)
                }
                .tag(4)
                .toolbar(.hidden, for: .tabBar)
        }
        .onPreferenceChange(DockHiddenPreferenceKey.self) { hidden in
            dockHiddenByPage = hidden
        }
        .onPreferenceChange(HomeHeroTintPreferenceKey.self) { tint in
            homeHeroTint = tint
        }
        .overlay(alignment: .bottom) {
            if selectedTab != 2 && !dockHiddenByPage && !dockVisibility.isHidden {
                floatingTabBar
                    .padding(.horizontal, 21)
                    .padding(.bottom, 10)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: selectedTab)
        .onChange(of: selectedTab) { _, _ in
            HapticManager.shared.selection()
        }
    }

    /// Rex dock：62 高悬浮玻璃胶囊、左右内缩 21，图标 24 + 标签 10
    /// 全槽常显；选中 pill 高 54 填满槽宽、纯透明灰玻璃底衬滑动，
    /// 选中主色字、未选浅色纯黑/深色纯白（用户 2026-12-12，
    /// 不再 55% 透明度）。内容区底部预留 96。
    private var floatingTabBar: some View {
        HStack(spacing: 4) {
            tabSlot(tab: 0, title: "首页", icon: "house.fill")
            tabSlot(tab: 1, title: "记录", icon: "clock.arrow.circlepath")
            if !hideLiveTab {
                tabSlot(tab: 2, title: "直播", icon: "tv.fill")
            }
            tabSlot(tab: 3, title: "追剧", icon: "calendar.badge.clock")
            tabSlot(tab: 4, title: "我的", icon: "person.fill")
        }
        .padding(.horizontal, 4)
        .frame(height: 62)
        // 首页时 dock 玻璃 tint 跟着海报取色/上滑底色走（Rex
        // 口径），低透明度只染氛围不压图标文字；其它 tab 无 tint。
        .glassCapsule(interactive: true,
                      tint: selectedTab == 0 ? homeHeroTint?.color.opacity(0.30) : nil)
        .animation(.easeOut(duration: 0.3), value: homeHeroTint)
        // Rex 同款：dock 整体进玻璃容器，选中 pill 与底栏玻璃液态融合。
        .glassContainer(spacing: 4)
    }

    private func tabSlot(tab: Int, title: String, icon: String) -> some View {
        let isSelected = selectedTab == tab
        return Button {
            // Rex 选中动画：弹性 spring 让 pill 滑动时液态拉伸、落位
            // 轻微回弹（阻尼低于常规切换，形变感来自玻璃容器融合）。
            withAnimation(.spring(response: 0.45, dampingFraction: 0.72)) {
                selectedTab = tab
            }
        } label: {
            VStack(spacing: 2) {
                Image(systemName: icon)
                    .font(.system(size: 22, weight: .semibold))
                    .frame(height: 24)
                    // 选中图标随 pill 同一弹性事务轻微放大回弹。
                    .scaleEffect(isSelected ? 1.08 : 1.0)
                Text(title)
                    .font(.system(size: 10, weight: isSelected ? .semibold : .medium))
                    .lineLimit(1)
            }
            // 未选中按真实主题纯黑/纯白：dock 内部被玻璃强制深色
            // 环境覆盖，Color.primary 恒为白，须用根视图 colorScheme
            // 单独解析；选中态与透明灰 pill 不变。
            .foregroundStyle(isSelected ? Color.primary : (colorScheme == .dark ? Color.white : Color.black))
            .frame(maxWidth: .infinity)
            .frame(height: 54)
            .background {
                if isSelected {
                    // Rex 选中 pill：纯透明灰真玻璃（不带淡蓝，深/浅
                    // 主题同档，例外于其余玻璃的深色固定），填满槽宽；
                    // matchedGeometry 滑动 + glassEffectID 玻璃形变，
                    // 在玻璃容器内液态拉伸融合、落位回弹。
                    Capsule()
                        .fill(Color.clear)
                        .glassCapsule(interactive: true, tint: RexSurface.selectionPillTint)
                        .glassMorph(id: "tabIndicator", in: tabIndicatorNamespace)
                        .matchedGeometryEffect(id: "tabIndicator", in: tabIndicatorNamespace)
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity)
        .accessibilityLabel(title)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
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
    /// 圆角 28 玻璃卡、描边输入框、保存按钮；背景为红雾（AnimatedMistBackground），
    /// 不再整屏种子红。Android 的点播/直播是分开添加的两个订阅，这里合并为同一页
    /// 分段切换输入目标，加载逻辑不变：点播必填、直播可空（跟随点播源）。
    private var setupView: some View {
        ZStack {
            AnimatedMistBackground()
                .ignoresSafeArea()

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
        .padding(4)
        .glassCapsule()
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
            .foregroundStyle(isSelected ? Color.white : Color.primary.opacity(0.55))
            .frame(maxWidth: .infinity)
            .frame(height: 40)
            .background {
                if isSelected {
                    Capsule().fill(AppTheme.primary)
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
                        await settingsVM.loadConfig()
                        if settingsVM.configSuccess {
                            appState.applyLoadedConfigState()
                            showSetup = false
                        }
                    }
                } label: {
                    HStack(spacing: 8) {
                        if settingsVM.isLoadingConfig {
                            ProgressView()
                                .tint(.white)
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
        .foregroundStyle(.red)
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
                    ProgressView()
                        .scaleEffect(0.7)
                        .tint(.white)
                }
            }
            .foregroundColor(.white)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(
                Capsule()
                    .fill(Color.red.opacity(0.85))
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
                    Button("重试", action: retry).buttonStyle(.borderedProminent).tint(AppTheme.primary)
                    Button("修改接口", action: edit).buttonStyle(.bordered)
                }
            } else {
                ProgressView("正在加载首页…")
                Text("正在恢复已保存的接口").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AnimatedMistBackground().ignoresSafeArea())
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
    var isHidden: Bool { !hiddenTokens.isEmpty }
    func hide(_ token: UUID) { hiddenTokens.insert(token) }
    func show(_ token: UUID) { hiddenTokens.remove(token) }
}
