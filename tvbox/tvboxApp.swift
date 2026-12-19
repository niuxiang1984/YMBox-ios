import SwiftUI
import SwiftData
import Combine
#if os(iOS)
import UIKit
#endif

/// 应用入口。
/// 负责初始化 SwiftData 容器，并将全局状态 `AppState` 注入到根视图。
#if os(iOS)
/// 仅承载播放页方向锁：supportedInterfaceOrientations 返回 PlayerOrientation.mask，
/// 其余生命周期仍由 SwiftUI 管理。
final class TVBoxAppDelegate: NSObject, UIApplicationDelegate {
    /// UIKit 侧默认色统一种子色：系统弹窗、文本光标、UIKit 控件不再露系统蓝/动态色；
    /// 种子色在设置里变更时经 UserDefaults 通知同步刷新全部窗口。
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        CrashLogStore.install()
        applySeedTint()
        // iOS 26 原生 dock 未选中图标/文字显式纯黑/纯白（用户
        // 2026-12-12）：只设 unselectedItemTintColor 染色，动态色
        // UIColor.label 浅色纯黑、深色纯白随外观自动切换；严禁
        // 设 backgroundColor/backgroundEffect/UITabBarAppearance
        // 背景，否则杀掉系统液态玻璃。须在首个 tab bar 创建前
        // （启动时）经 appearance 代理设置才对实例生效。选中色
        // 仍由 SwiftUI tint 走种子色，不受影响。低版本自绘 dock
        // 已是纯黑纯白，此设置对其隐藏的系统栏无可见影响。
        if #available(iOS 26.0, *) {
            UITabBar.appearance().unselectedItemTintColor = .label
        }
        NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.applySeedTint() }
        }
        // 后台切回像冷启动（用户 2026-12-13）：代码无前台重拉/
        // 整树重建，系内存压力被系统杀进程。进后台与内存警告时
        // 主动释放图片内存缓存与徽章渲染 WebView，降低常驻占用；
        // 磁盘缓存保留，切回不重拉配置/首页。
        for name in [UIApplication.didEnterBackgroundNotification,
                     UIApplication.didReceiveMemoryWarningNotification] {
            NotificationCenter.default.addObserver(
                forName: name, object: nil, queue: .main
            ) { note in
                if note.name == UIApplication.didEnterBackgroundNotification {
                    CrashLogStore.markCleanExit()
                }
                ImageCache.shared.clear()
                Task { @MainActor in
                    BadgeSVGRenderer.shared.releaseResidentResources()
                }
            }
        }
        // 回前台引擎心跳：后台挂起期间 worker/监听/socket 可能
        // 已失效，旧版无前台恢复，搜索/详情一直 Could not
        // connect/未找到直到杀 App。心跳不健康或队列堵死即
        // 共用自愈重启会话（健康时零副作用）。
        NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil, queue: .main
        ) { _ in
            // 延后心跳：空闲后台网关监听已被轻量停服，回
            // 前台 resume 命令经 JS 0.5 秒轮询才重监听。
            // 心跳立刻探活必然连不上、误判引擎死走 repair
            // 重建，与 resume 竞态（2026-12-19 暂停熄屏
            // 唤醒闪退，末条面包屑「网关回前台恢复监听」，
            // 未到「回前台播放恢复」）。先等 resume 落地。
            Task {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                await SpiderGatewayService.shared.heartbeatOrHeal()
            }
        }
        return true
    }

    /// 种子色变更后即时刷新 UIKit 侧染色。ContentView 的
    /// @AppStorage onChange 与 UserDefaults 通知双路调用，
    /// 保证 SwiftUI 状态落定后也刷到。
    @MainActor
    static func refreshSeedTint() {
        let tint = UIColor(AppTheme.primary)
        UIView.appearance().tintColor = tint
        for scene in UIApplication.shared.connectedScenes {
            (scene as? UIWindowScene)?.windows.forEach { $0.tintColor = tint }
        }
        applyTabBarTint(tint)
        // SwiftUI 可能在本轮更新后段把旧 tint 回写进 tab bar
        // （9251209 只延一轮 runloop 仍被覆盖、dock 不变色，
        // 用户 2026-12-19 实测）。多时点重刷压过回写；每次
        // 现读种子色，连续换色以最后一次为准。
        for delay in [0.05, 0.2, 0.5] {
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                applyTabBarTint(UIColor(AppTheme.primary))
            }
        }
    }

    @MainActor
    private func applySeedTint() {
        Self.refreshSeedTint()
    }

    @MainActor
    private static func applyTabBarTint(_ tint: UIColor) {
        // 收集全部 tab bar：视图树遍历 + 控制器层级
        // （root/presented/children 里的 UITabBarController）。
        // f806bd3 template 方案真机仍不变色，怀疑 iOS 26
        // Tab API 的栏不在主窗视图树内、遍历根本没找到，
        // 文字变色只是 SwiftUI tint 本身。双路收集去重，
        // 并记诊断计数，下包可证找到几栏几项。
        var tabBars: [UITabBar] = []
        var seen = Set<ObjectIdentifier>()
        func collect(_ tabBar: UITabBar) {
            if seen.insert(ObjectIdentifier(tabBar)).inserted {
                tabBars.append(tabBar)
            }
        }
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            for window in windowScene.windows {
                forEachTabBar(in: window) { collect($0) }
                var stack: [UIViewController] = []
                if let root = window.rootViewController { stack.append(root) }
                while let controller = stack.popLast() {
                    if let tabController = controller as? UITabBarController {
                        collect(tabController.tabBar)
                    }
                    stack.append(contentsOf: controller.children)
                    if let presented = controller.presentedViewController {
                        stack.append(presented)
                    }
                }
            }
        }
        let itemCount = tabBars.reduce(0) { $0 + ($1.items?.count ?? 0) }
        let hex = AppTheme.seedColorHex
        if hex != lastTabTintLoggedHex {
            lastTabTintLoggedHex = hex
            CrashLogStore.breadcrumb(
                "dock染色 栏\(tabBars.count) 项\(itemCount) 色\(hex)")
        }
        for tabBar in tabBars {
            tabBar.tintColor = tint
                    // iOS 26 选中色实际由 tab bar appearance 的
                    // selected icon/title 色决定，只设 tintColor
                    // 不生效（9251209 实测仍红）。在现有
                    // appearance 副本上只改 item 颜色再赋回，
                    // 背景/玻璃材质原样保留；appearance 为 nil
                    // 时不新建（新建默认背景会杀液态玻璃），
                    // 靠 tintColor 兜底。
                    if let standard = tabBar.standardAppearance.copy() as? UITabBarAppearance {
                        tintItemAppearances(of: standard, tint: tint)
                        tabBar.standardAppearance = standard
                    }
                    if let scrollEdge = tabBar.scrollEdgeAppearance?.copy() as? UITabBarAppearance {
                        tintItemAppearances(of: scrollEdge, tint: tint)
                        tabBar.scrollEdgeAppearance = scrollEdge
                    }
            tintTabBarItems(of: tabBar, tint: tint)
            tabBar.setNeedsLayout()
        }
    }

    private static var lastTabTintLoggedHex = ""

    private static func tintItemAppearances(of appearance: UITabBarAppearance, tint: UIColor) {
        for layout in [appearance.stackedLayoutAppearance,
                       appearance.inlineLayoutAppearance,
                       appearance.compactInlineLayoutAppearance] {
            tintItemAppearance(layout, tint: tint)
        }
    }

    private static func tintItemAppearance(_ layout: UITabBarItemAppearance, tint: UIColor) {
        layout.selected.iconColor = tint
        layout.selected.titleTextAttributes = [.foregroundColor: tint]
        // 未选中保持纯黑/纯白口径（启动时 appearance 代理
        // unselectedItemTintColor = .label，副本上显式同值，
        // 防赋回 appearance 时未选中色漂移）。
        layout.normal.iconColor = .label
        layout.normal.titleTextAttributes = [.foregroundColor: UIColor.label]
    }

    /// 图标单独刷（用户 2026-12-19 实测：文字已即时变色，
    /// 图标仍要重启）：SwiftUI 建 Tab 时把当时 tint 烘进
    /// item 的 selectedImage 且非 template 渲染，appearance
    /// 的 selected.iconColor 压不过烘焙色，重启重建 item
    /// 才吃新色。把现有 image/selectedImage 转 template
    /// （只留 alpha 形状，选中填充形态不变），颜色改由
    /// tintColor/未选中色决定；item 级 appearance 若存在
    /// 同步刷色（不新建，防杀液态玻璃）。多时点重刷的
    /// 既有排程会覆盖 SwiftUI 后段回写的旧图。
    private static func tintTabBarItems(of tabBar: UITabBar, tint: UIColor) {
        tabBar.unselectedItemTintColor = .label
        for item in tabBar.items ?? [] {
            // template 方案真机未生效（f806bd3）：改直刷
            // 烘焙色——选中图染种子色、未选中图染 .label，
            // alwaysOriginal 不再依赖 appearance/tint 传递。
            // withTintColor 以 alpha 形状染色，旧烘焙色被
            // 覆盖；搜索圆钮是 role .search 的独立 tab item，
            // 同在 items 内一并覆盖。
            let normalColor = UIColor.label.resolvedColor(with: tabBar.traitCollection)
            if let image = item.image {
                item.image = image.withTintColor(normalColor, renderingMode: .alwaysOriginal)
            }
            if let selectedImage = item.selectedImage {
                item.selectedImage = selectedImage.withTintColor(tint, renderingMode: .alwaysOriginal)
            } else if let image = item.image {
                item.selectedImage = image.withTintColor(tint, renderingMode: .alwaysOriginal)
            }
            if let standard = item.standardAppearance?.copy() as? UITabBarAppearance {
                tintItemAppearances(of: standard, tint: tint)
                item.standardAppearance = standard
            }
            if let scrollEdge = item.scrollEdgeAppearance?.copy() as? UITabBarAppearance {
                tintItemAppearances(of: scrollEdge, tint: tint)
                item.scrollEdgeAppearance = scrollEdge
            }
        }
    }

    private static func forEachTabBar(in view: UIView, _ body: (UITabBar) -> Void) {
        if let tabBar = view as? UITabBar { body(tabBar) }
        for subview in view.subviews {
            forEachTabBar(in: subview, body)
        }
    }

    func application(
        _ application: UIApplication,
        supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        MainActor.assumeIsolated { PlayerOrientation.mask }
    }
}
#endif

