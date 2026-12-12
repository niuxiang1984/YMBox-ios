import SwiftUI
import SwiftData
#if os(macOS)
import AppKit
#endif

/// 详情页滚动偏移（内容顶边相对滚动容器顶边的距离，取负为上滑量）。
private struct DetailScrollOffsetKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

/// 详情页 - 对齐 Android 壳子详情页（手机竖屏规格，dp→pt 1:1）。
///
/// 骨架：单列滚动，依次 Hero（海报+标题+简介+评分行+播放/四键）、选集、
/// 演职员、分类；无相关推荐、无分享、无线路区块（线路只在选集/下载弹窗），
/// 顶栏在 Hero 内随滚走，系统导航栏隐藏。背景为固定全屏海报模糊层，
/// Hero 海报取色生成整页 primary（无则种子红）。
/// 播放沿用现有内联/全屏路径：点播进全屏，退出后内联播放器在顶部续播。
struct DetailView: View {
    let video: Movie.Video
    var initialInfo: VodInfo? = nil
    var initialInfoCheckedAt: Date? = nil
    var preferredPlaybackFlag: String? = nil

    @StateObject private var viewModel = DetailViewModel()
    @StateObject private var sharedSystemController = SystemPlayerSessionController()
    @StateObject private var sharedVLCController = VLCPlayerController()
    @StateObject private var sharedMPVController = MPVPlayerController()
    @StateObject private var sharedKSController = KSPlayerSessionController()
    @ObservedObject private var followStore = FollowStore.shared
    @EnvironmentObject var appState: AppState
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    // 绑定种子色/纯黑键，设置变化即时重绘（AppTheme.primary 本身非响应式）。
    @AppStorage(AppTheme.seedColorStorageKey) private var seedColorHex: String = AppTheme.defaultSeedColorHex
    @AppStorage(AppTheme.pureBlackStorageKey) private var pureBlackDark = false

    @State private var showFullScreen = false
    /// VLC 全屏退出动画期间为 true，防止内联播放器与全屏播放器同时争抢 drawable
    @State private var isFullScreenDismissing = false
    #if os(macOS)
    @State private var pendingMacWindowFullScreen = false
    #endif
    @State private var lastPersistedProgress: Double = 0
    @State private var isCollected = false
    @State private var showDownloadSelection = false
    @State private var showEpisodeSheet = false
    @State private var showSourceSwitch = false
    /// 换源后的当前影片；nil 表示仍是入参影片。
    @State private var switchedVideo: Movie.Video?
    /// 海报取色（整页 primary）；取不到时回退种子色。
    @State private var posterColor: Color?
    @State private var synopsisExpanded = false
    @State private var scrollOffset: CGFloat = 0
    /// 历史续播状态（恢复线路/集/进度与「继续播放」填充百分比用）。
    @State private var restoredState: VodPlaybackState?
    @State private var toastMessage: String?
    @State private var toastGeneration = 0
    /// 收藏/追剧加入时的票根动画（Android FollowTicket 同口径）。
    @State private var ticketData: FollowTicketData?
    @State private var ticketToken = 0
    /// 移除提示（绿色真玻璃胶囊）。
    @State private var removedToastText: String?
    @State private var removedToken = 0
    /// 光碟进出场转场：进场覆盖层 / 出场覆盖层 / 出场后详情页放大长开。
    @State private var discEntering = false
    @State private var discExiting = false
    @State private var discRevealScale: CGFloat = 1
    /// TMDB 匹配（背景/Logo/评分/演职员头像增强，失败回退站点数据）。
    @State private var tmdbMatch: TmdbMatch?

    /// 当前影片（换源后为新源影片，收藏/追剧/历史均以它为键）。
    private var effectiveVideo: Movie.Video { switchedVideo ?? video }
    /// 整页 primary：海报取色优先，无则种子红。
    private var primary: Color {
        _ = seedColorHex
        return posterColor ?? AppTheme.primary
    }
    private var info: VodInfo? { viewModel.vodInfo }
    private var displayName: String {
        let name = info?.name.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? effectiveVideo.name : name
    }
    private var displayPic: String {
        // TMDB 背景图优先（Hero/模糊底），无则站点海报。
        if let backdrop = tmdbMatch?.backdropURL?.absoluteString { return backdrop }
        let pic = info?.pic.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return pic.isEmpty ? effectiveVideo.pic : pic
    }

