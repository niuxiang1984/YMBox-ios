import SwiftUI
#if os(iOS)
import UIKit
#endif

// MARK: - 音频模式（照搬 Yimi Music 唱片模式）
//
// 唱片/唱臂素材与几何数值来自 Yimi Music VinylPlayerArtwork
// （用户自己的 App）：唱片直径 0.80·框、封面 0.63·唱片只转封面层
// 36°/s、唱臂暂停 -5° 离开唱片、播放 5°→19° 随进度内走、
// 模糊封面背景 + 白色流光。控制行五键同 Yimi Music 形态，
// 随机位改倍速、循环位改片头片尾（照 YMBox 安卓音频页：
// 倍速 1.0→1.5→2.0→3.0 循环、片头片尾玻璃弹窗四行）。

/// 音乐模式循环档（照 YMBox 安卓 MusicPlayMode：无随机档，
/// 默认顺序播放，点按轮换 顺序→单曲→列表→顺序，
/// 持久化键 music_play_mode 同安卓）。
enum MusicPlayMode: String {
    case order = "ORDER"
    case list = "LIST"
    case single = "SINGLE"

    var label: String {
        switch self {
        case .order: return "顺序播放"
        case .list: return "列表循环"
        case .single: return "单曲循环"
        }
    }

    var icon: String {
        switch self {
        case .order: return "list.number"
        case .list: return "repeat"
        case .single: return "repeat.1"
        }
    }

    /// 点按轮换（安卓 toggled：SINGLE→LIST→ORDER→SINGLE）。
    var next: MusicPlayMode {
        switch self {
        case .order: return .single
        case .single: return .list
        case .list: return .order
        }
    }
}

/// 音频模式宿主信息（详情页经全屏播放器传入）。
struct AudioModeInfo {
    var title: String = ""
    var episode: String = ""
    var posterURL: URL? = nil
    var canPrevious: Bool = false
    var canNext: Bool = false
    var onPrevious: (() -> Void)? = nil
    var onNext: (() -> Void)? = nil
    /// 播放队列（当前线路曲目名表 + 当前序位，照安卓
    /// queueList = 当前 playFlag 的 series 表）；点播走宿主
    /// 选集，同序位宿主自行忽略（安卓 playAt 同位 no-op）。
    var queueNames: [String] = []
    var queueIndex: Int = 0
    var onSelectQueue: ((Int) -> Void)? = nil
    /// 收藏（整张专辑/影片级，照安卓 collectRepository 以
    /// sourceKey+vodId 为键；状态与切换由详情宿主持有）。
    var isCollected: Bool = false
    var onToggleCollect: (() -> Void)? = nil
    /// 左上返回：详情入口回详情停播，播放器入口回视频继续播，
    /// 语义由宿主决定。
    var onBack: () -> Void = {}
}

/// 音频模式播放状态与动作（两内核统一注入，同一会话不中断）。
struct AudioModePlayback {
    var isPlaying: Bool = false
    var isPreparing: Bool = false
    var currentTime: Double = 0
    var duration: Double = 0
    var rate: Float = 1
    var onTogglePlayPause: () -> Void = {}
    var onSeekTo: (Double) -> Void = { _ in }
    var onSelectRate: (Float) -> Void = { _ in }
}

struct AudioModeView: View {
    var info: AudioModeInfo
    var playback: AudioModePlayback

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var artwork: PlatformImage?
    @State private var lyricLines: [LyricLineItem] = []
    @State private var lyricStatus: LyricStatus = .searching
    /// 当前歌词对应的归一化片名|集名键：同键重跑不重搜、
    /// 真换歌才清旧歌词（口径变化走缓存不闪「搜索中」）。
    @State private var loadedLyricKey = ""
    @State private var showMarkPopup = false
    @State private var showLyricSearch = false
    @State private var showQueue = false
    /// 三点选项弹窗（自绘，见 optionsPopup 注释）。
    @State private var showOptions = false
    /// 循环档：进页读持久化（默认顺序），菜单点按轮换落盘。
    @State private var playMode: MusicPlayMode = AppSettings.musicPlayMode
    @State private var candidates: [LyricCandidate] = []
    @State private var candidatesSearching = false
    @State private var scrubSeconds: Double?
    @State private var skipIntroSeconds = 0
    @State private var skipOutroSeconds = 0
    /// 控制栏（进度条+五键）显隐（用户 2026-12-17）：
    /// 横竖屏 5 秒无动作自动隐藏，点任意处唤回并重新计时；
    /// 横屏隐藏时歌词由 6 行扩到 8 行。返回钮不随之隐藏。
    @State private var controlsVisible = true
    @State private var interactionToken = 0

    private enum LyricStatus {
        case searching
        case loaded
        case none
    }

    private var lyricKey: String { "\(info.title)|\(info.episode)" }
    private var displayTime: Double { scrubSeconds ?? playback.currentTime }
    private var progressFraction: Double {
        playback.duration > 0 ? displayTime / playback.duration : 0
    }

    private static func resolvedInsets(_ base: EdgeInsets) -> EdgeInsets {
        var insets = base
        #if os(iOS)
        if insets.top == 0 {
            let window = UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .flatMap { $0.windows }
                .first { $0.isKeyWindow }
            if let window {
                insets.top = window.safeAreaInsets.top
                insets.bottom = window.safeAreaInsets.bottom
                insets.leading = window.safeAreaInsets.left
                insets.trailing = window.safeAreaInsets.right
            }
        }
        #endif
        return insets
    }

    /// 全屏尺寸：proxy+insets 与窗口 bounds 取小者（见
    /// body 注释，防横屏安全区双重计数撑大布局）。
    private static func fullScreenSize(proxySize: CGSize,
                                       insets: EdgeInsets) -> CGSize {
        let expanded = CGSize(
            width: proxySize.width + insets.leading + insets.trailing,
            height: proxySize.height + insets.top + insets.bottom)
        #if os(iOS)
        if let window = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .flatMap({ $0.windows })
            .first(where: { $0.isKeyWindow }) {
            return CGSize(
                width: min(expanded.width, window.bounds.width),
                height: min(expanded.height, window.bounds.height))
        }
        #endif
        return expanded
    }