@main
struct tvboxApp: App {
    #if os(iOS)
    @UIApplicationDelegateAdaptor(TVBoxAppDelegate.self) private var appDelegate
    #endif
    /// 全局运行时状态（配置加载状态、当前源、分栏布局状态等）。
    @StateObject private var appState = AppState()
    /// 网络状态监控。
    @StateObject private var networkMonitor = NetworkMonitor.shared

    init() {
        CrashLogStore.breadcrumb("App init")
        // 退出删除开关开时清上次会话全部影视资源缓存
        // （返回退出未删净/后台被彻底关闭；TMDB/弹幕/
        // 图片缓存保留）；开关关保留复用。切后台不触发
        // 此路径（进程未重启）。
        SparseMediaCache.shared.handleLaunchCleanup()
        CrashLogStore.breadcrumb("App init清理已排程")
    }
    
    /// 全局共享的 SwiftData 容器。
    /// 这里显式声明 Schema，确保收藏/历史/缓存三类数据使用同一持久化存储。
    var sharedModelContainer: ModelContainer = {
        let schema = Schema([
            VodCollect.self,
            VodRecord.self,
            CacheItem.self
        ])
        let modelConfiguration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: false)
        do {
            return try ModelContainer(for: schema, configurations: [modelConfiguration])
        } catch {
            fatalError("Could not create ModelContainer: \(error)")
        }
    }()
    
    /// 应用窗口与根视图。
    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(appState)
                .environmentObject(networkMonitor)
                .modifier(AppAppearanceModifier())
        }
        .modelContainer(sharedModelContainer)
        #if os(macOS)
        .defaultSize(width: 1200, height: 800)
        #endif
    }
}

