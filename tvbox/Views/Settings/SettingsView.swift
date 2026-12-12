import SwiftUI
import SwiftData

/// 设置页 - 对齐 Android 壳子「我的」主页结构：信息卡 + 配置管理/主题设置/
/// 播放设置/偏好设置四跳转 + 默认启动页/历史上限/清除缓存/DOH + 关于弹层。
/// Android 有而 iOS 无对应实现的项不做假开关，统一进各子页「暂未支持」说明区。
struct SettingsView: View {
    enum ApiInputType {
        case vod
        case live
        case spiderGateway
        
        var title: String {
            switch self {
            case .vod: return "自定义点播接口"
            case .live: return "直播接口地址"
            case .spiderGateway: return "Spider Gateway 地址"
            }
        }
        
        var placeholder: String {
            switch self {
            case .vod: return "请输入点播接口地址"
            case .live: return "请输入直播接口地址（可留空跟随点播）"
            case .spiderGateway: return "例如：https://gateway.example.com"
            }
        }
    }
    
    @StateObject private var viewModel = SettingsViewModel()
    @StateObject private var apiConfig = ApiConfig.shared
    @ObservedObject private var sourceVerification = SourceVerificationStore.shared
    @StateObject private var verificationProbe = SourceVerificationProbe()
    @EnvironmentObject var appState: AppState
    @Environment(\.modelContext) private var modelContext
    /// 默认启动页：0 点播 / 1 直播（ContentView 启动时读同一键）。
    @AppStorage(HawkConfig.DEFAULT_START_PAGE) private var defaultStartPage = 0
    /// 历史记录上限：30 / 50 / 100（CacheStore 写入时读同一键裁剪）。
    @AppStorage(HawkConfig.HISTORY_NUM) private var historyLimit = 30
    @State private var showApiInput = false
    private enum ApiInputHost { case config, savedConfigs }
    @State private var apiInputHost: ApiInputHost = .config
    @State private var editingApiType: ApiInputType = .vod
    @State private var originalApiValue = ""
    @State private var originalSpiderGatewayToken = ""
    @State private var showAbout = false
    @State private var sourceSearchText = ""
    @State private var configSwitchMessage: String?
    @State private var showingPicker: PickerType = .none
    @State private var showClearCacheConfirm = false
    /// 默认倍速（绑 play_speed，播放器内选倍速写同一键）。
    @AppStorage(HawkConfig.PLAY_SPEED) private var defaultPlaySpeed = 1.0
    /// 画面适配方式（Rex 三档，播放器内切换写同一键）。
    @AppStorage(HawkConfig.PLAY_SCALE) private var playScale = 0
    /// 画面比例（原始/16:9/4:3/21:9，播放器内切换写同一键）。
    @AppStorage(HawkConfig.PLAY_ASPECT_RATIO) private var playAspectRatio = 0
    /// 自动连播（默认开）。
    @AppStorage(HawkConfig.PLAY_AUTO_NEXT) private var autoPlayNext = true
    @AppStorage(HawkConfig.PLAY_SKIP_INTRO) private var skipIntroSeconds = 0
    @AppStorage(HawkConfig.PLAY_SKIP_OUTRO) private var skipOutroSeconds = 0
    /// 长按倍速（默认 3，最高 4 倍对齐 Rex）。
    @AppStorage(HawkConfig.PLAY_LONG_PRESS_SPEED) private var longPressSpeed = 3.0
    /// 滑杆草稿：拖动中只改草稿，松手才落盘（见 SettingsSliderRow）。
    /// 无痕模式（默认关）：开启不写播放历史。
    @AppStorage(HawkConfig.PREF_INCOGNITO) private var incognitoMode = false
    /// 禁用手势控制（默认关）：亮度/音量竖滑失效。
    @AppStorage(HawkConfig.PREF_DISABLE_GESTURES) private var disableGestures = false
    /// 导航栏隐藏直播（默认关）。
    @AppStorage(HawkConfig.PREF_HIDE_LIVE_TAB) private var hideLiveTab = false
    /// 收藏页布局列数：2 双列 / 3 三列（默认三列）。
    @AppStorage(HawkConfig.PREF_FAVORITES_COLUMNS) private var favoritesColumns = 3
    /// 弹幕开关（播放器内同键，默认开）。
    @AppStorage(HawkConfig.DANMAKU_ON) private var danmakuOn = true
    /// 弹幕 API 地址（手填优先，空则用配置顶层 danmaku/内置）。
    @AppStorage(HawkConfig.DANMAKU_API) private var danmakuAPI = ""
    @AppStorage(HawkConfig.DANMAKU_ALPHA) private var danmakuAlpha = 1.0
    @AppStorage(HawkConfig.DANMAKU_SIZE) private var danmakuSize = 0.8
    @AppStorage(HawkConfig.DANMAKU_SPEED) private var danmakuSpeed = 1.5
    @AppStorage(HawkConfig.DANMAKU_MAX_LINE) private var danmakuMaxLine = 3
    /// 弹幕随机颜色（默认关）/花式弹幕（默认开）/弹幕图标（默认开），
    /// 与播放器弹幕设置弹窗同键同步，对齐 Android。
    @AppStorage(HawkConfig.DANMAKU_RANDOM_COLOR) private var danmakuRandomColor = false
    @AppStorage(HawkConfig.DANMAKU_FANCY) private var danmakuFancy = true
    @AppStorage(HawkConfig.DANMAKU_ICON) private var danmakuIcon = true
    /// TMDB 启用状态（配置管理入口行显示，子页同键）。
    @AppStorage(TmdbSettings.enableKey) private var tmdbEnabled = true
    @State private var skipIntroDraft: Double = 0
    @State private var skipOutroDraft: Double = 0
    @State private var longPressSpeedDraft: Double = 3
    @State private var danmakuAlphaDraft: Double = 1
    @State private var danmakuSizeDraft: Double = 0.8
    @State private var danmakuSpeedDraft: Double = 1.5
    @State private var danmakuMaxLineDraft: Double = 3

    enum PickerType {
        case none
        case vodPlayer
        case livePlayer
        case decode
        case playTimeStep
        case startPage
        case historyLimit
        case defaultSpeed
        case playScale
        case playAspectRatio
        case favoritesColumns
    }

    /// 默认倍速候选（与播放器内倍速档位一致）。
    private struct SpeedOption: Identifiable, Equatable {
        let value: Double
        var id: Double { value }
        var title: String { String(format: "%.2gx", value) }
    }

    private var defaultSpeedOptions: [SpeedOption] {
        [0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 3.0, 4.0].map { SpeedOption(value: $0) }
    }

    /// 当前默认倍速的最近档位（存储值可能来自播放器内选择）。
    private var selectedSpeedOption: SpeedOption {
        defaultSpeedOptions.min(by: { abs($0.value - defaultPlaySpeed) < abs($1.value - defaultPlaySpeed) })
            ?? SpeedOption(value: 1.0)
    }