    var body: some View {
        GeometryReader { proxy in
            // 不在外层 ignoresSafeArea：否则 proxy.safeAreaInsets
            // 恒 0，返回钮叠到状态栏时间上。尺寸按全屏算，
            // 背景自带 ignoresSafeArea 铺满。
            // 宿主全屏 cover ignoresSafeArea 时 proxy 安全区为 0，
            // 取 key window 安全区兜底（同 PlayerChrome），否则
            // 返回钮叠状态栏时间、与首页站点钮不对齐。
            let insets = Self.resolvedInsets(proxy.safeAreaInsets)
            // 全屏尺寸取窗口 bounds 封顶：宿主 ignoresSafeArea
            // 时 proxy 已是全屏尺寸，再加安全区会把 size 撑大
            // （横屏左右安全区各一份，整体右移、进度条出屏，
            // 用户 2026-12-15 截图）；proxy 是安全区尺寸时
            // proxy+insets 正好等于窗口。两种情况取小者。
            let size = Self.fullScreenSize(proxySize: proxy.size,
                                           insets: insets)
            ZStack {
                // 点按呼出控制栏挂背景层（控件之下）：祖先
                // simultaneousGesture 在 iPad 取消 SwiftUI
                // 按钮按压（2026-12-19 点播面实证）。
                background
                    .contentShape(Rectangle())
                    .onTapGesture { showControls() }
                Group {
                    if size.height >= size.width {
                        portraitLayout(size: size, insets: insets)
                    } else {
                        landscapeLayout(size: size, insets: insets)
                    }
                }
                .environment(\.pageIsActive,
                             !showLyricSearch && !showMarkPopup && !showQueue && !showOptions)
                topBar(insets: insets, size: size)
                if showOptions {
                    optionsPopup(insets: insets, size: size)
                }
                if showMarkPopup {
                    markPopup(insets: insets)
                }
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.35),
                   value: controlsVisible)
        .task(id: interactionToken) { await autoHideControls() }
        .onChange(of: showMarkPopup) { _, shown in
            if !shown { showControls() }
        }
        .onChange(of: showLyricSearch) { _, shown in
            if !shown { showControls() }
        }
        .onChange(of: showQueue) { _, shown in
            if !shown { showControls() }
        }
        .onChange(of: showOptions) { _, shown in
            if !shown { showControls() }
        }
        .onChange(of: scrubSeconds) { _, scrubbing in
            if scrubbing == nil { showControls() }
        }
        .environment(\.colorScheme, .dark)
        .task(id: info.posterURL) { await loadArtwork() }
        .onAppear {
            let marks = AppSettings.skipMarks(show: info.title)
            skipIntroSeconds = marks.intro
            skipOutroSeconds = marks.outro
        }
        .onChange(of: skipIntroSeconds) { _, _ in
            AppSettings.setSkipMarks(show: info.title,
                                     intro: skipIntroSeconds,
                                     outro: skipOutroSeconds)
        }
        .onChange(of: skipOutroSeconds) { _, _ in
            AppSettings.setSkipMarks(show: info.title,
                                     intro: skipIntroSeconds,
                                     outro: skipOutroSeconds)
        }
        .task(id: lyricKey) { await loadLyrics() }
        .sheet(isPresented: $showLyricSearch) {
            lyricCandidateSheet
        }
        .sheet(isPresented: $showQueue) {
            queueSheet
        }
    }

    // MARK: 背景（模糊封面 + 黑 0.2 + 白色流光，无封面流光底）

    @ViewBuilder
    private var background: some View {
        ZStack {
            Color.black
            if let artwork {
                Color.clear
                    .overlay {
                        // 模糊 72→40、罩层 0.2→0.32、饱和
                        // 1.15（用户 2026-12-15）：海报是竖图
                        // fill 裁切放大倍率比专辑方图大、本身
                        // 又多亮色，同参数下轮廓被糊没且发白。
                        platformImage(artwork)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .saturation(1.15)
                            .blur(radius: 40)
                    }
                    .overlay { Color.black.opacity(0.32) }
                    .overlay { AudioWhiteFlowingLight(paused: showLyricSearch || showMarkPopup || showQueue) }
                    .clipped()
            } else {
                AudioWhiteFlowingLight(paused: showLyricSearch || showMarkPopup || showQueue)
            }
        }
        .ignoresSafeArea()
    }

    private func platformImage(_ image: PlatformImage) -> Image {
        #if os(macOS)
        Image(nsImage: image)
        #else
        Image(uiImage: image)
        #endif
    }

    private func loadArtwork() async {
        artwork = nil
        guard let url = info.posterURL else { return }
        let cacheKey = url.absoluteString + "|800"
        if let cached = ImageCache.shared.get(forKey: cacheKey) {
            artwork = cached
            return
        }
        if let image = try? await ImageLoader.shared.load(url: url, maxPixelSize: 800),
           !Task.isCancelled {
            ImageCache.shared.set(image, forKey: cacheKey)
            artwork = image
        }
    }

    // MARK: 顶栏一行（左返回 / 右三点选项，同高同玻璃圆钮）
    //
    // 返回钮同详情返回钮（clear 玻璃、44×44）；三点钮与它
    // 同行右侧对齐（用户 2026-12-26），菜单三项照安卓
    // 底部四键里的循环/列表/收藏（投屏不搬）：循环行显
    // 当前档、点按轮换下一档；收藏行以实心心+「取消收藏」
    // 显已收藏态。两钮都不随控制栏 5 秒隐藏。