/// 应用级状态容器。
/// 统一管理配置加载与页面共享状态，避免在各页面重复拉取配置。
@MainActor
class AppState: ObservableObject {
    /// 解析后的配置单例，提供给所有页面与 ViewModel 使用。
    @Published var apiConfig = ApiConfig.shared
    /// 配置是否已经成功加载；配置依赖页面在成功后才开始请求内容。
    @Published var isConfigLoaded = false
    /// 当前首页选中的视频源 key（用于跨页面同步）。
    @Published var currentSourceKey: String = ""
    /// 配置加载错误信息，供 UI 展示。
    @Published var configLoadError: String?
    /// 是否正在重试加载配置。
    @Published var isRetryingConfig = false
    @Published private(set) var isLoadingConfig = false
    
    #if os(macOS)
    /// macOS 三栏布局可见性（侧栏/内容/详情）。
    @Published var splitViewVisibility: NavigationSplitViewVisibility = .all
    /// 进入播放器全屏前的分栏状态快照，用于退出全屏后恢复。
    private var splitViewVisibilityBeforePlayerFullScreen: NavigationSplitViewVisibility?
    #endif
    
    /// 上次尝试加载的配置地址（用于自动重试）。
    private var lastVodUrl: String = ""
    private var lastLiveUrl: String = ""
    private var networkRestoredCancellable: AnyCancellable?
    
