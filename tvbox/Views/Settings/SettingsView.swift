import SwiftUI
import SwiftData
import UniformTypeIdentifiers

/// 设置页 - 对齐 Android 壳子「我的」主页结构：信息卡 + 配置管理/主题设置/
/// 播放设置/偏好设置四跳转 + 默认启动页/历史上限/清除缓存 + 关于弹层。
/// Android 有而 iOS 无对应实现的项不做假开关，也不留说明行。
struct SettingsView: View {
    enum ApiInputType {
        case vod
        case live
        
        var title: String {
            switch self {
            case .vod: return "添加订阅"
            case .live: return "添加直播源"
            }
        }
        
        var placeholder: String {
            switch self {
            case .vod: return "请输入点播接口地址"
            case .live: return "请输入直播接口地址"
            }
        }
    }
    
    @StateObject private var viewModel = SettingsViewModel()
    @StateObject private var apiConfig = ApiConfig.shared
    @ObservedObject private var sourceVerification = SourceVerificationStore.shared
    @ObservedObject private var verificationProbe = SourceVerificationProbe.shared
    @EnvironmentObject var appState: AppState
    @Environment(\.modelContext) private var modelContext
    /// 默认启动页：0 点播 / 1 直播（ContentView 启动时读同一键）。
    @AppStorage(HawkConfig.DEFAULT_START_PAGE) private var defaultStartPage = 0
    /// 历史记录上限：30 / 50 / 100（CacheStore 写入时读同一键裁剪）。
    @AppStorage(HawkConfig.HISTORY_NUM) private var historyLimit = 30
    @State private var showApiInput = false
    @State private var showLocalBundleImporter = false
    private enum ApiInputHost { case config, savedConfigs }
    @State private var apiInputHost: ApiInputHost = .config
    @State private var editingApiType: ApiInputType = .vod
    @State private var originalApiValue = ""
    @State private var showAbout = false
    @State private var showDiagnostic = false
    @State private var sourceSearchText = ""
    @State private var configSwitchMessage: String?
    /// 配置管理页签：0 点播 / 1 TMDB / 2 直播（对齐 YMBox）。
    @State private var configTab = 0
    /// 订阅长按多选模式与选中集（点播/直播各一份）。
    @State private var selectingConfigs = false
    @State private var selectedVodConfigIDs: Set<UUID> = []
    @State private var selectedLiveConfigIDs: Set<UUID> = []
    /// 编辑中的订阅（表单保存走更新而非新增加载）。
    @State private var editingVodConfig: SavedVodConfig?
    @State private var editingLiveConfig: SavedLiveConfig?
    /// 已禁用源启用确认。
    @State private var disabledVodConfirm: SavedVodConfig?
    @State private var disabledLiveConfirm: SavedLiveConfig?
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
    /// 音乐播放页自动打开（默认开，对齐 Android music_auto_open_page）。
    @AppStorage(HawkConfig.MUSIC_AUTO_OPEN_PAGE) private var musicAutoOpenPage = true
    @AppStorage(HawkConfig.PLAY_SKIP_INTRO) private var skipIntroSeconds = 0
    @AppStorage(HawkConfig.PLAY_SKIP_OUTRO) private var skipOutroSeconds = 0
    /// 长按倍速（默认 3，最高 4 倍对齐 Rex）。
    @AppStorage(HawkConfig.PLAY_LONG_PRESS_SPEED) private var longPressSpeed = 2.0
    /// 滑杆草稿：拖动中只改草稿，松手才落盘（见 SettingsSliderRow）。
    /// 无痕模式（默认关）：开启不写播放历史。
    @AppStorage(HawkConfig.PREF_INCOGNITO) private var incognitoMode = false
    /// 禁用手势控制（默认关）：亮度/音量竖滑失效。
    @AppStorage(HawkConfig.PREF_DISABLE_GESTURES) private var disableGestures = false
    /// 双击两侧快进快退（默认开）：关则双击任意位置暂停/播放。
    @AppStorage(HawkConfig.PLAY_DOUBLE_TAP_SEEK) private var doubleTapSeek = true
    /// 上滑进后台自动画中画（默认开）。
    @AppStorage(HawkConfig.PLAY_AUTO_PIP_BACKGROUND) private var autoPiPBackground = true
    /// 暂停进后台回播放界面自动播放（默认开）。
    @AppStorage(HawkConfig.PLAY_AUTO_RESUME_FOREGROUND) private var autoResumeForeground = true
    /// 导航栏隐藏直播（默认关）。
    @AppStorage(HawkConfig.PREF_HIDE_LIVE_TAB) private var hideLiveTab = false
    @AppStorage(HawkConfig.LIVE_EPG_GLOBAL_URL) private var liveEpgGlobalUrl = ""
    /// 收藏页布局列数：2 双列 / 3 三列（默认三列）。
    @AppStorage(HawkConfig.PREF_FAVORITES_COLUMNS) private var favoritesColumns = 3
    /// 弹幕开关（播放器内同键，默认开）。
    @AppStorage(HawkConfig.DANMAKU_ON) private var danmakuOn = true
    /// 弹幕 API 地址（手填优先，空则用配置顶层 danmaku/内置）。
    @AppStorage(HawkConfig.DANMAKU_API) private var danmakuAPI = ""
    /// M3U8 净化去广告（临时默认关，播放安全模式）。
    @AppStorage(HawkConfig.M3U8_PURIFY) private var m3u8Purify = false
    /// 预缓冲到本地文件 Beta（临时默认关，播放安全模式）。
    @AppStorage(HawkConfig.PREBUFFER_FILE) private var prebufferToFile = false
    @AppStorage(HawkConfig.PREBUFFER_WIFI_LIMIT_MB) private var prebufferWifiLimitMB = 2048
    @AppStorage(HawkConfig.PREBUFFER_CELLULAR_LIMIT_MB) private var prebufferCellularLimitMB = 1024
    @AppStorage(HawkConfig.PREBUFFER_CLEAR_ON_CLOSE) private var prebufferClearOnClose = true
    /// 预载下一集（临时默认关，播放安全模式）。
    @AppStorage(HawkConfig.PRELOAD_NEXT_EPISODE) private var preloadNextEpisode = false
    /// 进入详情后预加载：0 始终开启 / 1 仅 Wi-Fi / 2 始终关闭
    /// （临时默认 2，播放安全模式）。
    @AppStorage(HawkConfig.DETAIL_PRELOAD_MODE) private var detailPreloadMode = 2
    /// 拖动时预览画面（默认开，对齐 Rex 进度预览组）。
    @AppStorage(HawkConfig.SEEK_PREVIEW_THUMBNAIL) private var seekPreviewThumbnail = true
    /// TMDB 启用状态（配置管理入口行显示，子页同键）。
    @AppStorage(TmdbSettings.enableKey) private var tmdbEnabled = true
    @State private var skipIntroDraft: Double = 0
    @State private var skipOutroDraft: Double = 0
    @State private var longPressSpeedDraft: Double = 2