    private var displayYear: String {
        let year = (info?.year ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return year.isEmpty ? effectiveVideo.year : year
    }
    private var isFollowing: Bool { followStore.isFollowing(effectiveVideo) }

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .top) {
                DetailBlurredBackground(
                    pic: displayPic, name: displayName, pureBlackDark: pureBlackDark
                )
                .equatable()
                .ignoresSafeArea()

                content(size: geometry.size, topInset: geometry.safeAreaInsets.top)
                    .scaleEffect(discEntering ? 1.25 : discRevealScale)
                    .animation(discEntering ? .timingCurve(0, 0, 0.2, 1, duration: 0.48) : nil,
                               value: discEntering)

                // 顶部固定黑渐变遮罩：高 = 状态栏 + 24，alpha .32 随滚动 300 内淡出。
                LinearGradient(
                    colors: [.black.opacity(topScrimAlpha), .clear],
                    startPoint: .top, endPoint: .bottom
                )
                .frame(height: geometry.safeAreaInsets.top + 24)
                .ignoresSafeArea(.container, edges: .top)
                .allowsHitTesting(false)

                if let toastMessage {
                    toastView(toastMessage)
                }
                if let ticketData {
                    FollowTicketOverlay(data: ticketData, playToken: ticketToken) {
                        self.ticketData = nil
                    }
                    .zIndex(4)
                }
                if let removedToastText {
                    FollowRemovedToast(text: removedToastText, playToken: removedToken) {
                        self.removedToastText = nil
                    }
                    .zIndex(4)
                }
                if discEntering {
                    DetailDiscTransitionOverlay(
                        posterURL: URL.posterURL(from: displayPic), mode: .enter
                    ) {
                        discEntering = false
                        presentFullScreenPlayer()
                    }
                    .zIndex(5)
                }
            }
        }
        #if os(iOS)
        .toolbar(.hidden, for: .navigationBar)
        .toolbar(.hidden, for: .tabBar)
        // 详情全屏：通知根视图隐藏悬浮 dock（旧版 dock 浮层一直盖在
        // 详情底部，看起来不是全屏）。
        .preference(key: DockHiddenPreferenceKey.self, value: true)
        #endif
        .sheet(isPresented: $showDownloadSelection) {
            if let info {
                DownloadSelectionView(info: info, flag: viewModel.selectedFlag,
                                      selectedIndex: viewModel.selectedEpisodeIndex, manager: .shared,
                                      primary: primary)
            }
        }
        .sheet(isPresented: $showEpisodeSheet) {
            DetailEpisodeSheet(
                title: displayName,
                flags: viewModel.flags,
                selectedFlag: viewModel.selectedFlag,
                episodes: viewModel.currentEpisodes,
                selectedIndex: viewModel.selectedEpisodeIndex,
                isPlaying: viewModel.isPlaying,
                qualityOptions: viewModel.qualityOptions,
                selectedQualityId: viewModel.selectedQualityId,
                primary: primary,
                onSelectFlag: { flag in
                    viewModel.selectFlag(flag)
                    if viewModel.isPlaying { saveHistoryForCurrentEpisode() }
                },
                onSelectQuality: { option in
                    viewModel.selectQuality(option)
                    if viewModel.isPlaying { saveHistoryForCurrentEpisode() }
                },
                onSelectEpisode: { index in
                    showEpisodeSheet = false
                    playEpisode(index: index, afterSheetDismiss: true)
                }
            )
        }
        .sheet(isPresented: $showSourceSwitch) {
            DetailSourceSwitchSheet(
                keyword: displayName,
                currentVideo: effectiveVideo,
                primary: primary,
                onSelect: { newVideo in
                    showSourceSwitch = false
                    switchSource(to: newVideo)
                }
            )
        }
        #if os(macOS)
        .toolbar((showFullScreen || pendingMacWindowFullScreen) ? .hidden : .visible, for: .windowToolbar)
        #endif
        .task(id: effectiveVideo.resourceID) {
            await loadCurrentVideo()
        }
        .task(id: displayPic) {
            await extractPosterColor()
        }
        .task(id: displayName + "|" + displayYear) {
            guard TmdbSettings.isActive else { tmdbMatch = nil; return }
            tmdbMatch = await TmdbService.shared.match(name: displayName, year: displayYear)
        }
        .onChange(of: viewModel.errorMessage) { _, message in
            // 有详情时的播放类错误走 Toast；无详情时由空状态文案承载。
            if let message, !message.isEmpty, viewModel.vodInfo != nil {
                showToast(message)
            }
        }
        .onChange(of: viewModel.playbackNotice?.message) { _, message in
            if let message, !message.isEmpty {
                showToast(message)
            }
        }
        .onDisappear {
            viewModel.commitPlaybackProgressSnapshot()
            persistHistoryIfNeeded(force: true)
            // 全屏播放/弹窗呈现时底层视图也会收到 onDisappear：
            // 此时重置 showFullScreen 或停共享控制器会让刚点开的
            // 播放器被立刻关掉/停掉，表现为「点播放没用」。
            // 仅在真正离开详情页（无任何呈现）时才清理。
            guard !showFullScreen, !showEpisodeSheet,
                  !showDownloadSelection, !showSourceSwitch else { return }
            sharedSystemController.stop()
            sharedVLCController.stop()
            sharedMPVController.stop()
            sharedKSController.stop()
            #if os(macOS)
            pendingMacWindowFullScreen = false
            appState.exitPlayerFullScreen()
            #endif
        }
        #if os(macOS)
        .overlay {
            if showFullScreen, let url = viewModel.playUrl {
                FullScreenPlayerView(
                    urlString: url,
                    headers: viewModel.playbackHeaders,
                    sourceSubtitles: viewModel.sourceSubtitles,
                    startPosition: viewModel.currentPlaybackSeconds(),
                    onProgressChanged: handlePlaybackProgress,
                    onPlaybackEnded: handlePlaybackEnded,
                    canPlayNext: canPlayNextEpisode,
                    onPlayNext: playNextEpisodeIfNeeded,
                    systemController: sharedSystemController,
                    vlcController: sharedVLCController,
                    mpvController: sharedMPVController,
                    ksController: sharedKSController,
                    onCloseRequested: closeMacFullScreenOverlay,
                    hostContext: fullScreenHostContext
                )
                .ignoresSafeArea()
                .transition(.opacity)
                .zIndex(2)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEnterFullScreenNotification)) { _ in
            guard pendingMacWindowFullScreen else { return }
            pendingMacWindowFullScreen = false
            showFullScreen = true
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) { _ in
            pendingMacWindowFullScreen = false
            if showFullScreen {
                showFullScreen = false
            }
            appState.exitPlayerFullScreen()
        }
        #endif
        #if os(iOS)
        .fullScreenCover(isPresented: $showFullScreen, onDismiss: {
            isFullScreenDismissing = false
            discExiting = false
            // 光碟交棒后详情页 200ms 放大长开（Android exitReveal 同口径）。
            discRevealScale = 0.56
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                withAnimation(.timingCurve(0.18, 0.92, 0.22, 1, duration: 0.2)) {
                    discRevealScale = 1
                }
            }
        }) {
          ZStack {
            if let url = viewModel.playUrl {
                FullScreenPlayerView(
                    urlString: url,
                    headers: viewModel.playbackHeaders,
                    sourceSubtitles: viewModel.sourceSubtitles,
                    startPosition: viewModel.currentPlaybackSeconds(),
                    onProgressChanged: handlePlaybackProgress,
                    onPlaybackEnded: handlePlaybackEnded,
                    canPlayNext: canPlayNextEpisode,
                    onPlayNext: playNextEpisodeIfNeeded,
                    systemController: sharedSystemController,
                    vlcController: sharedVLCController,
                    mpvController: sharedMPVController,
                    ksController: sharedKSController,
                    onCloseRequested: { startDiscExit() },
                    hostContext: fullScreenHostContext
                )
            } else {
                // Spider 解析中先全屏占位，地址到达后自动切到播放器；
                // 解析失败必须在全屏内可见（底层 Toast 被盖住等于静默失败），
                // 给重试/关闭，不再无限转圈。
                ZStack {
                    Color.black.ignoresSafeArea()
                    if let message = viewModel.errorMessage, !message.isEmpty,
                       !viewModel.isPlaying {
                        VStack(spacing: 16) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 36))
                                .foregroundStyle(.yellow)
                            Text(message)
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(.white.opacity(0.9))
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 32)
                            HStack(spacing: 12) {
                                Button("重试") {
                                    viewModel.errorMessage = nil
                                    if viewModel.playCurrent() {
                                        saveHistoryForCurrentEpisode()
                                    }
                                }
                                .buttonStyle(.borderedProminent)
                                Button("关闭") {
                                    isFullScreenDismissing = true
                                    showFullScreen = false
                                }
                                .buttonStyle(.bordered)
                                .tint(.white)
                            }
                        }
                    } else {
                        VStack(spacing: 16) {
                            ProgressView().tint(.white).scaleEffect(1.4)
                            Text("正在解析播放地址…")
                                .font(.system(size: 14, weight: .medium))
                                .foregroundStyle(.white.opacity(0.85))
                        }
                    }
                    VStack {
                        HStack {
                            Button {
                                isFullScreenDismissing = true
                                showFullScreen = false
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.title2)
                                    .foregroundStyle(.white.opacity(0.8))
                            }
                            Spacer()
                        }
                        .padding()
                        Spacer()
                    }
                }
            }
            if discExiting {
                DetailDiscTransitionOverlay(
                    posterURL: URL.posterURL(from: displayPic), mode: .exit
                ) {
                    isFullScreenDismissing = true
                    var transaction = Transaction()
                    transaction.disablesAnimations = true
                    withTransaction(transaction) { showFullScreen = false }
                }
                .zIndex(10)
            }
          }
        }
        #endif
    }

    private var topScrimAlpha: Double {
        0.32 * (1 - min(max(scrollOffset, 0), 300) / 300)
    }

    // MARK: - 内容骨架

    @ViewBuilder
    private func content(size: CGSize, topInset: CGFloat) -> some View {
        if viewModel.isLoading && info == nil {
            loadingState(topInset: topInset)
        } else if info == nil {
            emptyState(topInset: topInset)
        } else {
            ScrollView(showsIndicators: false) {
                VStack(spacing: 0) {
                    // 内联播放器（全屏退出后在顶部续播；点播本身进全屏）。
                    // 光碟进场期间不挂内联播放器：否则它先起播、全屏再挂
                    // 第二个，两内核抢同一共享会话/drawable 导致黑屏无声。
                    if !showFullScreen, !isFullScreenDismissing, !discEntering,
                       viewModel.isPlaying, let url = viewModel.playUrl {
                        inlinePlayer(url: url)
                    }

                    hero(size: size, topInset: inlinePlayerVisible ? 0 : topInset)

                    if !viewModel.currentEpisodes.isEmpty {
                        episodeSection(pageWidth: size.width)
                            .padding(.top, 8)
                    } else if !viewModel.isLoading {
                        Text("暂无片源,可尝试换源或搜索")
                            .font(.system(size: 14))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.top, 24)
                    }

                    castSection
                    categorySection
                }
                .padding(.bottom, bottomPadding)
                .background(
                    GeometryReader { proxy in
                        Color.clear.preference(
                            key: DetailScrollOffsetKey.self,
                            value: proxy.frame(in: .named("detailScroll")).minY
                        )
                    }
                )
            }
            .coordinateSpace(name: "detailScroll")
            .ignoresSafeArea(.container, edges: .top)
            .onPreferenceChange(DetailScrollOffsetKey.self) { minY in
                let offset = -minY
                // 只在变化足够大时更新，避免滚动逐帧重绘整页。
                if abs(offset - scrollOffset) > 2 || (offset <= 0 && scrollOffset != 0) {
                    scrollOffset = offset
                }
            }
        }
    }

    /// 底 padding 32；iOS 另加悬浮底栏避让（底栏浮在详情之上）。
    private var bottomPadding: CGFloat {
        #if os(iOS)
        return 32 + 76
        #else
        return 32
        #endif
    }

    private var inlinePlayerVisible: Bool {
        !showFullScreen && !isFullScreenDismissing && !discEntering
            && viewModel.isPlaying && viewModel.playUrl != nil
    }

    private func inlinePlayer(url: String) -> some View {
        PlayerView(
            urlString: url,
            headers: viewModel.playbackHeaders,
            sourceSubtitles: viewModel.sourceSubtitles,
            startPosition: viewModel.currentPlaybackSeconds(),
            onProgressChanged: handlePlaybackProgress,
            onPlaybackEnded: handlePlaybackEnded,
            onToggleFullScreen: { openFullScreenPlayer() },
            canPlayNext: canPlayNextEpisode,
            onPlayNext: playNextEpisodeIfNeeded,
            systemController: sharedSystemController,
            vlcController: sharedVLCController,
            mpvController: sharedMPVController,
            ksController: sharedKSController
        )
        .id("\(viewModel.selectedFlag)-\(viewModel.selectedEpisodeIndex)-\(url)")
        .aspectRatio(16 / 9, contentMode: .fit)
        .background(Color.black)
        .onTapGesture(count: 2) { openFullScreenPlayer() }
    }

    // MARK: - Hero

    private func hero(size: CGSize, topInset: CGFloat) -> some View {
        let heroHeight = min(700, max(420, size.height * 0.80))
        return ZStack(alignment: .bottom) {
            heroPoster(width: size.width, height: heroHeight)

            VStack(spacing: 0) {
                // TMDB Logo 优先，无 Logo 用文字标题（居中 24/32 字重 800 最多 2 行）。
                if let logoURL = tmdbMatch?.logoURL {
                    CachedAsyncImage(url: logoURL, maxPixelSize: 800) { image in
                        image.resizable().aspectRatio(contentMode: .fit)
                    } placeholder: {
                        // Logo 加载中/失败先显文字标题，不留空白。
                        Text(displayName)
                            .font(.system(size: 24, weight: .heavy))
                            .multilineTextAlignment(.center)
                            .lineLimit(2)
                    }
                    .frame(maxWidth: 280, maxHeight: 72)
                    .frame(maxWidth: .infinity, alignment: .center)
                } else {
                    Text(displayName)
                        .font(.system(size: 24, weight: .heavy))
                        .lineSpacing(3)
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .center)
                }

                if !synopsis.isEmpty {
                    Text(synopsis)
                        .font(.system(size: 14, weight: .medium))
                        .lineSpacing(3)
                        .foregroundStyle(Color.primary.opacity(0.82))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .lineLimit(synopsisExpanded ? nil : 3)
                        .padding(.top, 8)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) {
                                synopsisExpanded.toggle()
                            }
                        }
                }

                ratingRow
                    .padding(.top, synopsis.isEmpty ? 8 : 6)

                playRow
                    .padding(.top, 12)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 2)
        }
        .frame(maxWidth: .infinity)
        .overlay(alignment: .top) {
            topBar
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
                .padding(.top, topInset)
        }
    }

    private func heroPoster(width: CGFloat, height: CGFloat) -> some View {
        // Android DetailHero PosterSize.LARGE(w780) 竖版海报；旧版用
        // backdrop 横图裁竖框发糊。解码 1200 保高清。
        CachedAsyncImage(url: tmdbMatch?.largePosterURL ?? URL.posterURL(from: displayPic),
                         maxPixelSize: 1200) { image in
            image.resizable().aspectRatio(contentMode: .fill)
        } placeholder: {
            VodCardView.placeholderColor(for: displayName)
                .overlay(
                    Text(VodCardView.placeholderInitial(for: displayName))
                        .font(.system(size: 160, weight: .bold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                )
        }
        .frame(width: width, height: height)
        .clipped()
        // 底部约 28% 羽化淡出。
        .mask(
            LinearGradient(
                stops: [
                    .init(color: .black, location: 0),
                    .init(color: .black.opacity(0.97), location: 0.72),
                    .init(color: .black.opacity(0.58), location: 0.77),
                    .init(color: .black.opacity(0.38), location: 0.83),
                    .init(color: .black.opacity(0.20), location: 0.89),
                    .init(color: .black.opacity(0.06), location: 0.95),
                    .init(color: .clear, location: 1)
                ],
                startPoint: .top, endPoint: .bottom
            )
        )
        .allowsHitTesting(false)
    }

    /// Hero 内顶栏：左返回右收藏，40×40 圆形玻璃（统一深色外观），图标 22，收藏实心 primary。
    private var topBar: some View {
        HStack {
            Button { dismiss() } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(Color.primary)
                    .frame(width: 40, height: 40)
                    .glassCircle()
            }
            .buttonStyle(.plain)
            .accessibilityLabel("返回")

            Spacer()

            Button { toggleCollect() } label: {
                Image(systemName: isCollected ? "heart.fill" : "heart")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(isCollected ? primary : Color.primary)
                    .frame(width: 40, height: 40)
                    .glassCircle()
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isCollected ? "已收藏" : "收藏")
        }
    }

    // MARK: 评分/元信息行

    private var synopsis: String {
        let des = (info?.des ?? "").stripHTML.trimmingCharacters(in: .whitespacesAndNewlines)
        if !des.isEmpty { return des }
        let fallback = effectiveVideo.des.stripHTML.trimmingCharacters(in: .whitespacesAndNewlines)
        if !fallback.isEmpty { return fallback }
        return tmdbMatch?.overview.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private var noteText: String {
        let note = (info?.note ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return note.isEmpty
            ? effectiveVideo.note.trimmingCharacters(in: .whitespacesAndNewlines)
            : note
    }

    /// 评分优先 TMDB，无则从备注解析（复用首页卡片口径）。
    private var ratingText: String? {
        if let tmdbRating = tmdbMatch?.ratingText { return tmdbRating }
        guard let number = VodCardView.ratingNumber(in: noteText),
              let value = Double(number) else { return nil }
        return String(format: "%.1f", value)
    }

    /// 元信息「备注·年份·地区·类型」：备注过滤纯数字/评分型，
    /// 类型按 ,，、/|;； 切分后与各段统一以 " · " 重组。
    private var metaText: String {
        var parts: [String] = []
        if !noteText.isEmpty, VodCardView.ratingNumber(in: noteText) == nil {
            parts.append(noteText)
        }
        let year = (info?.year ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        parts.append(year.isEmpty ? effectiveVideo.year.trimmingCharacters(in: .whitespacesAndNewlines) : year)
        let area = (info?.area ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        parts.append(area.isEmpty ? effectiveVideo.area.trimmingCharacters(in: .whitespacesAndNewlines) : area)
        let type = (info?.typeName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let typeText = type.isEmpty ? effectiveVideo.type : type
        parts.append(contentsOf: Self.splitTokens(typeText))
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private var sourceName: String {
        ApiConfig.shared.getSource(key: effectiveVideo.sourceKey)?.name ?? ""
    }

    @ViewBuilder
    private var ratingRow: some View {
        if ratingText != nil || !metaText.isEmpty || !sourceName.isEmpty {
            HStack(alignment: .top, spacing: 12) {
                HStack(spacing: 6) {
                    if let ratingText {
                        Image(systemName: "star.fill")
                            .font(.system(size: 14))
                            .foregroundStyle(Color(hex: "FFC107"))
                        Text(ratingText)
                            .font(.system(size: 16, weight: .medium))
                    }
                    if !metaText.isEmpty {
                        Text(metaText)
                            .font(.system(size: 16, weight: .medium))
                            .lineLimit(2)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if !sourceName.isEmpty {
                    Text("来源：\(sourceName)")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.trailing)
                        .lineLimit(2)
                        .frame(maxWidth: 180, alignment: .trailing)
                }
            }
        }
    }

    /// 按 ,，、/|;； 切分并去空白/去空。
    static func splitTokens(_ text: String) -> [String] {
        text.components(separatedBy: CharacterSet(charactersIn: ",，、/|;；"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    // MARK: 播放行

    /// 有历史进度（或已在播放会话）时「继续播放」。
    private var hasProgress: Bool {
        viewModel.isPlaying
            || (restoredState?.progressSeconds ?? 0) > 0
            || viewModel.resumeSeconds > 0
    }

    /// 继续播放填充比例；总时长未知时为 0（只变文案不填充）。
    private var progressFraction: Double {
        let duration = viewModel.lastKnownDurationSeconds > 0
            ? viewModel.lastKnownDurationSeconds
            : (restoredState?.durationSeconds ?? 0)
        guard duration > 0 else { return 0 }
        let progress = max(restoredState?.progressSeconds ?? 0, viewModel.resumeSeconds)
        return min(max(progress / duration, 0), 1)
    }

    private var playRow: some View {
        HStack(spacing: 12) {
            Button { playTapped() } label: {
                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color(hex: "F2F2F4"))
                        if hasProgress, progressFraction > 0 {
                            // 按百分比硬边填充（不圆角收尾，靠外层胶囊裁切）。
                            Rectangle()
                                .fill(Color(hex: "D9DBDF"))
                                .frame(width: proxy.size.width * progressFraction)
                        }
                        HStack(spacing: 6) {
                            Image(systemName: "play.fill")
                                .font(.system(size: 20, weight: .semibold))
                            Text(hasProgress ? "继续播放" : "播放")
                                .font(.system(size: 14, weight: .medium))
                        }
                        .foregroundStyle(Color(hex: "1A1A1C"))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    .clipShape(Capsule())
                    .contentShape(Capsule())
                }
                .frame(height: 40)
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(hasProgress ? "继续播放" : "播放")

            // 四键玻璃胶囊：音乐/换源/下载/追剧，34×34 点击区图标 22 无文字。
            HStack(spacing: 0) {
                fourKeyButton(icon: "music.note", label: "音乐", tint: Color.primary) {
                    // iOS 无纯音频页，降级提示（形态保留四键）。
                    showToast("暂不支持")
                }
                fourKeyButton(icon: "arrow.left.arrow.right", label: "换源", tint: Color.primary) {
                    showSourceSwitch = true
                }
                fourKeyButton(icon: "arrow.down.to.line", label: "下载", tint: Color.primary) {
                    if viewModel.currentEpisodes.isEmpty {
                        showToast("暂无可播放的内容")
                    } else {
                        showDownloadSelection = true
                    }
                }
                fourKeyButton(
                    icon: isFollowing ? "calendar.badge.checkmark" : "calendar.badge.plus",
                    label: isFollowing ? "已追剧" : "追剧",
                    tint: isFollowing ? primary : Color.primary
                ) {
                    toggleFollow()
                }
            }
            .padding(.horizontal, 3.5)
            .frame(width: 143, height: 40)
            .glassCapsule()
        }
    }

    private func fourKeyButton(icon: String, label: String, tint: Color,
                               action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 22, weight: .medium))
                .foregroundStyle(tint)
                .frame(width: 34, height: 34)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    // MARK: - 选集

    @AppStorage("detail_episode_descending") private var episodeDescending = false

    /// 显示顺序的绝对集索引（倒序时反转）。
    private var orderedEpisodeIndices: [Int] {
        let indices = Array(viewModel.currentEpisodes.indices)
        return episodeDescending ? indices.reversed() : indices
    }

    private func episodeSection(pageWidth: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "list.bullet.rectangle")
                    .font(.system(size: 22, weight: .semibold))
                Text("选集")
                    .font(.system(size: 18, weight: .semibold))
                Spacer()
                // 排序钮文案为目标状态：正序时显「倒序」。
                Button {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                        episodeDescending.toggle()
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.up.arrow.down")
                            .font(.system(size: 16, weight: .medium))
                        Text(episodeDescending ? "正序" : "倒序")
                            .font(.system(size: 14, weight: .medium))
                    }
                    .foregroundStyle(Color.primary)
                    .frame(minHeight: 34)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Button { showEpisodeSheet = true } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "square.grid.2x2")
                            .font(.system(size: 16, weight: .medium))
                        Text("全部")
                            .font(.system(size: 14, weight: .medium))
                    }
                    .foregroundStyle(Color.primary)
                    .frame(minHeight: 34)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 16)

            // 无 TMDB 单集数据 → 纯名卡：一屏一张横滑翻页，进页滚到当前集。
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 10) {
                        ForEach(orderedEpisodeIndices, id: \.self) { index in
                            episodeNameCard(index: index, width: max(pageWidth - 32, 120))
                                .id(index)
                        }
                    }
                    .padding(.horizontal, 16)
                    .scrollTargetLayout()
                }
                .scrollTargetBehavior(.viewAligned)
                .onAppear {
                    scrollToCurrentEpisode(proxy)
                }
                .onChange(of: viewModel.selectedEpisodeIndex) { _, _ in
                    scrollToCurrentEpisode(proxy)
                }
                .onChange(of: episodeDescending) { _, _ in
                    scrollToCurrentEpisode(proxy)
                }
            }
        }
    }

    private func scrollToCurrentEpisode(_ proxy: ScrollViewProxy) {
        let target = viewModel.selectedEpisodeIndex
        guard viewModel.currentEpisodes.indices.contains(target) else { return }
        DispatchQueue.main.async {
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.3)) {
                proxy.scrollTo(target, anchor: .center)
            }
        }
    }

    private func episodeNameCard(index: Int, width: CGFloat) -> some View {
        let episode = viewModel.currentEpisodes[index]
        let isCurrent = index == viewModel.selectedEpisodeIndex
        return Button { playEpisode(index: index) } label: {
            Text(episode.name)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(isCurrent ? primary : Color.primary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .trueGlass(in: RoundedRectangle(cornerRadius: 16))
                .overlay(
                    RoundedRectangle(cornerRadius: 16)
                        .strokeBorder(
                            isCurrent ? primary : Color.white.opacity(0.14),
                            lineWidth: isCurrent ? 1.5 : 0.5
                        )
                )
                .frame(width: width)
                .contentShape(RoundedRectangle(cornerRadius: 16))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(episode.name)
        .accessibilityAddTraits(isCurrent ? [.isSelected] : [])
    }

    // MARK: - 演职员 / 分类（站源字段降级，字段为空整段隐藏）

    private struct CastMember: Identifiable {
        let name: String
        let role: String
        var profileURL: URL? = nil
        var id: String { "\(role)-\(name)" }
    }

    private var castMembers: [CastMember] {
        // TMDB 演职员（含头像）优先，无则站源导演/演员字段降级。
        if let cast = tmdbMatch?.cast, !cast.isEmpty {
            return cast.map {
                CastMember(
                    name: $0.name,
                    role: $0.character.isEmpty ? "演员" : $0.character,
                    profileURL: TmdbSettings.imageURL(path: $0.profilePath, size: "w185")
                )
            }
        }
        var seen = Set<String>()
        var members: [CastMember] = []
        let directors = Self.splitTokens(info?.director ?? effectiveVideo.director)
        let actors = Self.splitTokens(info?.actor ?? effectiveVideo.actor)
        for name in directors where seen.insert(name).inserted {
            members.append(CastMember(name: name, role: "导演"))
        }
        for name in actors where seen.insert(name).inserted {
            members.append(CastMember(name: name, role: "演员"))
        }
        return members
    }

    @ViewBuilder
    private var castSection: some View {
        if !castMembers.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Image(systemName: "person.2")
                        .font(.system(size: 22, weight: .semibold))
                    Text("演职员")
                        .font(.system(size: 18, weight: .semibold))
                    Spacer()
                }
                .padding(.horizontal, 16)

                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 12) {
                        ForEach(castMembers) { member in
                            VStack(spacing: 6) {
                                CachedAsyncImage(url: member.profileURL) { image in
                                    image.resizable().aspectRatio(contentMode: .fill)
                                } placeholder: {
                                    Circle()
                                        .fill(VodCardView.placeholderColor(for: member.name))
                                        .overlay(
                                            Text(VodCardView.placeholderInitial(for: member.name))
                                                .font(.system(size: 32, weight: .bold))
                                                .foregroundStyle(.white)
                                        )
                                }
                                .frame(width: 80, height: 80)
                                .clipShape(Circle())
                                Text(member.name)
                                    .font(.system(size: 13, weight: .medium))
                                    .multilineTextAlignment(.center)
                                    .lineLimit(2)
                                Text(member.role)
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                            }
                            .frame(width: 92)
                        }
                    }
                    .padding(.horizontal, 16)
                }
            }
            .padding(.top, 20)
        }
    }

    private var categoryTokens: [String] {
        let type = (info?.typeName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return Self.splitTokens(type.isEmpty ? effectiveVideo.type : type)
    }

    @ViewBuilder
    private var categorySection: some View {
        if !categoryTokens.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Image(systemName: "tag")
                        .font(.system(size: 22, weight: .semibold))
                    Text("分类")
                        .font(.system(size: 18, weight: .semibold))
                    Spacer()
                }
                DetailFlowLayout(spacing: 8) {
                    ForEach(categoryTokens, id: \.self) { token in
                        Text(token)
                            .font(.system(size: 14, weight: .medium))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 6)
                            .trueGlass(in: RoundedRectangle(cornerRadius: 20))
                            .overlay(
                                RoundedRectangle(cornerRadius: 20)
                                    .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5)
                            )
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 20)
        }
    }

    // MARK: - 状态（Loading / Empty）

    private func loadingState(topInset: CGFloat) -> some View {
        ZStack(alignment: .top) {
            VStack(spacing: 16) {
                ProgressView()
                    .controlSize(.large)
                    .scaleEffect(1.3)
                Text("正在加载…")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            topBar
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
                .padding(.top, topInset)
        }
        .ignoresSafeArea(.container, edges: .top)
    }

    private func emptyState(topInset: CGFloat) -> some View {
        ZStack(alignment: .top) {
            VStack(spacing: 14) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 34))
                    .foregroundStyle(primary)
                // 错误不能吞：有具体失败原因就原样显示，否则才用通用文案。
                Text(viewModel.errorMessage ?? "暂无片源,可尝试换源或搜索")
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
                Button {
                    Task { await loadCurrentVideo() }
                } label: {
                    Text("重试")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 28)
                        .frame(height: 44)
                        .background(primary, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(viewModel.isLoading)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            topBar
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
                .padding(.top, topInset)
        }
        .ignoresSafeArea(.container, edges: .top)
    }

    // MARK: - Toast / 票根

    private func toastView(_ message: String) -> some View {
        VStack {
            Spacer()
            Text(message)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(Color.primary)
                .multilineTextAlignment(.center)
                .lineLimit(3)
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
                .glassCapsule()
                .shadow(color: .black.opacity(0.18), radius: 12, y: 4)
                .padding(.horizontal, 32)
                .padding(.bottom, bottomPadding)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
        .transition(.opacity.combined(with: .move(edge: .bottom)))
        .zIndex(3)
    }

    private func showToast(_ message: String) {
        toastGeneration += 1
        let generation = toastGeneration
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
            toastMessage = message
        }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            guard toastGeneration == generation else { return }
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                toastMessage = nil
            }
        }
    }

    /// 加入票根数据（Android FollowTicketData 同口径：简介源优先 TMDB 回退，
    /// 日期行「YYYY年M月D日 上映」，双评分豆瓣备注解析 + TMDB）。
    private func makeTicketData() -> FollowTicketData {
        FollowTicketData(
            title: displayName,
            description: synopsis.replacingOccurrences(of: "\n", with: " "),
            dateText: ticketDateText,
            posterURL: URL.posterURL(from: displayPic),
            seedColor: posterColor,
            tmdbRating: tmdbMatch?.ratingText,
            doubanRating: Self.doubanRating(in: noteText)
        )
    }

    private var ticketDateText: String {
        let year = Int(displayYear.filter(\.isNumber).prefix(4)) ?? 0
        return year > 0 ? "\(year)年 上映" : ""
    }

    private static func doubanRating(in note: String) -> String? {
        if let range = note.range(of: #"豆瓣[^0-9]{0,4}([0-9]+(?:\.[0-9])?)"#,
                                  options: .regularExpression) {
            let matched = String(note[range])
            if let number = matched.range(of: #"[0-9]+(?:\.[0-9])?"#,
                                          options: .regularExpression) {
                return String(matched[number])
            }
        }
        guard let score = Double(note.trimmingCharacters(in: .whitespaces)), score > 0
        else { return nil }
        return String(format: "%.1f", score)
    }

    private func showTicket() {
        ticketData = makeTicketData()
        ticketToken += 1
    }

    private func showRemovedToast(_ text: String) {
        removedToastText = text
        removedToken += 1
    }

    /// 出场：先在全屏内放光碟倒放（托盘带碟滑出→落到交棒点），再无动画关 cover。
    private func startDiscExit() {
        #if os(iOS)
        if reduceMotion {
            isFullScreenDismissing = true
            showFullScreen = false
            return
        }
        discExiting = true
        #else
        isFullScreenDismissing = true
        showFullScreen = false
        #endif
    }

    // MARK: - 动作

    private func loadCurrentVideo() async {
        synopsisExpanded = false
        scrollOffset = 0
        restoredState = nil
        let isOriginal = switchedVideo == nil
        let freshInfo = isOriginal
            && initialInfoCheckedAt.map { Date().timeIntervalSince($0) < 60 } == true
            ? initialInfo : nil
        await viewModel.loadDetail(video: effectiveVideo, initialInfo: freshInfo)
        restorePlaybackFromHistory(applyPreferredFlag: isOriginal)
        refreshCollectState()
    }

    /// 换源：停掉当前播放，切到新源影片重载详情（task 以 resourceID 为键自动重跑）。
    private func switchSource(to newVideo: Movie.Video) {
        guard newVideo.resourceID != effectiveVideo.resourceID else { return }
        viewModel.commitPlaybackProgressSnapshot()
        persistHistoryIfNeeded(force: true)
        sharedSystemController.stop()
        sharedVLCController.stop()
        sharedMPVController.stop()
        sharedKSController.stop()
        posterColor = nil
        switchedVideo = newVideo
    }

    private func playTapped() {
        guard !viewModel.currentEpisodes.isEmpty else {
            showToast("暂无可播放的内容")
            return
        }
        if viewModel.isPlaying {
            openFullScreenPlayer()
            return
        }
        guard viewModel.playCurrent() else {
            showToast("暂无可播放的内容")
            return
        }
        saveHistoryForCurrentEpisode()
        openFullScreenPlayer()
    }

    private func playEpisode(index: Int, afterSheetDismiss: Bool = false) {
        guard viewModel.currentEpisodes.indices.contains(index) else {
            showToast("暂无可播放的内容")
            return
        }
        if index == viewModel.selectedEpisodeIndex, viewModel.isPlaying {
            openFullScreenPlayer(afterSheetDismiss: afterSheetDismiss)
            return
        }
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
            viewModel.selectEpisode(index: index)
        }
        saveHistoryForCurrentEpisode()
        openFullScreenPlayer(afterSheetDismiss: afterSheetDismiss)
    }

    private var canPlayNextEpisode: Bool {
        viewModel.selectedEpisodeIndex + 1 < viewModel.currentEpisodes.count
    }

    private var canPlayPreviousEpisode: Bool {
        viewModel.selectedEpisodeIndex > 0
    }

    private func playPreviousEpisode() {
        var moved = false
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
            moved = viewModel.playPrevious()
        }
        if moved {
            saveHistoryForCurrentEpisode()
        }
    }

    /// 全屏播放页宿主上下文：标题/集名/线路 + 选集弹窗数据（播放中切集切线切清晰度）。
    private var fullScreenHostContext: FullScreenHostContext {
        let episodeName = viewModel.vodInfo?.currentEpisode?.name
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return FullScreenHostContext(
            title: displayName,
            episodeName: episodeName.isEmpty
                ? "第\(viewModel.selectedEpisodeIndex + 1)集" : episodeName,
            flagName: viewModel.selectedFlag,
            flags: viewModel.flags,
            episodes: viewModel.currentEpisodes,
            selectedIndex: viewModel.selectedEpisodeIndex,
            isPlaying: viewModel.isPlaying,
            qualityOptions: viewModel.qualityOptions,
            selectedQualityId: viewModel.selectedQualityId,
            primary: primary,
            canPlayPrevious: canPlayPreviousEpisode,
            onPlayPrevious: playPreviousEpisode,
            onSelectFlag: { flag in
                viewModel.selectFlag(flag)
                if viewModel.isPlaying { saveHistoryForCurrentEpisode() }
            },
            onSelectQuality: { option in
                viewModel.selectQuality(option)
                if viewModel.isPlaying { saveHistoryForCurrentEpisode() }
            },
            onSelectEpisode: { index in
                guard index != viewModel.selectedEpisodeIndex else { return }
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                    viewModel.selectEpisode(index: index)
                }
                saveHistoryForCurrentEpisode()
            }
        )
    }

    private func saveHistoryForCurrentEpisode(progressOverride: Double? = nil) {
        let episodeName = viewModel.vodInfo?.currentEpisode?.name.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let episodeLabel = episodeName.isEmpty ? "第\(viewModel.selectedEpisodeIndex + 1)集" : episodeName
        let progress = max(progressOverride ?? viewModel.currentPlaybackSeconds(), 0)
        let timeLabel = progress > 0 ? Int(progress).durationString : ""
        let playNote = timeLabel.isEmpty ? episodeLabel : "\(episodeLabel) \(timeLabel)"

        let duration = viewModel.lastKnownDurationSeconds > 0
            ? viewModel.lastKnownDurationSeconds
            : restoredState?.durationSeconds
        let playbackState = VodPlaybackState(
            flag: viewModel.selectedFlag,
            episodeIndex: viewModel.selectedEpisodeIndex,
            progressSeconds: progress,
            durationSeconds: duration
        )
        restoredState = playbackState

        // 无痕模式（偏好设置）：不写播放历史，内存续播状态照常更新。
        guard !AppSettings.incognitoMode else { return }
        let target = effectiveVideo
        Task { @MainActor in
            CacheStore.shared.addRecord(
                target,
                playNote: playNote,
                playbackState: playbackState,
                context: modelContext
            )
        }
    }

    private func handlePlaybackProgress(_ seconds: Double, _ duration: Double?) {
        viewModel.observePlaybackEvidence(seconds: seconds, playing: sharedSystemController.isActuallyPlaying || sharedVLCController.isActuallyPlaying || sharedMPVController.isActuallyPlaying || sharedKSController.isActuallyPlaying)
        viewModel.updatePlaybackProgress(seconds: seconds, duration: duration)
        persistHistoryIfNeeded(force: false, currentProgress: seconds)
    }

    private func persistHistoryIfNeeded(force: Bool, currentProgress: Double? = nil) {
        guard viewModel.isPlaying else { return }
        let progress = max(currentProgress ?? viewModel.currentPlaybackSeconds(), 0)
        guard progress.isFinite else { return }

        if !force && abs(progress - lastPersistedProgress) < 20 {
            return
        }

        lastPersistedProgress = progress
        saveHistoryForCurrentEpisode(progressOverride: progress)
    }

    private func restorePlaybackFromHistory(applyPreferredFlag: Bool) {
        guard var playbackState = CacheStore.shared.getPlaybackState(
            vodId: effectiveVideo.id,
            sourceKey: effectiveVideo.sourceKey,
            context: modelContext
        ) else { return }
        if applyPreferredFlag,
           let preferredPlaybackFlag,
           initialInfoCheckedAt.map({ Date().timeIntervalSince($0) < 60 }) == true,
           viewModel.flags.contains(preferredPlaybackFlag) {
            playbackState.flag = preferredPlaybackFlag
        }

        restoredState = playbackState
        // 只恢复线路/集/进度，不自动播放；点「继续播放」起播。
        viewModel.applyPlaybackState(playbackState)
        lastPersistedProgress = max(playbackState.progressSeconds, 0)
    }

    private func refreshCollectState() {
        isCollected = CacheStore.shared.isCollected(
            vodId: effectiveVideo.id,
            sourceKey: effectiveVideo.sourceKey,
            context: modelContext
        )
    }

    private func toggleCollect() {
        if isCollected {
            CacheStore.shared.removeCollect(
                vodId: effectiveVideo.id,
                sourceKey: effectiveVideo.sourceKey,
                context: modelContext
            )
            refreshCollectState()
            showRemovedToast("已移出收藏夹")
        } else {
            var target = effectiveVideo
            target.name = displayName
            target.pic = displayPic
            CacheStore.shared.addCollect(target, context: modelContext)
            refreshCollectState()
            showTicket()
        }
    }

    private func toggleFollow() {
        if isFollowing {
            followStore.remove(vodId: effectiveVideo.id, sourceKey: effectiveVideo.sourceKey)
            showRemovedToast("已从追剧日历移除")
        } else {
            followStore.add(
                vodId: effectiveVideo.id,
                sourceKey: effectiveVideo.sourceKey,
                name: displayName,
                pic: displayPic,
                note: noteText
            )
            showTicket()
        }
    }

    /// 播完/跳过片尾的自动切集入口：自动连播关闭时停住（手动下一集走
    /// playNextEpisodeIfNeeded，不受此开关影响）。
    private func handlePlaybackEnded() {
        guard AppSettings.autoPlayNext else { return }
        playNextEpisodeIfNeeded()
    }

    private func playNextEpisodeIfNeeded() {
        var moved = false
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
            moved = viewModel.playNext()
        }

        if moved {
            saveHistoryForCurrentEpisode()
        }
    }

    /// 光碟进场结束（或 Reduce Motion）后无动画呈现全屏播放器，
    /// 与转场末帧黑底衔接不跳帧。
    private func presentFullScreenPlayer(afterSheetDismiss: Bool = false) {
        #if os(iOS)
        let present = {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { showFullScreen = true }
        }
        if afterSheetDismiss {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: present)
        } else {
            present()
        }
        #else
        openFullScreenPlayer(afterSheetDismiss: afterSheetDismiss)
        #endif
    }

    private func openFullScreenPlayer(afterSheetDismiss: Bool = false) {
        #if os(iOS)
        if reduceMotion {
            presentFullScreenPlayer(afterSheetDismiss: afterSheetDismiss)
        } else if afterSheetDismiss {
            // 等选集弹窗收起后再放光碟进场，避免呈现冲突被吞。
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                discEntering = true
            }
        } else {
            discEntering = true
        }
        #else
        guard viewModel.playUrl != nil else { return }
        appState.enterPlayerFullScreen()

        if let window = NSApp.keyWindow ?? NSApp.mainWindow,
           window.styleMask.contains(.fullScreen) {
            showFullScreen = true
            return
        }

        pendingMacWindowFullScreen = requestMacWindowFullScreen(enter: true)
        if !pendingMacWindowFullScreen {
            showFullScreen = true
        }
        #endif
    }

    // MARK: 海报取色

    private func extractPosterColor() async {
        guard let url = URL.posterURL(from: displayPic) else {
            posterColor = nil
            return
        }
        let image: PlatformImage?
        if let cached = ImageCache.shared.get(forKey: url.absoluteString + "|420") {
            image = cached
        } else {
            image = try? await ImageLoader.shared.load(url: url)
        }
        guard !Task.isCancelled, let image,
              let color = Self.averageColor(of: image) else { return }
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.4)) {
            posterColor = color
        }
    }

    /// 海报平均色作整页 primary；过亮时等比压暗，避免浅色底上图标/描边看不清。
    private static func averageColor(of image: PlatformImage) -> Color? {
        #if os(macOS)
        var rect = CGRect(x: 0, y: 0, width: image.size.width, height: image.size.height)
        guard let cgImage = image.cgImage(forProposedRect: &rect, context: nil, hints: nil) else { return nil }
        #else
        guard let cgImage = image.cgImage else { return nil }
        #endif
        var pixel: [UInt8] = [0, 0, 0, 0]
        guard let context = CGContext(
            data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.interpolationQuality = .medium
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        var r = Double(pixel[0]) / 255
        var g = Double(pixel[1]) / 255
        var b = Double(pixel[2]) / 255
        let luminance = 0.299 * r + 0.587 * g + 0.114 * b
        if luminance > 0.72 {
            let scale = 0.72 / luminance
            r *= scale
            g *= scale
            b *= scale
        }
        // 近灰/近黑平均色不适合做强调色，回退种子红。
        let spread = max(r, g, b) - min(r, g, b)
        guard spread > 0.04, luminance > 0.03 else { return nil }
        return Color(.sRGB, red: r, green: g, blue: b, opacity: 1)
    }

    #if os(macOS)
    @discardableResult
    private func requestMacWindowFullScreen(enter: Bool) -> Bool {
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow else { return false }
        let isFullScreen = window.styleMask.contains(.fullScreen)
        guard enter != isFullScreen else { return false }
        window.toggleFullScreen(nil)
        return true
    }

    private func closeMacFullScreenOverlay() {
        pendingMacWindowFullScreen = false
        let window = NSApp.keyWindow ?? NSApp.mainWindow
        if window?.styleMask.contains(.fullScreen) == true {
            requestMacWindowFullScreen(enter: false)
            return
        }
        showFullScreen = false
        appState.exitPlayerFullScreen()
    }
    #endif
}

