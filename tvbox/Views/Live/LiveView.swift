import SwiftUI
import AVKit
import AVFoundation
#if os(macOS)
import AppKit
#endif

/// 直播页 - 对齐 Android LivePlayActivity / LiveScreens：
/// 竖屏为 16:9 预览播放区 + 频道信息 + 可折叠分组频道列表，
/// 全屏为纯黑播放 + 返回/节目单/直播设置角钮；背景为主题流光。
struct LiveView: View {
    /// 退出直播回调（iOS 用于返回首页并显示底栏）。
    var onExit: (() -> Void)? = nil
    @StateObject private var viewModel = LiveViewModel()
    @EnvironmentObject var appState: AppState
    @AppStorage(AppTheme.seedColorStorageKey) private var seedColorHex: String = AppTheme.defaultSeedColorHex
    @AppStorage(HawkConfig.PLAY_TYPE_LIVE) private var livePlayTypeRaw = -1
    @AppStorage(HawkConfig.LIVE_SHOW_TIME) private var showTime = false
    @AppStorage(HawkConfig.LIVE_SHOW_SPEED) private var showSpeed = false
    @AppStorage(HawkConfig.LIVE_REVERSE) private var reverseChannel = false
    @AppStorage(HawkConfig.LIVE_CROSS_GROUP) private var crossGroup = false
    @AppStorage(HawkConfig.LIVE_SCALE) private var liveScale = 0

    @State private var avPlayer: AVPlayer?
    @State private var isFullScreen = false
    @State private var showEpgSheet = false
    @State private var showSettingsSheet = false
    @State private var passwordTarget: LiveChannelGroup?
    @State private var passwordText = ""
    @State private var passwordError = false
    @State private var allSourcesFailed = false
    @State private var reloadToken = 0
    /// 换台防抖：连续滑动 350ms 内只认一次，旧 load
    /// 没取消完不叠新 load。
    @State private var lastChannelSwitchAt = Date.distantPast
    @State private var failedSourceIndices: Set<Int> = []
    @State private var trackedChannelId: String = ""
    @State private var itemStatusObserver: NSKeyValueObservation?
    @State private var playbackFailedObserver: NSObjectProtocol?
    @State private var playbackStalledObserver: NSObjectProtocol?
    @State private var timeoutTask: Task<Void, Never>?
    @State private var playbackStarted = false
    @State private var nowText = ""
    /// 直播网速文案（系统内核 accessLog / AE 遥测回调）。
    @State private var liveSpeedText = "0B/s"
    // 本地 DVR（学 Arcane）：暂停回拖/落后提示/回直播。
    // AE 控制器由本页持有并传 sharedController，轮询读
    // 窗口，不订阅其 @Published 防整页逐 tick 重渲染。
    @State private var aeController = AetherPlayerSessionController()
    @State private var livePaused = false
    @State private var dvrWindowStart: Double = 0
    @State private var dvrEdge: Double = 0
    @State private var dvrCurrent: Double = 0
    @State private var dvrScrubValue: Double? = nil
    private let speedTimer = Timer.publish(
        every: 1, on: .main, in: .common).autoconnect()
    @State private var overlayVisible = true
    @State private var autoSwitchCount = 0
    /// 原生分页换台当前页（0/1/2，1 为中间页）：滑到边页触发换台后复位。
    @State private var livePage = 1
    @State private var livePageResetting = false
    private let clockTimer = Timer.publish(every: 30, on: .main, in: .common).autoconnect()
    @State private var playerTimeControlObserver: NSKeyValueObservation?
    @Environment(\.pageIsActive) private var pageIsActive
    @Environment(\.scenePhase) private var scenePhase
    #if os(macOS)
    @State private var sleepPreventionOwner = UUID()
    #endif

    private var selectedEngine: PlayerEngine {
        // 直播默认系统内核：AE 直播 load 后 3 秒
        // 异常退出多次（DVR/探针收紧均未解，用户
        // 2026-12-16）；直播多为 HLS，AVPlayer
        // 原生更稳。存值由 SettingsViewModel 一次性
        // 迁移落盘 system，这里直读存值——不能走
        // fromStoredValue，它按点播可用列表把 system
        // 迁回 AE。用户在直播设置显式选 AE 仍走 AE。
        if PlayerEngine.isAetherAvailable {
            return livePlayTypeRaw == PlayerEngine.aether.rawValue
                ? .aether : .system
        }
        return PlayerEngine.fromStoredValue(livePlayTypeRaw)
    }