    private func topBar(insets: EdgeInsets, size: CGSize) -> some View {
        VStack {
            HStack {
                Button {
                    info.onBack()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                        .glassCircle(interactive: true, clear: true)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("返回")
                Spacer()
                optionsMenu
            }
            Spacer()
        }
        // 钉死与首页站点圆钮同坐标同尺寸：安全区内 top 8、
        // leading 16、44×44。宿主 ignoresSafeArea 时 proxy
        // 顶即屏顶，必须自己加回顶部安全区（竖屏灵动岛下
        // 写死兜底 59，横屏对齐站点钮 top 8）。
        .padding(.top, Self.pinnedTopInset(insets, size: size) + 8)
        .padding(.leading, insets.leading + 16)
        .padding(.trailing, insets.trailing + 16)
        .onAppear {
            AppDiagnosticStore.shared.audioInsetNote =
                "音频返回钮 inset top=\(Int(insets.top)) leading=\(Int(insets.leading)) 钉死top=\(Int(Self.pinnedTopInset(insets, size: size) + 8))"
        }
    }

    private var optionsMenu: some View {
        Button {
            withAnimation(reduceMotion ? nil
                          : .easeInOut(duration: 0.2)) {
                showOptions.toggle()
            }
            showControls()
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.white)
                // 竖排三点与首页顶栏搜索设置钮同形态。
                .rotationEffect(.degrees(90))
                .frame(width: 44, height: 44)
                .glassCircle(interactive: true, clear: true)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("更多选项")
    }

    /// 三点选项弹窗（自绘玻璃卡，不用 SwiftUI Menu）：
    /// Menu 内容随父视图高频重绘（进度/歌词 tick）重建，
    /// 真机表现为文字闪烁、首点被重绘吞掉要点两次，
    /// 且 Menu 选中必自动关闭（用户 2026-12-26 视频反馈）。
    /// 自绘卡只读 playMode/isCollected/队列数三个低频值，
    /// 父视图重绘不重建行；循环/收藏点选后保持打开并
    /// 原地更新文案；任一选项点了都不关（播放列表
    /// sheet 打开时弹窗保持、sheet 关后仍在），只有
    /// 点空白位置才关闭（用户 2026-12-26 澄清）。
    private func optionsPopup(insets: EdgeInsets,
                              size: CGSize) -> some View {
        ZStack {
            Color.black.opacity(0.001)
                .ignoresSafeArea()
                .onTapGesture {
                    withAnimation(reduceMotion ? nil
                                  : .easeInOut(duration: 0.2)) {
                        showOptions = false
                    }
                }
            VStack {
                HStack {
                    Spacer()
                    VStack(spacing: 0) {
                        markRow(icon: playMode.icon,
                                title: "循环模式：\(playMode.label)",
                                value: nil) {
                            playMode = playMode.next
                            AppSettings.musicPlayMode = playMode
                            showControls()
                        }
                        markRow(icon: "music.note.list",
                                title: info.queueNames.isEmpty
                                    ? "播放列表"
                                    : "播放列表（\(info.queueNames.count)首）",
                                value: nil,
                                enabled: !info.queueNames.isEmpty
                                    && info.onSelectQueue != nil) {
                            showQueue = true
                            showControls()
                        }
                        markRow(icon: "text.magnifyingglass",
                                title: "搜索歌词",
                                value: nil) {
                            showLyricSearch = true
                            Task { await searchCandidates() }
                            showControls()
                        }
                        markRow(icon: info.isCollected
                                    ? "heart.fill" : "heart",
                                title: info.isCollected
                                    ? "取消收藏" : "收藏",
                                value: nil,
                                enabled: info.onToggleCollect != nil) {
                            info.onToggleCollect?()
                            showControls()
                        }
                    }
                    .frame(width: 216)
                    .padding(.vertical, 6)
                    .trueGlass(in: RoundedRectangle(cornerRadius: 18),
                               interactive: true, clear: true)
                }
                .padding(.trailing, insets.trailing + 16)
                Spacer()
            }
            // 三点钮正下方：顶栏行 top+8 高 44，卡顶再留 8。
            .padding(.top, Self.pinnedTopInset(insets, size: size)
                     + 8 + 44 + 8)
        }
        .transition(.opacity)
    }

    // MARK: 播放列表（照安卓底部弹窗：当前曲主题色加粗+
    // 播放图标、打开自动滚到当前曲、点选关弹窗切歌、无删除）

    private var queueSheet: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                List {
                    ForEach(Array(info.queueNames.enumerated()),
                            id: \.offset) { index, name in
                        let current = index == info.queueIndex
                        Button {
                            showQueue = false
                            info.onSelectQueue?(index)
                        } label: {
                            HStack(spacing: 10) {
                                Text(name.isEmpty
                                        ? "第 \(index + 1) 首" : name)
                                    .font(.system(
                                        size: 16,
                                        weight: current
                                            ? .bold : .regular))
                                    .foregroundStyle(current
                                        ? AppTheme.primary : Color.primary)
                                    .lineLimit(1)
                                Spacer()
                                if current {
                                    Image(systemName: "play.fill")
                                        .font(.system(size: 14,
                                                      weight: .semibold))
                                        .foregroundStyle(AppTheme.primary)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .id(index)
                    }
                }
                .onAppear {
                    if info.queueNames.indices
                        .contains(info.queueIndex) {
                        proxy.scrollTo(info.queueIndex, anchor: .center)
                    }
                }
            }
            .navigationTitle("播放列表")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { showQueue = false } label: { Text("关闭") }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private static func pinnedTopInset(_ insets: EdgeInsets,
                                       size: CGSize) -> CGFloat {
        if insets.top > 0 { return insets.top }
        return size.height >= size.width ? 59 : 0
    }

    /// 点任意处/操作控件：唤回控制栏并重置 5 秒计时。
    private func showControls() {
        if !controlsVisible { controlsVisible = true }
        interactionToken += 1
    }

    /// 5 秒无动作隐藏控制栏；片头片尾弹窗、歌词搜索、
    /// 拖进度期间不隐藏，顺延到下一轮计时。
    private func autoHideControls() async {
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            if Task.isCancelled { return }
            if showMarkPopup || showLyricSearch || showQueue || showOptions
                || scrubSeconds != nil {
                continue
            }
            controlsVisible = false
            return
        }
    }

    /// 歌词块高度：行高 22·倍率、行距 6·倍率+额外行距。
    private static func lyricBlockHeight(lineCount: Int, scale: CGFloat,
                                         extraSpacing: CGFloat = 0) -> CGFloat {
        CGFloat(lineCount) * 22 * scale
            + CGFloat(max(lineCount - 1, 0)) * (6 * scale + extraSpacing)
    }

    // MARK: 竖屏布局（唱片→歌名/歌手/六行歌词→进度→五键）
    //
    // 文字三块（用户 2026-12-17）：整体上移到距唱片下沿一行
    // 歌词行高处，字号按「唱片下沿到进度条」的可用高度等比
    // 放大填满——旧块高 218（标题 56+歌词 162）+一行行高 22
    // 为基准倍率 1，iPad 竖屏唱片缩小后空档大、倍率约 1.5，
    // iPhone 约 1.1；上限 1.75 防超大屏字过大，余量留作
    // 末行歌词与进度条间距。iPad 控制栏隐藏时布局不回缩，
    // 仍六行、位置不变；手机隐藏时文字随之放大填满到
    // 原控制栏底距处（用户 2026-12-17），仍六行、距唱片
    // 仍一行歌词行高，唤回时缩回显示倍率。

    private func portraitLayout(size: CGSize, insets: EdgeInsets) -> some View {
        let width = min(size.width - 48, 960)
        let controlsWidth = min(width - 16, 420)
        let controlScale = min(1.15, max(0.95, controlsWidth / 356))
        let controlsHeight = (52 + 12 + 82 + 16) * controlScale
        let portraitDiscBox = max(min(width, size.height - insets.top - insets.bottom
                              - controlsHeight - 56 - 162 - 40 - 27), 160)
        // iPad 竖屏（宽≥600，同详情页判定）唱片改与横屏一样大
        // （用户 2026-12-17）：把横屏公式的宽高互换代入——
        // 横屏宽=竖屏高、横屏高=竖屏宽，iPad 上下安全区旋转
        // 不变。iPhone 竖屏维持原尺寸。
        let landscapeDiscBox = max(min(size.height * 0.44,
                                       size.width - insets.top - insets.bottom - 16), 160)
        let discBox = size.width >= 600
            ? min(portraitDiscBox, landscapeDiscBox) : portraitDiscBox
        // 唱片上沿钉在原位置：框内唱片顶距框顶 0.16·框
        // （圆心 0.56·框 − 半径 0.40·框，见 VinylArtworkView），
        // 框缩小后下移 0.16·(原框−新框) 补回。
        let discTopOffset = (portraitDiscBox - discBox) * 0.16
        let topPad = insets.top + 52
        // 唱片下沿（圆心 0.56·框+半径 0.40·框=0.96·框）与
        // 进度条顶（底锚定：底距+五键+间隔+进度高）的绝对位置，
        // 两者之间即文字三块可用高度。
        let discBottomY = topPad + discTopOffset + discBox * 0.96
        let progressTopY = size.height - (insets.bottom + 16)
            - (82 + 12 + 52) * controlScale
        let visibleTextScale = min(max((progressTopY - discBottomY) / (218 + 22),
                                       0.95), 1.75)
        // 手机（宽<600）隐藏倍率：可用高度延到原控制栏
        // 底边（底距 insets.bottom+16 与显示时一致），
        // 同公式填满、上限同 1.75。iPhone 16 Pro Max
        // 约 1.10→1.75，歌名约 22→35、歌词约 19/17→30/26。
        let hiddenBottomY = size.height - (insets.bottom + 16)
        let hiddenTextScale = min(max((hiddenBottomY - discBottomY) / (218 + 22),
                                      visibleTextScale), 1.75)
        let textScale = size.width < 600 && !controlsVisible
            ? hiddenTextScale : visibleTextScale
        let discGap = 22 * textScale
        return ZStack(alignment: .bottom) {
            VStack(spacing: 0) {
                Color.clear.frame(height: topPad)
                VinylArtworkView(image: artwork, isPlaying: playback.isPlaying,
                                 progressFraction: progressFraction)
                    .frame(width: discBox, height: discBox)
                    .offset(y: discTopOffset)
                    // 占位只到唱片下沿，文字随即上移贴近；
                    // 唱臂/阴影溢出框外不裁剪。
                    .frame(width: portraitDiscBox,
                           height: discTopOffset + discBox * 0.96,
                           alignment: .top)
                Color.clear.frame(height: discGap)
                titleBlock(scale: textScale, horizontalPadding: 48)
                lyricPreview(lineCount: 6, scale: textScale)
                    .frame(width: controlsWidth,
                           height: Self.lyricBlockHeight(lineCount: 6,
                                                         scale: textScale))
                Spacer(minLength: 0)
            }
            .frame(width: size.width, height: size.height)
            controlsBar(width: controlsWidth, scale: controlScale)
                .padding(.bottom, insets.bottom + 16)
        }
        .frame(width: size.width, height: size.height)
    }

    /// 控制栏：进度条+五键，5 秒无动作淡出（占位保留、
    /// 隐藏时不拦截点按，点任意处唤回）。
    private func controlsBar(width: CGFloat, scale: CGFloat) -> some View {
        VStack(spacing: 0) {
            progressRow(width: width, scale: scale)
            Color.clear.frame(height: 12 * scale)
            transportRow(width: width, scale: scale)
        }
        .opacity(controlsVisible ? 1 : 0)
        .allowsHitTesting(controlsVisible)
    }

    // MARK: 横屏布局（左唱片、右歌名/歌手/歌词，控制栏底锚定）
    //
    // 文字三块（用户 2026-12-17）：整体放大，歌名到屏顶距离
    // 比旧布局（上下 Spacer 平分余量）缩小 1/3；倍率取
    // 「控制栏显示时六行不压进度条」与「隐藏时八行填满
    // 歌名顶距—屏底同距」两约束的小者，上限 1.6
    // （iPad 约 1.6、iPhone 约 1.05）。隐藏时歌词扩到八行、
    // 行距撑开使第八行下沿到屏底距离=歌名到屏顶距离，
    // iPad 歌名位置与字号不变，只多两行、行距变宽；
    // 手机隐藏时字号随之放大到八行约束倍率（用户
    // 2026-12-17，iPhone 16 Pro Max 约 1.07→1.39，
    // 歌名约 21→28、歌词约 18/16→24/21），歌名顶距
    // 不变、第八行下沿仍与歌名顶距对称，余量摊行距。

    private func landscapeLayout(size: CGSize, insets: EdgeInsets) -> some View {
        let discBox = max(min(size.width * 0.44, size.height - insets.top - insets.bottom - 16), 160)
        let rightWidth = max(size.width - discBox - insets.leading - insets.trailing - 72, 280)
        let controlsWidth = min(rightWidth, 460)
        let controlScale = min(1.0, max(0.72, size.height * 0.62 / 280))
        // 唱片圆心对齐屏幕高度中心（用户 2026-12-17）：框在
        // 上下 padding 区内居中，框心比屏心偏 (top−bottom)/2；
        // 框内圆心又下移 0.06·框（见 VinylArtworkView），
        // 两项一并上移抵消。唱臂/阴影随整框同移，右侧不动。
        let discCenterOffsetY = -(discBox * 0.06
                                  + (insets.top - insets.bottom) / 2)
        let topPad = insets.top + 8
        let bottomPad = insets.bottom + 8
        // 旧布局歌名顶距：内容区内上下 Spacer 平分余量
        // （旧固定高=标题56+间隔18+歌词150+控制栏146·倍率）。
        let contentHeight = size.height - topPad - bottomPad
        let oldFixed = 56 + 18 + 150 + 146 * controlScale
        let oldTitleTopY = topPad + max((contentHeight - oldFixed) / 2, 0)
        let titleTopY = oldTitleTopY * 2 / 3
        let progressTopY = size.height - bottomPad - 146 * controlScale
        // 旧文字块高：标题56+间隔18+歌词（六行162/八行218）。
        let visibleScale = (progressTopY - titleTopY) / (56 + 18 + 162)
        let hiddenScale = (size.height - 2 * titleTopY) / (56 + 18 + 218)
        let sharedScale = min(max(min(visibleScale, hiddenScale), 0.95), 1.6)
        // 手机（高<600，iPad 横屏高≥744）显隐两档倍率；
        // iPad 维持显隐同倍率。隐藏倍率不低于显示倍率。
        let phoneVisibleScale = min(max(visibleScale, 0.95), 1.6)
        let phoneHiddenScale = min(max(hiddenScale, phoneVisibleScale), 1.6)
        let textScale = size.height < 600
            ? (controlsVisible ? phoneVisibleScale : phoneHiddenScale)
            : sharedScale
        let lineCount = controlsVisible ? 6 : 8
        // 隐藏时把余量摊进七道行距，第八行下沿落到
        // 距屏底 titleTopY 处；显示时行距保持基准。
        let hiddenBlock = (56 + 18) * textScale
            + Self.lyricBlockHeight(lineCount: 8, scale: textScale)
        let extraSpacing = controlsVisible ? 0
            : max((size.height - 2 * titleTopY - hiddenBlock) / 7, 0)
        return HStack(spacing: 24) {
            VinylArtworkView(image: artwork, isPlaying: playback.isPlaying,
                             progressFraction: progressFraction)
                .frame(width: discBox, height: discBox)
                .offset(y: discCenterOffsetY)
            ZStack(alignment: .bottom) {
                VStack(spacing: 0) {
                    Color.clear.frame(height: max(titleTopY - topPad, 0))
                    titleBlock(scale: textScale, horizontalPadding: 0)
                        .frame(width: controlsWidth)
                    Color.clear.frame(height: 18 * textScale)
                    lyricPreview(lineCount: lineCount, scale: textScale,
                                 extraSpacing: extraSpacing)
                        .frame(width: controlsWidth,
                               height: Self.lyricBlockHeight(
                                   lineCount: lineCount, scale: textScale,
                                   extraSpacing: extraSpacing))
                    Spacer(minLength: 0)
                }
                controlsBar(width: controlsWidth, scale: controlScale)
            }
            .frame(width: rightWidth, height: contentHeight)
        }
        .padding(.leading, insets.leading + 24)
        .padding(.trailing, insets.trailing + 24)
        .padding(.top, topPad)
        .padding(.bottom, bottomPad)
        .frame(width: size.width, height: size.height)
    }

    /// 歌名+歌手：基准歌名 20 semibold、歌手 15、块高 56，
    /// 按横竖屏算出的倍率整体放大。
    private func titleBlock(scale: CGFloat,
                            horizontalPadding: CGFloat) -> some View {
        VStack(spacing: 2 * scale) {
            Text(info.title.isEmpty ? "正在播放" : info.title)
                .font(.system(size: 20 * scale, weight: .semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(info.episode)
                .font(.system(size: 15 * scale))
                .foregroundStyle(.white.opacity(0.62))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .frame(minHeight: 56 * scale)
        .padding(.horizontal, horizontalPadding)
        .padding(.bottom, 2 * scale)
    }

    // MARK: 歌词预览（当前行居中高亮，上下行淡显）

    private var activeLyricIndex: Int {
        guard !lyricLines.isEmpty else { return -1 }
        var index = -1
        for (offset, line) in lyricLines.enumerated() {
            if line.time <= displayTime { index = offset } else { break }
        }
        return index
    }

    @ViewBuilder
    private func lyricPreview(lineCount: Int, scale: CGFloat,
                              extraSpacing: CGFloat = 0) -> some View {
        if lyricLines.isEmpty {
            VStack {
                Spacer()
                if lyricStatus == .searching {
                    HStack(spacing: 8) {
                        YimiPetalLoadingView(size: 18)
                        Text("正在搜索歌词…")
                            .font(.system(size: 15 * scale))
                            .foregroundStyle(.white.opacity(0.55))
                    }
                } else {
                    Text("暂无歌词")
                        .font(.system(size: 15 * scale))
                        .foregroundStyle(.white.opacity(0.55))
                }
                Spacer()
            }
        } else {
            let active = max(activeLyricIndex, 0)
            let start = min(max(active - lineCount / 2, 0),
                            max(lyricLines.count - lineCount, 0))
            VStack(spacing: 6 * scale + extraSpacing) {
                ForEach(start..<min(start + lineCount, lyricLines.count), id: \.self) { index in
                    Text(lyricLines[index].text)
                        .font(index == active
                              ? .system(size: 17 * scale, weight: .semibold)
                              : .system(size: 15 * scale))
                        .foregroundStyle(.white.opacity(index == active ? 1 : 0.55))
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .frame(minHeight: 22 * scale)
                        .animation(reduceMotion ? nil : .easeInOut(duration: 0.25),
                                   value: active)
                }
            }
            .frame(maxWidth: .infinity)
        }
    }

    // MARK: 进度条（可拖，松开 seek；左已播右剩余）

    private func progressRow(width: CGFloat, scale: CGFloat) -> some View {
        VStack(spacing: 5) {
            GeometryReader { proxy in
                let trackWidth = proxy.size.width
                let fraction = playback.duration > 0
                    ? min(max(displayTime / playback.duration, 0), 1) : 0
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.25))
                    Capsule().fill(.white)
                        .frame(width: trackWidth * fraction)
                    if scrubSeconds != nil {
                        Circle().fill(.white)
                            .frame(width: 13, height: 13)
                            .shadow(color: .black.opacity(0.3), radius: 2, y: 1)
                            .offset(x: trackWidth * fraction - 6.5)
                    }
                }
                .frame(height: 7 * scale)
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            guard playback.duration > 0 else { return }
                            let ratio = min(max(value.location.x / trackWidth, 0), 1)
                            scrubSeconds = ratio * playback.duration
                        }
                        .onEnded { _ in
                            if let scrubSeconds {
                                playback.onSeekTo(scrubSeconds)
                            }
                            scrubSeconds = nil
                        }
                )
            }
            .frame(height: 24)
            HStack {
                Text(Self.clock(displayTime))
                Spacer()
                Text(playback.duration > 0
                     ? "-\(Self.clock(max(playback.duration - displayTime, 0)))"
                     : "--:--")
            }
            .font(.footnote.monospacedDigit())
            .foregroundStyle(.white.opacity(0.55))
        }
        .frame(width: width, height: 52 * scale)
    }