// MARK: - 固定模糊背景

/// 全屏海报模糊层：Crop 铺满放大 1.3、模糊 40，叠 surface 渐变
/// alpha .22/.48/.80；固定不动（不随滚动）。Equatable 避免滚动逐帧重算模糊。
private struct DetailBlurredBackground: View, Equatable {
    let pic: String
    let name: String
    let pureBlackDark: Bool

    @Environment(\.colorScheme) private var colorScheme

    static func == (lhs: DetailBlurredBackground, rhs: DetailBlurredBackground) -> Bool {
        lhs.pic == rhs.pic && lhs.name == rhs.name && lhs.pureBlackDark == rhs.pureBlackDark
    }

    private var surface: Color {
        if colorScheme == .dark {
            return pureBlackDark ? .black : Color(hex: "121212")
        }
        return .white
    }

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                surface
                CachedAsyncImage(url: URL.posterURL(from: pic), maxPixelSize: 1200) { image in
                    image.resizable().aspectRatio(contentMode: .fill)
                } placeholder: {
                    VodCardView.placeholderColor(for: name)
                }
                .frame(width: geometry.size.width, height: geometry.size.height)
                .clipped()
                .scaleEffect(1.3)
                .blur(radius: 40)

                LinearGradient(
                    stops: [
                        .init(color: surface.opacity(0.22), location: 0),
                        .init(color: surface.opacity(0.48), location: 0.5),
                        .init(color: surface.opacity(0.80), location: 1)
                    ],
                    startPoint: .top, endPoint: .bottom
                )
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .clipped()
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

// MARK: - 流式布局（分类 chip 换行）

private struct DetailFlowLayout: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var totalWidth: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > maxWidth {
                totalWidth = max(totalWidth, x - spacing)
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        totalWidth = max(totalWidth, x - spacing)
        return CGSize(
            width: maxWidth == .infinity ? totalWidth : maxWidth,
            height: y + rowHeight
        )
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize,
                       subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX, x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + spacing
                rowHeight = 0
            }
            subview.place(
                at: CGPoint(x: x, y: y),
                anchor: .topLeading,
                proposal: ProposedViewSize(size)
            )
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

/// 全屏播放页宿主上下文（详情页下传；下载页等无宿主时为 nil）。
struct FullScreenHostContext {
    var title: String
    var episodeName: String
    var flagName: String
    var flags: [String]
    var episodes: [VodInfo.Episode]
    var selectedIndex: Int
    var isPlaying: Bool
    var qualityOptions: [PlaybackQualityOption]
    var selectedQualityId: String
    var primary: Color
    var canPlayPrevious: Bool
    var onPlayPrevious: () -> Void
    var onSelectFlag: (String) -> Void
    var onSelectQuality: (PlaybackQualityOption) -> Void
    var onSelectEpisode: (Int) -> Void
}

/// 全屏播放器：顶栏/底栏由共享 PlayerChrome 渲染（随控制栏显隐），
/// 选集/线路/清晰度弹窗在此呈现，播放中可打开切集切线。
struct FullScreenPlayerView: View {
    let urlString: String
    var headers: [String: String] = [:]
    var sourceSubtitles: [SourceSubtitle] = []
    var startPosition: Double = 0
    var onProgressChanged: ((Double, Double?) -> Void)? = nil
    var onPlaybackEnded: (() -> Void)? = nil
    var canPlayNext: Bool = false
    var onPlayNext: (() -> Void)? = nil
    var systemController: SystemPlayerSessionController? = nil
    var vlcController: VLCPlayerController? = nil
    var mpvController: MPVPlayerController? = nil
    var ksController: KSPlayerSessionController? = nil
    var onCloseRequested: (() -> Void)? = nil
    var hostContext: FullScreenHostContext? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var showEpisodeSheet = false

