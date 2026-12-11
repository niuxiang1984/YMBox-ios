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
    /// 已访问过的主页签（保活挂载，保留各页状态；直播除外，见 iosMainView）。
    @State private var visitedTabs: Set<Int> = [ContentView.initialTab()]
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
            .navigationTitle("TVBox")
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
    /// 自绘替代系统 TabView；页间左右滑切与各页 NavigationStack 返回手势冲突，
    /// 故不做滑切，只靠底栏点击切换。搜索不再占 Tab，入口在首页，网盘聚合源保留在搜索页内。
    private var iosMainView: some View {
        ZStack(alignment: .bottom) {
            iosPageStack
            // 直播为全屏动作页，播放时隐藏底栏，退出经 onExit 回首页。
            if selectedTab != 2 {
                floatingTabBar
                    .padding(.horizontal, 16)
                    .padding(.bottom, 12)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: selectedTab)
        .onChange(of: selectedTab) { _, newValue in
            visitedTabs.insert(newValue)
            HapticManager.shared.selection()
        }
    }

    /// 各页保活挂载（首次访问后保留状态）；直播只在选中时挂载，
    /// 避免未进入就加载频道/起播，离开即卸载触发其 onDisappear 清理。
    private var iosPageStack: some View {
        ZStack {
            iosPage(tab: 0) { configurationContent { HomeView() } }
            iosPage(tab: 1) { RecordsView() }
            if selectedTab == 2 {
                configurationContent {
                    LiveView(onExit: { selectedTab = 0 })
                }
            }
            iosPage(tab: 3) { FollowView(isActive: selectedTab == 3) }
            iosPage(tab: 4) {
                // 我的直达设置；底部留白避开悬浮底栏（SettingsView 不在本批次改动内）。
                SettingsView()
                    .safeAreaInset(edge: .bottom) {
                        Color.clear.frame(height: 84)
                    }
            }
        }
    }

    @ViewBuilder
    private func iosPage<Content: View>(tab: Int, @ViewBuilder content: () -> Content) -> some View {
        if visitedTabs.contains(tab) {
            content()
                .opacity(selectedTab == tab ? 1 : 0)
                .allowsHitTesting(selectedTab == tab)
                .accessibilityHidden(selectedTab != tab)
        }
    }

    /// 悬浮玻璃胶囊：左右边距16、底距12、高64；仅选中项显示文字，
    /// 选中指示胶囊以 matchedGeometryEffect 在槽位间滑动。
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
        .padding(.horizontal, 8)
        .frame(height: 64)
        .glassCapsule()
        .shadow(color: .black.opacity(0.18), radius: 16, y: 6)
    }

    private func tabSlot(tab: Int, title: String, icon: String) -> some View {
        let isSelected = selectedTab == tab
        return Button {
            withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                selectedTab = tab
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 19, weight: .semibold))
                if isSelected {
                    Text(title)
                        .font(.system(size: 14, weight: .semibold))
                        .lineLimit(1)
                        .fixedSize()
                }
            }
            .foregroundStyle(isSelected ? Color.white : Color.secondary)
            .padding(.horizontal, isSelected ? 16 : 10)
            .frame(height: 48)
            .background {
                if isSelected {
                    Capsule()
                        .fill(AppTheme.primary)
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
    private var setupView: some View {
        ZStack {
            // 背景装饰
            AppTheme.primaryGradient
                .ignoresSafeArea()
            
            // 装饰性光晕
            VStack {
                HStack {
                    Circle()
                        .fill(AppTheme.primary.opacity(0.15))
                        .frame(width: 300, height: 300)
                        .blur(radius: 80)
                        .offset(x: -100, y: -100)
                    Spacer()
                }
                Spacer()
                HStack {
                    Spacer()
                    Circle()
                        .fill(Color.red.opacity(0.15))
                        .frame(width: 300, height: 300)
                        .blur(radius: 80)
                        .offset(x: 100, y: 100)
                }
            }
            .ignoresSafeArea()
            
            ScrollView {
                VStack(spacing: 32) {
                    if appState.shouldShowMainInterface {
                        Button("返回首页") { showSetup = false }
                            .buttonStyle(.plain).foregroundStyle(AppTheme.primary)
                            .padding(.top, 20)
                    }
                    // Logo 区域
                    VStack(spacing: 20) {
                        ZStack {
                            Circle()
                                .fill(AppTheme.accentGradient)
                                .frame(width: 100, height: 100)
                                .blur(radius: 20)
                                .opacity(0.5)
                            
                            Image(systemName: "play.tv.fill")
                                .font(.system(size: 80))
                                .foregroundStyle(
                                    AppTheme.accentGradient
                                )
                                .shadow(color: .red.opacity(0.3), radius: 15, x: 0, y: 10)
                        }
                        
                        VStack(spacing: 8) {
                            Text("TVBox")
                                .font(.system(size: 48, weight: .heavy, design: .rounded))
                                .foregroundColor(.primary)
                                .tracking(2)
                            
                            Text("极致视听 · 简洁至上")
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                                .tracking(4)
                        }
                    }
                    .padding(.top, 60)
                    
                    // 输入表单
                    VStack(spacing: 24) {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("接口配置")
                                .font(.headline)
                                .foregroundColor(.primary)
                                .padding(.leading, 4)
                            
                            HStack {
                                Image(systemName: "link")
                                    .foregroundColor(AppTheme.primary)
                                TextField("请输入点播接口地址 (URL)", text: $settingsVM.vodApiUrl)
                                    .textFieldStyle(.plain)
                                    .foregroundColor(.primary)
                                    .onTapGesture {
                                        setupInputTarget = .vod
                                    }
                                    #if os(iOS)
                                    .autocapitalization(.none)
                                    .keyboardType(.URL)
                                    #endif
                                
                                Button {
                                    if let text = readPasteboardText() {
                                        settingsVM.vodApiUrl = text
                                    }
                                } label: {
                                    Image(systemName: "doc.on.clipboard")
                                        .foregroundColor(AppTheme.primary)
                                }
                                .buttonStyle(.plain)
                            }
                            .padding()
                            .glassCard(cornerRadius: 15)
                            
                            HStack {
                                Image(systemName: "tv")
                                    .foregroundColor(AppTheme.primary)
                                TextField("请输入直播接口地址 (URL，可留空跟随点播)", text: $settingsVM.liveApiUrl)
                                    .textFieldStyle(.plain)
                                    .foregroundColor(.primary)
                                    .onTapGesture {
                                        setupInputTarget = .live
                                    }
                                    #if os(iOS)
                                    .autocapitalization(.none)
                                    .keyboardType(.URL)
                                    #endif
                                
                                Button {
                                    if let text = readPasteboardText() {
                                        settingsVM.liveApiUrl = text
                                    }
                                } label: {
                                    Image(systemName: "doc.on.clipboard")
                                        .foregroundColor(AppTheme.primary)
                                }
                                .buttonStyle(.plain)
                            }
                            .padding()
                            .glassCard(cornerRadius: 15)
                        }
                        
                        // 确认按钮
                        Button {
                            Task {
                                await settingsVM.loadConfig()
                                if settingsVM.configSuccess {
                                    appState.applyLoadedConfigState()
                                    showSetup = false
                                }
                            }
                        } label: {
                            HStack {
                                if settingsVM.isLoadingConfig {
                                    ProgressView()
                                        .tint(.white)
                                        .padding(.trailing, 8)
                                }
                                Text(settingsVM.isLoadingConfig ? "正在解析配置..." : "开启影音之旅")
                                    .fontWeight(.bold)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 16)
                            .background(AppTheme.accentGradient)
                            .foregroundColor(.white)
                            .clipShape(Capsule())
                            .shadow(color: .red.opacity(0.4), radius: 12, x: 0, y: 6)
                        }
                        .buttonStyle(.plain)
                        .disabled(
                            settingsVM.isLoadingConfig
                            || settingsVM.vodApiUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        )
                        
                        // 历史记录
                        if !settingsVM.apiHistory.isEmpty {
                            VStack(alignment: .leading, spacing: 12) {
                                Text("最近使用")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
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
                                        HStack {
                                            Image(systemName: "clock.arrow.2.circlepath")
                                                .font(.caption)
                                            Text(SensitiveURLRedactor.redact(url))
                                                .font(.caption)
                                                .lineLimit(1)
                                            Spacer()
                                            Image(systemName: "chevron.right")
                                                .font(.system(size: 8))
                                        }
                                        .padding(.vertical, 10)
                                        .padding(.horizontal, 16)
                                        .foregroundColor(.secondary)
                                        .glassCard(cornerRadius: 10)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 30)
                    
                    // 错误提示
                    if let error = settingsVM.configError {
                        HStack {
                            Image(systemName: "exclamationmark.circle.fill")
                            Text(error)
                        }
                        .font(.caption)
                        .foregroundColor(.red)
                        .padding()
                        .glassCard(cornerRadius: 10)
                        .padding(.horizontal, 30)
                    }
                    
                    Spacer(minLength: 50)
                }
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
            Image(systemName: error == nil ? "play.tv.fill" : "wifi.exclamationmark")
                .font(.system(size: 42)).foregroundStyle(AppTheme.primary)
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
        .background(AppTheme.primaryGradient)
    }
}