    /// 应用版本（信息卡胶囊与关于弹层共用）。
    private var appVersionText: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        return build.isEmpty ? version : "\(version) (\(build))"
    }
    
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 24) {
                    profileCard

                    // 组1：四行跳转
                    SectionCard(title: "") {
                        NavigationLink {
                            configSettingsView
                        } label: {
                            SettingsRow(
                                icon: "server.rack",
                                title: "配置管理",
                                subtitle: "导入或删除订阅源",
                                value: viewModel.currentVodConfigLabel,
                                action: nil
                            )
                        }
                        .buttonStyle(.plain)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        Divider().background(Color.primary.opacity(0.1))
                        NavigationLink {
                            themeSettingsView
                        } label: {
                            SettingsRow(
                                icon: "paintpalette",
                                title: "主题设置",
                                subtitle: "修改应用的配色和效果",
                                value: "",
                                action: nil
                            )
                        }
                        .buttonStyle(.plain)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        Divider().background(Color.primary.opacity(0.1))
                        NavigationLink {
                            playbackSettingsView
                        } label: {
                            SettingsRow(
                                icon: "play.rectangle",
                                title: "播放设置",
                                subtitle: "播放核心和解码方式",
                                value: viewModel.vodPlayerEngine.title,
                                action: nil
                            )
                        }
                        .buttonStyle(.plain)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        Divider().background(Color.primary.opacity(0.1))
                        NavigationLink {
                            preferenceSettingsView
                        } label: {
                            SettingsRow(
                                icon: "slider.horizontal.3",
                                title: "偏好设置",
                                subtitle: "修改应用的使用偏好",
                                value: "",
                                action: nil
                            )
                        }
                        .buttonStyle(.plain)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }

                    // 组2：启动页 / 历史上限 / 清除缓存 / DOH
                    SectionCard(title: "") {
                        SettingsRow(
                            icon: "house",
                            title: "默认启动页",
                            value: defaultStartPage == 1 ? "直播" : "点播"
                        ) {
                            showingPicker = .startPage
                        }
                        Divider().background(Color.primary.opacity(0.1))
                        SettingsRow(
                            icon: "clock.arrow.circlepath",
                            title: "历史记录上限",
                            value: "\(historyLimit) 条"
                        ) {
                            showingPicker = .historyLimit
                        }
                        Divider().background(Color.primary.opacity(0.1))
                        SettingsRow(icon: "trash", title: "清除缓存", value: viewModel.cacheSizeString) {
                            showClearCacheConfirm = true
                        }
                        Divider().background(Color.primary.opacity(0.1))
                        SettingsRow(
                            icon: "network",
                            title: "DOH",
                            subtitle: "DNS over HTTPS",
                            value: "暂未支持",
                            showsChevron: false,
                            action: nil
                        )
                        Divider().background(Color.primary.opacity(0.1))
                        SettingsHelpRow(
                            text: "iOS 版暂无 DOH 机制，域名解析跟随系统网络设置；Android 的关闭/腾讯/阿里/360 选项在此不提供。"
                        )
                    }

                    // 组3：关于
                    SectionCard(title: "") {
                        SettingsRow(
                            icon: "info.circle",
                            title: "关于",
                            subtitle: "查看详细信息",
                            value: appVersionText
                        ) {
                            showAbout = true
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 24)
            }
            .themedPageBackground()
            .enableSwipeBack()
            .navigationTitle(settingsHomeTitle)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            #endif
            .task {
                viewModel.refreshCurrentVodConfigInspectionIfAvailable()
            }
            .confirmationDialog(
                "清除缓存",
                isPresented: $showClearCacheConfirm,
                titleVisibility: .visible
            ) {
                Button("清除", role: .destructive) {
                    viewModel.clearCache()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("将清除图片与网络缓存（当前 \(viewModel.cacheSizeString)），不影响配置、收藏与播放历史。")
            }
            .sheet(isPresented: $showAbout) {
                aboutSheet
            }
        }
        .overlay(pickerOverlay)
    }

    /// 主页标题对齐 Android「我的」；macOS 侧栏入口仍叫「设置」，标题随之。
    private var settingsHomeTitle: String {
        #if os(macOS)
        return "设置"
        #else
        return "我的"
        #endif
    }

    /// 顶部信息卡：图标 + 壹米影视 + 让观影成为一种享受 + 版本胶囊。
    private var profileCard: some View {
        HStack(spacing: 16) {
            // 透明底壹米图标，不加底色方块。
            Image("YMBoxIcon")
                .resizable()
                .scaledToFit()
                .frame(width: 60, height: 60)
            VStack(alignment: .leading, spacing: 4) {
                Text("壹米影视")
                    .font(.title3.bold())
                    .foregroundColor(.primary)
                Text("让观影成为一种享受")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            }
            Spacer()
            Text("v\(appVersionText)")
                .font(.caption.bold())
                .foregroundColor(.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Capsule().fill(Color.primary.opacity(0.08)))
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard(cornerRadius: 16)
    }

    // MARK: - 配置管理子页（原数据源分组整体移入，功能不丢）

    private var configSettingsView: some View {
        ScrollView {
            VStack(spacing: 24) {
                SectionCard(title: "数据源") {
                    SettingsRow(
                        icon: "plus.circle",
                        title: "添加点播接口",
                        value: viewModel.currentVodConfigLabel
                    ) {
                        beginEditingApi(.vod, host: .config)
                    }
                    Divider().background(Color.primary.opacity(0.1))
                    NavigationLink {
                        configPresetPickerView
                    } label: {
                        SettingsRow(
                            icon: "list.bullet.rectangle.portrait",
                            title: "我的点播配置",
                            value: "\(viewModel.savedVodConfigs.count) 个",
                            action: nil
                        )
                    }
                    .buttonStyle(.plain)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Divider().background(Color.primary.opacity(0.1))
                    SettingsRow(
                        icon: "tv",
                        title: "直播接口地址",
                        value: viewModel.liveApiUrl.isEmpty
                            ? "跟随点播接口"
                            : SensitiveURLRedactor.redact(viewModel.liveApiUrl)
                    ) {
                        beginEditingApi(.live, host: .config)
                    }
#if !os(macOS)
                    Divider().background(Color.primary.opacity(0.1))
                    SettingsRow(
                        icon: "shippingbox",
                        title: "外部 Spider Gateway（可选）",
                        value: viewModel.spiderGatewayUrl.isEmpty
                            ? "CatVod 使用手机内置引擎"
                            : SensitiveURLRedactor.redact(viewModel.spiderGatewayUrl)
                    ) {
                        beginEditingApi(.spiderGateway, host: .config)
                    }
#endif
                    Divider().background(Color.primary.opacity(0.1))
                    SettingsHelpRow(
                        text: "添加接口后会自动识别配置协议、站点协议和适配情况；加载成功的接口会保存到“我的点播配置”，以后可以直接切换或删除。"
                    )
                    Divider().background(Color.primary.opacity(0.1))
                    if !apiConfig.sourceBeanList.isEmpty {
                        NavigationLink {
                            sourcePickerView
                        } label: {
                            SettingsRow(icon: "server.rack", title: "主页数据源", value: apiConfig.homeSourceBean?.name ?? "", action: nil)
                        }
                        .buttonStyle(.plain)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Divider().background(Color.primary.opacity(0.1))
                    NavigationLink {
                        TmdbSettingsView()
                    } label: {
                        SettingsRow(
                            icon: "sparkles.tv",
                            title: "TMDB",
                            subtitle: "海报、评分、Logo 与演职员增强",
                            value: tmdbEnabled ? "已启用" : "已关闭",
                            action: nil
                        )
                    }
                    .buttonStyle(.plain)
                    .frame(maxWidth: .infinity, alignment: .leading)
#if os(macOS)
                    Divider().background(Color.primary.opacity(0.1))
                    NavigationLink {
                        CloudDriveSettingsView()
                    } label: {
                        SettingsRow(
                            icon: "externaldrive.badge.icloud",
                            title: "网盘设置",
                            value: CloudDriveCredentialStore.configuredCount == 0
                                ? "123 无需凭据"
                                : "已配置 \(CloudDriveCredentialStore.configuredCount) 项",
                            action: nil
                        )
                    }
                    .buttonStyle(.plain)
                    .frame(maxWidth: .infinity, alignment: .leading)
#endif
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 24)
        }
        .themedPageBackground()
        .navigationTitle("配置管理")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .sheet(isPresented: apiInputPresentation(for: .config), onDismiss: {
            if apiInputHost == .config { viewModel.dismissConfigInspection() }
        }) {
            apiInputSheet
        }
    }

    // MARK: - 主题设置子页（复用 AppearanceSettingsView + 液态玻璃说明）

    private var themeSettingsView: some View {
        ScrollView {
            VStack(spacing: 24) {
                SectionCard(title: "主题模式") {
                    AppearanceSettingsView()
                }
                SectionCard(title: "应用效果") {
                    SettingsHelpRow(
                        text: "液态玻璃：iOS 版玻璃效果常开，底部导航与应用控件的玻璃材质跟随系统渲染，无单独开关；Android 的底部导航/应用控件开关在此不提供。"
                    )
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 24)
        }
        .themedPageBackground()
        .navigationTitle("主题设置")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }

    // MARK: - 播放设置子页（内核与画面 / 播放行为 / 暂未支持说明区）

    private var playbackSettingsView: some View {
        ScrollView {
            VStack(spacing: 24) {
                SectionCard(title: "内核与画面") {
                    SettingsRow(icon: "play.rectangle", title: "点播播放器", value: viewModel.vodPlayerEngine.title) {
                        if viewModel.playerEngineOptions.count > 1 {
                            showingPicker = .vodPlayer
                        }
                    }
                    Divider().background(Color.primary.opacity(0.1))
                    SettingsRow(icon: "dot.radiowaves.left.and.right", title: "直播播放器", value: viewModel.livePlayerEngine.title) {
                        if viewModel.playerEngineOptions.count > 1 {
                            showingPicker = .livePlayer
                        }
                    }
                    // 视频解码仅 macOS mpv 消费；iOS 单内核 KSPlayer
                    // 内部自动硬解/软解，不提供此行。
                    if PlayerEngine.isMPVAvailable {
                        Divider().background(Color.primary.opacity(0.1))
                        SettingsRow(icon: "cpu", title: "视频解码", value: viewModel.decodeMode.title) {
                            showingPicker = .decode
                        }
                    }
                    Divider().background(Color.primary.opacity(0.1))
                    SettingsRow(
                        icon: "rectangle.arrowtriangle.2.inward",
                        title: "画面适配方式",
                        value: PlayScaleMode.from(raw: playScale).title
                    ) {
                        showingPicker = .playScale
                    }
                    Divider().background(Color.primary.opacity(0.1))
                    SettingsRow(
                        icon: "aspectratio",
                        title: "画面比例",
                        value: PlayAspectRatioMode.from(raw: playAspectRatio).title
                    ) {
                        showingPicker = .playAspectRatio
                    }
                    Divider().background(Color.primary.opacity(0.1))
                    SettingsRow(icon: "forward", title: "快进步长", value: "\(viewModel.playTimeStep)秒") {
                        showingPicker = .playTimeStep
                    }
                }

                SectionCard(title: "播放行为") {
                    SettingsRow(icon: "gauge.with.needle", title: "默认倍速", value: selectedSpeedOption.title) {
                        showingPicker = .defaultSpeed
                    }
                    Divider().background(Color.primary.opacity(0.1))
                    SettingsToggleRow(
                        icon: "forward.end",
                        title: "自动连播",
                        subtitle: "播完自动播放下一集，关闭则停住",
                        isOn: $autoPlayNext
                    )
                    Divider().background(Color.primary.opacity(0.1))
                    SettingsSliderRow(
                        icon: "forward.frame",
                        title: "跳过片头",
                        valueText: skipIntroDraft <= 0 ? "关闭" : "\(Int(skipIntroDraft)) 秒",
                        draft: $skipIntroDraft,
                        range: 0...300,
                        step: 5
                    ) {
                        skipIntroSeconds = Int(skipIntroDraft)
                    }
                    Divider().background(Color.primary.opacity(0.1))
                    SettingsSliderRow(
                        icon: "backward.frame",
                        title: "跳过片尾",
                        valueText: skipOutroDraft <= 0 ? "关闭" : "\(Int(skipOutroDraft)) 秒",
                        draft: $skipOutroDraft,
                        range: 0...300,
                        step: 5
                    ) {
                        skipOutroSeconds = Int(skipOutroDraft)
                    }
                    Divider().background(Color.primary.opacity(0.1))
                    SettingsSliderRow(
                        icon: "hand.tap",
                        title: "长按倍速",
                        valueText: String(format: "%.1fx", longPressSpeedDraft),
                        draft: $longPressSpeedDraft,
                        range: 2...4,
                        step: 0.5
                    ) {
                        longPressSpeed = longPressSpeedDraft
                    }
                    Divider().background(Color.primary.opacity(0.1))
                    SettingsHelpRow(
                        text: "跳过片头：起播直接跳到片头点，续播进度已超过片头点时不回跳。跳过片尾：距片尾达设定秒数时自动切下一集（自动连播关闭时不切，播到自然结束；最后一集不切）。"
                    )
                }

                SectionCard(title: "暂未支持") {
                    SettingsHelpRow(
                        text: "以下 Android 播放项在 iOS 版暂无对应实现，不提供开关：画面渲染、Anime4K 档位、内核预热、隧道模式、AAC 优先、音乐播放页、下一集预载与预载时长、边播边缓存、关闭播放器时清空视频缓存、缓存容量。缓存清理见设置主页「清除缓存」。"
                    )
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 24)
        }
        .themedPageBackground()
        .navigationTitle("播放设置")
        .onAppear {
            skipIntroDraft = Double(skipIntroSeconds)
            skipOutroDraft = Double(skipOutroSeconds)
            longPressSpeedDraft = min(max(longPressSpeed, 2), 4)
            danmakuAlphaDraft = min(max(danmakuAlpha, 0.1), 1)
            danmakuSizeDraft = min(max(danmakuSize, 0.6), 2)
            danmakuSpeedDraft = min(max(danmakuSpeed, 0.5), 3)
            danmakuMaxLineDraft = Double(min(max(danmakuMaxLine, 1), 15))
            longPressSpeed = longPressSpeedDraft
        }
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }

    // MARK: - 偏好设置子页（语言与布局 / 隐私与交互 / 播放与搜索 / 暂未支持）

    private var preferenceSettingsView: some View {
        ScrollView {
            VStack(spacing: 24) {
                SectionCard(title: "语言与布局") {
                    SettingsRow(
                        icon: "square.grid.2x2",
                        title: "收藏页布局",
                        value: favoritesColumns == 2 ? "双列" : "三列"
                    ) {
                        showingPicker = .favoritesColumns
                    }
                    Divider().background(Color.primary.opacity(0.1))
                    SettingsHelpRow(
                        text: "语言跟随系统，暂不支持在应用内切换。"
                    )
                }

                SectionCard(title: "隐私与交互") {
                    SettingsToggleRow(
                        icon: "eye.slash",
                        title: "无痕模式",
                        subtitle: "开启后不写入播放历史",
                        isOn: $incognitoMode
                    )
                    Divider().background(Color.primary.opacity(0.1))
                    SettingsToggleRow(
                        icon: "hand.raised",
                        title: "禁用手势控制",
                        subtitle: "播放时亮度/音量竖滑失效，横滑进度保留",
                        isOn: $disableGestures
                    )
                    Divider().background(Color.primary.opacity(0.1))
                    SettingsToggleRow(
                        icon: "tv.slash",
                        title: "导航栏隐藏直播",
                        subtitle: "隐藏底栏直播入口",
                        isOn: $hideLiveTab
                    )
                }

                SectionCard(title: "播放与搜索") {
                    SettingsToggleRow(
                        icon: "text.bubble",
                        title: "弹幕开关",
                        subtitle: "与播放器内弹幕开关同步",
                        isOn: $danmakuOn
                    )
                    Divider().background(Color.primary.opacity(0.1))
                    SettingsToggleRow(
                        icon: "paintpalette",
                        title: "弹幕随机颜色",
                        subtitle: "关为弹幕自带颜色，开为随机取色",
                        isOn: $danmakuRandomColor
                    )
                    Divider().background(Color.primary.opacity(0.1))
                    SettingsToggleRow(
                        icon: "sparkles",
                        title: "花式弹幕",
                        subtitle: "气泡/波浪/闪电/果冻彩虹等装饰样式",
                        isOn: $danmakuFancy
                    )
                    Divider().background(Color.primary.opacity(0.1))
                    // 花式关时图标行置灰不可选（存值保留，对齐 Android）。
                    SettingsToggleRow(
                        icon: "face.smiling",
                        title: "弹幕图标",
                        subtitle: "花式弹幕左侧带图标",
                        isOn: $danmakuIcon
                    )
                    .opacity(danmakuFancy ? 1 : 0.4)
                    .allowsHitTesting(danmakuFancy)
                    Divider().background(Color.primary.opacity(0.1))
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 16) {
                            Image(systemName: "link")
                                .font(.system(size: 16))
                                .foregroundColor(AppTheme.primary)
                                .frame(width: 24)
                            Text("弹幕API")
                                .font(.body)
                                .foregroundColor(.primary)
                            Spacer()
                        }
                        TextField("请输入弹幕 API 地址", text: $danmakuAPI)
                            .textFieldStyle(.plain)
                            .font(.subheadline)
                            #if os(iOS)
                            .autocapitalization(.none)
                            .keyboardType(.URL)
                            #endif
                            .padding(10)
                            .background(Color.secondary.opacity(0.1))
                            .cornerRadius(8)
                            .padding(.leading, 40)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 14)
                    Divider().background(Color.primary.opacity(0.1))
                    SettingsSliderRow(
                        icon: "circle.lefthalf.filled",
                        title: "弹幕透明度",
                        valueText: "\(Int(danmakuAlphaDraft * 100))%",
                        draft: $danmakuAlphaDraft,
                        range: 0.1...1,
                        step: 0.05
                    ) { danmakuAlpha = danmakuAlphaDraft }
                    Divider().background(Color.primary.opacity(0.1))
                    SettingsSliderRow(
                        icon: "textformat.size",
                        title: "弹幕字号",
                        valueText: String(format: "%.1fx", danmakuSizeDraft),
                        draft: $danmakuSizeDraft,
                        range: 0.6...2,
                        step: 0.1
                    ) { danmakuSize = danmakuSizeDraft }
                    Divider().background(Color.primary.opacity(0.1))
                    SettingsSliderRow(
                        icon: "gauge.with.needle",
                        title: "弹幕速度",
                        valueText: String(format: "%.1fx", danmakuSpeedDraft),
                        draft: $danmakuSpeedDraft,
                        range: 0.5...3,
                        step: 0.1
                    ) { danmakuSpeed = danmakuSpeedDraft }
                    Divider().background(Color.primary.opacity(0.1))
                    SettingsSliderRow(
                        icon: "list.bullet",
                        title: "弹幕行数",
                        valueText: "\(Int(danmakuMaxLineDraft)) 行",
                        draft: $danmakuMaxLineDraft,
                        range: 1...15,
                        step: 1
                    ) { danmakuMaxLine = Int(danmakuMaxLineDraft) }
                    Divider().background(Color.primary.opacity(0.1))
                    SettingsHelpRow(
                        text: "弹幕按片名与集数自动匹配。API 优先级：此处手填 > 配置接口顶层 danmaku 字段 > 内置默认；站点配置 danmaku=0 时该站不显示弹幕。"
                    )
                }

                BadgeSettingsSection()

                SectionCard(title: "暂未支持") {
                    SettingsHelpRow(
                        text: "以下 Android 偏好项在 iOS 版暂无对应实现，不提供开关：历史合并（iOS 历史已默认按剧合并）、隐藏状态栏、禁用导航动画、自动换线、M3U8 净化、缓冲时间（KSPlayer 内核内部调度）、搜索线程（搜索按优先策略截断站源并发，无线程池）。"
                    )
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 24)
        }
        .themedPageBackground()
        .navigationTitle("偏好设置")
        .onAppear {
            danmakuAlphaDraft = min(max(danmakuAlpha, 0.1), 1)
            danmakuSizeDraft = min(max(danmakuSize, 0.6), 2)
            danmakuSpeedDraft = min(max(danmakuSpeed, 0.5), 3)
            danmakuMaxLineDraft = Double(min(max(danmakuMaxLine, 1), 15))
        }
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }

    // MARK: - 关于弹层

    private var aboutSheet: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 24) {
                    profileCard
                    SectionCard(title: "版本信息") {
                        SettingsRow(icon: "info.circle", title: "版本", value: appVersionText, showsChevron: false, action: nil)
                        Divider().background(Color.primary.opacity(0.1))
                        SettingsRow(icon: "globe", title: "站点数量", value: "\(apiConfig.sourceBeanList.count)", showsChevron: false, action: nil)
                        Divider().background(Color.primary.opacity(0.1))
                        SettingsRow(icon: "wand.and.stars", title: "解析数量", value: "\(apiConfig.parseBeanList.count)", showsChevron: false, action: nil)
                        Divider().background(Color.primary.opacity(0.1))
                        SettingsRow(icon: "tv", title: "直播分组", value: "\(apiConfig.liveChannelGroupList.count)", showsChevron: false, action: nil)
                    }
                    SectionCard(title: "免责声明") {
                        SettingsHelpRow(
                            text: "本应用仅为媒体播放工具，不提供、不存储任何影视内容；所有内容均来自用户自行配置的第三方接口，版权归原权利人所有。如有侵权，请联系内容提供方删除。本应用仅供学习交流，请勿用于商业用途，使用者需自行承担使用第三方接口的责任。"
                        )
                    }
                    SectionCard(title: "上游项目") {
                        if let url = URL(string: "https://github.com/shareu007/tvbox-Swift-macOS") {
                            Link(destination: url) {
                                SettingsRow(
                                    icon: "link",
                                    title: "tvbox-Swift",
                                    subtitle: "上游开源项目（shareu007）",
                                    value: "",
                                    action: nil
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 24)
            }
            .themedPageBackground()
            .navigationTitle("关于")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { showAbout = false }
                }
            }
        }
        #if os(iOS)
        .presentationDetents([.medium, .large])
        #endif
    }

    // MARK: - 选择器 Overlay
    
    @ViewBuilder
    private var pickerOverlay: some View {
        switch showingPicker {
        case .vodPlayer:
            SelectionModal(
                title: "选择点播播放器",
                icon: "play.rectangle.fill",
                items: viewModel.playerEngineOptions,
                selectedItem: viewModel.vodPlayerEngine,
                itemTitle: { $0.title },
                onSelect: { engine in
                    viewModel.setVodPlayerEngine(engine)
                    showingPicker = .none
                },
                onCancel: { showingPicker = .none }
            )
        case .livePlayer:
            SelectionModal(
                title: "选择直播播放器",
                icon: "dot.radiowaves.left.and.right",
                items: viewModel.playerEngineOptions,
                selectedItem: viewModel.livePlayerEngine,
                itemTitle: { $0.title },
                onSelect: { engine in
                    viewModel.setLivePlayerEngine(engine)
                    showingPicker = .none
                },
                onCancel: { showingPicker = .none }
            )
        case .decode:
            SelectionModal(
                title: "视频解码模式",
                icon: "cpu.fill",
                items: viewModel.decodeModeOptions,
                selectedItem: viewModel.decodeMode,
                itemTitle: { $0.title },
                onSelect: { mode in
                    viewModel.setDecodeMode(mode)
                    showingPicker = .none
                },
                onCancel: { showingPicker = .none }
            )
        case .playTimeStep:
            SelectionModal(
                title: "快进步长",
                icon: "forward.fill",
                items: viewModel.playTimeStepOptions,
                selectedItem: viewModel.playTimeStep,
                itemTitle: { "\($0) 秒" },
                onSelect: { step in
                    viewModel.setPlayTimeStep(step)
                    showingPicker = .none
                },
                onCancel: { showingPicker = .none }
            )
        case .startPage:
            SelectionModal(
                title: "默认启动页",
                icon: "house.fill",
                items: [0, 1],
                selectedItem: defaultStartPage,
                itemTitle: { $0 == 1 ? "直播" : "点播" },
                onSelect: { page in
                    defaultStartPage = page
                    showingPicker = .none
                },
                onCancel: { showingPicker = .none }
            )
        case .historyLimit:
            SelectionModal(
                title: "历史记录上限",
                icon: "clock.arrow.circlepath",
                items: [30, 50, 100],
                selectedItem: historyLimit,
                itemTitle: { "\($0) 条" },
                onSelect: { limit in
                    historyLimit = limit
                    // 改小上限立即裁剪存量历史，不等下一次写入。
                    CacheStore.shared.trimHistory(limit: limit, context: modelContext)
                    showingPicker = .none
                },
                onCancel: { showingPicker = .none }
            )
        case .defaultSpeed:
            SelectionModal(
                title: "默认倍速",
                icon: "gauge.with.needle",
                items: defaultSpeedOptions,
                selectedItem: selectedSpeedOption,
                itemTitle: { $0.title },
                onSelect: { option in
                    defaultPlaySpeed = option.value
                    showingPicker = .none
                },
                onCancel: { showingPicker = .none }
            )
        case .playScale:
            SelectionModal(
                title: "画面适配方式",
                icon: "rectangle.arrowtriangle.2.inward",
                items: PlayScaleMode.allCases.map(\.rawValue),
                selectedItem: PlayScaleMode.from(raw: playScale).rawValue,
                itemTitle: { PlayScaleMode.from(raw: $0).title },
                onSelect: { scale in
                    playScale = scale
                    showingPicker = .none
                },
                onCancel: { showingPicker = .none }
            )
        case .playAspectRatio:
            SelectionModal(
                title: "画面比例",
                icon: "aspectratio",
                items: PlayAspectRatioMode.allCases.map(\.rawValue),
                selectedItem: PlayAspectRatioMode.from(raw: playAspectRatio).rawValue,
                itemTitle: { PlayAspectRatioMode.from(raw: $0).title },
                onSelect: { ratio in
                    playAspectRatio = ratio
                    showingPicker = .none
                },
                onCancel: { showingPicker = .none }
            )
        case .favoritesColumns:
            SelectionModal(
                title: "收藏页布局",
                icon: "square.grid.2x2.fill",
                items: [3, 2],
                selectedItem: favoritesColumns == 2 ? 2 : 3,
                itemTitle: { $0 == 2 ? "双列" : "三列" },
                onSelect: { columns in
                    favoritesColumns = columns
                    showingPicker = .none
                },
                onCancel: { showingPicker = .none }
            )
        case .none:
            EmptyView()
        }
    }
    
    // MARK: - API 输入弹窗
    
    private var apiInputSheet: some View {
        NavigationStack {
            if let result = viewModel.configInspectionResult {
                ConfigInspectionResultView(result: result, buttonTitle: "完成并关闭") {
                    viewModel.dismissConfigInspection { showApiInput = false }
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .navigationTitle(editingApiType.title)
            } else {
                apiInputForm
            }
        }
        .overlay(multiRepoSelectionOverlay)
        #if os(iOS)
        .presentationDetents([.medium, .large])
        #endif
    }

    private var apiInputForm: some View {
        VStack(spacing: 16) {
            if editingApiType == .vod {
                Text("系统会识别配置协议、站点协议和适配情况，并把可用接口加入“我的点播配置”。接口地址只保存在本机。")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            HStack {
                Image(systemName: "link")
                    .foregroundColor(.secondary)
                TextField(editingApiType.placeholder, text: currentApiBinding)
                    .textFieldStyle(.plain)
                    #if os(iOS)
                    .autocapitalization(.none)
                    .keyboardType(.URL)
                    #endif
            }
            .padding()
            .background(Color.secondary.opacity(0.1))
            .cornerRadius(10)

            if editingApiType == .spiderGateway {
                HStack {
                    Image(systemName: "key")
                        .foregroundColor(.secondary)
                    SecureField("Bearer Token（本机无鉴权可留空）", text: $viewModel.spiderGatewayToken)
                        .textFieldStyle(.plain)
                }
                .padding()
                .background(Color.secondary.opacity(0.1))
                .cornerRadius(10)
            }

            // 粘贴按钮
            HStack {
                Button {
                    if let text = readPasteboardText() {
                        currentApiBinding.wrappedValue = text
                    }
                } label: {
                    Label("粘贴", systemImage: "doc.on.clipboard")
                        .font(.subheadline)
                }

                Spacer()
            }

            // 历史记录
            if editingApiType != .spiderGateway, !viewModel.apiHistory.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("最近使用（仅保存在本机）")
                        .font(.caption)
                        .foregroundColor(.secondary)

                    ForEach(viewModel.apiHistory, id: \.self) { url in
                        HStack {
                            Button {
                                currentApiBinding.wrappedValue = url
                            } label: {
                                HStack {
                                    Image(systemName: "clock")
                                        .font(.caption)
                                    Text(SensitiveURLRedactor.redact(url))
                                        .font(.caption)
                                        .lineLimit(1)
                                }
                                .foregroundColor(.secondary)
                            }

                            Spacer()

                            Button {
                                viewModel.removeApiHistory(url)
                            } label: {
                                Image(systemName: "xmark.circle")
                                    .font(.caption)
                                    .foregroundColor(.gray)
                            }
                        }
                    }
                }
            }

            if let error = viewModel.configError {
                Text(error)
                    .font(.caption)
                    .foregroundColor(AppTheme.primary)
            }

            Spacer()
        }
        .padding()
        .navigationTitle(editingApiType.title)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("取消") { cancelApiEditing() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button {
                    if editingApiType == .spiderGateway {
                        if viewModel.saveSpiderGateway() {
                            appState.currentSourceKey = ApiConfig.shared.homeSourceBean?.key ?? ""
                            showApiInput = false
                        }
                    } else {
                        Task {
                            await viewModel.loadConfig(
                                presentInspection: editingApiType == .vod
                            )
                            if viewModel.configSuccess {
                                appState.applyLoadedConfigState()
                                if editingApiType != .vod {
                                    showApiInput = false
                                }
                            }
                        }
                    }
                } label: {
                    if viewModel.isLoadingConfig {
                        YimiPetalLoadingView(size: 32)
                    } else {
                        Text("加载并使用")
                    }
                }
                .disabled(
                    viewModel.isLoadingConfig
                    || (editingApiType != .spiderGateway
                        && viewModel.vodApiUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                )
            }
        }
    }

    @ViewBuilder
    private var multiRepoSelectionOverlay: some View {
        if let pending = viewModel.pendingMultiRepoSelection {
            SelectionModal(
                title: "选择\(pending.target.title)仓库",
                icon: "list.bullet.rectangle.portrait.fill",
                items: pending.options,
                selectedItem: nil,
                itemTitle: { $0.name },
                onSelect: { option in
                    Task {
                        await viewModel.selectPendingMultiRepoOption(option)
                        if viewModel.configSuccess {
                            appState.applyLoadedConfigState()
                            if editingApiType != .vod
                                || viewModel.configInspectionResult == nil {
                                showApiInput = false
                            }
                        }
                    }
                },
                onCancel: {
                    viewModel.cancelPendingMultiRepoSelection()
                }
            )
        }
    }
    
    private var currentApiBinding: Binding<String> {
        switch editingApiType {
        case .vod:
            return $viewModel.vodApiUrl
        case .live:
            return $viewModel.liveApiUrl
        case .spiderGateway:
            return $viewModel.spiderGatewayUrl
        }
    }

    private func readPasteboardText() -> String? {
        #if os(iOS)
        UIPasteboard.general.string
        #else
        NSPasteboard.general.string(forType: .string)
        #endif
    }
    
    /// NavigationStack 推入列表后，输入窗口必须由当前可见页面持有。
    /// 两个宿主互斥；隐藏宿主的关闭回写不能关闭可见宿主的窗口。
    private func apiInputPresentation(for host: ApiInputHost) -> Binding<Bool> {
        Binding(
            get: { showApiInput && apiInputHost == host },
            set: { if apiInputHost == host { showApiInput = $0 } }
        )
    }

    private func beginEditingApi(_ type: ApiInputType, host: ApiInputHost = .config) {
        viewModel.dismissConfigInspection()
        configSwitchMessage = nil
        apiInputHost = host
        editingApiType = type
        originalApiValue = currentApiBinding.wrappedValue
        originalSpiderGatewayToken = viewModel.spiderGatewayToken
        viewModel.configError = nil
        showApiInput = true
    }

    private func cancelApiEditing() {
        viewModel.dismissConfigInspection()
        viewModel.cancelPendingMultiRepoSelection()
        currentApiBinding.wrappedValue = originalApiValue
        if editingApiType == .spiderGateway {
            viewModel.spiderGatewayToken = originalSpiderGatewayToken
        }
        viewModel.configError = nil
        showApiInput = false
    }

    // MARK: - 源选择

    private var configPresetPickerView: some View {
        ScrollView {
            LazyVStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 8) {
                    Label("这里保存用户成功加载过的点播接口。", systemImage: "info.circle")
                    Text("协议支持、首页实测和播放实测分别记录。首页检测仅抽查部分分类；播放成功样本不代表全部影片可播放，记录仅反映当时结果。点击配置可切换。")
                }
                .font(.caption)
                .foregroundColor(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
                .glassCard(cornerRadius: 16)

                Text("我的配置")
                    .font(.subheadline.bold())
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if viewModel.isLoadingConfig {
                    YimiPetalLoadingView(size: 40, label: "正在切换配置…")
                        .tint(AppTheme.primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else if let error = viewModel.configError {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundColor(AppTheme.primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else if let message = configSwitchMessage {
                    Label(message, systemImage: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundColor(AppTheme.primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                if !showApiInput, let result = viewModel.configInspectionResult {
                    ConfigInspectionResultView(result: result, buttonTitle: "完成") {
                        viewModel.dismissConfigInspection()
                    }
                    .padding(16)
                    .glassCard(cornerRadius: 16)
                }

                if viewModel.savedVodConfigs.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "tray")
                            .font(.system(size: 28))
                            .foregroundColor(AppTheme.primary.opacity(0.8))
                        Text("还没有保存的点播配置")
                            .font(.headline)
                            .foregroundColor(.primary)
                        Text("点击右上角“添加”输入接口地址。")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 32)
                    .glassCard(cornerRadius: 16)
                }

                ForEach(viewModel.savedVodConfigs) { config in
                    VStack(alignment: .leading, spacing: 0) {
                        HStack(alignment: .center, spacing: 0) {
                            Button {
                                configSwitchMessage = nil
                                Task {
                                    await viewModel.loadSavedVodConfig(config)
                                    if viewModel.configSuccess {
                                        appState.applyLoadedConfigState()
                                        configSwitchMessage = "已切换配置，返回首页即可浏览新的内容。"
                                    }
                                }
                            } label: {
                                HStack(alignment: .top, spacing: 14) {
                                    Image(systemName: config.compatibility == .incompatible ? "exclamationmark.triangle" : "server.rack")
                                        .foregroundColor(config.compatibility == .incompatible ? AppTheme.primary : AppTheme.primary)
                                    .frame(width: 22)

                                    VStack(alignment: .leading, spacing: 7) {
                                        HStack(spacing: 8) {
                                            Text(config.name)
                                                .font(.system(size: 16, weight: .semibold))
                                                .foregroundColor(.primary)
                                            Group {
                                                Text(compatibilityLabel(for: config))
                                                    .font(.system(size: 10, weight: .bold))
                                                    .foregroundColor(config.compatibility == .compatible ? AppTheme.primary : AppTheme.primary)
                                                    .padding(.horizontal, 6)
                                                    .padding(.vertical, 3)
                                                    .background(Capsule().fill(Color.primary.opacity(0.08)))
                                            }
                                        }
                                        Text(config.configurationProtocol + protocolSuffix(for: config.sourceProtocols))
                                            .font(.system(size: 12))
                                            .foregroundColor(.secondary)
                                        Text(SensitiveURLRedactor.redact(config.url))
                                            .font(.system(size: 11))
                                            .foregroundColor(.secondary)
                                            .lineLimit(1)
                                    }

                                    Spacer()

                                    if ApiConfig.normalizeConfigUrl(viewModel.vodApiUrl)
                                        == ApiConfig.normalizeConfigUrl(config.url) {
                                        if viewModel.isLoadingConfig {
                                            YimiPetalLoadingView(size: 20)
                                            Text("切换中…").font(.caption).foregroundColor(AppTheme.primary)
                                        } else {
                                            Label("当前使用", systemImage: "checkmark.circle.fill")
                                                .font(.caption)
                                                .foregroundColor(AppTheme.primary)
                                        }
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(16)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("savedConfig.\(config.id)")

                            Button {
                                viewModel.removeSavedVodConfig(config)
                            } label: {
                                Image(systemName: "trash")
                                    .foregroundColor(.secondary)
                                    .padding(8)
                            }
                            .buttonStyle(.plain)
                            .padding(.trailing, 8)
                        }
                        verificationSummary(for: config)
                            .padding(.horizontal, 16).padding(.bottom, 16)
                    }
                    .glassCard(cornerRadius: 16)
                    .disabled(viewModel.isLoadingConfig)
                }

                let unusedPresets = viewModel.configPresets.filter {
                    SettingsViewModel.matchingSavedConfig(for: $0.url, in: viewModel.savedVodConfigs) == nil
                }
                if !unusedPresets.isEmpty {
                    Text("可添加配置")
                        .font(.subheadline.bold())
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 8)

                    ForEach(unusedPresets) { preset in
                        Button {
                            Task {
                                await viewModel.loadPreset(preset)
                                if viewModel.configSuccess {
                                    appState.applyLoadedConfigState()
                                }
                            }
                        } label: {
                            HStack(spacing: 14) {
                                Image(systemName: "shippingbox")
                                    .foregroundColor(AppTheme.primary)
                                    .frame(width: 22)
                                VStack(alignment: .leading, spacing: 6) {
                                    Text(preset.name)
                                        .font(.system(size: 16, weight: .semibold))
                                        .foregroundColor(.primary)
                                    Text("\(SettingsViewModel.inferredConfigurationProtocol(for: preset.url)) · \(preset.compatibility.rawValue)")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                    Text(SensitiveURLRedactor.redact(preset.url))
                                        .font(.system(size: 11))
                                        .foregroundColor(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer()
                            }
                            .padding(16)
                            .glassCard(cornerRadius: 16)
                        }
                        .buttonStyle(.plain)
                        .disabled(!preset.compatibility.isSelectable || viewModel.isLoadingConfig)
                    }
                }

            }
            .padding(20)
        }
        .themedPageBackground()
        .navigationTitle("我的点播配置")
        .onDisappear { if verificationProbe.checkingConfigID != nil { verificationProbe.stop() } }
        .onChange(of: apiConfig.configUrl) { _, _ in
            if verificationProbe.checkingConfigID != nil { verificationProbe.stop() }
        }
        .overlay(multiRepoSelectionOverlay)
        .sheet(isPresented: apiInputPresentation(for: .savedConfigs), onDismiss: {
            if apiInputHost == .savedConfigs { viewModel.dismissConfigInspection() }
        }) {
            apiInputSheet
        }
        .toolbar {
            Button("添加") {
                beginEditingApi(.vod, host: .savedConfigs)
            }
        }
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }

    private func verificationSummary(for config: SavedVodConfig) -> some View {
        let report = sourceVerification.report(for: config.url)
        let isCurrent = apiConfig.isLoaded && ApiConfig.normalizeConfigUrl(apiConfig.configUrl) == ApiConfig.normalizeConfigUrl(config.url)
        let isChecking = verificationProbe.checkingConfigID == SourceVerificationStore.configID(config.url)
        return VStack(alignment: .leading, spacing: 7) {
            if let checkedAt = config.protocolCheckedAt {
                Text("协议检测：\(checkedAt.formatted(date: .numeric, time: .shortened))")
                    .foregroundStyle(.secondary)
            }
            Text(report?.homeSummary ?? "首页实测：未检测")
            if let checkedAt = report?.lastHomeCheck {
                Text("最近首页检测：\(checkedAt.formatted(date: .numeric, time: .shortened))")
                    .foregroundStyle(.secondary)
            }
            Text(report?.playbackSummary ?? "播放实测：未验证")
            if let playedAt = report?.lastPlayback {
                Text("最近成功播放：\(playedAt.formatted(date: .numeric, time: .shortened))")
                    .foregroundStyle(.secondary)
            }
            if isCurrent {
                HStack {
                    if isChecking {
                        YimiPetalLoadingView(size: 20)
                        Text("本轮已测 \(verificationProbe.completedCount)/\(verificationProbe.totalCount)")
                        Button("停止检测") { verificationProbe.stop() }
                    } else {
                        Button("检测首页") {
                            Task { await verificationProbe.check(configURL: config.url, sources: apiConfig.sourceBeanList) }
                        }
                        .disabled(verificationProbe.checkingConfigID != nil)
                    }
                }
                if let message = verificationProbe.message { Text(message).foregroundStyle(.secondary) }
            } else {
                Text("切换到此配置后可检测首页").foregroundStyle(.secondary)
            }
            if let report, report.checkedCount > 0 || report.playedCount > 0 {
                DisclosureGroup("站点检测详情") {
                    ForEach(report.sites) { site in
                        let evidence = report.evidence[site.id]
                        VStack(alignment: .leading, spacing: 3) {
                            Text(site.name).fontWeight(.medium)
                            Text(evidence?.home?.title ?? "首页未检测")
                            if let time = evidence?.homeCheckedAt {
                                Text(time.formatted(date: .numeric, time: .shortened)).foregroundStyle(.secondary)
                            }
                            if let time = evidence?.playedAt {
                                Text("播放成功样本：\(time.formatted(date: .numeric, time: .shortened))")
                            } else { Text("播放未验证").foregroundStyle(.secondary) }
                        }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 4)
                    }
                }
            }
            if sourceVerification.persistenceFailed {
                Text("检测记录暂未保存到磁盘，本次结果仅在当前运行期间保留").foregroundStyle(AppTheme.primary)
            }
        }
        .font(.caption)
        .buttonStyle(.bordered)
    }

    private func protocolSuffix(for sourceProtocols: [String]) -> String {
        guard !sourceProtocols.isEmpty else { return "" }
        return " · " + sourceProtocols.joined(separator: " / ")
    }

    private func compatibilityLabel(for config: SavedVodConfig) -> String {
        guard config.totalSourceCount > 0 else {
            return config.compatibility.title
        }
        return "协议支持 \(config.supportedSourceCount)/\(config.totalSourceCount)"
    }

    
    private var filteredSources: [SourceBean] {
        // 与站点弹层同口径：只排除 hide 站点（当前首页源保留），不按种类隐藏。
        let homeKey = apiConfig.homeSourceBean?.key
        let sources = apiConfig.sourceBeanList.filter {
            !$0.isSearchOnly && (!$0.isHidden || $0.key == homeKey)
        }
        if sourceSearchText.isEmpty {
            return sources
        } else {
            return sources.filter { $0.name.localizedCaseInsensitiveContains(sourceSearchText) || $0.api.localizedCaseInsensitiveContains(sourceSearchText) }
        }
    }

    private var sourcePickerView: some View {
        VStack(spacing: 0) {
            // 搜索栏
            HStack {
                Image(systemName: "magnifyingglass")
                    .foregroundColor(.secondary)
                TextField("搜索数据源", text: $sourceSearchText)
                    .textFieldStyle(.plain)
                if !sourceSearchText.isEmpty {
                    Button(action: { sourceSearchText = "" }) {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(12)
            .glassCard(cornerRadius: 12)
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            
            ScrollView {
                LazyVStack(spacing: 12) {
                    ForEach(filteredSources) { source in
                        Button {
                            apiConfig.setHomeSource(source)
                            appState.currentSourceKey = source.key
                        } label: {
                            HStack(alignment: .center, spacing: 16) {
                                VStack(alignment: .leading, spacing: 8) {
                                    HStack(spacing: 8) {
                                        Text(source.name)
                                            .font(.system(size: 16, weight: .semibold))
                                            .foregroundColor(source.isSupportedInSwift ? .primary : .secondary)
                                        
                                        // 类型标签
                                        Text(source.typeDescription)
                                            .font(.system(size: 10, weight: .bold))
                                            .foregroundColor(source.isSupportedInSwift ? AppTheme.primary : .gray)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 3)
                                            .background(
                                                Capsule().fill(
                                                    source.isSupportedInSwift ? AppTheme.primary.opacity(0.2) : Color.gray.opacity(0.2)
                                                )
                                            )
                                        
                                        if !source.isSupportedInSwift {
                                            Text(unsupportedReason(for: source))
                                                .font(.system(size: 10, weight: .medium))
                                                .foregroundColor(AppTheme.primary.opacity(0.8))
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 3)
                                                .background(Capsule().fill(AppTheme.primary.opacity(0.15)))
                                        }
                                    }
                                    
                                    Text(source.api)
                                        .font(.system(size: 12))
                                        .foregroundColor(.secondary)
                                        .lineLimit(1)
                                }
                                
                                Spacer()
                                
                                HStack(spacing: 12) {
                                    if source.isSearchable {
                                        Image(systemName: "magnifyingglass")
                                            .font(.system(size: 14, weight: .medium))
                                            .foregroundColor(AppTheme.primary.opacity(0.8))
                                    }
                                    
                                    if source.key == apiConfig.homeSourceBean?.key {
                                        Image(systemName: "checkmark.circle.fill")
                                            .font(.system(size: 20))
                                            .foregroundColor(AppTheme.primary)
                                    } else {
                                        Circle()
                                            .strokeBorder(Color.primary.opacity(0.2), lineWidth: 1)
                                            .frame(width: 20, height: 20)
                                    }
                                }
                            }
                            .padding(16)
                            .glassCard(cornerRadius: 16)
                            .overlay(
                                RoundedRectangle(cornerRadius: 16)
                                    .stroke(
                                        source.key == apiConfig.homeSourceBean?.key ? AppTheme.primary.opacity(0.5) : Color.clear,
                                        lineWidth: 1
                                    )
                                            )
                                        }
                        .buttonStyle(.plain)
                        .disabled(!source.isSelectableAsHome)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 24)
            }
        }
        .themedPageBackground()
        .navigationTitle("选择数据源")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }

    private func unsupportedReason(for source: SourceBean) -> String {
        guard source.type == 3 else { return "暂不支持" }
#if os(macOS)
        return source.api.hasPrefix("csp_") ? "JAR 暂不支持" : "运行组件不可用"
#else
        return source.api.hasPrefix("csp_") ? "Android JAR 需要兼容运行环境" : "Spider 配置不完整"
#endif
    }
}

// MARK: - 辅助组件

struct SectionCard<Content: View>: View {
    let title: String
    @ViewBuilder let content: () -> Content
    
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !title.isEmpty {
                Text(title)
                    .font(.subheadline)
                    .fontWeight(.bold)
                    .foregroundColor(.secondary)
                    .padding(.leading, 8)
            }
            
            VStack(alignment: .leading, spacing: 0) {
                content()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassCard(cornerRadius: 16)
        }
    }
}

struct SettingsRow: View {
    let icon: String
    let title: String
    var subtitle: String? = nil
    let value: String
    var showsChevron: Bool = true
    let action: (() -> Void)?
    
    var body: some View {
        Group {
            if let action = action {
                Button(action: action) {
                    rowContent
                }
                .buttonStyle(.plain)
            } else {
                rowContent
            }
        }
    }
    
    private var rowContent: some View {
        HStack(spacing: 16) {
            Image(systemName: icon)
                .font(.system(size: 16))
                .foregroundColor(AppTheme.primary)
                .frame(width: 24)
            
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.body)
                    .foregroundColor(.primary)
                if let subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer()
            
            Text(value)
                .font(.subheadline)
                .foregroundColor(.secondary)
                .lineLimit(1)
            
            if showsChevron {
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundColor(.secondary)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .contentShape(Rectangle())
    }
}

/// 与设置项共用同一图标列和内容起点的说明行。
struct SettingsHelpRow: View {
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            Image(systemName: "info.circle")
                .font(.system(size: 16))
                .foregroundColor(AppTheme.primary)
                .frame(width: 24)

            Text(text)
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// 开关行：整行可点切换（开关本身不接收点击，避免与整行手势双触发）。
struct SettingsToggleRow: View {
    let icon: String
    let title: String
    var subtitle: String? = nil
    @Binding var isOn: Bool

    var body: some View {
        HStack(spacing: 16) {
            Image(systemName: icon)
                .font(.system(size: 16))
                .foregroundColor(AppTheme.primary)
                .frame(width: 24)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.body)
                    .foregroundColor(.primary)
                if let subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                }
            }

            Spacer()

            Toggle("", isOn: $isOn)
                .labelsHidden()
                .tint(AppTheme.primary)
                .allowsHitTesting(false)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .contentShape(Rectangle())
        .onTapGesture { isOn.toggle() }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(title)
        .accessibilityValue(isOn ? "开" : "关")
        .accessibilityAddTraits(.isButton)
    }
}

/// 滑杆行：拖动中只改草稿值，松手（onEditingChanged=false）才回调落盘。
struct SettingsSliderRow: View {
    let icon: String
    let title: String
    let valueText: String
    @Binding var draft: Double
    let range: ClosedRange<Double>
    let step: Double
    let onCommit: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 16) {
                Image(systemName: icon)
                    .font(.system(size: 16))
                    .foregroundColor(AppTheme.primary)
                    .frame(width: 24)
                Text(title)
                    .font(.body)
                    .foregroundColor(.primary)
                Spacer()
                Text(valueText)
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            }
            Slider(value: $draft, in: range, step: step) { editing in
                if !editing {
                    onCommit()
                }
            }
            .tint(AppTheme.primary)
            .padding(.leading, 40)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
    }
}