    static func clock(_ seconds: Double) -> String {
        let total = max(0, Int(seconds))
        if total >= 3600 {
            return String(format: "%d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
        }
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    // MARK: 五键控制行（倍速/上一集/播放/下一集/片头片尾）

    private func transportRow(width: CGFloat, scale: CGFloat) -> some View {
        HStack(spacing: 0) {
            speedButton(width: width / 5, scale: scale)
            transportButton(icon: "backward.end.fill", label: "上一集",
                            size: 28, width: width / 5, scale: scale,
                            enabled: info.canPrevious) {
                info.onPrevious?()
            }
            ZStack {
                transportButton(icon: playback.isPlaying ? "pause.fill" : "play.fill",
                                label: playback.isPlaying ? "暂停" : "播放",
                                size: 40, width: width / 5, scale: scale,
                                enabled: true) {
                    playback.onTogglePlayPause()
                }
                if playback.isPreparing {
                    YimiPetalLoadingView(size: 30)
                        .allowsHitTesting(false)
                }
            }
            transportButton(icon: "forward.end.fill", label: "下一集",
                            size: 28, width: width / 5, scale: scale,
                            enabled: info.canNext) {
                info.onNext?()
            }
            transportButton(icon: "timer", label: "片头片尾",
                            size: 20, width: width / 5, scale: scale,
                            enabled: true, active: skipIntroSeconds > 0 || skipOutroSeconds > 0) {
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                    showMarkPopup.toggle()
                }
            }
        }
        .frame(width: width, height: 82 * scale)
    }

    /// 倍速圆钮：1.0→1.5→2.0→3.0→1.0 循环（纯音频上限 3x），
    /// >1 种子色高亮；与播放器同一会话速度，切回视频不丢。
    private func speedButton(width: CGFloat, scale: CGFloat) -> some View {
        Button {
            let cycle: [Float] = [1.0, 1.5, 2.0, 3.0] // 纯音频上限 3x
            let next = cycle.first { $0 > playback.rate + 0.01 } ?? 1.0
            playback.onSelectRate(next)
        } label: {
            Text(String(format: "%.1fx", playback.rate))
                .font(.system(size: 17 * scale,
                              weight: playback.rate > 1 ? .bold : .semibold))
                .foregroundStyle(playback.rate > 1 ? AppTheme.primary : .white)
                .frame(width: width, height: 82 * scale)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("倍速")
    }

    private func transportButton(icon: String, label: String, size: CGFloat,
                                 width: CGFloat, scale: CGFloat, enabled: Bool,
                                 active: Bool = false,
                                 action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: size * scale, weight: .semibold))
                .foregroundStyle(active ? AppTheme.primary : .white)
                .frame(width: width, height: 82 * scale)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.35)
        .accessibilityLabel(label)
    }

    // MARK: 片头片尾弹窗（照 YMBox：右下玻璃卡四行）

    private func markPopup(insets: EdgeInsets) -> some View {
        ZStack {
            Color.black.opacity(0.001)
                .ignoresSafeArea()
                .onTapGesture {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                        showMarkPopup = false
                    }
                }
            VStack {
                Spacer()
                HStack {
                    Spacer()
                    VStack(spacing: 0) {
                        markRow(icon: "forward.end.alt.fill", title: "设为片头",
                                value: skipIntroSeconds > 0
                                    ? Self.clock(Double(skipIntroSeconds)) : nil) {
                            skipIntroSeconds = min(max(Int(playback.currentTime), 0), 300)
                            showMarkPopup = false
                        }
                        markRow(icon: "backward.end.alt.fill", title: "设为片尾",
                                value: skipOutroSeconds > 0
                                    ? Self.clock(Double(skipOutroSeconds)) : nil) {
                            if playback.duration > playback.currentTime {
                                skipOutroSeconds = min(
                                    max(Int(playback.duration - playback.currentTime), 0), 300)
                            }
                            showMarkPopup = false
                        }
                        markRow(icon: "text.magnifyingglass", title: "搜索歌词",
                                value: nil) {
                            showMarkPopup = false
                            showLyricSearch = true
                            Task { await searchCandidates() }
                        }
                        markRow(icon: "trash", title: "清空", value: nil,
                                danger: true,
                                enabled: skipIntroSeconds > 0 || skipOutroSeconds > 0) {
                            skipIntroSeconds = 0
                            skipOutroSeconds = 0
                            showMarkPopup = false
                        }
                    }
                    .frame(width: 196)
                    .padding(.vertical, 6)
                    .trueGlass(in: RoundedRectangle(cornerRadius: 18),
                               interactive: true, clear: true)
                }
                .padding(.trailing, insets.trailing + 16)
                .padding(.bottom, insets.bottom + 150)
            }
        }
    }

    private func markRow(icon: String, title: String, value: String?,
                         danger: Bool = false, enabled: Bool = true,
                         action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .medium))
                    .frame(width: 22)
                Text(title)
                    .font(.system(size: 15, weight: .medium))
                Spacer()
                if let value {
                    Text(value)
                        .font(.system(size: 13).monospacedDigit())
                        .foregroundStyle(.white.opacity(0.6))
                }
            }
            .foregroundStyle(danger ? Color.red : .white)
            .padding(.horizontal, 14)
            .frame(height: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.35)
    }

    // MARK: 歌词加载 / 搜索候选

    private func loadLyrics() async {
        let title = info.title
        let episode = info.episode
        let key = LyricsService.cacheKey(title: title, episode: episode)
        // 同歌已加载：任务因口径/重建重跑也不重搜。
        if loadedLyricKey == key, lyricStatus == .loaded {
            return
        }
        if let remembered = LyricsService.rememberedChoice(
            title: title, episode: episode) {
            lyricLines = remembered.lines
            lyricStatus = .loaded
            loadedLyricKey = key
            return
        }
        // 会话缓存：音频页重建/切歌切回/口径变化直接命中，
        // 不再七源重搜（用户 2026-12-17 重新匹配+卡一下）。
        if case .hit(let cached) = LyricsService.cachedAutoMatch(
            title: title, episode: episode) {
            lyricLines = cached?.lines ?? []
            lyricStatus = cached == nil ? .none : .loaded
            loadedLyricKey = key
            return
        }
        // 真换歌才清旧歌词显搜索中；同歌重搜（未找到缓存
        // 过期）保留现状不闪。
        if loadedLyricKey != key {
            lyricLines = []
            lyricStatus = .searching
        }
        var applied = false
        await LyricsService.search(
            title: title, episode: episode,
            duration: playback.duration
        ) { found, complete in
            guard !applied, let best = found.first else {
                if complete, !applied, lyricLines.isEmpty {
                    lyricStatus = .none
                    loadedLyricKey = key
                    LyricsService.storeAutoMatch(
                        nil, title: title, episode: episode)
                }
                return applied
            }
            // 高分先到先用并停掉其余源；全部完成取最高分，
            // 避免低分结果抢先锁定。
            if best.score >= 90 || complete {
                if best.score >= 50 {
                    lyricLines = best.lines
                    lyricStatus = .loaded
                    loadedLyricKey = key
                    applied = true
                    LyricsService.storeAutoMatch(
                        best, title: title, episode: episode)
                    // 高分自动匹配落盘记住，下次进音频页/重开
                    // App 直接用；手动搜索选择可覆盖。
                    if best.score >= 90 {
                        LyricsService.remember(
                            best, title: title, episode: episode)
                    }
                } else if complete {
                    lyricStatus = .none
                    loadedLyricKey = key
                    LyricsService.storeAutoMatch(
                        nil, title: title, episode: episode)
                }
            }
            return applied
        }
    }

    private func searchCandidates() async {
        candidates = []
        candidatesSearching = true
        await LyricsService.search(
            title: info.title, episode: info.episode,
            duration: playback.duration
        ) { found, complete in
            candidates = found
            candidatesSearching = !complete
            return false
        }
        candidatesSearching = false
    }

    private var lyricCandidateSheet: some View {
        NavigationStack {
            List {
                if candidatesSearching {
                    HStack(spacing: 10) {
                        YimiPetalLoadingView(size: 20)
                        Text("正在搜索歌词…")
                            .foregroundStyle(.secondary)
                    }
                }
                if !candidatesSearching, candidates.isEmpty {
                    Text("未找到歌词")
                        .foregroundStyle(.secondary)
                }
                ForEach(candidates) { candidate in
                    Button {
                        lyricLines = candidate.lines
                        lyricStatus = .loaded
                        loadedLyricKey = LyricsService.cacheKey(
                            title: info.title, episode: info.episode)
                        LyricsService.remember(candidate, title: info.title,
                                               episode: info.episode)
                        showLyricSearch = false
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(candidate.trackName)
                                .font(.system(size: 16, weight: .medium))
                                .foregroundStyle(.primary)
                            Text([candidate.artistName, candidate.source]
                                .filter { !$0.isEmpty }.joined(separator: " · "))
                                .font(.system(size: 13))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .navigationTitle("搜索歌词")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { showLyricSearch = false } label: { Text("关闭") }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

// MARK: - 唱片本体（Yimi Music VinylArtworkView 照搬，封面只转封面层）

struct VinylArtworkView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.pageIsActive) private var pageIsActive
    @Environment(\.scenePhase) private var scenePhase

    let image: PlatformImage?
    let isPlaying: Bool
    let progressFraction: Double

    // 封面旋转走 Core Animation 图层动画（SpinningCoverView），
    // 不再 TimelineView 60fps 逐帧重建整个唱片 ZStack——旧实现
    // 每帧重绘阴影模糊/碟图/封面裁剪/唱臂，是旋转卡帧根因。
    var body: some View {
        GeometryReader { geometry in
            let size = min(geometry.size.width, geometry.size.height)
            let discSize = size * 0.80
            let center = CGPoint(x: geometry.size.width / 2,
                                 y: geometry.size.height / 2 + size * 0.06)
            ZStack {
                // 阴影（用户 2026-12-15 两轮）：原 0.8 太浅、
                // 0.95 太重，取中间 0.88，模糊/大小/下移
                // 同步回调一半。
                Ellipse()
                    .fill(Color.black.opacity(0.88))
                    .frame(width: discSize * 0.95, height: discSize * 0.95)
                    .blur(radius: discSize * 0.04)
                    .position(x: center.x, y: center.y + discSize * 0.045)
                Image("VinylDisc")
                    .resizable()
                    .scaledToFit()
                    .frame(width: discSize, height: discSize)
                    .position(x: center.x, y: center.y)
                cover(size: discSize)
                    .position(x: center.x, y: center.y)
                Circle()
                    .fill(Color.black.opacity(0.85))
                    .overlay(Circle().stroke(Color.white.opacity(0.7), lineWidth: 1.5))
                    .frame(width: discSize * 0.045, height: discSize * 0.045)
                    .position(x: center.x, y: center.y)
                tonearm(size: discSize, center: center)
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
    }

    @ViewBuilder
    private func cover(size: CGFloat) -> some View {
        let diameter = size * 0.63
        ZStack {
            Circle().fill(Color.white.opacity(0.08))
            if let image {
                // 不加 appeared 门控：竖横分支重建时 onAppear 时序
                // 会让封面创建期算出 false 且后续同值更新被吞，
                // 永久不转（2026-12-23 竖屏实测）。representable
                // 挂载/卸载本身即可见性，pageIsActive+scenePhase 足够。
                SpinningCoverView(image: image,
                                  spinning: isPlaying && !reduceMotion && pageIsActive && scenePhase == .active)
                    .onChange(of: isPlaying) { _, _ in noteSpinCondition() }
                    .onChange(of: pageIsActive) { _, _ in noteSpinCondition() }
                    .onAppear { noteSpinCondition() }
            } else {
                Image(systemName: "music.note")
                    .font(.system(size: size * 0.12, weight: .light))
                    .foregroundStyle(.white.opacity(0.35))
            }
        }
        .frame(width: diameter, height: diameter)
        .clipShape(Circle())
        .overlay {
            Circle()
                .stroke(Color.white.opacity(0.24), lineWidth: max(1, size * 0.002))
                .padding(max(3, size * 0.03))
        }
    }

    private func noteSpinCondition() {
        AppDiagnosticStore.shared.audioSpinNote =
            "唱片旋转 isPlaying=\(isPlaying) reduceMotion=\(reduceMotion) "
            + "pageIsActive=\(pageIsActive) scenePhase=\(scenePhase) "
            + "spinning=\(isPlaying && !reduceMotion && pageIsActive && scenePhase == .active)"
    }

    private func tonearm(size: CGFloat, center: CGPoint) -> some View {
        // 唱臂素材 580x3280，转轴 (284, 724)；暂停 -5° 离开唱片，
        // 播放外圈 5°→内圈 19° 随进度内走（Yimi Music 口径）。
        let height = size * 0.76
        let width = height * 580 / 3280
        let anchor = UnitPoint(x: 284.0 / 580.0, y: 724.0 / 3280.0)
        let pivotX = center.x + size * 0.5
        let pivotY = center.y - size * 0.46
        let angle: Double = isPlaying ? 5 + 14 * min(max(progressFraction, 0), 1) : -5
        return Image("VinylTonearm")
            .resizable()
            .scaledToFit()
            .frame(width: width, height: height)
            .rotationEffect(.degrees(angle), anchor: anchor)
            .position(x: pivotX + (0.5 - anchor.x) * width,
                      y: pivotY + (0.5 - anchor.y) * height)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.7), value: angle)
    }
}

/// 封面旋转：CA 图层动画 36°/s（10s 一圈），暂停冻结当前角度、
/// 恢复续转；渲染在合成器完成，SwiftUI 不逐帧参与。
#if os(macOS)
private struct SpinningCoverView: NSViewRepresentable {
    let image: PlatformImage
    let spinning: Bool

    func makeNSView(context: Context) -> SpinningCoverNSView {
        let view = SpinningCoverNSView()
        view.update(image: image, spinning: spinning)
        return view
    }

    func updateNSView(_ view: SpinningCoverNSView, context: Context) {
        view.update(image: image, spinning: spinning)
    }
}

private final class SpinningCoverNSView: NSView {
    private let coverLayer = CALayer()
    private var currentImage: PlatformImage?
    private var spinning = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        coverLayer.contentsGravity = .resizeAspectFill
        coverLayer.masksToBounds = true
        layer?.addSublayer(coverLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        coverLayer.frame = bounds
        coverLayer.cornerRadius = min(bounds.width, bounds.height) / 2
    }

    func update(image: PlatformImage, spinning: Bool) {
        if currentImage !== image {
            currentImage = image
            coverLayer.contents = image
        }
        setSpinning(spinning)
    }

    private func setSpinning(_ on: Bool) {
        guard on != spinning else { return }
        spinning = on
        if on {
            if coverLayer.animation(forKey: "spin") == nil {
                let anim = CABasicAnimation(keyPath: "transform.rotation.z")
                anim.fromValue = 0
                anim.toValue = Double.pi * 2
                anim.duration = 10
                anim.repeatCount = .infinity
                anim.isRemovedOnCompletion = false
                coverLayer.add(anim, forKey: "spin")
            }
            let pausedTime = coverLayer.timeOffset
            coverLayer.speed = 1
            coverLayer.timeOffset = 0
            coverLayer.beginTime = 0
            let timeSincePause = coverLayer.convertTime(CACurrentMediaTime(), from: nil) - pausedTime
            coverLayer.beginTime = timeSincePause
        } else {
            let pausedTime = coverLayer.convertTime(CACurrentMediaTime(), from: nil)
            coverLayer.speed = 0
            coverLayer.timeOffset = pausedTime
        }
    }
}
#else
private struct SpinningCoverView: UIViewRepresentable {
    let image: PlatformImage
    let spinning: Bool

    func makeUIView(context: Context) -> SpinningCoverUIView {
        let view = SpinningCoverUIView()
        view.update(image: image, spinning: spinning)
        return view
    }

    func updateUIView(_ view: SpinningCoverUIView, context: Context) {
        view.update(image: image, spinning: spinning)
    }
}

private final class SpinningCoverUIView: UIView {
    private let coverLayer = CALayer()
    private var currentImage: PlatformImage?
    private var spinning = false
    private var currentAngle: Double = 0
    private var sampleGeneration = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        coverLayer.contentsGravity = .resizeAspectFill
        coverLayer.masksToBounds = true
        layer.addSublayer(coverLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        // 不用 frame：旋转 transform 非恒等时 frame 语义
        // 未定义、setter 会反推 bounds/position 干涉动画。
        coverLayer.bounds = CGRect(origin: .zero, size: bounds.size)
        coverLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        coverLayer.cornerRadius = min(bounds.width, bounds.height) / 2
        healSpinAnimationIfNeeded()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            // 离窗期间 CA 可能剥掉动画；入窗按当前角度重挂。
            if spinning {
                startSpinAnimation()
            }
        } else {
            currentAngle = presentationAngle()
        }
    }

    func update(image: PlatformImage, spinning: Bool) {
        if currentImage !== image {
            currentImage = image
            coverLayer.contents = image.cgImage
        }
        setSpinning(spinning)
    }

    private func healSpinAnimationIfNeeded() {
        guard spinning, window != nil,
              coverLayer.animation(forKey: "spin") == nil
        else { return }
        startSpinAnimation()
    }

    private func presentationAngle() -> Double {
        guard let transform = coverLayer.presentation()?.transform else {
            return currentAngle
        }
        return atan2(Double(transform.m12), Double(transform.m11))
    }

    private func setSpinning(_ on: Bool) {
        guard on != spinning
            || (on && coverLayer.animation(forKey: "spin") == nil)
        else { return }
        spinning = on
        if on {
            startSpinAnimation()
        } else {
            currentAngle = presentationAngle()
            coverLayer.removeAnimation(forKey: "spin")
            coverLayer.transform = CATransform3DMakeRotation(
                CGFloat(currentAngle), 0, 0, 1)
            noteAnimationDiagnostic(sample: "停")
        }
    }

    /// 不碰 layer speed/timeOffset/beginTime：旧实现初始启动就
    /// 按 Apple 暂停/恢复配方改图层时钟，离窗创建时
    /// convertTime 口径与入窗后父时钟不一致，本地时间可为负，
    /// 动画永远未开始（2026-12-23 横竖都不转、五值全真）。
    /// 改为动画自身 from 当前角度续转，暂停摘动画冻角度。
    private func startSpinAnimation() {
        coverLayer.speed = 1
        coverLayer.timeOffset = 0
        coverLayer.beginTime = 0
        coverLayer.transform = CATransform3DIdentity
        coverLayer.removeAnimation(forKey: "spin")
        let anim = CABasicAnimation(keyPath: "transform.rotation.z")
        anim.fromValue = currentAngle
        anim.toValue = currentAngle + Double.pi * 2
        anim.duration = 10
        anim.repeatCount = .infinity
        anim.isRemovedOnCompletion = false
        anim.fillMode = .forwards
        coverLayer.add(anim, forKey: "spin")
        noteAnimationDiagnostic(sample: "起")
        sampleGeneration += 1
        let generation = sampleGeneration
        let angle0 = presentationAngle()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            guard let self, generation == self.sampleGeneration else { return }
            let angle1 = self.presentationAngle()
            var delta = (angle1 - angle0) * 180 / Double.pi
            while delta < -180 { delta += 360 }
            while delta > 180 { delta -= 360 }
            self.noteAnimationDiagnostic(
                sample: String(format: "采样1.2s角度%.1f→%.1f Δ%.1f°",
                               angle0 * 180 / Double.pi,
                               angle1 * 180 / Double.pi, delta))
        }
    }

    private func noteAnimationDiagnostic(sample: String) {
        let keys = coverLayer.animationKeys()?.joined(separator: ",") ?? "无"
        if AppDiagnosticStore.shared.audioSpinNote.count > 600 {
            AppDiagnosticStore.shared.audioSpinNote = "唱片旋转"
        }
        AppDiagnosticStore.shared.audioSpinNote +=
            " | 动画[\(sample)] keys=\(keys) speed=\(coverLayer.speed) "
            + "timeOffset=\(coverLayer.timeOffset) beginTime=\(coverLayer.beginTime) "
            + String(format: "角度=%.1f°", presentationAngle() * 180 / Double.pi)
    }
}
#endif

/// 模糊背景上的白色流光（Yimi Music WhiteFlowingLight 照搬）。
private struct AudioWhiteFlowingLight: View {
    var paused: Bool = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.pageIsActive) private var pageIsActive
    @Environment(\.scenePhase) private var scenePhase
    @State private var appeared = false

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: reduceMotion || paused || !pageIsActive || !appeared || scenePhase != .active)) { context in
            let t = reduceMotion ? 0 : context.date.timeIntervalSinceReferenceDate
            GeometryReader { geo in
                ZStack {
                    mist(t: t, size: geo.size, speed: 0.38, phase: 0.6, opacity: 0.22)
                    mist(t: t, size: geo.size, speed: 0.30, phase: 3.4, opacity: 0.18)
                }
            }
        }
        .allowsHitTesting(false)
        .onAppear { appeared = true }
        .onDisappear { appeared = false }
    }

    private func mist(t: Double, size: CGSize, speed: Double,
                      phase: Double, opacity: Double) -> some View {
        Circle()
            .fill(Color.white.opacity(opacity))
            .frame(width: size.width * 1.1, height: size.width * 1.1)
            .blur(radius: 80)
            .position(
                x: size.width * (0.5 + 0.38 * sin(t * speed + phase)),
                y: size.height * (0.5 + 0.38 * cos(t * speed * 0.83 + phase))
            )
    }
}