    var body: some View {
        let _ = seedColorHex
        ZStack {
            if isFullScreen {
                Color.black.ignoresSafeArea()
            } else {
                FlowingLightBackground(
                    paused: showEpgSheet || showSettingsSheet)
            }

            Group {
            if viewModel.channelGroups.isEmpty {
                if ApiConfig.shared.isLoaded {
                    emptyState
                } else {
                    YimiPetalLoadingView(size: 32)
                        .controlSize(.large)
                }
            } else {
                readyContent
            }
            }
            .environment(\.pageIsActive,
                         !showEpgSheet && !showSettingsSheet)
        }
        #if os(iOS)
        .navigationBarHidden(true)
        .toolbar(.hidden, for: .navigationBar)
        .toolbar(.hidden, for: .tabBar)
        #endif
        .enableSwipeBack()
        .onAppear {
            viewModel.loadChannels()
            updateClock()
        }
        .onReceive(clockTimer) { _ in if pageIsActive, scenePhase == .active { updateClock() } }
        .onReceive(speedTimer) { _ in if pageIsActive, scenePhase == .active { updateLiveSpeed(); updateDvrState() } }
        .onChange(of: viewModel.currentChannel?.currentUrl) { _, newValue in
            playbackStarted = false
            resetDvrState()
            scheduleTimeoutSwitch()
            if selectedEngine == .system {
                playChannel(url: newValue)
            } else {
                cleanupPlayer()
            }
        }
        .onChange(of: viewModel.currentChannel?.id) { _, _ in
            resetFailureTracking(for: viewModel.currentChannel)
        }
        .onChange(of: selectedEngine) { _, _ in
            resetDvrState()
            if selectedEngine == .system {
                playChannel(url: viewModel.currentChannel?.currentUrl)
            } else {
                cleanupPlayer()
            }
        }
        .onChange(of: isFullScreen) { _, full in
            // 直播全屏强制横屏、退出恢复竖屏：旧版只改
            // 布局不转屏，直播不能横屏（用户 2026-12-15）。
            #if os(iOS)
            if full {
                PlayerOrientation.beginExplicitPlaybackEntry()
                PlayerOrientation.allowLandscape()
                PlayerOrientation.markEntrySettled()
            } else {
                PlayerOrientation.restore(force: true)
            }
            #endif
        }
        .onDisappear {
            cleanupPlayer()
            #if os(iOS)
            if isFullScreen {
                PlayerOrientation.restore(force: true)
            }
            #endif
            #if os(macOS)
            appState.exitPlayerFullScreen()
            #endif
        }
        .sheet(isPresented: $showEpgSheet) { epgSheet }
        .sheet(isPresented: $showSettingsSheet) { settingsSheet }
        .alert("请输入密码", isPresented: passwordAlertBinding) {
            SecureField("频道分组密码", text: $passwordText)
            Button("确定") { confirmPassword() }
            Button("取消", role: .cancel) { passwordTarget = nil }
        } message: {
            if passwordError { Text("密码错误") }
        }
    }

    private var passwordAlertBinding: Binding<Bool> {
        Binding(
            get: { passwordTarget != nil },
            set: { if !$0 { passwordTarget = nil } }
        )
    }

    private func confirmPassword() {
        guard let group = passwordTarget else { return }
        if viewModel.unlock(group: group, password: passwordText.trimmingCharacters(in: .whitespaces)) {
            passwordTarget = nil
            passwordError = false
        } else {
            passwordError = true
        }
        passwordText = ""
    }

    // MARK: - 空状态（对齐 Android：暂无直播频道,请检查直播配置 + 重试）

    private var emptyState: some View {
        VStack(spacing: 16) {
            HStack {
                backButton
                Spacer()
            }
            .padding(.horizontal, 16)
            Spacer()
            Image(systemName: "tv.slash")
                .font(.system(size: 48))
                .foregroundColor(.secondary)
            Text("暂无直播频道,请检查直播配置")
                .font(.system(size: 15))
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            Button("重试") {
                Task {
                    let vod = ApiConfig.shared.configUrl
                    let live = ApiConfig.shared.liveConfigUrl
                    if !vod.isEmpty {
                        try? await ApiConfig.shared.loadConfigs(vodApiUrl: vod, liveApiUrl: live)
                    }
                    viewModel.loadChannels()
                }
            }
            .font(.system(size: 15, weight: .semibold))
            .foregroundColor(.white)
            .padding(.horizontal, 28)
            .padding(.vertical, 10)
            .background(AppTheme.primary)
            .clipShape(Capsule())
            Spacer()
        }
        .padding(.top, 18)
    }

    // MARK: - 就绪内容