    private func close() {
        if let onCloseRequested {
            onCloseRequested()
        } else {
            dismiss()
        }
    }

    private var chromeContext: PlayerChromeContext {
        var context = PlayerChromeContext()
        context.title = hostContext?.title ?? ""
        if let hostContext {
            context.subtitle = [hostContext.episodeName, hostContext.flagName]
                .filter { !$0.isEmpty }
                .joined(separator: " · ")
            if !hostContext.episodes.isEmpty {
                context.onShowEpisodes = { showEpisodeSheet = true }
                context.onShowLines = { showEpisodeSheet = true }
            }
            context.qualityOptions = hostContext.qualityOptions.map {
                PlayerQualityChoice(id: $0.id, name: $0.name)
            }
            context.selectedQualityID = hostContext.selectedQualityId
            context.onSelectQuality = { id in
                if let option = hostContext.qualityOptions.first(where: { $0.id == id }) {
                    hostContext.onSelectQuality(option)
                }
            }
            context.canPlayPrevious = hostContext.canPlayPrevious
            context.onPlayPrevious = hostContext.onPlayPrevious
        }
        context.isFullScreen = true
        context.onClose = close
        return context
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            PlayerView(
                urlString: urlString,
                headers: headers,
                sourceSubtitles: sourceSubtitles,
                startPosition: startPosition,
                onProgressChanged: onProgressChanged,
                onPlaybackEnded: onPlaybackEnded,
                onToggleFullScreen: close,
                canPlayNext: canPlayNext,
                onPlayNext: onPlayNext,
                systemController: systemController,
                vlcController: vlcController,
                mpvController: mpvController,
                ksController: ksController,
                chromeContext: chromeContext
            )
                .ignoresSafeArea()
        }
        .sheet(isPresented: $showEpisodeSheet) {
            if let hostContext {
                DetailEpisodeSheet(
                    title: hostContext.title,
                    flags: hostContext.flags,
                    selectedFlag: hostContext.flagName,
                    episodes: hostContext.episodes,
                    selectedIndex: hostContext.selectedIndex,
                    isPlaying: hostContext.isPlaying,
                    qualityOptions: hostContext.qualityOptions,
                    selectedQualityId: hostContext.selectedQualityId,
                    primary: hostContext.primary,
                    onSelectFlag: hostContext.onSelectFlag,
                    onSelectQuality: hostContext.onSelectQuality,
                    onSelectEpisode: { index in
                        showEpisodeSheet = false
                        hostContext.onSelectEpisode(index)
                    }
                )
            }
        }
    }
}