    enum PickerType {
        case none
        case playTimeStep
        case startPage
        case historyLimit
        case defaultSpeed
        case playScale
        case playAspectRatio
        case favoritesColumns
        case prebufferWifiLimit
        case prebufferCellularLimit
        case detailPreloadMode
    }

    /// 默认倍速候选（AE 上限 2x，不设 3x/4x 假档）。
    private struct SpeedOption: Identifiable, Equatable {
        let value: Double
        var id: Double { value }
        var title: String { String(format: "%.2gx", value) }
    }

    private var defaultSpeedOptions: [SpeedOption] {
        [0.5, 0.75, 1.0, 1.25, 1.5, 2.0].map { SpeedOption(value: $0) }
    }

    /// 当前默认倍速的最近档位（存储值可能来自播放器内选择）。
    private var selectedSpeedOption: SpeedOption {
        defaultSpeedOptions.min(by: { abs($0.value - defaultPlaySpeed) < abs($1.value - defaultPlaySpeed) })
            ?? SpeedOption(value: 1.0)
    }

    /// 应用版本（信息卡胶囊与关于弹层共用）。
    private var appVersionText: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
        return version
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
                                subtitle: "画面、倍速与播放行为",
                                value: "",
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

                    // 组2：启动页 / 历史上限 / 清除缓存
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
                    }

                    // 组3：关于
                    SectionCard(title: "") {
                        SettingsRow(
                            icon: "stethoscope",
                            title: "诊断导出",
                            subtitle: "复制播放/弹幕/徽章诊断发给开发者",
                            value: ""
                        ) {
                            showDiagnostic = true
                        }
                        Divider().background(Color.primary.opacity(0.1))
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
            .sheet(isPresented: $showDiagnostic) {
                NavigationStack {
                    ScrollView {
                        Text(AppDiagnosticStore.shared.report())
                            .font(.system(size: 12, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(20)
                    }
                    .navigationTitle("诊断导出")
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("复制") {
                                AppDiagnosticStore.shared.copyToPasteboard()
                            }
                        }
                        ToolbarItem(placement: .cancellationAction) {
                            ShareLink(item: AppDiagnosticStore.shared.report()) {
                                Text("分享")
                            }
                        }
                    }
                }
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

    // MARK: - 配置管理子页（点播/TMDB/直播三页签，对齐 YMBox）

    private var configSettingsView: some View {
        ScrollView {
            VStack(spacing: 24) {
                configTabBar
                switch configTab {
                case 1:
                    TmdbSettingsView(embedded: true)
                case 2:
                    liveConfigTab
                default:
                    vodConfigTab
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
        .toolbar {
            if selectingConfigs {
                ToolbarItemGroup(placement: .primaryAction) {
                    Button("编辑") { beginEditingSelectedConfig() }
                        .disabled(selectedConfigCount != 1)
                    Button("删除", role: .destructive) { deleteSelectedConfigs() }
                        .disabled(selectedConfigCount == 0)
                    Button("完成") { exitConfigSelection() }
                }
            } else if configTab != 1 {
                ToolbarItemGroup(placement: .primaryAction) {
                    if configTab == 0 {
                        Button {
                            Task { await viewModel.requestWarehouseSelection() }
                        } label: {
                            Image(systemName: "arrow.triangle.2.circlepath")
                        }
                        .accessibilityLabel("换仓")
                    }
                    Button {
                        beginEditingApi(configTab == 2 ? .live : .vod, host: .config)
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel(configTab == 2 ? "添加直播源" : "添加订阅")
                }
            }
        }
        .sheet(isPresented: apiInputPresentation(for: .config), onDismiss: {
            if apiInputHost == .config { viewModel.dismissConfigInspection() }
        }) {
            apiInputSheet
        }
        .overlay(multiRepoSelectionOverlay)
        .confirmationDialog(
            "该源已被自动停用",
            isPresented: Binding(
                get: { disabledVodConfirm != nil },
                set: { if !$0 { disabledVodConfirm = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("仍要启用") {
                if let config = disabledVodConfirm {
                    viewModel.enableSavedVodConfig(config)
                    switchToVodConfig(config)
                }
                disabledVodConfirm = nil
            }
            Button("取消", role: .cancel) { disabledVodConfirm = nil }
        } message: {
            Text("「\(disabledVodConfirm?.name ?? "")」此前导致应用崩溃，已被自动停用。")
        }
        .confirmationDialog(
            "该源已被自动停用",
            isPresented: Binding(
                get: { disabledLiveConfirm != nil },
                set: { if !$0 { disabledLiveConfirm = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("仍要启用") {
                if let config = disabledLiveConfirm {
                    viewModel.enableSavedLiveConfig(config)
                    switchToLiveConfig(config)
                }
                disabledLiveConfirm = nil
            }
            Button("取消", role: .cancel) { disabledLiveConfirm = nil }
        } message: {
            Text("「\(disabledLiveConfirm?.name ?? "")」此前导致应用崩溃，已被自动停用。")
        }
    }

    private var selectedConfigCount: Int {
        configTab == 2 ? selectedLiveConfigIDs.count : selectedVodConfigIDs.count
    }

    private func exitConfigSelection() {
        selectingConfigs = false
        selectedVodConfigIDs = []
        selectedLiveConfigIDs = []
    }

    private func beginEditingSelectedConfig() {
        if configTab == 2 {
            guard let id = selectedLiveConfigIDs.first,
                  let config = viewModel.savedLiveConfigs.first(where: { $0.id == id })
            else { return }
            exitConfigSelection()
            beginEditingSavedLive(config)
        } else {
            guard let id = selectedVodConfigIDs.first,
                  let config = viewModel.savedVodConfigs.first(where: { $0.id == id })
            else { return }
            exitConfigSelection()
            beginEditingSavedVod(config)
        }
    }

    private func deleteSelectedConfigs() {
        let skipped: Int
        if configTab == 2 {
            skipped = viewModel.removeSavedLiveConfigs(ids: selectedLiveConfigIDs)
        } else {
            skipped = viewModel.removeSavedVodConfigs(ids: selectedVodConfigIDs)
        }
        exitConfigSelection()
        configSwitchMessage = skipped > 0 ? "正在使用的源不能删除" : nil
    }

    /// 胶囊分段页签：点播 / TMDB / 直播（切换退出多选）。
    private var configTabBar: some View {
        HStack(spacing: 4) {
            configTabButton(index: 0, title: "点播", icon: "play.circle")
            configTabButton(index: 1, title: "TMDB", icon: "sparkles.tv")
            configTabButton(index: 2, title: "直播", icon: "tv")
        }
        .padding(4)
        .glassCapsule()
    }

    private func configTabButton(index: Int, title: String, icon: String) -> some View {
        let isSelected = configTab == index
        return Button {
            exitConfigSelection()
            withAnimation(.easeInOut(duration: 0.2)) {
                configTab = index
            }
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

    // MARK: 点播页签

    /// 当前使用中的订阅排最前（对齐 YMBox）。
    private var sortedVodConfigs: [SavedVodConfig] {
        viewModel.savedVodConfigs.sorted { lhs, rhs in
            let lhsCurrent = isCurrentVodConfig(lhs)
            let rhsCurrent = isCurrentVodConfig(rhs)
            if lhsCurrent != rhsCurrent { return lhsCurrent }
            return lhs.lastUsedAt > rhs.lastUsedAt
        }
    }

    private func isCurrentVodConfig(_ config: SavedVodConfig) -> Bool {
        ApiConfig.normalizeConfigUrl(viewModel.vodApiUrl)
            == ApiConfig.normalizeConfigUrl(config.url)
    }

    private var vodConfigTab: some View {
        LazyVStack(spacing: 12) {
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

            if sortedVodConfigs.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "tray")
                        .font(.system(size: 28))
                        .foregroundColor(AppTheme.primary.opacity(0.8))
                    Text("暂无订阅")
                        .font(.headline)
                        .foregroundColor(.primary)
                    Text("点击右上角添加接口地址。")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 32)
                .glassCard(cornerRadius: 16)
            }

            ForEach(sortedVodConfigs) { config in
                vodConfigCard(config)
            }

            // 本地猫源包导入（参考 ReelFlow，用户
            // 2026-12-15）：选 .js 文件拷进 App 目录直接读。
            Button {
                showLocalBundleImporter = true
            } label: {
                HStack(spacing: 14) {
                    Image(systemName: "folder.badge.plus")
                        .foregroundColor(AppTheme.primary)
                        .frame(width: 22)
                    VStack(alignment: .leading, spacing: 6) {
                        Text("本地导入")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundColor(.primary)
                        Text("选择本地 .js 文件，直接读取运行")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                }
                .padding(16)
                .glassCard(cornerRadius: 16)
            }
            .buttonStyle(.plain)
            .disabled(viewModel.isLoadingConfig)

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

            SectionCard(title: "") {
                if !apiConfig.sourceBeanList.isEmpty {
                    NavigationLink {
                        sourcePickerView
                    } label: {
                        SettingsRow(icon: "server.rack", title: "主页数据源", value: apiConfig.homeSourceBean?.name ?? "", action: nil)
                    }
                    .buttonStyle(.plain)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Divider().background(Color.primary.opacity(0.1))
                }
                NavigationLink {
                    CloudDriveSettingsView()
                } label: {
                    SettingsRow(
                        icon: "externaldrive.badge.icloud",
                        title: "网盘设置",
                        value: CloudDriveCredentialStore.configuredCount == 0
                            ? "按接口识别 \(CloudDriveProvider.detected(from: apiConfig.sourceBeanList).count) 家"
                            : "已配置 \(CloudDriveCredentialStore.configuredCount) 项",
                        action: nil
                    )
                }
                .buttonStyle(.plain)
                .frame(maxWidth: .infinity, alignment: .leading)
                Divider().background(Color.primary.opacity(0.1))
            }
            .padding(.top, 8)
        }
        .onDisappear { if verificationProbe.isManualCheck { verificationProbe.stop() } }
        .onChange(of: apiConfig.configUrl) { _, _ in
            if verificationProbe.isManualCheck { verificationProbe.stop() }
        }
        .sheet(isPresented: $showLocalBundleImporter) {
            LocalBundleDocumentPicker { url in
                showLocalBundleImporter = false
                if let url { importLocalBundle(url) }
            }
            .ignoresSafeArea()
        }
    }

    private func importLocalBundle(_ picked: URL) {
        let scoped = picked.startAccessingSecurityScopedResource()
        defer { if scoped { picked.stopAccessingSecurityScopedResource() } }
        do {
            let support = try FileManager.default.url(
                for: .applicationSupportDirectory,
                in: .userDomainMask, appropriateFor: nil, create: true)
            // 落在 MobileSpiderConfig 目录内与凭据 runtime 同根，
            // 备份/迁移按同一棵目录走。
            let dir = support.appendingPathComponent(
                "TVBox/MobileSpiderConfig/LocalBundles", isDirectory: true)
            try FileManager.default.createDirectory(
                at: dir, withIntermediateDirectories: true)
            var name = picked.lastPathComponent
            if !name.lowercased().hasSuffix(".js") {
                name += ".js"
            }
            let destination = dir.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.copyItem(at: picked, to: destination)
            viewModel.vodApiUrl = destination.absoluteString
            viewModel.configNameInput =
                picked.deletingPathExtension().lastPathComponent
            Task {
                await viewModel.loadConfig(presentInspection: true)
                if viewModel.configSuccess {
                    appState.applyLoadedConfigState()
                }
            }
        } catch {
            configSwitchMessage = "本地导入失败：\(error.localizedDescription)"
        }
    }

    private func vodConfigCard(_ config: SavedVodConfig) -> some View {
        let isCurrent = isCurrentVodConfig(config)
        let isSelected = selectedVodConfigIDs.contains(config.id)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 14) {
                Image(systemName: config.compatibility == .incompatible
                    ? "exclamationmark.triangle" : "server.rack")
                    .foregroundColor(AppTheme.primary)
                    .frame(width: 22)

                VStack(alignment: .leading, spacing: 7) {
                    HStack(spacing: 8) {
                        Text(config.name)
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundColor(.primary)
                            .lineLimit(1)
                        if config.isDisabled {
                            Text("已禁用")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundColor(.white)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 3)
                                .background(Capsule().fill(AppTheme.primary))
                        }
                        Text(compatibilityLabel(for: config))
                            .font(.system(size: 10, weight: .bold))
                            .foregroundColor(AppTheme.primary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(Color.primary.opacity(0.08)))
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

                if selectingConfigs {
                    Image(systemName: isSelected
                        ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 22))
                        .foregroundColor(isSelected ? AppTheme.primary : .secondary)
                } else if isCurrent && viewModel.isLoadingConfig {
                    YimiPetalLoadingView(size: 20)
                } else {
                    Toggle("", isOn: Binding(
                        get: { isCurrent },
                        set: { on in
                            // 点播关开关无动作（不能关掉当前源）。
                            if on { requestSwitchVod(config) }
                        }
                    ))
                    .labelsHidden()
                    .tint(AppTheme.primary)
                    .accessibilityLabel("使用 \(config.name)")
                }
            }
            .padding(16)
            .contentShape(Rectangle())
            .onTapGesture {
                if selectingConfigs {
                    toggleVodSelection(config)
                } else if !isCurrent {
                    requestSwitchVod(config)
                }
            }
            .onLongPressGesture {
                if !selectingConfigs {
                    selectingConfigs = true
                    selectedVodConfigIDs = [config.id]
                }
            }
            .accessibilityIdentifier("savedConfig.\(config.id)")

            verificationSummary(for: config)
                .padding(.horizontal, 16).padding(.bottom, 16)
        }
        .glassCard(cornerRadius: 16)
        .disabled(viewModel.isLoadingConfig && !selectingConfigs)
    }

    private func toggleVodSelection(_ config: SavedVodConfig) {
        if selectedVodConfigIDs.contains(config.id) {
            selectedVodConfigIDs.remove(config.id)
        } else {
            selectedVodConfigIDs.insert(config.id)
        }
        if selectedVodConfigIDs.isEmpty {
            selectingConfigs = false
        }
    }

    private func requestSwitchVod(_ config: SavedVodConfig) {
        if config.isDisabled {
            disabledVodConfirm = config
            return
        }
        switchToVodConfig(config)
    }

    private func switchToVodConfig(_ config: SavedVodConfig) {
        configSwitchMessage = nil
        Task {
            await viewModel.loadSavedVodConfig(config)
            if viewModel.configSuccess {
                appState.applyLoadedConfigState()
                configSwitchMessage = "已切换配置，返回首页即可浏览新的内容。"
            }
        }
    }

    // MARK: 直播页签

    private var sortedLiveConfigs: [SavedLiveConfig] {
        viewModel.savedLiveConfigs.sorted { lhs, rhs in
            let lhsCurrent = isCurrentLiveConfig(lhs)
            let rhsCurrent = isCurrentLiveConfig(rhs)
            if lhsCurrent != rhsCurrent { return lhsCurrent }
            return lhs.lastUsedAt > rhs.lastUsedAt
        }
    }

    private func isCurrentLiveConfig(_ config: SavedLiveConfig) -> Bool {
        !viewModel.liveFollowVod
            && ApiConfig.normalizeConfigUrl(viewModel.liveApiUrl)
                == ApiConfig.normalizeConfigUrl(config.url)
    }

    private var liveConfigTab: some View {
        LazyVStack(spacing: 12) {
            // 跟随点播源开关卡（对齐 YMBox，空列表时也显示）。
            HStack(spacing: 14) {
                Image(systemName: "tv")
                    .foregroundColor(AppTheme.primary)
                    .frame(width: 22)
                VStack(alignment: .leading, spacing: 4) {
                    Text("跟随点播源")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(.primary)
                    Text(viewModel.vodApiUrl.isEmpty
                        ? "未配置点播源"
                        : "当前点播源：\(viewModel.currentVodConfigLabel)")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Toggle("", isOn: Binding(
                    get: { viewModel.liveFollowVod },
                    set: { on in
                        // 只有打开才生效；关跟随要选一个直播订阅。
                        if on {
                            Task {
                                await viewModel.followVodForLive()
                                if viewModel.configSuccess {
                                    appState.applyLoadedConfigState()
                                    configSwitchMessage = "直播已跟随点播源"
                                }
                            }
                        }
                    }
                ))
                .labelsHidden()
                .tint(AppTheme.primary)
                .accessibilityLabel("跟随点播源")
            }
            .padding(16)
            .glassCard(cornerRadius: 16)

            if let error = viewModel.configError {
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

            if sortedLiveConfigs.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "tray")
                        .font(.system(size: 28))
                        .foregroundColor(AppTheme.primary.opacity(0.8))
                    Text("暂无直播源")
                        .font(.headline)
                        .foregroundColor(.primary)
                    Text("点击右上角添加直播接口地址。")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 32)
                .glassCard(cornerRadius: 16)
            }

            ForEach(sortedLiveConfigs) { config in
                liveConfigCard(config)
            }
            .glassCard(cornerRadius: 16)
        }
    }

    private func liveConfigCard(_ config: SavedLiveConfig) -> some View {
        let isCurrent = isCurrentLiveConfig(config)
        let isSelected = selectedLiveConfigIDs.contains(config.id)
        return HStack(alignment: .center, spacing: 14) {
            Image(systemName: "tv")
                .foregroundColor(AppTheme.primary)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 8) {
                    Text(config.name)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundColor(.primary)
                        .lineLimit(1)
                    if config.isDisabled {
                        Text("已禁用")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(AppTheme.primary))
                    }
                }
                Text(SensitiveURLRedactor.redact(config.url))
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            if selectingConfigs {
                Image(systemName: isSelected
                    ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 22))
                    .foregroundColor(isSelected ? AppTheme.primary : .secondary)
            } else {
                Toggle("", isOn: Binding(
                    get: { isCurrent },
                    set: { on in
                        if on {
                            requestSwitchLive(config)
                        } else if isCurrent {
                            // 直播关开关 = 回到跟随点播源。
                            Task {
                                await viewModel.followVodForLive()
                                if viewModel.configSuccess {
                                    appState.applyLoadedConfigState()
                                    configSwitchMessage = "直播已跟随点播源"
                                }
                            }
                        }
                    }
                ))
                .labelsHidden()
                .tint(AppTheme.primary)
                .accessibilityLabel("使用 \(config.name)")
            }
        }
        .padding(16)
        .contentShape(Rectangle())
        .glassCard(cornerRadius: 16)
        .onTapGesture {
            if selectingConfigs {
                toggleLiveSelection(config)
            } else if !isCurrent {
                requestSwitchLive(config)
            }
        }
        .onLongPressGesture {
            if !selectingConfigs {
                selectingConfigs = true
                selectedLiveConfigIDs = [config.id]
            }
        }
        .disabled(viewModel.isLoadingConfig && !selectingConfigs)
    }

    private func toggleLiveSelection(_ config: SavedLiveConfig) {
        if selectedLiveConfigIDs.contains(config.id) {
            selectedLiveConfigIDs.remove(config.id)
        } else {
            selectedLiveConfigIDs.insert(config.id)
        }
        if selectedLiveConfigIDs.isEmpty {
            selectingConfigs = false
        }
    }

    private func requestSwitchLive(_ config: SavedLiveConfig) {
        if config.isDisabled {
            disabledLiveConfirm = config
            return
        }
        switchToLiveConfig(config)
    }

    private func switchToLiveConfig(_ config: SavedLiveConfig) {
        configSwitchMessage = nil
        Task {
            await viewModel.loadSavedLiveConfig(config)
            if viewModel.configSuccess {
                appState.applyLoadedConfigState()
                configSwitchMessage = "已切换直播源"
            }
        }
    }

    // MARK: - 主题设置子页（复用 AppearanceSettingsView + 液态玻璃说明）

    private var themeSettingsView: some View {
        ScrollView {
            VStack(spacing: 24) {
                SectionCard(title: "主题模式") {
                    AppearanceSettingsView()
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

    // MARK: - 播放设置子页（画面 / 播放行为）

    private var playbackSettingsView: some View {
        ScrollView {
            VStack(spacing: 24) {
                // 单内核不展示内核行（用户 2026-12-12）。
                SectionCard(title: "画面") {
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
                    SettingsToggleRow(
                        icon: "music.note",
                        title: "音乐播放页",
                        subtitle: "识别为纯音频时自动打开",
                        isOn: $musicAutoOpenPage
                    )
                    Divider().background(Color.primary.opacity(0.1))
                    SettingsSliderRow(
                        icon: "hand.tap",
                        title: "长按倍速",
                        valueText: String(format: "%.1fx", longPressSpeedDraft),
                        draft: $longPressSpeedDraft,
                        range: 1...2,
                        step: 0.5
                    ) {
                        longPressSpeed = longPressSpeedDraft
                    }
                    Divider().background(Color.primary.opacity(0.1))
                }

                SectionCard(title: "缓存与预载") {
                    SettingsToggleRow(
                        icon: "internaldrive",
                        title: "预缓冲到本地文件（Beta）",
                        subtitle: "所有资源落盘缓存（采集/网盘/直链），暂停继续预拉",
                        isOn: $prebufferToFile
                    )
                    Divider().background(Color.primary.opacity(0.1))
                    SettingsRow(
                        icon: "wifi",
                        title: "Wi-Fi 落盘缓存上限",
                        value: AppSettings.prebufferLimitTitle(
                            AppSettings.prebufferLimitOptionsMB.contains(prebufferWifiLimitMB)
                                ? prebufferWifiLimitMB : 2048)
                    ) {
                        showingPicker = .prebufferWifiLimit
                    }
                    Divider().background(Color.primary.opacity(0.1))
                    SettingsRow(
                        icon: "antenna.radiowaves.left.and.right",
                        title: "蜂窝落盘缓存上限",
                        value: AppSettings.prebufferLimitTitle(
                            AppSettings.prebufferLimitOptionsMB.contains(prebufferCellularLimitMB)
                                ? prebufferCellularLimitMB : 1024)
                    ) {
                        showingPicker = .prebufferCellularLimit
                    }
                    Divider().background(Color.primary.opacity(0.1))
                    SettingsToggleRow(
                        icon: "trash",
                        title: "关闭播放器时清空视频缓存",
                        subtitle: "返回退出或彻底关闭 App 时删除全部影视缓存（不含 TMDB/弹幕/图片），切后台不删；切集自动删上一集",
                        isOn: $prebufferClearOnClose
                    )
                    Divider().background(Color.primary.opacity(0.1))
                    Divider().background(Color.primary.opacity(0.1))
                    SettingsToggleRow(
                        icon: "forward.end.alt",
                        title: "预载下一集",
                        subtitle: "剩余 3 分钟时提前解析下一集并预拉片头",
                        isOn: $preloadNextEpisode
                    )
                    Divider().background(Color.primary.opacity(0.1))
                    Divider().background(Color.primary.opacity(0.1))
                    SettingsToggleRow(
                        icon: "rectangle.on.rectangle",
                        title: "拖动时预览画面",
                        subtitle: "已播段缓存帧，未播段 HLS/MP4 抽帧",
                        isOn: $seekPreviewThumbnail
                    )
                    Divider().background(Color.primary.opacity(0.1))
                    SettingsRow(
                        icon: "bolt",
                        title: "进入详情后预加载",
                        value: ["始终开启", "仅 Wi-Fi", "始终关闭"][
                            (0...2).contains(detailPreloadMode) ? detailPreloadMode : 2]
                    ) {
                        showingPicker = .detailPreloadMode
                    }
                    Divider().background(Color.primary.opacity(0.1))
                }

                BadgeSettingsSection()
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 24)
        }
        .themedPageBackground()
        .navigationTitle("播放设置")
        .onAppear {
            skipIntroDraft = Double(skipIntroSeconds)
            skipOutroDraft = Double(skipOutroSeconds)
            longPressSpeedDraft = min(max(longPressSpeed, 1), 2)
            longPressSpeed = longPressSpeedDraft
            // 旧存值 3x/4x 超 AE 上限，钳回 2x 防假档残留。
            if defaultPlaySpeed > 2 { defaultPlaySpeed = 2 }
        }
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }

    // MARK: - 偏好设置子页（语言与布局 / 隐私与交互 / 播放与搜索 / 徽章）

    private var preferenceSettingsView: some View {
        ScrollView {
            VStack(spacing: 24) {
                SectionCard(title: "布局") {
                    SettingsRow(
                        icon: "square.grid.2x2",
                        title: "收藏页布局",
                        value: favoritesColumns == 2 ? "双列" : "三列"
                    ) {
                        showingPicker = .favoritesColumns
                    }
                    Divider().background(Color.primary.opacity(0.1))
                }

                SectionCard(title: "交互") {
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
                    Divider().background(Color.primary.opacity(0.1))
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 16) {
                            Image(systemName: "calendar")
                                .font(.system(size: 16))
                                .foregroundColor(AppTheme.primary)
                                .frame(width: 24)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("全局 EPG 兜底地址")
                                    .font(.body)
                                    .foregroundColor(.primary)
                                Text("直播源自带节目单优先，无结果时用它（XMLTV .xml/.xml.gz 或含 {name} 模板）")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                        }
                        TextField("请输入 EPG 地址", text: $liveEpgGlobalUrl)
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
                }

                SectionCard(title: "弹幕与去广告") {
                    SettingsToggleRow(
                        icon: "forward.end",
                        title: "双击两侧快进快退",
                        subtitle: "关闭后双击任意位置暂停/播放",
                        isOn: $doubleTapSeek
                    )
                    Divider().background(Color.primary.opacity(0.1))
                    SettingsToggleRow(
                        icon: "pip.enter",
                        title: "上滑进后台自动画中画",
                        subtitle: "播放中切到后台自动进入画中画",
                        isOn: $autoPiPBackground
                    )
                    Divider().background(Color.primary.opacity(0.1))
                    SettingsToggleRow(
                        icon: "play.circle",
                        title: "回播放界面自动播放",
                        subtitle: "暂停进后台后回到播放界面自动续播",
                        isOn: $autoResumeForeground
                    )
                    Divider().background(Color.primary.opacity(0.1))
                    SettingsToggleRow(
                        icon: "text.bubble",
                        title: "弹幕开关",
                        subtitle: "与播放器内弹幕开关同步",
                        isOn: $danmakuOn
                    )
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
                    SettingsToggleRow(
                        icon: "shield.lefthalf.filled",
                        title: "去广告",
                        subtitle: "M3U8 净化：播放前剔除广告分片，失败自动直连原地址",
                        isOn: $m3u8Purify
                    )
                    Divider().background(Color.primary.opacity(0.1))
                }


            }
            .padding(.horizontal, 20)
            .padding(.vertical, 24)
        }
        .themedPageBackground()
        .navigationTitle("偏好设置")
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
                            text: "本应用仅为媒体播放工具，不提供、不存储任何影视内容；所有内容均来自用户自行配置的第三方接口，版权归原权利人所有。如有侵权，请联系内容提供方删除。本应用仅供学习交流，请勿用于商业用途，使用者需自行承担使用第三方接口的责任。")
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
        case .prebufferWifiLimit:
            SelectionModal(
                title: "Wi-Fi 缓冲上限",
                icon: "wifi",
                items: AppSettings.prebufferLimitOptionsMB,
                selectedItem: AppSettings.prebufferWifiLimitMB,
                itemTitle: { AppSettings.prebufferLimitTitle($0) },
                onSelect: { limit in
                    prebufferWifiLimitMB = limit
                    showingPicker = .none
                },
                onCancel: { showingPicker = .none }
            )
        case .prebufferCellularLimit:
            SelectionModal(
                title: "蜂窝网络缓冲上限",
                icon: "antenna.radiowaves.left.and.right",
                items: AppSettings.prebufferLimitOptionsMB,
                selectedItem: AppSettings.prebufferCellularLimitMB,
                itemTitle: { AppSettings.prebufferLimitTitle($0) },
                onSelect: { limit in
                    prebufferCellularLimitMB = limit
                    showingPicker = .none
                },
                onCancel: { showingPicker = .none }
            )
        case .detailPreloadMode:
            SelectionModal(
                title: "进入详情后预加载",
                icon: "bolt.fill",
                items: [0, 1, 2],
                selectedItem: AppSettings.detailPreloadMode,
                itemTitle: { ["始终开启", "仅 Wi-Fi", "始终关闭"][$0] },
                onSelect: { mode in
                    detailPreloadMode = mode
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
            if editingApiType == .live {
                Text("支持配置 JSON / m3u / txt 直播源。保存后将使用该直播源，不再跟随点播源。")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if editingApiType == .vod {
                Text("系统会识别配置协议、站点协议和适配情况，并把可用接口加入订阅列表。接口地址只保存在本机。")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("接口名称")
                    .font(.caption)
                    .foregroundColor(.secondary)
                HStack {
                    Image(systemName: "tag")
                        .foregroundColor(.secondary)
                    TextField("选填，留空按地址显示", text: $viewModel.configNameInput)
                        .textFieldStyle(.plain)
                }
                .padding()
                .background(Color.secondary.opacity(0.1))
                .cornerRadius(10)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("链接")
                    .font(.caption)
                    .foregroundColor(.secondary)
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
            if !viewModel.apiHistory.isEmpty {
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
        .navigationTitle(apiFormTitle)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("取消") { cancelApiEditing() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button {
                    saveApiInput()
                } label: {
                    if viewModel.isLoadingConfig {
                        YimiPetalLoadingView(size: 32)
                    } else {
                        Text(editingVodConfig != nil || editingLiveConfig != nil
                            ? "保存" : "加载并使用")
                    }
                }
                .disabled(
                    viewModel.isLoadingConfig
                    || currentApiBinding.wrappedValue
                        .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || (editingApiType == .vod
                        && viewModel.vodApiUrl
                            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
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

    private var apiFormTitle: String {
        if editingVodConfig != nil { return "编辑订阅" }
        if editingLiveConfig != nil { return "编辑直播源" }
        return editingApiType.title
    }

    private func saveApiInput() {
        Task {
            if let config = editingVodConfig {
                await viewModel.updateSavedVodConfig(
                    config,
                    name: viewModel.configNameInput,
                    url: viewModel.vodApiUrl
                )
                if viewModel.configError == nil {
                    appState.applyLoadedConfigState()
                    editingVodConfig = nil
                    showApiInput = false
                }
                return
            }
            if let config = editingLiveConfig {
                await viewModel.updateSavedLiveConfig(
                    config,
                    name: viewModel.configNameInput,
                    url: viewModel.liveApiUrl
                )
                if viewModel.configError == nil {
                    appState.applyLoadedConfigState()
                    editingLiveConfig = nil
                    showApiInput = false
                }
                return
            }
            if editingApiType == .live {
                // 新增直播源保存即启用：关跟随，失败恢复。
                let previousFollow = viewModel.liveFollowVod
                viewModel.liveFollowVod = false
                await viewModel.loadConfig()
                if viewModel.configSuccess {
                    appState.applyLoadedConfigState()
                    showApiInput = false
                } else if viewModel.pendingMultiRepoSelection == nil {
                    viewModel.liveFollowVod = previousFollow
                }
                return
            }
            await viewModel.loadConfig(presentInspection: true)
            if viewModel.configSuccess {
                appState.applyLoadedConfigState()
            }
        }
    }

    private func beginEditingApi(_ type: ApiInputType, host: ApiInputHost = .config) {
        viewModel.dismissConfigInspection()
        configSwitchMessage = nil
        apiInputHost = host
        editingApiType = type
        editingVodConfig = nil
        editingLiveConfig = nil
        originalApiValue = currentApiBinding.wrappedValue
        // 名称回填：当前地址已有订阅则带出其名称，否则留空。
        switch type {
        case .vod:
            viewModel.configNameInput =
                viewModel.selectedSavedVodConfig?.name ?? ""
        case .live:
            viewModel.configNameInput =
                viewModel.selectedSavedLiveConfig?.name ?? ""
        }
        viewModel.configError = nil
        showApiInput = true
    }

    private func beginEditingSavedVod(_ config: SavedVodConfig) {
        viewModel.dismissConfigInspection()
        configSwitchMessage = nil
        apiInputHost = .config
        editingApiType = .vod
        editingVodConfig = config
        editingLiveConfig = nil
        originalApiValue = viewModel.vodApiUrl
        viewModel.vodApiUrl = config.url
        viewModel.configNameInput = config.name
        viewModel.configError = nil
        showApiInput = true
    }

    private func beginEditingSavedLive(_ config: SavedLiveConfig) {
        viewModel.dismissConfigInspection()
        configSwitchMessage = nil
        apiInputHost = .config
        editingApiType = .live
        editingLiveConfig = config
        editingVodConfig = nil
        originalApiValue = viewModel.liveApiUrl
        viewModel.liveApiUrl = config.url
        viewModel.configNameInput = config.name
        viewModel.configError = nil
        showApiInput = true
    }

    private func cancelApiEditing() {
        viewModel.dismissConfigInspection()
        viewModel.cancelPendingMultiRepoSelection()
        currentApiBinding.wrappedValue = originalApiValue
        editingVodConfig = nil
        editingLiveConfig = nil
        viewModel.configError = nil
        showApiInput = false
    }

    // MARK: - 源选择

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
                            Task { await verificationProbe.check(configURL: config.url, sources: apiConfig.sourceBeanList, manual: true) }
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




/// 本地导入用 UIKit 文档选择器：SwiftUI fileImporter 在本页真机点选无反应
/// （与 YMMusic 相同 UTType 列表仍复现），UIDocumentPicker 以 .data 打开。
struct LocalBundleDocumentPicker: UIViewControllerRepresentable {
    let onPick: (URL?) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick) }
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(
            forOpeningContentTypes: [.data], asCopy: true)
        picker.delegate = context.coordinator
        picker.allowsMultipleSelection = false
        return picker
    }
    func updateUIViewController(
        _ controller: UIDocumentPickerViewController, context: Context) {}
    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: (URL?) -> Void
        init(onPick: @escaping (URL?) -> Void) { self.onPick = onPick }
        func documentPicker(
            _ controller: UIDocumentPickerViewController,
            didPickDocumentsAt urls: [URL]) { onPick(urls.first) }
        func documentPickerWasCancelled(
            _ controller: UIDocumentPickerViewController) { onPick(nil) }
    }
}