    typealias ConfigLoader = @MainActor (String, String) async throws -> Void
    private let configLoader: ConfigLoader
    private let savedConfiguration: (vodURL: String, liveURL: String)
    private var didAttemptStartupRestore = false
    private var configRequestID = UUID()

    /// 同步读取的保存状态决定首帧路由，不能等远程接口返回后才离开引导页。
    var shouldShowMainInterface: Bool { isConfigLoaded || !savedConfiguration.vodURL.isEmpty }

    init(
        savedConfiguration: (vodURL: String, liveURL: String)? = nil,
        configLoader: @escaping ConfigLoader = { vod, live in
            try await ApiConfig.shared.loadConfigs(vodApiUrl: vod, liveApiUrl: live)
        }
    ) {
        let saved = savedConfiguration ?? (
            PrivateSettingsStore.value(for: .vodURL, migratingLegacyKey: HawkConfig.API_URL),
            PrivateSettingsStore.value(for: .liveURL, migratingLegacyKey: HawkConfig.LIVE_API_URL)
        )
        // 冷启动恢复先迁移本地导入旧绝对路径，首帧加载
        // 就走相对标识拼当前容器，不等设置页初始化。
        let trimmedVod = LocalBundleStore.migratedReference(saved.0)
        var trimmedLive = LocalBundleStore.migratedReference(saved.1)
        // 直播跟随点播源（默认开）：开时直播用点播配置，单独
        // 保存的直播地址不参与启动加载。旧数据无开关存值时按
        // 直播地址空否迁移（空=跟随）。
        let defaults = UserDefaults.standard
        let followVod = defaults.object(forKey: HawkConfig.LIVE_FOLLOW_VOD) == nil
            ? trimmedLive.isEmpty
            : defaults.bool(forKey: HawkConfig.LIVE_FOLLOW_VOD)
        if followVod {
            trimmedLive = ""
        }
        self.savedConfiguration = (trimmedVod, trimmedLive)
        self.configLoader = configLoader
        setupNetworkRestoredAutoRetry()
    }