    private var readyContent: some View {
        GeometryReader { geometry in
            let previewHeight = min(
                max(geometry.size.width * 9 / 16, 150),
                max(150, geometry.size.height / 2)
            )
            VStack(spacing: 0) {
                playerArea
                    .frame(height: isFullScreen ? geometry.size.height : previewHeight)
                if !isFullScreen {
                    channelInfoSection
                    channelListSection
                }
            }
        }
    }

    private var playerArea: some View {
        ZStack {
            Color.black
            playerSurface
                .modifier(LiveScaleModifier(scale: liveScale))
            #if os(iOS)
            // 上下滑动换频道（用户 2026-12-15）：上滑下一台、
            // 下滑上一台，换台反转设置取反。透明层接手势，
            // 播放面不重建；单击全屏/OSD 走外层 onTapGesture。
            // 单击/长按同挂此层（控制按钮之下）：祖先
            // onTapGesture 在 iPad 取消 SwiftUI 按钮按压
            // （2026-12-19 点播面实证），按钮天然优先。
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture {
                    // 非全屏单击进全屏；全屏单击切换 OSD（对齐 Android）。
                    withAnimation(.easeInOut(duration: 0.2)) {
                        if isFullScreen {
                            overlayVisible.toggle()
                        } else {
                            isFullScreen = true
                            overlayVisible = true
                        }
                    }
                }
                .onLongPressGesture {
                    showSettingsSheet = true
                }
                .simultaneousGesture(
                    DragGesture(minimumDistance: 40)
                        .onEnded { value in
                            let dy = value.translation.height
                            let dx = value.translation.width
                            guard abs(dy) > 60,
                                  abs(dy) > abs(dx) * 1.5 else { return }
                            guard Date().timeIntervalSince(
                                lastChannelSwitchAt) > 0.35 else { return }
                            lastChannelSwitchAt = Date()
                            HapticManager.shared.lightImpact()
                            let goNext = dy < 0
                            if goNext != reverseChannel {
                                viewModel.nextChannel(
                                    crossGroup: crossGroup)
                            } else {
                                viewModel.previousChannel(
                                    crossGroup: crossGroup)
                            }
                        }
                )
            #endif
            if allSourcesFailed {
                VStack(spacing: 12) {
                    Text("播放失败")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(.white)
                    Button("重试") {
                        resetFailureTracking(for: viewModel.currentChannel)
                        reloadToken += 1
                        if selectedEngine == .system {
                            playChannel(url: viewModel.currentChannel?.currentUrl)
                        }
                    }
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 22)
                    .padding(.vertical, 8)
                    .background(AppTheme.primary)
                    .clipShape(Capsule())
                }
            }
            VStack {
                HStack(alignment: .top) {
                    backButton
                    Spacer()
                    cornerButtons
                }
                .opacity(!isFullScreen || overlayVisible ? 1 : 0)
                Spacer()
                dvrBar
                    .opacity(!isFullScreen || overlayVisible ? 1 : 0)
                HStack {
                    if showSpeed {
                        Text(liveSpeedText)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Color.black.opacity(0.4))
                            .clipShape(Capsule())
                    }
                    Spacer()
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) { isFullScreen.toggle() }
                        #if os(macOS)
                        toggleWindowFullScreen()
                        #endif
                    } label: {
                        Image(systemName: isFullScreen
                              ? "arrow.down.right.and.arrow.up.left"
                              : "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(width: 34, height: 34)
                            .background(Color.black.opacity(0.4))
                            .clipShape(Circle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(8)
        }
        .clipped()
        #if os(macOS)
        .simultaneousGesture(channelSwipeGesture)
        .onTapGesture {
            withAnimation(.easeInOut(duration: 0.2)) {
                if isFullScreen {
                    overlayVisible.toggle()
                } else {
                    isFullScreen = true
                    overlayVisible = true
                }
            }
        }
        .onLongPressGesture {
            showSettingsSheet = true
        }
        #endif
    }

    @ViewBuilder
    private var playerSurface: some View {
        let url = viewModel.currentChannel?.currentUrl ?? ""
        if selectedEngine == .aether {
            if !url.isEmpty {
                AetherPlayerContentView(
                    urlString: url,
                    headers: ["User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"],
                    isLive: true,
                    onProgressChanged: { seconds, _ in
                        if seconds > 0 {
                            playbackStarted = true
                            autoSwitchCount = 0
                        }
                    },
                    sharedController: aeController,
                    onPlaybackFailed: { handlePlaybackFailure() },
                    onNetSpeedChanged: { liveSpeedText = $0 },
                    interactive: false
                )
                // 不按频道重建播放面：连续快速换台时旧
                // 引擎 teardown 与新 load 竞态会崩/被杀
                // （用户 2026-12-16 连换 9 台后异常退出）。
                // 同一会话 onChange(url) 换 load 即可。
                .id("ae-live-\(reloadToken)")
            }
        } else if let player = avPlayer {
            PlatformVideoPlayer(player: player)
        }
    }

    #if os(macOS)
    /// 横滑换台（Android onHorizontalFling；换台反转取反方向）。
    /// iOS 已换原生分页滚动（见 playerArea），此手势仅 macOS。
    private var channelSwipeGesture: some Gesture {
        DragGesture(minimumDistance: 60)
            .onEnded { value in
                let dx = value.translation.width
                let dy = value.translation.height
                guard abs(dx) > 60, abs(dx) > abs(dy) * 1.5 else { return }
                // 右滑下一台、左滑上一台（对齐 Android；换台反转只影响自动切台）。
                let goNext = dx > 0
                HapticManager.shared.lightImpact()
                if goNext {
                    viewModel.nextChannel(crossGroup: crossGroup)
                } else {
                    viewModel.previousChannel(crossGroup: crossGroup)
                }
            }
    }
    #endif

    private var backButton: some View {
        Button {
            HapticManager.shared.lightImpact()
            if isFullScreen {
                withAnimation(.easeInOut(duration: 0.2)) { isFullScreen = false }
            } else {
                onExit?()
            }
        } label: {
            Image(systemName: "chevron.left")
                .font(.system(size: 15, weight: .bold))
                .foregroundColor(.white)
                .frame(width: 34, height: 34)
                .background(Color.black.opacity(0.4))
                .clipShape(Circle())
        }
        .buttonStyle(.plain)
    }

    /// 右上角节目单 / 直播设置角钮（34 圆、黑 0.4 底、图标 20，对齐 Android）。
    private var cornerButtons: some View {
        HStack(spacing: 8) {
            cornerButton(icon: "calendar") { showEpgSheet = true }
            cornerButton(icon: "gearshape.fill") { showSettingsSheet = true }
        }
    }

    private func cornerButton(icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 17))
                .foregroundColor(.white)
                .frame(width: 34, height: 34)
                .background(Color.black.opacity(0.4))
                .clipShape(Circle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - 频道信息（对齐 Android ChannelInfoSection）

    @ViewBuilder
    private var channelInfoSection: some View {
        if let channel = viewModel.currentChannel {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    Text("\(channel.channelNum)")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundColor(AppTheme.primary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(AppTheme.primary.opacity(0.18))
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                    Text(channel.channelName)
                        .font(.system(size: 22, weight: .bold))
                        .lineLimit(1)
                    Spacer()
                    Text("直播中")
                        .font(.system(size: 12))
                        .foregroundColor(AppTheme.primary)
                    if channel.sourceNum > 0 {
                        Text("线路\(channel.sourceIndex + 1)/\(channel.sourceNum)")
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                    }
                }
                Spacer().frame(height: 6)
                Text(epgLine(viewModel.currentEpg, fallback: fallbackEpgLine))
                    .font(.system(size: 13))
                    .lineLimit(1)
                Spacer().frame(height: 2)
                Text(epgLine(viewModel.nextEpg, fallback: viewModel.currentEpg == nil ? "暂无节目预告信息" : ""))
                    .font(.system(size: 13))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                if showTime, !nowText.isEmpty {
                    Spacer().frame(height: 2)
                    Text(nowText)
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
    }

    /// 无 EPG 数据时伪造整点时段（对齐 Android 信息区）。
    private var fallbackEpgLine: String {
        let hour = Calendar.current.component(.hour, from: Date())
        return String(format: "%02d:00-%02d:00  精彩节目", hour, (hour + 1) % 24)
    }

    private func epgLine(_ epg: Epginfo?, fallback: String) -> String {
        guard let epg else { return fallback }
        return "\(epg.startTime)-\(epg.endTime)  \(epg.title)"
    }

    /// 系统内核网速：accessLog observedBitrate（bps）换算；
    /// AE 内核走 onNetSpeedChanged 遥测回调，这里不覆盖。
    private func updateLiveSpeed() {
        guard showSpeed, selectedEngine == .system else { return }
        if let event = avPlayer?.currentItem?.accessLog()?
            .events.last, event.observedBitrate > 0 {
            liveSpeedText = NetSpeedFormat.display(
                bytesPerSecond: event.observedBitrate / 8)
        } else {
            liveSpeedText = "0B/s"
        }
    }


    // MARK: - 本地 DVR（学 Arcane：回到直播/落后提示/窗内回拖）

    private var dvrLagSeconds: Double {
        LiveDvrMath.lag(edge: dvrEdge, current: dvrCurrent)
    }

    /// 窗口够宽才给拖动条；源不支持回看（窗口≈0）
    /// 只显暂停钮，不放假拖动条。
    private var dvrSeekable: Bool {
        LiveDvrMath.isSeekable(
                start: dvrWindowStart, edge: dvrEdge)
    }

    private func resetDvrState() {
        livePaused = false
        dvrWindowStart = 0
        dvrEdge = 0
        dvrCurrent = 0
        dvrScrubValue = nil
    }

    /// 1s 轮询窗口：系统核读 seekableTimeRanges，
    /// AE 读控制器窗口；暂停超窗（窗口滑过当前位置）
    /// 自动跳直播边缘（Arcane 口径）。
    private func updateDvrState() {
        guard playbackStarted, dvrScrubValue == nil else { return }
        switch selectedEngine {
        case .system:
            guard let item = avPlayer?.currentItem,
                  let range = item.seekableTimeRanges.last?
                      .timeRangeValue else { return }
            let start = range.start.seconds
            let edge = (range.start + range.duration).seconds
            let current = avPlayer?.currentTime().seconds ?? dvrCurrent
            guard start.isFinite, edge.isFinite,
                  current.isFinite else { return }
            dvrWindowStart = start
            dvrEdge = edge
            dvrCurrent = current
        case .aether:
            dvrWindowStart = aeController.liveWindowStartSeconds
            dvrEdge = aeController.liveEdgeSeconds
            dvrCurrent = aeController.currentTimeSeconds
        }
        guard dvrWindowStart.isFinite, dvrEdge.isFinite,
              dvrCurrent.isFinite else { return }
        if LiveDvrMath.shouldJumpToEdge(
            current: dvrCurrent, start: dvrWindowStart) {
            CrashLogStore.breadcrumb(
                "直播DVR超窗跳边缘 当前\(Int(dvrCurrent))s 窗口起\(Int(dvrWindowStart))s")
            jumpToLiveEdge()
        }
    }

    private func toggleLivePause() {
        HapticManager.shared.lightImpact()
        livePaused.toggle()
        switch selectedEngine {
        case .system:
            if livePaused { avPlayer?.pause() } else { avPlayer?.play() }
        case .aether:
            aeController.togglePlayback()
        }
    }

    private func dvrSeek(to seconds: Double) {
        let target = LiveDvrMath.clampSeek(
            seconds, start: dvrWindowStart, edge: dvrEdge)
        dvrCurrent = target
        switch selectedEngine {
        case .system:
            avPlayer?.seek(
                to: CMTime(seconds: target, preferredTimescale: 600),
                toleranceBefore: CMTime(seconds: 1, preferredTimescale: 600),
                toleranceAfter: CMTime(seconds: 1, preferredTimescale: 600))
        case .aether:
            aeController.liveSeek(to: target)
        }
    }

    private func jumpToLiveEdge() {
        livePaused = false
        switch selectedEngine {
        case .system:
            dvrSeek(to: dvrEdge)
            avPlayer?.play()
        case .aether:
            aeController.jumpToLiveEdge()
        }
        dvrCurrent = max(dvrWindowStart, dvrEdge - 2)
    }

    @ViewBuilder
    private var dvrBar: some View {
        if playbackStarted {
            HStack(spacing: 10) {
                Button { toggleLivePause() } label: {
                    Image(systemName: livePaused
                          ? "play.fill" : "pause.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(.white)
                        .frame(width: 32, height: 32)
                        .background(Color.black.opacity(0.4))
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                if dvrSeekable {
                    Slider(
                        value: Binding(
                            get: { dvrScrubValue ?? dvrCurrent },
                            set: { dvrScrubValue = $0 }),
                        in: dvrWindowStart...max(dvrWindowStart + 1, dvrEdge)
                    ) { editing in
                        if editing {
                            dvrScrubValue = dvrCurrent
                        } else if let value = dvrScrubValue {
                            dvrSeek(to: value)
                            dvrScrubValue = nil
                        }
                    }
                    .tint(AppTheme.primary)
                } else {
                    Spacer()
                }
                if dvrLagSeconds > 10 || livePaused {
                    Text(livePaused && dvrLagSeconds <= 10
                         ? "已暂停"
                         : "落后\(LiveDvrMath.lagText(dvrLagSeconds))")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.black.opacity(0.4))
                        .clipShape(Capsule())
                    Button { jumpToLiveEdge() } label: {
                        Text("回到直播")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(AppTheme.primary)
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                } else {
                    HStack(spacing: 4) {
                        Circle().fill(Color.red)
                            .frame(width: 6, height: 6)
                        Text("直播中")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(.white)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.black.opacity(0.4))
                    .clipShape(Capsule())
                }
            }
            .padding(.horizontal, 4)
            .padding(.bottom, 6)
        }
    }

    private func updateClock() {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        nowText = formatter.string(from: Date())
    }

    // MARK: - 频道列表（可折叠分组，对齐 Android ChannelListSection）

    private var channelListSection: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(viewModel.channelGroups) { group in
                        groupHeaderRow(group)
                        if viewModel.isExpanded(group.groupIndex),
                           !viewModel.needsPassword(group) {
                            ForEach(group.channels) { channel in
                                channelRow(group: group, channel: channel)
                                    .id(channel.id)
                            }
                        }
                    }
                }
                .padding(.bottom, 24)
            }
            .onAppear { scrollToCurrent(proxy) }
            .onChange(of: viewModel.currentChannel?.id) { _, _ in scrollToCurrent(proxy) }
        }
    }

    private func scrollToCurrent(_ proxy: ScrollViewProxy) {
        guard let id = viewModel.currentChannel?.id else { return }
        withAnimation(.easeInOut(duration: 0.25)) {
            proxy.scrollTo(id, anchor: .center)
        }
    }

    private func groupHeaderRow(_ group: LiveChannelGroup) -> some View {
        Button {
            if viewModel.needsPassword(group) {
                passwordError = false
                passwordTarget = group
            } else {
                withAnimation(.easeInOut(duration: 0.2)) {
                    viewModel.toggleGroup(group.groupIndex)
                }
            }
        } label: {
            HStack(spacing: 6) {
                Text(group.groupName)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(.primary)
                Spacer()
                if viewModel.needsPassword(group) {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 13))
                        .foregroundColor(.secondary)
                }
                Image(systemName: "chevron.right")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.secondary)
                    .rotationEffect(.degrees(viewModel.isExpanded(group.groupIndex) ? 90 : 0))
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func channelRow(group: LiveChannelGroup, channel: LiveChannelItem) -> some View {
        let selected = group.groupIndex == viewModel.selectedGroupIndex
            && channel.channelIndex == viewModel.selectedChannelIndex
        return Button {
            guard !selected else { return }
            HapticManager.shared.lightImpact()
            viewModel.selectChannel(
                groupIndex: group.groupIndex,
                channelIndex: channel.channelIndex
            )
        } label: {
            HStack(spacing: 8) {
                Text("\(channel.channelNum)")
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                    .frame(width: 36, alignment: .leading)
                Text(channel.channelName)
                    .font(.system(size: 15, weight: selected ? .bold : .regular))
                    .foregroundColor(selected ? AppTheme.primary : .primary)
                    .lineLimit(1)
                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
            .background(selected ? AppTheme.primary.opacity(0.12) : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - 节目单弹层（对齐 Android EpgSheet）

    private var epgSheet: some View {
        NavigationStack {
            Group {
                if viewModel.epgList.isEmpty {
                    VStack(spacing: 12) {
                        if viewModel.isEpgLoading {
                            YimiPetalLoadingView(size: 32)
                        }
                        Text("暂无节目单")
                            .font(.system(size: 15))
                            .foregroundColor(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(viewModel.epgList) { item in
                                HStack(spacing: 12) {
                                    Text("\(item.startTime)-\(item.endTime)")
                                        .font(.system(size: 13))
                                        .foregroundColor(.secondary)
                                    Text(item.title)
                                        .font(.system(size: 14, weight: item.isLive ? .bold : .regular))
                                        .foregroundColor(item.isLive ? .primary : .secondary)
                                        .lineLimit(1)
                                    Spacer()
                                    if item.isLive {
                                        Text("正在播出")
                                            .font(.system(size: 12))
                                            .foregroundColor(AppTheme.primary)
                                    }
                                }
                                .padding(.horizontal, 16)
                                .padding(.vertical, 10)
                            }
                        }
                        .padding(.bottom, 16)
                    }
                }
            }
            .navigationTitle(epgSheetTitle)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { showEpgSheet = false } label: { GlassToolbarText(title: "关闭") }.buttonStyle(.plain)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private var epgSheetTitle: String {
        let name = viewModel.currentChannel?.channelName ?? ""
        return name.isEmpty ? "节目单" : "节目单 · \(name)"
    }

    // MARK: - 直播设置弹层（对齐 Android 七组，能接通的接通）

    private var settingsSheet: some View {
        NavigationStack {
            List {
                if let channel = viewModel.currentChannel, channel.sourceNum > 1 {
                    Section("线路选择") {
                        ForEach(Array(channel.sourceNames.enumerated()), id: \.offset) { index, name in
                            settingRow(title: name, selected: index == channel.sourceIndex) {
                                resetFailureTracking(for: viewModel.currentChannel)
                                viewModel.selectSource(index)
                            }
                        }
                    }
                }
                Section("画面比例") {
                    ForEach(Array(["默认", "16:9", "4:3", "填充", "原始", "裁剪"].enumerated()), id: \.offset) { index, name in
                        settingRow(title: name, selected: index == liveScale) {
                            liveScale = index
                        }
                    }
                }
                Section("播放内核") {
                    // 直播 iOS 可选系统内核（默认）/AE；
                    // macOS 系统内核。
                    ForEach(PlayerEngine.isAetherAvailable
                        ? [PlayerEngine.system, .aether]
                        : PlayerEngine.availableEngines) { engine in
                        settingRow(title: engine.title, selected: selectedEngine == engine) {
                            livePlayTypeRaw = engine.rawValue
                        }
                    }
                }
                Section("超时换源") {
                    ForEach([5, 10, 15, 20, 25, 30], id: \.self) { seconds in
                        settingRow(
                            title: "\(seconds)s",
                            selected: seconds == timeoutSeconds
                        ) {
                            UserDefaults.standard.set(seconds, forKey: HawkConfig.LIVE_TIMEOUT)
                        }
                    }
                }
                Section("偏好设置") {
                    Toggle("显示时间", isOn: $showTime)
                    Toggle("显示网速", isOn: $showSpeed)
                    Toggle("换台反转", isOn: $reverseChannel)
                    Toggle("跨选分类", isOn: $crossGroup)
                }
            }
            .navigationTitle("直播设置")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { showSettingsSheet = false } label: { GlassToolbarText(title: "关闭") }.buttonStyle(.plain)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private var timeoutSeconds: Int {
        let stored = UserDefaults.standard.integer(forKey: HawkConfig.LIVE_TIMEOUT)
        return [5, 10, 15, 20, 25, 30].contains(stored) ? stored : 10
    }

    private func settingRow(title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(title)
                    .foregroundColor(.primary)
                Spacer()
                if selected {
                    Image(systemName: "checkmark")
                        .foregroundColor(AppTheme.primary)
                }
            }
        }
    }

    // MARK: - 系统内核播放

    private func playChannel(url: String?) {
        guard let urlStr = url, let url = URL(string: urlStr) else {
            handlePlaybackFailure()
            return
        }
        cleanupPlayer()
        CrashLogStore.breadcrumb("直播系统内核play")
        let headers: [String: String] = [
            "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"
        ]
        let asset = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
        let playerItem = AVPlayerItem(asset: asset)
        playerItem.preferredForwardBufferDuration = 3
        playerItem.canUseNetworkResourcesForLiveStreamingWhilePaused = true
        observePlaybackFailure(for: playerItem)
        let newPlayer = AVPlayer(playerItem: playerItem)
        playerTimeControlObserver = newPlayer.observe(\.timeControlStatus, options: [.initial, .new]) { player, _ in
            let isPlaying = player.timeControlStatus == .playing
            DispatchQueue.main.async {
                if isPlaying { playbackStarted = true }
                #if os(macOS)
                PlaybackSleepPreventer.shared.setPlaybackActive(isPlaying, owner: sleepPreventionOwner)
                #endif
            }
        }
        newPlayer.play()
        avPlayer = newPlayer
    }

    private func cleanupPlayer() {
        playerTimeControlObserver?.invalidate()
        playerTimeControlObserver = nil
        #if os(macOS)
        PlaybackSleepPreventer.shared.end(owner: sleepPreventionOwner)
        #endif
        if let observer = playbackFailedObserver {
            NotificationCenter.default.removeObserver(observer)
            playbackFailedObserver = nil
        }
        if let observer = playbackStalledObserver {
            NotificationCenter.default.removeObserver(observer)
            playbackStalledObserver = nil
        }
        itemStatusObserver = nil
        avPlayer?.pause()
        avPlayer?.replaceCurrentItem(with: nil)
        avPlayer = nil
    }

    private func observePlaybackFailure(for item: AVPlayerItem) {
        itemStatusObserver = item.observe(\.status, options: [.new]) { observedItem, _ in
            if observedItem.status == .failed {
                DispatchQueue.main.async { handlePlaybackFailure() }
            }
        }
        playbackFailedObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main
        ) { _ in handlePlaybackFailure() }
        playbackStalledObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemPlaybackStalled, object: item, queue: .main
        ) { _ in
            // 暂停/回拖 DVR 期间的 stall 不是源失败，
            // 不触发自动切线。
            guard !livePaused, dvrLagSeconds <= 10 else { return }
            handlePlaybackFailure()
        }
    }

    /// 超时换源：切台/切线后超时仍未起播则自动换下一条线路。
    private func scheduleTimeoutSwitch() {
        timeoutTask?.cancel()
        let seconds = timeoutSeconds
        timeoutTask = Task { [weak viewModel] in
            try? await Task.sleep(nanoseconds: UInt64(seconds) * 1_000_000_000)
            guard !Task.isCancelled, !playbackStarted, !livePaused,
                  viewModel?.currentChannel != nil else { return }
            handlePlaybackFailure()
        }
    }

    // MARK: - 失败自动切线

    private func resetFailureTracking(for channel: LiveChannelItem?) {
        failedSourceIndices = []
        trackedChannelId = channel?.id ?? ""
        allSourcesFailed = false
    }

    private func handlePlaybackFailure() {
        guard let channel = viewModel.currentChannel else { return }
        if trackedChannelId != channel.id {
            resetFailureTracking(for: channel)
        }
        let failedIndex = channel.sourceIndex
        guard !failedSourceIndices.contains(failedIndex) else { return }
        failedSourceIndices.insert(failedIndex)
        guard failedSourceIndices.count < channel.sourceNum else {
            autoMoveToNextChannel()
            return
        }
        for _ in 0..<channel.sourceNum {
            viewModel.switchSource()
            if let next = viewModel.currentChannel?.sourceIndex,
               !failedSourceIndices.contains(next) {
                return
            }
        }
        autoMoveToNextChannel()
    }

    /// 全部线路失败后自动切台（换台反转开则上一台；连切 20 台仍失败才停住报错）。
    private func autoMoveToNextChannel() {
        autoSwitchCount += 1
        guard autoSwitchCount <= 20 else {
            allSourcesFailed = true
            return
        }
        if reverseChannel {
            viewModel.previousChannel(crossGroup: crossGroup)
        } else {
            viewModel.nextChannel(crossGroup: crossGroup)
        }
    }

    #if os(macOS)
    private func toggleWindowFullScreen() {
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow else { return }
        if !window.styleMask.contains(.fullScreen) {
            appState.enterPlayerFullScreen()
        }
        window.toggleFullScreen(nil)
    }
    #else
    private func toggleWindowFullScreen() {}
    #endif
}


/// 直播画面比例：默认/16:9/4:3 按比例居中，填充/裁剪放大铺满，原始不缩放。
private struct LiveScaleModifier: ViewModifier {
    let scale: Int

    func body(content: Content) -> some View {
        switch scale {
        case 1:
            content.aspectRatio(16 / 9, contentMode: .fit)
        case 2:
            content.aspectRatio(4 / 3, contentMode: .fit)
        case 3, 5:
            content.scaleEffect(1.25).clipped()
        default:
            content
        }
    }
}

/// 直播 DVR 纯计算（窗口/落后/超窗判定），供单测。
enum LiveDvrMath {
    /// 窗口至少 30 秒才算可回拖。
    static func isSeekable(start: Double, edge: Double) -> Bool {
        start.isFinite && edge.isFinite && edge - start >= 30
    }

    static func lag(edge: Double, current: Double) -> Double {
        guard edge.isFinite, current.isFinite else { return 0 }
        return max(0, edge - current)
    }

    /// 当前位置已被窗口滑过（落后超过整个窗口）→ 跳边缘。
    static func shouldJumpToEdge(current: Double, start: Double) -> Bool {
        current.isFinite && start.isFinite && start > 0
            && current < start - 2
    }

    /// 拖动目标钳进窗口，边缘留 2 秒防 seek 到未生产段卡死。
    static func clampSeek(
        _ seconds: Double, start: Double, edge: Double
    ) -> Double {
        guard seconds.isFinite else { return start }
        return min(max(seconds, start), max(start, edge - 2))
    }

    static func lagText(_ seconds: Double) -> String {
        let total = max(0, Int(seconds.rounded()))
        if total < 60 { return "\(total)秒" }
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}