    /// 根视图可能多次出现，同一 AppState 只自动恢复一次；取消后允许再次恢复。
    func restoreSavedConfigurationIfNeeded() async {
        guard !didAttemptStartupRestore, !isConfigLoaded, !isLoadingConfig,
              !savedConfiguration.vodURL.isEmpty else { return }
        didAttemptStartupRestore = true
        CrashLogStore.breadcrumb("启动恢复配置开始")
        await loadConfig(vodUrl: savedConfiguration.vodURL, liveUrl: savedConfiguration.liveURL)
        CrashLogStore.breadcrumb(
            "启动恢复配置结束 loaded=\(isConfigLoaded)")
        if Task.isCancelled, !isConfigLoaded { didAttemptStartupRestore = false }
    }

    func retryConfig() async {
        guard !isLoadingConfig, !lastVodUrl.isEmpty else { return }
        isRetryingConfig = true
        defer { isRetryingConfig = false }
        await loadConfig(vodUrl: lastVodUrl, liveUrl: lastLiveUrl)
    }
    
    /// 仅提供点播地址时的快捷加载入口（直播地址默认与点播一致）。
    func loadConfig(url: String) async {
        await loadConfig(vodUrl: url, liveUrl: nil)
    }
    
    /// 加载点播与直播配置。
    /// - Parameters:
    ///   - vodUrl: 点播配置地址
    ///   - liveUrl: 直播配置地址；为空时自动回退到点播地址
    func loadConfig(vodUrl: String, liveUrl: String?) async {
        let trimmedVod = vodUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedLive = (liveUrl ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedVod.isEmpty else { return }
        let resolvedLive = trimmedLive.isEmpty ? trimmedVod : trimmedLive
        
        let requestID = UUID()
        configRequestID = requestID
        lastVodUrl = trimmedVod
        lastLiveUrl = resolvedLive
        configLoadError = nil
        isLoadingConfig = true
        defer { if configRequestID == requestID { isLoadingConfig = false } }
        
        do {
            try await configLoader(trimmedVod, resolvedLive)
            try Task.checkCancellation()
            guard configRequestID == requestID else { return }
            applyLoadedConfigState()
        } catch {
            guard configRequestID == requestID, !Task.isCancelled else { return }
            if !(error is CancellationError) {
                configLoadError = error.localizedDescription
            }
        }
    }
    
    /// 将"配置已加载"的统一状态写回全局。
    /// 该方法会在设置页和启动自动加载两个入口中复用。
    func applyLoadedConfigState() {
        configRequestID = UUID()
        isLoadingConfig = false
        isConfigLoaded = true
        configLoadError = nil
        currentSourceKey = ApiConfig.shared.homeSourceBean?.key ?? ""
    }
    
    /// 网络恢复时，若配置未成功加载过，自动重试一次。
    private func setupNetworkRestoredAutoRetry() {
        networkRestoredCancellable = NetworkMonitor.shared.networkRestoredPublisher
            .sink { [weak self] in
                guard let self else { return }
                Task { @MainActor [weak self] in
                    guard let self, !self.isConfigLoaded else { return }
                    await self.retryConfig()
                }
            }
    }
    
    #if os(macOS)
    /// 进入播放器全屏时隐藏侧栏，减少播放器可视区域干扰。
    func enterPlayerFullScreen() {
        if splitViewVisibilityBeforePlayerFullScreen == nil {
            splitViewVisibilityBeforePlayerFullScreen = splitViewVisibility
        }
        splitViewVisibility = .detailOnly
    }
    
    /// 退出播放器全屏时恢复之前的分栏状态。
    func exitPlayerFullScreen() {
        guard let previous = splitViewVisibilityBeforePlayerFullScreen else { return }
        splitViewVisibility = previous
        splitViewVisibilityBeforePlayerFullScreen = nil
    }
    #endif
}
